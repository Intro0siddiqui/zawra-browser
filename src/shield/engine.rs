//! Zawra Sieve — Native adblocking, scriptlet injection, and tracking protection engine.
//!
//! Powered by Brave's native `adblock` crate (MPL-2.0). Provides sub-microsecond
//! network request blocking, cosmetic element-hiding CSS injection, `document_start`
//! scriptlet injection (`json-prune`, `set-constant`, `abort-on-property-read`, `noopjs`),
//! per-domain toggles/whitelisting, external filter-list/resource loading from
//! `$XDG_DATA_HOME/zawra/filters/` (or `~/.local/share/zawra/filters/`), and C-ABI FFI
//! exports (`Zawra_Sieve_*`) for UIProcess (Zig/WPE) and WPENetworkProcess (C++).

use std::collections::HashMap;
use std::ffi::{c_char, c_int, CString};
use std::fs;
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime};

use adblock::cosmetic_filter_cache::UrlSpecificResources;
use adblock::lists::{FilterSet, ParseOptions};
use adblock::request::Request;
use adblock::resources::{MimeType, PermissionMask, Resource, ResourceType};
use adblock::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use base64::Engine as _;
use dashmap::DashMap;

use crate::bridge::ffi::c_str;

/// Estimated bandwidth saved per blocked ad request (50 KB).
pub const ESTIMATED_BYTES_PER_BLOCKED_REQUEST: u64 = 50 * 1024;

/// Decision made by Zawra Sieve for a network request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ShieldDecision {
    /// Request is safe and allowed to proceed.
    Allow,
    /// Request was blocked by an adblock filter rule.
    Block { filter: String },
    /// Request should be redirected to an alternate resource or data URI.
    Redirect(String),
}

/// Snapshot of Zawra Sieve operational statistics.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ShieldStats {
    pub blocked_count: u64,
    pub total_requests: u64,
    pub bytes_saved_estimate: u64,
}

/// Cosmetic element-hiding CSS and `document_start` scriptlet payload for a page URL.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CosmeticResources {
    /// Combined CSS rules (`selector1, selector2 { display: none !important; }`) if any.
    pub css: Option<String>,
    /// JavaScript scriptlet payload to inject at `document_start`, if any.
    pub injected_script: Option<String>,
}

/// Alias branding the native adblock engine as `ZawraSieve` while preserving `ZawraShield`.
pub type ZawraSieve = ZawraShield;

/// Global singleton instance of Zawra Sieve.
static GLOBAL_SHIELD: OnceLock<ZawraShield> = OnceLock::new();

/// Cached result of checking `ZAWRA_DISABLE_SIEVE` in the current process environment.
static SIEVE_DISABLED_BY_ENV: OnceLock<bool> = OnceLock::new();

fn parse_env_truthy(val: &str) -> bool {
    let trimmed = val.trim();
    trimmed == "1"
        || trimmed.eq_ignore_ascii_case("true")
        || trimmed.eq_ignore_ascii_case("yes")
        || trimmed.eq_ignore_ascii_case("on")
}

/// Returns `true` when `ZAWRA_DISABLE_SIEVE` is set to a truthy value
/// (`"1"`, `"true"`, `"yes"`, `"on"`, case-insensitive). Cached once per process via `OnceLock<bool>`.
pub fn is_sieve_disabled_by_env() -> bool {
    *SIEVE_DISABLED_BY_ENV.get_or_init(|| {
        crate::zrt::env_is_truthy("ZAWRA_DISABLE_SIEVE")
            || crate::zrt::env_get("ZAWRA_DISABLE_SIEVE")
                .map(|v| parse_env_truthy(&v))
                .unwrap_or(false)
    })
}

/// Built-in default filter rules covering major ad exchanges, trackers, telemetry,
/// YouTube ad endpoints, YouTube `json-prune` / `set-constant` scriptlets, and cosmetic hiding.
pub const DEFAULT_FILTER_RULES: &str = r#"
! ==============================================================================
! Zawra Sieve - Built-in Native Protection Rules
! ==============================================================================

! --- Major Ad Networks & Tracking Exchanges ---
||doubleclick.net^
||googleads.g.doubleclick.net^
||googleads.g.doubleclick.net/pagead/id$xhr,redirect=nooptext
||ad.doubleclick.net^
||static.doubleclick.net^
||static.doubleclick.net/instream/ad_status.js^$script,xhr,redirect=doubleclick_instream_ad_status.js
||pagead2.googlesyndication.com^
||googleadservices.com^
||googleadservices.com/pagead/aclk^$document
||googlesyndication.com^
||adservice.google.com^
||s0.2mdn.net^
||adnxs.com^
||adroll.com^
||ads.yahoo.com^
||criteo.com^
||criteo.net^
||taboola.com^
||outbrain.com^
||rubiconproject.com^
||pubmatic.com^
||openx.net^
||casalemedia.com^
||advertising.com^
||moatads.com^
||amazon-adsystem.com^
||ads.twitter.com^
||ads.linkedin.com^
||bidswitch.net^
||smartadserver.com^
||popads.net^
||propellerads.com^

! --- YouTube Network Ad Endpoints ---
||youtube.com/pagead/
||youtube.com/api/stats/ads
||youtube.com/api/stats/qoe?*adformat=
||youtube.com/ptracking
||youtube.com/get_midroll_info
||youtube.com/youtubei/v1/player/ad_break
||youtube.com/youtubei/v1/log_event
! Preserve core video stream delivery
@@||googlevideo.com/videoplayback

! --- Telemetry, Analytics & Tracking Beacons ---
||google-analytics.com^
||analytics.google.com^
||googletagmanager.com^
||googletagservices.com^
||stats.g.doubleclick.net^
||pixel.facebook.com^
||connect.facebook.net/*/fbevents.js
||facebook.com/tr/$image
||scorecardresearch.com^
||quantserve.com^
||hotjar.com^
||clarity.ms^
||telemetry.mozilla.org^
||segment.io^
||segment.com/analytics.js
||mixpanel.com^
||amplitude.com^
||browser-intake-datadoghq.com^
||newrelic.com/nr-*.js

! --- YouTube Scriptlets (document_start) ---
youtube.com##+js(json-prune, adPlacements playerAds adSlots auxiliaryUi.messageRenderers.enforcementMessageViewModel playerResponse.adPlacements playerResponse.playerAds playerResponse.adSlots playerResponse.auxiliaryUi.messageRenderers.enforcementMessageViewModel)
youtube.com##+js(set-constant, google_ad_status, 1)
! Disabled: Object.prototype / yt.config_ traps break YouTube secondaryResults hydration
! youtube.com##+js(set-constant, Object.prototype.adBlocksFound, 0)
! youtube.com##+js(set-constant, Object.prototype.hasAllowedInstreamAd, true)
! youtube.com##+js(set-constant, yt.config_.openPopupConfig.supportedPopups.adBlockMessageViewModel, false)
youtube.com##+js(set-constant, ytInitialPlayerResponse.adPlacements, undefined)
youtube.com##+js(set-constant, ytInitialPlayerResponse.playerAds, undefined)
youtube.com##+js(set-constant, ytInitialPlayerResponse.adSlots, undefined)
youtube.com##+js(set-constant, playerResponse.adPlacements, undefined)
youtube.com##+js(set-constant, ytInitialPlayerResponse.auxiliaryUi.messageRenderers.enforcementMessageViewModel, undefined)
youtube.com##+js(set-constant, yt.config_.EXPERIMENT_FLAGS.web_player_enable_ad_abnormality_detection, false)
youtube.com##+js(prevent-dom-bypass)

! --- YouTube Cosmetic Ad Containers ---
youtube.com##ytd-enforcement-message-view-model
youtube.com##tp-yt-paper-dialog:has(ytd-enforcement-message-view-model)
youtube.com##.video-ads
youtube.com##.ytp-ad-module
youtube.com##.ytp-ad-overlay-container
youtube.com##.ytp-ad-player-overlay
youtube.com##.ytp-ad-progress-list
youtube.com##ytd-ad-slot-renderer
youtube.com##ytd-rich-item-renderer:has(ytd-ad-slot-renderer)
youtube.com##ytd-banner-promo-renderer
youtube.com##ytd-companion-slot-renderer
youtube.com##ytd-display-ad-renderer
youtube.com##ytd-in-feed-ad-layout-renderer
youtube.com##ytd-rich-item-renderer:has(ytd-in-feed-ad-layout-renderer)
youtube.com##ytd-promoted-sparkles-web-renderer
youtube.com##ytd-promoted-video-renderer
youtube.com###player-ads
youtube.com###masthead-ad

! --- Generic Cosmetic Element Hiding Rules ---
##.ad-banner
##.adsbygoogle
###ad-container
###sponsored-ad
##.sponsored-post
##.taboola-ad
##.outbrain-ad
##div[class*="sponsored"]
##div[id*="google_ads"]
##.advertisement
"#;

/// Built-in `json-prune` scriptlet implementation (hooks `JSON.parse` and `Response.prototype.json`).
const SCRIPTLET_JSON_PRUNE: &str = r#"function jsonPrune(rawPrunePaths = '', rawNeedlePaths = '') {
    /* json-prune */
    if (!rawPrunePaths) { return; }
    const prunePaths = rawPrunePaths.split(/ +/).map(p => p.split('.')).filter(p => p.length > 0);
    const fastKeys = Array.from(new Set(prunePaths.map(p => p[p.length - 1]).filter(k => k && k !== '*')));
    const needlePaths = rawNeedlePaths ? rawNeedlePaths.split(/ +/).map(p => p.split('.')).filter(p => p.length > 0) : [];
    const hasPath = (obj, path) => {
        let cur = obj;
        for (let i = 0; i < path.length; i++) {
            if (cur === null || typeof cur !== 'object' || !(path[i] in cur)) { return false; }
            cur = cur[path[i]];
        }
        return true;
    };
    const deletePath = (obj, path) => {
        if (obj === null || typeof obj !== 'object') { return; }
        let cur = obj;
        for (let i = 0; i < path.length - 1; i++) {
            const key = path[i];
            if (cur === null || typeof cur !== 'object') { return; }
            if (key === '[]' && Array.isArray(cur)) {
                const rest = path.slice(i + 1);
                for (let j = 0; j < cur.length; j++) { deletePath(cur[j], rest); }
                return;
            }
            if (!(key in cur)) { return; }
            cur = cur[key];
        }
        const last = path[path.length - 1];
        if (cur !== null && typeof cur === 'object' && last in cur) {
            delete cur[last];
        }
    };
    const pruneObject = (root) => {
        if (root === null || typeof root !== 'object') { return root; }
        if (needlePaths.length > 0 && !needlePaths.every(np => hasPath(root, np))) {
            return root;
        }
        for (let i = 0; i < prunePaths.length; i++) {
            deletePath(root, prunePaths[i]);
        }
        return root;
    };
    const origParse = JSON.parse;
    JSON.parse = function(...args) {
        const result = origParse.apply(this, args);
        try { return pruneObject(result); } catch (_) { return result; }
    };
    if (typeof Response !== 'undefined' && Response.prototype && Response.prototype.json) {
        const origJson = Response.prototype.json;
        Response.prototype.json = function(...args) {
            return origJson.apply(this, args).then(data => {
                try { return pruneObject(data); } catch (_) { return data; }
            });
        };
    }
    if (typeof Response !== 'undefined' && Response.prototype && Response.prototype.text) {
        const origText = Response.prototype.text;
        Response.prototype.text = function(...args) {
            return origText.apply(this, args).then(txt => {
                if (typeof txt !== 'string' || txt.length < 2 || (txt[0] !== '{' && txt[0] !== '[')) {
                    return txt;
                }
                if (fastKeys.length > 0 && !fastKeys.some(k => txt.indexOf(k) !== -1)) {
                    return txt;
                }
                try {
                    const parsed = origParse(txt);
                    pruneObject(parsed);
                    return JSON.stringify(parsed);
                } catch (_) {
                    return txt;
                }
            });
        };
    }
    if (typeof XMLHttpRequest !== 'undefined' && XMLHttpRequest.prototype) {
        const respDesc = Object.getOwnPropertyDescriptor(XMLHttpRequest.prototype, 'responseText');
        if (respDesc && respDesc.get) {
            const origGet = respDesc.get;
            Object.defineProperty(XMLHttpRequest.prototype, 'responseText', {
                configurable: true,
                get() {
                    const txt = origGet.call(this);
                    if (typeof txt !== 'string' || txt.length < 2 || (txt[0] !== '{' && txt[0] !== '[')) {
                        return txt;
                    }
                    if (fastKeys.length > 0 && !fastKeys.some(k => txt.indexOf(k) !== -1)) {
                        return txt;
                    }
                    try {
                        const parsed = origParse(txt);
                        pruneObject(parsed);
                        return JSON.stringify(parsed);
                    } catch (_) {
                        return txt;
                    }
                }
            });
        }
    }
}"#;

/// Built-in `set-constant` scriptlet implementation.
const SCRIPTLET_SET_CONSTANT: &str = r#"function setConstant(chain = '', cValue = '') {
    /* set-constant */
    if (!chain) { return; }
    let val;
    if (cValue === 'undefined') { val = undefined; }
    else if (cValue === 'false') { val = false; }
    else if (cValue === 'true') { val = true; }
    else if (cValue === 'null') { val = null; }
    else if (cValue === "''" || cValue === '') { val = ''; }
    else if (cValue === 'noopFunc') { val = function() {}; }
    else if (cValue === 'trueFunc') { val = function() { return true; }; }
    else if (cValue === 'falseFunc') { val = function() { return false; }; }
    else if (cValue === 'emptyObj') { val = {}; }
    else if (cValue === 'emptyArr') { val = []; }
    else if (/^-?\d+(\.\d+)?$/.test(cValue)) { val = Number(cValue); }
    else { val = cValue; }

    const parts = chain.split('.');
    const applyOn = (owner, idx) => {
        if (owner === null || (typeof owner !== 'object' && typeof owner !== 'function')) { return; }
        const prop = parts[idx];
        if (idx === parts.length - 1) {
            try {
                Object.defineProperty(owner, prop, {
                    configurable: true,
                    get() { return val; },
                    set() {}
                });
            } catch (_) {}
            return;
        }
        let current = owner[prop];
        if (current !== undefined && current !== null) {
            applyOn(current, idx + 1);
        } else {
            try {
                const prevDesc = Object.getOwnPropertyDescriptor(owner, prop);
                const hooks = (prevDesc && prevDesc.get && prevDesc.get.__zawraHooks) ? prevDesc.get.__zawraHooks : [];
                hooks.push((v) => {
                    if (v !== null && (typeof v === 'object' || typeof v === 'function')) {
                        applyOn(v, idx + 1);
                    }
                });
                if (!prevDesc || !prevDesc.get || !prevDesc.get.__zawraHooks) {
                    let stored = current;
                    const getter = function() { return stored; };
                    getter.__zawraHooks = hooks;
                    Object.defineProperty(owner, prop, {
                        configurable: true,
                        get: getter,
                        set(v) {
                            stored = v;
                            for (let i = 0; i < hooks.length; i++) {
                                hooks[i](v);
                            }
                        }
                    });
                }
            } catch (_) {}
        }
    };
    applyOn(window, 0);
}"#;

/// Built-in `abort-on-property-read` scriptlet implementation.
const SCRIPTLET_ABORT_ON_PROPERTY_READ: &str = r#"function abortOnPropertyRead(chain = '') {
    /* abort-on-property-read */
    if (!chain) { return; }
    const magic = 'zawraSieveAbort_' + Math.random().toString(36).slice(2);
    const abort = () => { throw new ReferenceError(magic); };
    const parts = chain.split('.');
    const trap = (owner, idx) => {
        if (owner === null || (typeof owner !== 'object' && typeof owner !== 'function')) { return; }
        const prop = parts[idx];
        if (idx === parts.length - 1) {
            try {
                Object.defineProperty(owner, prop, {
                    configurable: true,
                    get: abort,
                    set() {}
                });
            } catch (_) {}
            return;
        }
        let current = owner[prop];
        if (current !== undefined && current !== null) {
            trap(current, idx + 1);
        } else {
            try {
                Object.defineProperty(owner, prop, {
                    configurable: true,
                    get() { return current; },
                    set(v) {
                        current = v;
                        if (v !== null && (typeof v === 'object' || typeof v === 'function')) {
                            trap(v, idx + 1);
                        }
                    }
                });
            } catch (_) {}
        }
    };
    trap(window, 0);
}"#;

/// Built-in `noopjs` redirect and scriptlet resource.
const SCRIPTLET_NOOPJS: &str = "/* noopjs */\n(function() {})();";

/// Built-in `prevent-dom-bypass` / `trusted-prevent-dom-bypass` scriptlet:
/// neutralizes YouTube `onAbnormalityDetected` callbacks and DOM-bypass enforcement
/// without installing `Object.prototype` traps.
const SCRIPTLET_PREVENT_DOM_BYPASS: &str = r#"function preventDomBypass() {
    try {
        const noop = function() {};
        const guardAbnormality = (obj) => {
            if (!obj || (typeof obj !== 'object' && typeof obj !== 'function')) return;
            try {
                const desc = Object.getOwnPropertyDescriptor(obj, 'onAbnormalityDetected');
                if (desc && desc.configurable === false) return;
                Object.defineProperty(obj, 'onAbnormalityDetected', {
                    configurable: true,
                    enumerable: false,
                    get() { return noop; },
                    set() {}
                });
            } catch (_) {}
        };
        guardAbnormality(window);
        if (window.ytplayer && window.ytplayer.config) {
            guardAbnormality(window.ytplayer.config);
        }
        const isBlockedNode = (node) => {
            if (!node || node.nodeType !== 1) return false;
            return (node.tagName || '').toUpperCase() === 'YTD-ENFORCEMENT-MESSAGE-VIEW-MODEL';
        };
        const origAppendChild = Node.prototype.appendChild;
        if (typeof origAppendChild === 'function') {
            Node.prototype.appendChild = function(child) {
                if (isBlockedNode(child)) return child;
                return origAppendChild.call(this, child);
            };
        }
        const origInsertBefore = Node.prototype.insertBefore;
        if (typeof origInsertBefore === 'function') {
            Node.prototype.insertBefore = function(child, ref) {
                if (isBlockedNode(child)) return child;
                return origInsertBefore.call(this, child, ref);
            };
        }
        const origReplaceChild = Node.prototype.replaceChild;
        if (typeof origReplaceChild === 'function') {
            Node.prototype.replaceChild = function(child, oldChild) {
                if (isBlockedNode(child)) return oldChild;
                return origReplaceChild.call(this, child, oldChild);
            };
        }
        const origAppend = Element.prototype.append;
        if (typeof origAppend === 'function') {
            Element.prototype.append = function(...nodes) {
                const kept = nodes.filter(n => !isBlockedNode(n));
                if (kept.length === 0) return;
                return origAppend.apply(this, kept);
            };
        }
        const origPrepend = Element.prototype.prepend;
        if (typeof origPrepend === 'function') {
            Element.prototype.prepend = function(...nodes) {
                const kept = nodes.filter(n => !isBlockedNode(n));
                if (kept.length === 0) return;
                return origPrepend.apply(this, kept);
            };
        }
    } catch (_) {}
}"#;

/// Built-in `doubleclick_instream_ad_status.js` redirect resource (prevents YouTube anti-adblock error).
const REDIRECT_DOUBLECLICK_AD_STATUS: &str = "window.google_ad_status = 1;\n";

/// Returns the built-in scriptlet and redirect resources bundled with Zawra Sieve.
pub fn builtin_resources() -> Vec<Resource> {
    vec![
        Resource {
            name: "doubleclick_instream_ad_status.js".to_string(),
            aliases: vec!["doubleclick-instream-ad-status.js".to_string()],
            kind: ResourceType::Mime(MimeType::ApplicationJavascript),
            content: BASE64_STANDARD.encode(REDIRECT_DOUBLECLICK_AD_STATUS),
            dependencies: vec![],
            permission: PermissionMask::default(),
        },
        Resource {
            name: "nooptext".to_string(),
            aliases: vec!["noop.txt".to_string()],
            kind: ResourceType::Mime(MimeType::TextPlain),
            content: BASE64_STANDARD.encode(""),
            dependencies: vec![],
            permission: PermissionMask::default(),
        },
        Resource {
            name: "json-prune.js".to_string(),
            aliases: vec!["json-prune".to_string()],
            kind: ResourceType::Mime(MimeType::ApplicationJavascript),
            content: BASE64_STANDARD.encode(SCRIPTLET_JSON_PRUNE),
            dependencies: vec![],
            permission: PermissionMask::default(),
        },
        Resource {
            name: "set-constant.js".to_string(),
            aliases: vec!["set-constant".to_string(), "set.js".to_string()],
            kind: ResourceType::Mime(MimeType::ApplicationJavascript),
            content: BASE64_STANDARD.encode(SCRIPTLET_SET_CONSTANT),
            dependencies: vec![],
            permission: PermissionMask::default(),
        },
        Resource {
            name: "abort-on-property-read.js".to_string(),
            aliases: vec![
                "abort-on-property-read".to_string(),
                "aopr.js".to_string(),
            ],
            kind: ResourceType::Mime(MimeType::ApplicationJavascript),
            content: BASE64_STANDARD.encode(SCRIPTLET_ABORT_ON_PROPERTY_READ),
            dependencies: vec![],
            permission: PermissionMask::default(),
        },
        Resource {
            name: "noopjs.js".to_string(),
            aliases: vec!["noopjs".to_string(), "noop.js".to_string()],
            kind: ResourceType::Mime(MimeType::ApplicationJavascript),
            content: BASE64_STANDARD.encode(SCRIPTLET_NOOPJS),
            dependencies: vec![],
            permission: PermissionMask::default(),
        },
        Resource {
            name: "prevent-dom-bypass.js".to_string(),
            aliases: vec![
                "prevent-dom-bypass".to_string(),
                "trusted-prevent-dom-bypass".to_string(),
                "trusted-prevent-dom-bypass.js".to_string(),
            ],
            kind: ResourceType::Mime(MimeType::ApplicationJavascript),
            content: BASE64_STANDARD.encode(SCRIPTLET_PREVENT_DOM_BYPASS),
            dependencies: vec![],
            permission: PermissionMask::default(),
        },
    ]
}

/// Resolves the user filter directory: `$XDG_DATA_HOME/zawra/filters` if `XDG_DATA_HOME`
/// is set and non-empty, otherwise `~/.local/share/zawra/filters`.
pub fn resolve_filters_dir() -> Option<PathBuf> {
    crate::zrt::dirs_data("zawra").map(|dir| dir.join("filters"))
}

/// Loads user `.txt` / `.list` filter files and optional `resources.json` from `filters_dir`.
/// Collect class/id tokens from generic (`##...`) cosmetic rules in `rules`.
///
/// adblock-rs deliberately keeps simple generic class/id hide rules out of
/// `url_cosmetic_resources` (they are meant to be looked up per page via
/// `hidden_class_id_selectors` for the classes/ids actually present). We do
/// not have a per-page class/id feed, and our generic rule sets are small, so
/// we enumerate every class/id token appearing in a generic selector and ask
/// the engine for the matching selectors once per page (see
/// `get_cosmetic_resources`).
const MAX_GENERIC_COSMETIC_TOKENS: usize = 4096;

fn collect_generic_class_id_tokens(rules: &str, classes: &mut Vec<String>, ids: &mut Vec<String>) {
    let mut seen_classes: std::collections::HashSet<String> = classes.iter().cloned().collect();
    let mut seen_ids: std::collections::HashSet<String> = ids.iter().cloned().collect();
    for line in rules.lines() {
        if classes.len() >= MAX_GENERIC_COSMETIC_TOKENS && ids.len() >= MAX_GENERIC_COSMETIC_TOKENS {
            break;
        }
        let line = line.trim();
        let Some(selector) = line.strip_prefix("##") else {
            continue;
        };
        let bytes = selector.as_bytes();
        let mut i = 0;
        let mut bracket_depth = 0usize;
        let mut quote: Option<u8> = None;
        while i < bytes.len() {
            let b = bytes[i];
            if let Some(q) = quote {
                if b == b'\\' && i + 1 < bytes.len() {
                    i += 2;
                    continue;
                }
                if b == q {
                    quote = None;
                }
                i += 1;
                continue;
            }
            match b {
                b'"' | b'\'' => quote = Some(b),
                b'[' => bracket_depth += 1,
                b']' => bracket_depth = bracket_depth.saturating_sub(1),
                b'.' | b'#' if bracket_depth == 0 => {
                    let is_class = b == b'.';
                    let start = i + 1;
                    let mut end = start;
                    while end < bytes.len()
                        && (bytes[end].is_ascii_alphanumeric() || bytes[end] == b'_' || bytes[end] == b'-')
                    {
                        end += 1;
                    }
                    if end > start {
                        let tok = &selector[start..end];
                        if is_class {
                            if classes.len() < MAX_GENERIC_COSMETIC_TOKENS && seen_classes.insert(tok.to_string()) {
                                classes.push(tok.to_string());
                            }
                        } else if ids.len() < MAX_GENERIC_COSMETIC_TOKENS && seen_ids.insert(tok.to_string()) {
                            ids.push(tok.to_string());
                        }
                    }
                    i = end;
                    continue;
                }
                _ => {}
            }
            i += 1;
        }
    }
}

fn load_external_filters_and_resources(
    filters_dir: &Path,
    filter_set: &mut FilterSet,
    resources: &mut Vec<Resource>,
    generic_classes: &mut Vec<String>,
    generic_ids: &mut Vec<String>,
) {
    if !filters_dir.is_dir() {
        return;
    }

    // Load user filter lists (*.txt, *.list) in deterministic sorted order.
    if let Ok(entries) = fs::read_dir(filters_dir) {
        let mut filter_paths: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| {
                p.is_file()
                    && matches!(
                        p.extension().and_then(|ext| ext.to_str()),
                        Some("txt" | "list")
                    )
            })
            .collect();
        filter_paths.sort();

        for path in filter_paths {
            if let Ok(content) = fs::read_to_string(&path) {
                collect_generic_class_id_tokens(&content, generic_classes, generic_ids);
                filter_set.add_filter_list(content, ParseOptions::default());
            }
        }
    }

    // Load optional user resources.json and merge over built-ins by canonical name.
    let resources_json = filters_dir.join("resources.json");
    if resources_json.is_file() {
        if let Ok(raw) = fs::read_to_string(&resources_json) {
            if let Ok(external_resources) = serde_json::from_str::<Vec<Resource>>(&raw) {
                let mut by_name: HashMap<String, Resource> = resources
                    .drain(..)
                    .map(|r| (r.name.clone(), r))
                    .collect();
                for res in external_resources {
                    by_name.insert(res.name.clone(), res);
                }
                *resources = by_name.into_values().collect();
            }
        }
    }
}

/// Normalizes a domain name, URL, or host string into a clean lowercase domain.
pub fn normalize_domain(input: &str) -> String {
    let s = input.trim();
    if s.is_empty() {
        return String::new();
    }
    // Strip scheme if present
    let s = if let Some(idx) = s.find("://") {
        &s[idx + 3..]
    } else {
        s
    };
    // Strip path, query, fragment
    let host_part = s.split(&['/', '?', '#'][..]).next().unwrap_or(s);
    // Strip port
    let host = if let Some(colon_pos) = host_part.rfind(':') {
        if host_part.contains(']') {
            host_part
        } else {
            &host_part[..colon_pos]
        }
    } else {
        host_part
    };
    host.trim_matches('.').to_ascii_lowercase()
}

/// The core Zawra Sieve protection engine (exported as both `ZawraShield` and `ZawraSieve`).
const SIEVE_DOMAINS_FILE: &str = "sieve_disabled_domains.txt";
const SIEVE_STATS_FILE: &str = "sieve_stats.bin";
const SIEVE_SYNC_INTERVAL: Duration = Duration::from_millis(250);
static SIEVE_TEMP_SEQ: AtomicU64 = AtomicU64::new(0);

struct SieveSyncState {
    last_domain_poll: Option<Instant>,
    last_domain_mtime: Option<SystemTime>,
    last_stats_flush: Option<Instant>,
}

impl SieveSyncState {
    fn new() -> Self {
        Self {
            last_domain_poll: None,
            last_domain_mtime: None,
            last_stats_flush: None,
        }
    }
}

pub struct ZawraShield {
    engine: Engine,
    /// Class/id tokens from generic cosmetic rules, fed to
    /// `Engine::hidden_class_id_selectors` per page (see `get_cosmetic_resources`).
    generic_classes: Vec<String>,
    generic_ids: Vec<String>,
    domain_toggles: DashMap<String, bool>,
    pub blocked_count: AtomicU64,
    pub total_requests: AtomicU64,
    pub bytes_saved_estimate: AtomicU64,
    sync_dir: Option<PathBuf>,
    sync_state: Mutex<SieveSyncState>,
}

impl ZawraShield {
    /// Returns the process-wide singleton `ZawraSieve` / `ZawraShield` instance,
    /// backed by cross-process profile-dir sync when `ZAWRA_PROFILE_DIR` is configured.
    pub fn global() -> &'static ZawraShield {
        GLOBAL_SHIELD.get_or_init(|| {
            let mut shield = Self::new();
            if std::env::var_os("ZAWRA_PROFILE_DIR").is_some() || std::env::var_os("ZAWRA_PROFILE").is_some() {
                let dir = crate::zrt::resolve_zawra_profile_dir();
                if dir.is_dir() {
                    shield.sync_dir = Some(dir);
                    shield.refresh_disabled_domains_from_disk(true);
                } else {
                    eprintln!("[ZAWRA-SIEVE] Configured profile dir '{}' is not a directory; cross-process sync disabled", dir.display());
                }
            }
            shield
        })
    }

    /// Initializes a new `ZawraSieve` instance using the built-in default rules & scriptlets,
    /// augmented with any user filter lists (`*.txt`, `*.list`) and `resources.json` found in
    /// `$XDG_DATA_HOME/zawra/filters/` (or `~/.local/share/zawra/filters/`).
    pub fn new() -> Self {
        let mut filter_set = FilterSet::new(true);
        filter_set.add_filter_list(DEFAULT_FILTER_RULES.to_string(), ParseOptions::default());
        let mut generic_classes = Vec::new();
        let mut generic_ids = Vec::new();
        collect_generic_class_id_tokens(DEFAULT_FILTER_RULES, &mut generic_classes, &mut generic_ids);

        let mut resources = builtin_resources();
        if let Some(dir) = resolve_filters_dir() {
            load_external_filters_and_resources(&dir, &mut filter_set, &mut resources, &mut generic_classes, &mut generic_ids);
        }

        let mut engine = Engine::new_with_filter_set(filter_set);
        engine.use_resources(resources);

        Self {
            engine,
            generic_classes,
            generic_ids,
            domain_toggles: DashMap::new(),
            blocked_count: AtomicU64::new(0),
            total_requests: AtomicU64::new(0),
            bytes_saved_estimate: AtomicU64::new(0),
            sync_dir: None,
            sync_state: Mutex::new(SieveSyncState::new()),
        }
    }

    /// Initializes a new `ZawraSieve` instance from a specific filters directory (for testing
    /// or isolated profiles), layered on top of `DEFAULT_FILTER_RULES` and `builtin_resources()`.
    pub fn new_with_filters_dir(filters_dir: &Path) -> Self {
        let mut filter_set = FilterSet::new(true);
        filter_set.add_filter_list(DEFAULT_FILTER_RULES.to_string(), ParseOptions::default());
        let mut generic_classes = Vec::new();
        let mut generic_ids = Vec::new();
        collect_generic_class_id_tokens(DEFAULT_FILTER_RULES, &mut generic_classes, &mut generic_ids);

        let mut resources = builtin_resources();
        load_external_filters_and_resources(filters_dir, &mut filter_set, &mut resources, &mut generic_classes, &mut generic_ids);

        let mut engine = Engine::new_with_filter_set(filter_set);
        engine.use_resources(resources);

        Self {
            engine,
            generic_classes,
            generic_ids,
            domain_toggles: DashMap::new(),
            blocked_count: AtomicU64::new(0),
            total_requests: AtomicU64::new(0),
            bytes_saved_estimate: AtomicU64::new(0),
            sync_dir: None,
            sync_state: Mutex::new(SieveSyncState::new()),
        }
    }

    /// Initializes a new `ZawraSieve` instance with custom rule text and built-in scriptlets.
    pub fn new_with_rules(rules: &str) -> Self {
        let mut filter_set = FilterSet::new(true); // true = debug mode preserves rule text
        filter_set.add_filter_list(rules.to_string(), ParseOptions::default());
        let mut generic_classes = Vec::new();
        let mut generic_ids = Vec::new();
        collect_generic_class_id_tokens(rules, &mut generic_classes, &mut generic_ids);
        let mut engine = Engine::new_with_filter_set(filter_set);
        engine.use_resources(builtin_resources());

        Self {
            engine,
            generic_classes,
            generic_ids,
            domain_toggles: DashMap::new(),
            blocked_count: AtomicU64::new(0),
            total_requests: AtomicU64::new(0),
            bytes_saved_estimate: AtomicU64::new(0),
            sync_dir: None,
            sync_state: Mutex::new(SieveSyncState::new()),
        }
    }

    /// Check if a network request should be allowed, blocked, or redirected (defaults to `"GET"`).
    pub fn check_network_request(
        &self,
        url: &str,
        source_url: &str,
        request_type: &str,
    ) -> ShieldDecision {
        self.check_network_request_with_method(url, source_url, request_type, "GET")
    }

    /// Check if a network request should be allowed, blocked, or redirected using the real
    /// `http_method`, `source_url`, and `request_type`.
    pub fn check_network_request_with_method(
        &self,
        url: &str,
        source_url: &str,
        request_type: &str,
        http_method: &str,
    ) -> ShieldDecision {
        self.evaluate_network_request(url, source_url, request_type, http_method, true)
    }

    fn evaluate_network_request(
        &self,
        url: &str,
        source_url: &str,
        request_type: &str,
        http_method: &str,
        record_stats: bool,
    ) -> ShieldDecision {
        if record_stats {
            self.total_requests.fetch_add(1, Ordering::Relaxed);
            self.flush_stats_to_disk(false);
        }

        // Check if sieve is disabled for the source domain or target URL
        if !source_url.is_empty() && !self.is_enabled_for_domain(source_url) {
            return ShieldDecision::Allow;
        }
        if !self.is_enabled_for_domain(url) {
            return ShieldDecision::Allow;
        }

        // Prepare full URL for adblock request parser
        let full_url = if !url.contains("://") {
            format!("https://{}", url)
        } else {
            url.to_string()
        };

        let full_source = if !source_url.is_empty() && !source_url.contains("://") {
            format!("https://{}", source_url)
        } else {
            source_url.to_string()
        };

        let req_type = if request_type.is_empty() {
            "other"
        } else {
            request_type
        };

        let method = if http_method.trim().is_empty() {
            "GET"
        } else {
            http_method.trim()
        };

        let req = match Request::new(&full_url, &full_source, req_type, method) {
            Ok(r) => r,
            Err(_) => return ShieldDecision::Allow,
        };

        let blocker_result = self.engine.check_network_request(&req);

        if blocker_result.should_block() {
            if record_stats {
                self.blocked_count.fetch_add(1, Ordering::Relaxed);
                self.bytes_saved_estimate
                    .fetch_add(ESTIMATED_BYTES_PER_BLOCKED_REQUEST, Ordering::Relaxed);
                self.flush_stats_to_disk(true);
            }

            if let Some(redirect) = blocker_result.redirect {
                ShieldDecision::Redirect(redirect)
            } else {
                let filter = blocker_result
                    .filter
                    .as_ref()
                    .and_then(|f| f.raw_line.clone())
                    .or_else(|| blocker_result.filter.as_ref().map(|f| f.to_string()))
                    .unwrap_or_else(|| "matched adblock rule".to_string());
                ShieldDecision::Block { filter }
            }
        } else if let Some(redirect) = blocker_result.redirect {
            ShieldDecision::Redirect(redirect)
        } else {
            ShieldDecision::Allow
        }
    }

    /// Enable or disable Zawra Sieve for a specific domain (or subdomain).
    pub fn set_enabled_for_domain(&self, domain: &str, enabled: bool) {
        let norm = normalize_domain(domain);
        if !norm.is_empty() {
            self.domain_toggles.insert(norm, enabled);
            self.persist_disabled_domains_to_disk();
        }
    }

    /// Query whether Zawra Sieve is active for a domain. Defaults to `true`.
    pub fn is_enabled_for_domain(&self, domain: &str) -> bool {
        self.refresh_disabled_domains_from_disk(false);
        let norm = normalize_domain(domain);
        if norm.is_empty() {
            return true;
        }
        // Direct match check
        if let Some(entry) = self.domain_toggles.get(&norm) {
            return *entry;
        }
        // Hierarchical domain check (e.g. sub.domain.com -> domain.com)
        let mut current = norm.as_str();
        while let Some(dot_idx) = current.find('.') {
            let parent = &current[dot_idx + 1..];
            if let Some(entry) = self.domain_toggles.get(parent) {
                return *entry;
            }
            current = parent;
        }
        true
    }

    /// Clear all domain toggles and whitelist entries.
    pub fn clear_domain_toggles(&self) {
        self.domain_toggles.clear();
        self.persist_disabled_domains_to_disk();
    }

    /// Returns raw `adblock::cosmetic_filter_cache::UrlSpecificResources` for a page URL,
    /// respecting per-domain toggles.
    pub fn url_cosmetic_resources(&self, url: &str) -> UrlSpecificResources {
        if !self.is_enabled_for_domain(url) {
            return UrlSpecificResources::empty();
        }

        let full_url = if !url.contains("://") {
            format!("https://{}", url)
        } else {
            url.to_string()
        };

        self.engine.url_cosmetic_resources(&full_url)
    }

    /// Returns BOTH cosmetic element-hiding CSS (`hide_selectors`) AND scriptlet JS
    /// (`injected_script`) for the given page URL.
    pub fn get_cosmetic_resources(&self, url: &str) -> CosmeticResources {
        if !self.is_enabled_for_domain(url) {
            return CosmeticResources::default();
        }

        let resources = self.url_cosmetic_resources(url);

        // Generic simple class/id rules (e.g. `##.ad-banner`) are not part of
        // `hide_selectors`; adblock-rs serves them via
        // `hidden_class_id_selectors` for classes/ids present on the page.
        // We have no per-page class/id feed, so query with every class/id
        // token from our generic rules and merge the results (skipped when
        // the page is under `$generichide`).
        let mut selectors: Vec<_> = resources.hide_selectors.iter().cloned().collect();
        if !resources.generichide {
            selectors.extend(self.engine.hidden_class_id_selectors(
                self.generic_classes.iter().map(|c| c.as_str()),
                self.generic_ids.iter().map(|i| i.as_str()),
                &resources.exceptions,
            ));
        }
        selectors.sort();
        selectors.dedup();
        let css = if selectors.is_empty() {
            None
        } else {
            Some(format!("{} {{ display: none !important; }}", selectors.join(", ")))
        };

        let injected_script = if resources.injected_script.trim().is_empty() {
            None
        } else {
            Some(resources.injected_script)
        };

        CosmeticResources {
            css,
            injected_script,
        }
    }

    /// Convenience helper returning only cosmetic element-hiding CSS for `url`.
    pub fn get_cosmetic_css(&self, url: &str) -> Option<String> {
        self.get_cosmetic_resources(url).css
    }

    /// Convenience helper returning only the `document_start` injected scriptlet JS for `url`.
    pub fn get_injected_script(&self, url: &str) -> Option<String> {
        self.get_cosmetic_resources(url).injected_script
    }

    /// Returns a snapshot of the live shielding metrics (merging cross-process stats when available).
    pub fn stats(&self) -> ShieldStats {
        if let Some((b, t, s)) = self.read_synced_stats_from_disk() {
            ShieldStats {
                blocked_count: self.blocked_count.load(Ordering::Relaxed).max(b),
                total_requests: self.total_requests.load(Ordering::Relaxed).max(t),
                bytes_saved_estimate: self.bytes_saved_estimate.load(Ordering::Relaxed).max(s),
            }
        } else {
            ShieldStats {
                blocked_count: self.blocked_count.load(Ordering::Relaxed),
                total_requests: self.total_requests.load(Ordering::Relaxed),
                bytes_saved_estimate: self.bytes_saved_estimate.load(Ordering::Relaxed),
            }
        }
    }

    /// Attach a shared profile directory for cross-process UIProcess <-> NetworkProcess sync.
    #[cfg(test)]
    pub fn with_sync_dir(mut self, dir: PathBuf) -> Self {
        self.sync_dir = Some(dir);
        self.refresh_disabled_domains_from_disk(true);
        self
    }

    fn persist_disabled_domains_to_disk(&self) {
        let Some(ref dir) = self.sync_dir else { return; };
        let path = dir.join(SIEVE_DOMAINS_FILE);
        let seq = SIEVE_TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp = dir.join(format!("{}.tmp.{}.{}", SIEVE_DOMAINS_FILE, std::process::id(), seq));
        let mut lines: Vec<String> = self
            .domain_toggles
            .iter()
            .filter(|e| !*e.value())
            .map(|e| e.key().clone())
            .collect();
        lines.sort();
        let payload = lines.join("\n");
        if let Err(e) = fs::write(&tmp, payload.as_bytes()) {
            eprintln!("[ZAWRA-SIEVE] Failed writing disabled domains temp file '{}': {}", tmp.display(), e);
            return;
        }
        if let Err(e) = fs::rename(&tmp, &path) {
            eprintln!("[ZAWRA-SIEVE] Failed renaming '{}' -> '{}': {}", tmp.display(), path.display(), e);
            if let Err(rm_err) = fs::remove_file(&tmp) {
                eprintln!("[ZAWRA-SIEVE] Failed removing temp file '{}': {}", tmp.display(), rm_err);
            }
            return;
        }
        match self.sync_state.lock() {
            Ok(mut st) => {
                st.last_domain_mtime = fs::metadata(&path).ok().and_then(|m| m.modified().ok());
                st.last_domain_poll = Some(Instant::now());
            }
            Err(e) => {
                eprintln!("[ZAWRA-SIEVE] sync_state mutex poisoned in persist_disabled_domains_to_disk: {}", e);
            }
        }
    }

    fn refresh_disabled_domains_from_disk(&self, force: bool) {
        let Some(ref dir) = self.sync_dir else { return; };
        let now = Instant::now();
        let path = dir.join(SIEVE_DOMAINS_FILE);
        let mtime = {
            let mut st = match self.sync_state.lock() {
                Ok(g) => g,
                Err(e) => {
                    eprintln!("[ZAWRA-SIEVE] sync_state mutex poisoned in refresh_disabled_domains_from_disk: {}", e);
                    return;
                }
            };
            if !force {
                if let Some(last) = st.last_domain_poll {
                    if now.duration_since(last) < SIEVE_SYNC_INTERVAL {
                        return;
                    }
                }
            }
            st.last_domain_poll = Some(now);
            let mtime = match fs::metadata(&path).and_then(|m| m.modified()) {
                Ok(t) => t,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => return,
                Err(e) => {
                    eprintln!("[ZAWRA-SIEVE] Failed reading metadata for '{}': {}", path.display(), e);
                    return;
                }
            };
            if !force && st.last_domain_mtime == Some(mtime) {
                return;
            }
            mtime
        };
        let contents = match fs::read_to_string(&path) {
            Ok(c) => c,
            Err(e) => {
                eprintln!("[ZAWRA-SIEVE] Failed reading disabled domains file '{}': {}", path.display(), e);
                return;
            }
        };
        for line in contents.lines() {
            let norm = normalize_domain(line);
            if !norm.is_empty() {
                self.domain_toggles.entry(norm).or_insert(false);
            }
        }
        if let Ok(mut st) = self.sync_state.lock() {
            st.last_domain_mtime = Some(mtime);
        }
    }

    fn flush_stats_to_disk(&self, force: bool) {
        let Some(ref dir) = self.sync_dir else { return; };
        let now = Instant::now();
        {
            let mut st = match self.sync_state.lock() {
                Ok(g) => g,
                Err(e) => {
                    eprintln!("[ZAWRA-SIEVE] sync_state mutex poisoned in flush_stats_to_disk: {}", e);
                    return;
                }
            };
            if !force {
                if let Some(last) = st.last_stats_flush {
                    if now.duration_since(last) < SIEVE_SYNC_INTERVAL {
                        return;
                    }
                }
            }
        }
        let disk = self.read_synced_stats_from_disk().unwrap_or((0, 0, 0));
        let mut buf = [0u8; 24];
        buf[0..8].copy_from_slice(&self.blocked_count.load(Ordering::Relaxed).max(disk.0).to_le_bytes());
        buf[8..16].copy_from_slice(&self.total_requests.load(Ordering::Relaxed).max(disk.1).to_le_bytes());
        buf[16..24].copy_from_slice(&self.bytes_saved_estimate.load(Ordering::Relaxed).max(disk.2).to_le_bytes());
        let path = dir.join(SIEVE_STATS_FILE);
        let seq = SIEVE_TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp = dir.join(format!("{}.tmp.{}.{}", SIEVE_STATS_FILE, std::process::id(), seq));
        if let Err(e) = fs::write(&tmp, &buf) {
            eprintln!("[ZAWRA-SIEVE] Failed writing stats temp file '{}': {}", tmp.display(), e);
            return;
        }
        if let Err(e) = fs::rename(&tmp, &path) {
            eprintln!("[ZAWRA-SIEVE] Failed renaming stats '{}' -> '{}': {}", tmp.display(), path.display(), e);
            if let Err(rm_err) = fs::remove_file(&tmp) {
                eprintln!("[ZAWRA-SIEVE] Failed removing stats temp file '{}': {}", tmp.display(), rm_err);
            }
            return;
        }
        if let Ok(mut st) = self.sync_state.lock() {
            st.last_stats_flush = Some(now);
        }
    }

    fn read_synced_stats_from_disk(&self) -> Option<(u64, u64, u64)> {
        let dir = self.sync_dir.as_ref()?;
        let path = dir.join(SIEVE_STATS_FILE);
        let bytes = match fs::read(&path) {
            Ok(b) => b,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return None,
            Err(e) => {
                eprintln!("[ZAWRA-SIEVE] Failed reading stats file '{}': {}", path.display(), e);
                return None;
            }
        };
        if bytes.len() != 24 {
            eprintln!("[ZAWRA-SIEVE] Ignoring malformed stats file '{}' (len={}, expected 24)", path.display(), bytes.len());
            return None;
        }
        let blocked = u64::from_le_bytes(bytes[0..8].try_into().ok()?);
        let total = u64::from_le_bytes(bytes[8..16].try_into().ok()?);
        let saved = u64::from_le_bytes(bytes[16..24].try_into().ok()?);
        Some((blocked, total, saved))
    }

    /// Number of blocked network requests (merging cross-process NetworkProcess stats when present).
    pub fn blocked_count(&self) -> u64 {
        let local = self.blocked_count.load(Ordering::Relaxed);
        self.read_synced_stats_from_disk()
            .map(|(b, _, _)| local.max(b))
            .unwrap_or(local)
    }

    /// Total number of network requests checked (merging cross-process NetworkProcess stats when present).
    pub fn total_requests(&self) -> u64 {
        let local = self.total_requests.load(Ordering::Relaxed);
        self.read_synced_stats_from_disk()
            .map(|(_, t, _)| local.max(t))
            .unwrap_or(local)
    }

    /// Estimated network bandwidth saved (bytes).
    pub fn bytes_saved_estimate(&self) -> u64 {
        let local = self.bytes_saved_estimate.load(Ordering::Relaxed);
        self.read_synced_stats_from_disk()
            .map(|(_, _, s)| local.max(s))
            .unwrap_or(local)
    }

    /// Reset all live counters back to zero (and remove cross-process stats file when present).
    pub fn reset_stats(&self) {
        self.blocked_count.store(0, Ordering::Relaxed);
        self.total_requests.store(0, Ordering::Relaxed);
        self.bytes_saved_estimate.store(0, Ordering::Relaxed);
        if let Some(ref dir) = self.sync_dir {
            let path = dir.join(SIEVE_STATS_FILE);
            if let Err(e) = fs::remove_file(&path) {
                if e.kind() != std::io::ErrorKind::NotFound {
                    eprintln!("[ZAWRA-SIEVE] Failed removing stats file '{}': {}", path.display(), e);
                }
            }
        }
    }
}

impl Default for ZawraShield {
    fn default() -> Self {
        Self::new()
    }
}

// ============================================================================
// Zawra Sieve C-ABI FFI Exports
// ============================================================================

/// Returns a heap-allocated, NUL-terminated CSS stylesheet string for hiding ad elements on `url`,
/// or `NULL` if `url` is null/invalid or no cosmetic selectors apply.
///
/// # Ownership
/// Any non-null pointer returned by this function is owned by the caller and MUST be released
/// via `Zawra_Sieve_FreeString`.
#[unsafe(no_mangle)]
pub extern "C" fn Zawra_Sieve_GetCosmeticCss(url: *const c_char) -> *mut c_char {
    if is_sieve_disabled_by_env() {
        return ptr::null_mut();
    }
    // SAFETY: Caller guarantees non-null `url` points to a valid NUL-terminated C string.
    let Some(url_str) = (unsafe { c_str(url) }) else {
        return ptr::null_mut();
    };
    if url_str.is_empty() {
        return ptr::null_mut();
    }
    match ZawraSieve::global().get_cosmetic_css(url_str) {
        Some(css) => CString::new(css).map_or(ptr::null_mut(), CString::into_raw),
        None => ptr::null_mut(),
    }
}

/// Returns a heap-allocated, NUL-terminated JavaScript scriptlet string to inject at
/// `document_start` for `url`, or `NULL` if `url` is null/invalid or no scriptlets apply.
///
/// # Ownership
/// Any non-null pointer returned by this function is owned by the caller and MUST be released
/// via `Zawra_Sieve_FreeString`.
#[unsafe(no_mangle)]
pub extern "C" fn Zawra_Sieve_GetInjectedScript(url: *const c_char) -> *mut c_char {
    if is_sieve_disabled_by_env() {
        return ptr::null_mut();
    }
    // SAFETY: Caller guarantees non-null `url` points to a valid NUL-terminated C string.
    let Some(url_str) = (unsafe { c_str(url) }) else {
        return ptr::null_mut();
    };
    if url_str.is_empty() {
        return ptr::null_mut();
    }
    match ZawraSieve::global().get_injected_script(url_str) {
        Some(js) => CString::new(js).map_or(ptr::null_mut(), CString::into_raw),
        None => ptr::null_mut(),
    }
}

/// Evaluates whether a network request should be allowed, blocked, or redirected.
///
/// - `url`: target request URL (required; if null/invalid, returns `0` = Allow).
/// - `source_url`: first-party/document URL (optional; null treated as `""`).
/// - `request_type`: resource type such as `"script"`, `"image"`, `"xmlhttprequest"`,
///   `"document"`, `"other"` (optional; null treated as `"other"`).
/// - `http_method`: HTTP verb such as `"GET"`, `"POST"` (optional; null treated as `"GET"`).
///
/// # Return values
/// - `0`: Allow
/// - `1`: Block
/// - `2`: Redirect
#[unsafe(no_mangle)]
pub extern "C" fn Zawra_Sieve_CheckRequest(
    url: *const c_char,
    source_url: *const c_char,
    request_type: *const c_char,
    http_method: *const c_char,
) -> i32 {
    if is_sieve_disabled_by_env() {
        return 0;
    }
    // SAFETY: Caller guarantees non-null `url` points to a valid NUL-terminated C string.
    let Some(url_str) = (unsafe { c_str(url) }) else {
        return 0;
    };
    if url_str.is_empty() {
        return 0;
    }
    // SAFETY: Caller guarantees non-null `source_url` points to a valid NUL-terminated C string.
    let source_str = unsafe { c_str(source_url) }.unwrap_or("");
    // SAFETY: Caller guarantees non-null `request_type` points to a valid NUL-terminated C string.
    let type_str = unsafe { c_str(request_type) }.unwrap_or("other");
    // SAFETY: Caller guarantees non-null `http_method` points to a valid NUL-terminated C string.
    let method_str = unsafe { c_str(http_method) }.unwrap_or("GET");

    match ZawraSieve::global().check_network_request_with_method(
        url_str,
        source_str,
        type_str,
        method_str,
    ) {
        ShieldDecision::Allow => 0,
        ShieldDecision::Block { .. } => 1,
        ShieldDecision::Redirect(_) => 2,
    }
}

/// Evaluates a request and, if it resolves to a `ShieldDecision::Redirect(data_url)`,
/// returns a heap-allocated NUL-terminated string formatted as `"<mime>\n<body>"`.
/// Returns `NULL` otherwise. Caller MUST free non-null pointers via `Zawra_Sieve_FreeString`.
#[unsafe(no_mangle)]
pub extern "C" fn Zawra_Sieve_GetRedirectPayload(
    url: *const c_char,
    source_url: *const c_char,
    request_type: *const c_char,
    http_method: *const c_char,
) -> *mut c_char {
    if is_sieve_disabled_by_env() {
        return ptr::null_mut();
    }
    // SAFETY: Caller guarantees non-null `url` points to a valid NUL-terminated C string.
    let Some(url_str) = (unsafe { c_str(url) }) else {
        return ptr::null_mut();
    };
    if url_str.is_empty() {
        return ptr::null_mut();
    }
    // SAFETY: Caller guarantees non-null `source_url` points to a valid NUL-terminated C string.
    let source_str = unsafe { c_str(source_url) }.unwrap_or("");
    // SAFETY: Caller guarantees non-null `request_type` points to a valid NUL-terminated C string.
    let type_str = unsafe { c_str(request_type) }.unwrap_or("other");
    // SAFETY: Caller guarantees non-null `http_method` points to a valid NUL-terminated C string.
    let method_str = unsafe { c_str(http_method) }.unwrap_or("GET");

    let ShieldDecision::Redirect(data_url) = ZawraSieve::global().evaluate_network_request(
        url_str,
        source_str,
        type_str,
        method_str,
        false,
    ) else {
        return ptr::null_mut();
    };

    let Some(rest) = data_url.strip_prefix("data:") else {
        return ptr::null_mut();
    };
    let Some((meta, encoded)) = rest.split_once(',') else {
        return ptr::null_mut();
    };
    let mime = meta.strip_suffix(";base64").unwrap_or(meta);
    let mime = if mime.is_empty() { "text/plain" } else { mime };
    let decoded = if meta.ends_with(";base64") {
        match BASE64_STANDARD.decode(encoded) {
            Ok(bytes) => String::from_utf8_lossy(&bytes).into_owned(),
            Err(e) => {
                eprintln!("[ZAWRA-SIEVE] WARNING: base64 decode failed for redirect '{url_str}': {e}");
                return ptr::null_mut();
            }
        }
    } else {
        encoded.to_string()
    };

    let payload = format!("{mime}\n{decoded}");
    match CString::new(payload) {
        Ok(cs) => cs.into_raw(),
        Err(e) => {
            eprintln!("[ZAWRA-SIEVE] WARNING: redirect payload for '{url_str}' contained interior NUL: {e}");
            ptr::null_mut()
        }
    }
}

/// Frees a C string previously returned by `Zawra_Sieve_GetCosmeticCss` or
/// `Zawra_Sieve_GetInjectedScript`.
///
/// # Safety
/// Passing `NULL` is a safe no-op. Any non-null pointer MUST have been allocated by a
/// `Zawra_Sieve_Get*` function and MUST NOT be freed more than once.
#[unsafe(no_mangle)]
pub extern "C" fn Zawra_Sieve_FreeString(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    // SAFETY: `ptr` is non-null and caller guarantees it was produced by
    // `CString::into_raw` via `Zawra_Sieve_Get*` and is freed exactly once.
    unsafe {
        drop(CString::from_raw(ptr));
    }
}

/// Returns the total number of network requests blocked by the global Zawra Sieve instance.
#[unsafe(no_mangle)]
pub extern "C" fn Zawra_Sieve_GetBlockedCount() -> u64 {
    ZawraSieve::global().blocked_count()
}

/// Returns the total number of network requests evaluated by the global Zawra Sieve instance.
#[unsafe(no_mangle)]
pub extern "C" fn Zawra_Sieve_GetTotalRequests() -> u64 {
    ZawraSieve::global().total_requests()
}

/// Enables (`enabled != 0`) or disables (`enabled == 0`) Zawra Sieve for `domain`.
///
/// # Return values
/// - `1`: domain toggle applied
/// - `0`: invalid, null, or empty domain (no-op)
#[unsafe(no_mangle)]
pub extern "C" fn Zawra_Sieve_SetDomainEnabled(domain: *const c_char, enabled: c_int) -> c_int {
    // SAFETY: Caller guarantees non-null `domain` points to a valid NUL-terminated C string.
    let Some(domain_str) = (unsafe { c_str(domain) }) else {
        return 0;
    };
    let norm = normalize_domain(domain_str);
    if norm.is_empty() {
        return 0;
    }
    ZawraSieve::global().set_enabled_for_domain(&norm, enabled != 0);
    1
}

/// Queries whether Zawra Sieve is active for `domain` (defaults to enabled for unknown domains).
///
/// # Return values
/// - `1`: enabled (or null/invalid/empty domain, matching default-enabled behavior)
/// - `0`: disabled
#[unsafe(no_mangle)]
pub extern "C" fn Zawra_Sieve_IsDomainEnabled(domain: *const c_char) -> c_int {
    // SAFETY: Caller guarantees non-null `domain` points to a valid NUL-terminated C string.
    let Some(domain_str) = (unsafe { c_str(domain) }) else {
        return 1;
    };
    if ZawraSieve::global().is_enabled_for_domain(domain_str) {
        1
    } else {
        0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_block_ad_domains() {
        let shield = ZawraShield::new();

        // DoubleClick ad URL
        let decision = shield.check_network_request(
            "https://googleads.g.doubleclick.net/pagead/ads",
            "https://news.ycombinator.com",
            "script",
        );
        match decision {
            ShieldDecision::Block { filter } => {
                assert!(!filter.is_empty(), "Filter rule description should not be empty");
            }
            other => panic!("Expected DoubleClick ad to be blocked, got {:?}", other),
        }

        // Google Analytics collection endpoint
        let decision = shield.check_network_request(
            "https://analytics.google.com/collect",
            "https://example.com",
            "ping",
        );
        match decision {
            ShieldDecision::Block { filter } => {
                assert!(!filter.is_empty(), "Filter rule description should not be empty");
            }
            other => panic!("Expected Google Analytics to be blocked, got {:?}", other),
        }

        // Facebook tracking pixel
        let decision = shield.check_network_request(
            "https://pixel.facebook.com/tr/?id=123456",
            "https://shopping.com",
            "image",
        );
        assert!(matches!(decision, ShieldDecision::Block { .. }));

        // Criteo ad tracker
        let decision = shield.check_network_request(
            "https://static.criteo.net/js/ld/ld.js",
            "https://shopping.com",
            "script",
        );
        assert!(matches!(decision, ShieldDecision::Block { .. }));
    }

    #[test]
    fn test_allow_standard_content() {
        let shield = ZawraShield::new();

        // Wikipedia Zig page
        let decision = shield.check_network_request(
            "https://wikipedia.org/wiki/Zig",
            "",
            "document",
        );
        assert_eq!(decision, ShieldDecision::Allow);

        // GitHub main page
        let decision = shield.check_network_request(
            "https://github.com",
            "",
            "document",
        );
        assert_eq!(decision, ShieldDecision::Allow);

        // Rust-lang official site
        let decision = shield.check_network_request(
            "https://www.rust-lang.org/learn",
            "",
            "document",
        );
        assert_eq!(decision, ShieldDecision::Allow);
    }

    #[test]
    fn test_youtube_network_ad_blocking_and_playback_allowed() {
        let sieve = ZawraSieve::new();
        let yt_watch = "https://www.youtube.com/watch?v=dQw4w9WgXcQ";

        // YouTube ad endpoints must be blocked (with real HTTP methods)
        let blocked_urls = [
            ("https://www.youtube.com/pagead/adview?ai=123", "xmlhttprequest", "GET"),
            ("https://www.youtube.com/api/stats/ads?ad_id=1", "ping", "POST"),
            ("https://www.youtube.com/ptracking?pltype=adhost", "xmlhttprequest", "GET"),
            ("https://googleads.g.doubleclick.net/pagead/viewthroughconversion/123/", "script", "GET"),
            ("https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js", "script", "GET"),
        ];
        for (url, req_type, method) in blocked_urls {
            let decision = sieve.check_network_request_with_method(url, yt_watch, req_type, method);
            assert!(
                matches!(decision, ShieldDecision::Block { .. }),
                "Expected YouTube ad URL `{}` ({} {}) to be blocked, got {:?}",
                url,
                method,
                req_type,
                decision
            );
        }

        // Core YouTube watch page and googlevideo.com stream chunks must be allowed
        assert_eq!(
            sieve.check_network_request_with_method(yt_watch, "", "document", "GET"),
            ShieldDecision::Allow
        );
        assert_eq!(
            sieve.check_network_request_with_method(
                "https://rr1---sn-4g5e6nsz.googlevideo.com/videoplayback?expire=1700000000&itag=248",
                yt_watch,
                "media",
                "GET"
            ),
            ShieldDecision::Allow
        );
    }

    #[test]
    fn test_youtube_cosmetic_and_scriptlet_resources() {
        let sieve = ZawraSieve::new();
        let yt_watch = "https://www.youtube.com/watch?v=dQw4w9WgXcQ";

        let raw = sieve.url_cosmetic_resources(yt_watch);
        assert!(
            !raw.injected_script.is_empty(),
            "Expected non-empty injected_script for YouTube watch URL"
        );
        assert!(
            raw.injected_script.contains("json-prune"),
            "Expected injected_script to contain json-prune"
        );
        assert!(
            raw.injected_script.contains("adPlacements"),
            "Expected injected_script to prune adPlacements"
        );
        assert!(
            !raw.hide_selectors.is_empty(),
            "Expected non-empty cosmetic hide_selectors for YouTube watch URL"
        );

        let cosmetic = sieve.get_cosmetic_resources(yt_watch);
        let css = cosmetic.css.expect("Expected cosmetic CSS for YouTube");
        assert!(css.contains("display: none !important;"));
        assert!(css.contains("ytd-ad-slot-renderer") || css.contains(".ytp-ad-module"));

        let js = cosmetic
            .injected_script
            .expect("Expected injected_script in get_cosmetic_resources for YouTube");
        assert!(js.contains("json-prune"));
        assert!(js.contains("adPlacements"));
    }

    #[test]
    fn test_whitelist_exemption() {
        let shield = ZawraShield::new();

        let ad_url = "https://googleads.g.doubleclick.net/pagead/ads";

        // Initially blocked
        let initial = shield.check_network_request(ad_url, "", "script");
        assert!(matches!(initial, ShieldDecision::Block { .. }));

        // Disable shielding for parent domain
        shield.set_enabled_for_domain("doubleclick.net", false);
        assert!(!shield.is_enabled_for_domain("doubleclick.net"));
        assert!(!shield.is_enabled_for_domain("googleads.g.doubleclick.net"));

        // Now request is allowed due to whitelist exemption
        let after_whitelist = shield.check_network_request(ad_url, "", "script");
        assert_eq!(after_whitelist, ShieldDecision::Allow);

        // Re-enable shielding
        shield.set_enabled_for_domain("doubleclick.net", true);
        assert!(shield.is_enabled_for_domain("doubleclick.net"));

        let after_reenable = shield.check_network_request(ad_url, "", "script");
        assert!(matches!(after_reenable, ShieldDecision::Block { .. }));

        // Whitelist by source URL
        shield.set_enabled_for_domain("trustedsite.com", false);
        let from_trusted = shield.check_network_request(
            ad_url,
            "https://trustedsite.com/article",
            "script",
        );
        assert_eq!(from_trusted, ShieldDecision::Allow);
    }

    #[test]
    fn test_cosmetic_rule_generation() {
        let custom_rules = r#"
! Specific site cosmetic rules
example.com##.sponsor-box
example.com###ad-banner
##div[class*="sponsored"]
"#;
        let shield = ZawraShield::new_with_rules(custom_rules);

        let cosmetic = shield.get_cosmetic_resources("https://example.com");
        let css = cosmetic
            .css
            .expect("Should generate CSS for example.com");

        assert!(css.contains("display: none !important;"));
        assert!(css.contains(".sponsor-box"));
        assert!(css.contains("#ad-banner"));

        // If domain is whitelisted, no cosmetic rules or scripts should be injected
        shield.set_enabled_for_domain("example.com", false);
        assert_eq!(
            shield.get_cosmetic_resources("https://example.com"),
            CosmeticResources::default()
        );
    }

    #[test]
    fn test_statistics_tracking() {
        let shield = ZawraShield::new();
        shield.reset_stats();

        assert_eq!(shield.total_requests(), 0);
        assert_eq!(shield.blocked_count(), 0);
        assert_eq!(shield.bytes_saved_estimate(), 0);

        // 1 allowed request
        shield.check_network_request("https://wikipedia.org/wiki/Zig", "", "document");
        assert_eq!(shield.total_requests(), 1);
        assert_eq!(shield.blocked_count(), 0);
        assert_eq!(shield.bytes_saved_estimate(), 0);

        // 1 blocked request
        shield.check_network_request(
            "https://googleads.g.doubleclick.net/pagead/ads",
            "https://example.com",
            "script",
        );
        assert_eq!(shield.total_requests(), 2);
        assert_eq!(shield.blocked_count(), 1);
        assert_eq!(shield.bytes_saved_estimate(), ESTIMATED_BYTES_PER_BLOCKED_REQUEST);

        let stats = shield.stats();
        assert_eq!(stats.total_requests, 2);
        assert_eq!(stats.blocked_count, 1);
        assert_eq!(stats.bytes_saved_estimate, ESTIMATED_BYTES_PER_BLOCKED_REQUEST);
    }

    #[test]
    fn test_generic_class_id_cosmetic_rules_applied() {
        // Simple generic class/id rules (##.ad-banner, ###ad-container) are not
        // in UrlSpecificResources.hide_selectors; they must still reach the
        // generated CSS for any site (incl. IP/localhost hosts).
        let shield = ZawraShield::new_with_rules(DEFAULT_FILTER_RULES);
        for url in ["http://127.0.0.1:9999/page", "http://localhost:9999/page", "https://example.com/"] {
            let css = shield.get_cosmetic_css(url).expect("generic cosmetic CSS");
            assert!(css.contains(".ad-banner"), "{url}: missing .ad-banner in {css}");
            assert!(css.contains("#ad-container"), "{url}: missing #ad-container in {css}");
            assert!(css.contains("display: none !important;"), "{url}: missing hide declaration");
        }
    }

    #[test]
    fn test_ffi_roundtrip_and_null_safety() {
        // Null safety checks
        assert!(Zawra_Sieve_GetCosmeticCss(ptr::null()).is_null());
        assert!(Zawra_Sieve_GetInjectedScript(ptr::null()).is_null());
        assert_eq!(
            Zawra_Sieve_CheckRequest(ptr::null(), ptr::null(), ptr::null(), ptr::null()),
            0
        );
        // Freeing null must be a safe no-op
        Zawra_Sieve_FreeString(ptr::null_mut());

        // Valid YouTube watch URL: CSS + injected script round-trip
        let yt_url = CString::new("https://www.youtube.com/watch?v=dQw4w9WgXcQ").unwrap();

        let css_ptr = Zawra_Sieve_GetCosmeticCss(yt_url.as_ptr());
        assert!(!css_ptr.is_null(), "Expected non-null CSS pointer for YouTube");
        // SAFETY: `css_ptr` is a non-null NUL-terminated C string returned by `Zawra_Sieve_GetCosmeticCss`.
        let css_str = unsafe { c_str(css_ptr) }.unwrap();
        assert!(css_str.contains("display: none !important;"));
        Zawra_Sieve_FreeString(css_ptr);

        let js_ptr = Zawra_Sieve_GetInjectedScript(yt_url.as_ptr());
        assert!(!js_ptr.is_null(), "Expected non-null injected script pointer for YouTube");
        // SAFETY: `js_ptr` is a non-null NUL-terminated C string returned by `Zawra_Sieve_GetInjectedScript`.
        let js_str = unsafe { c_str(js_ptr) }.unwrap();
        assert!(js_str.contains("json-prune"));
        assert!(js_str.contains("adPlacements"));
        Zawra_Sieve_FreeString(js_ptr);

        // Network request check via FFI (ad blocked, videoplayback allowed)
        let ad_url = CString::new("https://www.youtube.com/pagead/adview?ai=1").unwrap();
        let req_type = CString::new("xmlhttprequest").unwrap();
        let method = CString::new("GET").unwrap();
        assert_eq!(
            Zawra_Sieve_CheckRequest(
                ad_url.as_ptr(),
                yt_url.as_ptr(),
                req_type.as_ptr(),
                method.as_ptr()
            ),
            1
        );

        let video_url = CString::new("https://rr1---sn-abc.googlevideo.com/videoplayback?itag=248").unwrap();
        let media_type = CString::new("media").unwrap();
        assert_eq!(
            Zawra_Sieve_CheckRequest(
                video_url.as_ptr(),
                yt_url.as_ptr(),
                media_type.as_ptr(),
                method.as_ptr()
            ),
            0
        );
    }

    #[test]
    fn test_global_singleton() {
        let shield = ZawraShield::global();
        let decision = shield.check_network_request(
            "https://analytics.google.com/collect",
            "",
            "ping",
        );
        assert!(matches!(decision, ShieldDecision::Block { .. }));
    }

    #[test]
    fn test_youtube_grid_card_has_cosmetic_rules() {
        let sieve = ZawraSieve::new();
        let css = sieve
            .get_cosmetic_css("https://www.youtube.com/")
            .expect("Expected cosmetic CSS for YouTube homepage");

        assert!(
            css.contains("ytd-rich-item-renderer:has(ytd-ad-slot-renderer)"),
            "Expected YouTube CSS to collapse parent grid card containing ytd-ad-slot-renderer, got: {}",
            css
        );
        assert!(
            css.contains("ytd-rich-item-renderer:has(ytd-in-feed-ad-layout-renderer)"),
            "Expected YouTube CSS to collapse parent grid card containing ytd-in-feed-ad-layout-renderer, got: {}",
            css
        );
    }

    #[test]
    fn test_ffi_settings_stats_and_domain_toggle_with_null_safety() {
        // Null and empty string safety
        assert_eq!(Zawra_Sieve_SetDomainEnabled(ptr::null(), 0), 0);
        assert_eq!(Zawra_Sieve_IsDomainEnabled(ptr::null()), 1);

        let empty = CString::new("").unwrap();
        assert_eq!(Zawra_Sieve_SetDomainEnabled(empty.as_ptr(), 0), 0);
        assert_eq!(Zawra_Sieve_IsDomainEnabled(empty.as_ptr()), 1);

        // Domain toggle round-trip on an isolated test domain
        let domain = CString::new("settings-ffi-test.example.org").unwrap();
        let sub_url = CString::new("https://sub.settings-ffi-test.example.org/page").unwrap();
        assert_eq!(Zawra_Sieve_IsDomainEnabled(domain.as_ptr()), 1);
        assert_eq!(Zawra_Sieve_SetDomainEnabled(domain.as_ptr(), 0), 1);
        assert_eq!(Zawra_Sieve_IsDomainEnabled(domain.as_ptr()), 0);
        assert_eq!(Zawra_Sieve_IsDomainEnabled(sub_url.as_ptr()), 0);

        // Re-enable domain and verify restored state
        assert_eq!(Zawra_Sieve_SetDomainEnabled(domain.as_ptr(), 1), 1);
        assert_eq!(Zawra_Sieve_IsDomainEnabled(domain.as_ptr()), 1);
        assert_eq!(Zawra_Sieve_IsDomainEnabled(sub_url.as_ptr()), 1);

        // Live stats getters reflect blocked and total requests via FFI
        let total_before = Zawra_Sieve_GetTotalRequests();
        let blocked_before = Zawra_Sieve_GetBlockedCount();

        let ad_url = CString::new("https://googleads.g.doubleclick.net/pagead/ads").unwrap();
        let source = CString::new("https://settings-ffi-test.example.org/").unwrap();
        let script = CString::new("script").unwrap();
        let get = CString::new("GET").unwrap();
        assert_eq!(
            Zawra_Sieve_CheckRequest(ad_url.as_ptr(), source.as_ptr(), script.as_ptr(), get.as_ptr()),
            1
        );

        assert!(Zawra_Sieve_GetTotalRequests() > total_before);
        assert!(Zawra_Sieve_GetBlockedCount() > blocked_before);
    }

    #[test]
    fn test_youtube_prevent_dom_bypass_and_cross_process_sync() {
        let sieve = ZawraSieve::new();
        let js = sieve
            .get_injected_script("https://www.youtube.com/watch?v=dQw4w9WgXcQ")
            .expect("Expected injected script for YouTube");
        assert!(
            js.contains("onAbnormalityDetected"),
            "Expected YouTube scriptlet bundle to neutralize onAbnormalityDetected"
        );
        assert!(
            !js.contains("Object.prototype.adBlocksFound"),
            "Must keep Object.prototype traps disabled"
        );

        let sync_dir = std::env::temp_dir().join(format!(
            "zawra_sieve_sync_test_{}",
            std::process::id()
        ));
        let _ = fs::create_dir_all(&sync_dir);

        let ui_proc = ZawraSieve::new().with_sync_dir(sync_dir.clone());
        let net_proc = ZawraSieve::new().with_sync_dir(sync_dir.clone());

        ui_proc.set_enabled_for_domain("sync-test.example.org", false);
        net_proc.refresh_disabled_domains_from_disk(true);
        assert!(!net_proc.is_enabled_for_domain("https://sub.sync-test.example.org/"));

        let _ = net_proc.check_network_request(
            "https://googleads.g.doubleclick.net/pagead/ads",
            "https://other.example.org/",
            "script",
        );
        assert!(ui_proc.blocked_count() >= 1);
        assert!(ui_proc.total_requests() >= 1);

        let _ = fs::remove_dir_all(&sync_dir);
    }

    #[test]
    fn test_parse_env_truthy() {
        for truthy in ["1", "true", "TRUE", "True", "yes", "YES", "Yes", " 1 ", "\ttrue\n"] {
            assert!(parse_env_truthy(truthy), "Expected `{truthy}` to be truthy");
        }
        for falsy in ["", "   ", "0", "false", "FALSE", "no", "NO", "off", "2", "truthy"] {
            assert!(!parse_env_truthy(falsy), "Expected `{falsy}` to be falsy");
        }
    }
}
