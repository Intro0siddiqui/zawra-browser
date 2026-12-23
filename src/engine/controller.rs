//! Zawra Browser — Safe-Rust Engine Controller (Wave 1, Track 3)
//!
//! Pure-Rust (`std`-only, zero external crates) policy and state controller
//! consolidating the rules previously implemented across:
//! - `ui/webview/downloads.zig`
//! - `ui/webview/permissions.zig`
//! - `ui/webview/context_menu.zig`
//! - `ui/webview/userscripts.zig`
//! - `ui/webview/print_view.zig`
//!
//! Safety invariant: all business logic is 100% safe Rust. `unsafe` is
//! strictly confined to the thin `#[unsafe(no_mangle)] pub unsafe extern "C"`
//! FFI shims at the bottom of this module, each documented with `// SAFETY:`.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::{CStr, c_char};
use std::fmt;

// ============================================================================
// Constants (mirrored from ui/webview/*.zig & AGENTS.md §5)
// ============================================================================

/// XPCOM/Mozilla-compatible success status for C-ABI functions returning `i32`.
pub const NS_OK: i32 = 0;
/// XPCOM/Mozilla-compatible generic failure status (`0x80004005` as `i32`).
pub const NS_ERROR_FAILURE: i32 = -2_147_467_259;

pub const MAX_ACTIVE_DOWNLOADS: usize = 64;
pub const MAX_OPEN_PATH_LEN: usize = 4096;
pub const MAX_UNIQUE_ATTEMPTS: usize = 1000;
pub const DEFAULT_DOWNLOAD_FILENAME: &str = "download";

pub const MAX_PERMISSION_ENTRIES: usize = 128;
pub const MAX_ORIGIN_LEN: usize = 256;

pub const MAX_SCRIPTS: usize = 32;
pub const MAX_NAME_LEN: usize = 128;
pub const MAX_PATTERN_LEN: usize = 256;
pub const MAX_MATCH_PATTERNS: usize = 8;
pub const MAX_EXCLUDE_PATTERNS: usize = 4;

pub const MAX_MENU_ITEMS: usize = 8;
pub const MAX_URI_LEN: usize = 1024;

const PDF_EXTENSION: &str = ".pdf";
const MAX_PDF_STEM_LEN: usize = 120;
const DEFAULT_PDF_STEM: &str = "page";

// ============================================================================
// Shared ASCII / URL Helpers
// ============================================================================

#[inline]
fn has_control_bytes(s: &str) -> bool {
    s.bytes().any(|b| b < 0x20 || b == 0x7f)
}

#[inline]
fn has_control_or_tab(s: &str) -> bool {
    s.bytes()
        .any(|b| b == b'\t' || b == b'\n' || b == b'\r' || b == 0 || b < 0x20 || b == 0x7f)
}

#[inline]
fn is_valid_scheme(scheme: &str) -> bool {
    let mut bytes = scheme.bytes();
    match bytes.next() {
        Some(first) if first.is_ascii_alphabetic() => {}
        _ => return false,
    }
    bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
}

fn extract_scheme(uri: &str) -> Option<&str> {
    let colon = uri.find(':')?;
    let scheme = &uri[..colon];
    if is_valid_scheme(scheme) {
        Some(scheme)
    } else {
        None
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ParsedUrl<'a> {
    scheme: &'a str,
    host: &'a str,
    path: &'a str,
}

fn split_url(url: &str) -> Option<ParsedUrl<'_>> {
    let scheme_end = url.find("://")?;
    let scheme = &url[..scheme_end];
    if scheme.is_empty() || !is_valid_scheme(scheme) {
        return None;
    }

    let rest = &url[scheme_end + 3..];
    let path_start = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let host = &rest[..path_start];
    let path = if path_start < rest.len() {
        &rest[path_start..]
    } else {
        "/"
    };

    Some(ParsedUrl { scheme, host, path })
}

// ============================================================================
// 1. Navigation Policy Engine
// ============================================================================

/// Outcome of evaluating a navigation request.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NavigationDecision {
    /// Proceed with loading the URI in the current tab.
    Allow = 0,
    /// Open the URI in a new tab (e.g. permitted `target="_blank"` / popup).
    OpenNewTab = 1,
    /// Route the response to the download manager instead of rendering.
    Download = 2,
    /// Hand the URI off to an external OS handler (e.g. `mailto:`, `tel:`).
    ExternalUri = 3,
    /// Reject the navigation (dangerous scheme, malformed URI, blocked popup).
    Block = 4,
}

/// Input parameters describing a navigation request to evaluate.
#[derive(Debug, Clone, Copy)]
pub struct NavigationRequest<'a> {
    pub uri: &'a str,
    pub mime_type: Option<&'a str>,
    pub content_disposition_attachment: bool,
    pub is_new_window: bool,
    pub has_user_gesture: bool,
    pub has_download_attr: bool,
}

impl<'a> NavigationRequest<'a> {
    pub fn simple(uri: &'a str) -> Self {
        Self {
            uri,
            mime_type: None,
            content_disposition_attachment: false,
            is_new_window: false,
            has_user_gesture: true,
            has_download_attr: false,
        }
    }
}

fn is_allowed_internal_scheme(scheme_lower: &str) -> bool {
    matches!(
        scheme_lower,
        "http" | "https" | "file" | "about" | "data" | "blob" | "zawra"
    )
}

fn is_blocked_scheme(scheme_lower: &str) -> bool {
    matches!(
        scheme_lower,
        "javascript" | "vbscript" | "livescript" | "mocha" | "jscript"
    )
}

fn is_download_mime_type(mime_raw: &str) -> bool {
    let base = mime_raw
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    if base.is_empty() {
        return false;
    }
    matches!(
        base.as_str(),
        "application/octet-stream"
            | "application/zip"
            | "application/x-zip-compressed"
            | "application/gzip"
            | "application/x-gzip"
            | "application/x-tar"
            | "application/x-bzip2"
            | "application/x-xz"
            | "application/x-7z-compressed"
            | "application/x-rar-compressed"
            | "application/x-msdownload"
            | "application/x-debian-package"
            | "application/x-rpm"
            | "application/vnd.android.package-archive"
            | "application/vnd.ms-excel"
            | "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
            | "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
            | "application/vnd.openxmlformats-officedocument.presentationml.presentation"
    )
}

/// Evaluates scheme validity, popup/target-blank policy, and download triggers.
pub fn evaluate_navigation(req: &NavigationRequest<'_>) -> NavigationDecision {
    let uri = req.uri.trim();
    if uri.is_empty() || has_control_bytes(uri) {
        return NavigationDecision::Block;
    }

    let Some(raw_scheme) = extract_scheme(uri) else {
        return NavigationDecision::Block;
    };
    let scheme = raw_scheme.to_ascii_lowercase();

    // Explicitly dangerous script/code schemes are always rejected.
    if is_blocked_scheme(&scheme) {
        return NavigationDecision::Block;
    }

    // Well-formed non-browser schemes (e.g. mailto:, tel:, magnet:) go to OS handler.
    if !is_allowed_internal_scheme(&scheme) {
        return NavigationDecision::ExternalUri;
    }

    // Popup / target="_blank" policy: block unsolicited popups without user gesture.
    if req.is_new_window && !req.has_user_gesture {
        return NavigationDecision::Block;
    }

    // Download trigger detection.
    let should_download = req.has_download_attr
        || req.content_disposition_attachment
        || req.mime_type.is_some_and(is_download_mime_type);
    if should_download {
        return NavigationDecision::Download;
    }

    if req.is_new_window {
        NavigationDecision::OpenNewTab
    } else {
        NavigationDecision::Allow
    }
}

/// Builds a `view-source:<url>` URI following `ui/webview/print_view.zig`.
///
/// Accepts `http://`, `https://`, and `file://` URLs (case-insensitive) with
/// non-empty body and no ASCII control bytes. Rejects `view-source:`, `zawra://`,
/// `about:`, `javascript:`, and empty strings.
pub fn build_view_source_url(url: &str) -> Option<String> {
    if url.is_empty() || has_control_bytes(url) {
        return None;
    }
    let lower = url.to_ascii_lowercase();
    let allowed = ["http://", "https://", "file://"]
        .iter()
        .any(|prefix| lower.starts_with(prefix) && url.len() > prefix.len());
    if !allowed {
        return None;
    }
    Some(format!("view-source:{url}"))
}

// ============================================================================
// 2. Download Manager
// ============================================================================

/// Reserved device names on Windows (case-insensitive, matched on stem before `.`).
fn is_windows_reserved_name(stem: &str) -> bool {
    let upper = stem.to_ascii_uppercase();
    matches!(
        upper.as_str(),
        "CON"
            | "PRN"
            | "AUX"
            | "NUL"
            | "COM1"
            | "COM2"
            | "COM3"
            | "COM4"
            | "COM5"
            | "COM6"
            | "COM7"
            | "COM8"
            | "COM9"
            | "LPT1"
            | "LPT2"
            | "LPT3"
            | "LPT4"
            | "LPT5"
            | "LPT6"
            | "LPT7"
            | "LPT8"
            | "LPT9"
    )
}

/// Sanitizes a suggested download filename:
/// - Keeps only the trailing path component after `/` or `\`.
/// - Strips `..` sequences, path separators, NUL, and ASCII control chars (`< 0x20`, `0x7f`).
/// - Preserves valid Unicode characters.
/// - Trims leading/trailing spaces and dots.
/// - Replaces Windows/POSIX reserved names (`CON`, `NUL`, `COM1`, `.`, `..`, etc.)
///   with `"download"` (preserving any non-empty extension if present).
/// - Falls back to `"download"` if nothing remains.
pub fn sanitize_download_filename(suggested: &str) -> String {
    // Take only the trailing path component after '/' or '\'.
    let base = match suggested.rfind(['/', '\\']) {
        Some(idx) => &suggested[idx + 1..],
        None => suggested,
    };
    let base = base.trim_matches(|c: char| matches!(c, ' ' | '\t' | '\r' | '\n'));

    let mut out = String::with_capacity(base.len().max(DEFAULT_DOWNLOAD_FILENAME.len()));
    let mut chars = base.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '.' && chars.peek() == Some(&'.') {
            let _ = chars.next();
            continue;
        }
        if matches!(ch, '/' | '\\' | '\0') || (ch as u32) < 0x20 || ch == '\x7f' {
            continue;
        }
        out.push(ch);
    }

    let cleaned = out.trim_matches(|c: char| c == ' ' || c == '.');
    if cleaned.is_empty() {
        return DEFAULT_DOWNLOAD_FILENAME.to_string();
    }

    // Check Windows reserved device names on the stem before the first '.'.
    let (stem, rest) = match cleaned.find('.') {
        Some(dot) if dot > 0 => (&cleaned[..dot], &cleaned[dot..]),
        _ => (cleaned, ""),
    };
    if is_windows_reserved_name(stem) {
        let trimmed_rest = rest.trim_end_matches(|c: char| c == ' ' || c == '.');
        if trimmed_rest.is_empty() {
            return DEFAULT_DOWNLOAD_FILENAME.to_string();
        }
        return format!("{DEFAULT_DOWNLOAD_FILENAME}{trimmed_rest}");
    }

    cleaned.to_string()
}

/// Formats a candidate filename with an optional deduplication index.
///
/// Mirrors `ui/webview/downloads.zig::formatDownloadDestination`:
/// - `attempt == 0` -> `name`
/// - `same.txt` + `1` -> `same (1).txt`
/// - `.gitignore` + `1` -> `.gitignore (1)` (leading dot is not an extension)
pub fn format_unique_filename(name: &str, attempt: usize) -> String {
    if attempt == 0 {
        return name.to_string();
    }
    if let Some(dot) = name.rfind('.')
        && dot > 0
        && dot + 1 < name.len()
    {
        return format!("{} ({}){}", &name[..dot], attempt, &name[dot..]);
    }
    format!("{name} ({attempt})")
}

/// Chooses the first filename not present in `existing`, up to `MAX_UNIQUE_ATTEMPTS`.
pub fn allocate_unique_filename(suggested: &str, existing: &HashSet<String>) -> Option<String> {
    let safe = sanitize_download_filename(suggested);
    for attempt in 0..MAX_UNIQUE_ATTEMPTS {
        let candidate = format_unique_filename(&safe, attempt);
        if !existing.contains(&candidate) {
            return Some(candidate);
        }
    }
    None
}

/// Validates a path before dispatching to an external opener (`ui/webview/downloads.zig`).
pub fn is_valid_open_path(path: &str) -> bool {
    !path.is_empty() && path.len() < MAX_OPEN_PATH_LEN && !has_control_bytes(path)
}

/// Returns the parent directory of `path`, mirroring `ui/webview/downloads.zig::parentDirectory`.
pub fn parent_directory(path: &str) -> &str {
    match path.rfind('/') {
        Some(0) => "/",
        Some(idx) => &path[..idx],
        None => path,
    }
}

fn is_unsafe_pdf_char(ch: char) -> bool {
    (ch as u32) < 0x20
        || ch == '\x7f'
        || matches!(
            ch,
            '/' | '\\'
                | ':'
                | '*'
                | '?'
                | '"'
                | '<'
                | '>'
                | '|'
                | '$'
                | '`'
                | ';'
                | '&'
                | '('
                | ')'
                | '\''
                | '!'
                | '#'
                | '%'
                | '@'
                | '='
                | '+'
                | ','
                | '['
                | ']'
                | '{'
                | '}'
                | '~'
                | '^'
        )
}

fn extract_host_for_pdf(url: &str) -> &str {
    let Some(parsed) = split_url(url) else {
        return "";
    };
    let authority = match parsed.host.rfind('@') {
        Some(at) => &parsed.host[at + 1..],
        None => parsed.host,
    };
    if authority.starts_with('[') {
        if let Some(close) = authority.find(']') {
            return &authority[1..close];
        }
        return authority;
    }
    match authority.find(':') {
        Some(colon) => &authority[..colon],
        None => authority,
    }
}

fn write_sanitized_pdf_stem(raw: &str, max_len: usize) -> String {
    let mut out = String::with_capacity(raw.len().min(max_len));
    let mut pending_sep = false;

    for ch in raw.chars() {
        if out.len() >= max_len {
            break;
        }
        if is_unsafe_pdf_char(ch) || ch == ' ' || ch == '\t' || ch == '-' || ch == '_' {
            if !out.is_empty() {
                pending_sep = true;
            }
            continue;
        }
        if ch == '.' && (out.is_empty() || out.ends_with('.')) {
            continue;
        }
        let ch_len = ch.len_utf8();
        if pending_sep {
            if out.len() + 1 + ch_len > max_len {
                break;
            }
            out.push('_');
            pending_sep = false;
        }
        if out.len() + ch_len > max_len {
            break;
        }
        out.push(ch);
    }

    while out.ends_with('.') || out.ends_with('_') {
        out.pop();
    }
    out
}

/// Builds a safe `<name>.pdf` export filename mirroring `ui/webview/print_view.zig`.
pub fn sanitize_pdf_export_name(title: &str, url: &str) -> String {
    let mut stem = write_sanitized_pdf_stem(title, MAX_PDF_STEM_LEN);
    if stem.is_empty() {
        let host = extract_host_for_pdf(url);
        stem = write_sanitized_pdf_stem(host, MAX_PDF_STEM_LEN);
    }
    if stem.is_empty() {
        stem = DEFAULT_PDF_STEM.to_string();
    }
    format!("{stem}{PDF_EXTENSION}")
}

/// Lifecycle state for a managed download.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DownloadState {
    Pending,
    Active,
    Completed,
    Failed,
    Cancelled,
}

impl DownloadState {
    pub fn is_terminal(self) -> bool {
        matches!(self, Self::Completed | Self::Failed | Self::Cancelled)
    }

    pub fn can_transition_to(self, next: Self) -> bool {
        matches!(
            (self, next),
            (Self::Pending, Self::Active)
                | (Self::Pending, Self::Failed)
                | (Self::Pending, Self::Cancelled)
                | (Self::Active, Self::Completed)
                | (Self::Active, Self::Failed)
                | (Self::Active, Self::Cancelled)
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DownloadError {
    NotFound(u64),
    CapacityExceeded(usize),
    InvalidTransition {
        id: u64,
        from: DownloadState,
        to: DownloadState,
    },
}

impl fmt::Display for DownloadError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotFound(id) => write!(f, "download {id} not found"),
            Self::CapacityExceeded(max) => write!(f, "active download limit reached ({max})"),
            Self::InvalidTransition { id, from, to } => {
                write!(f, "invalid download {id} transition: {from:?} -> {to:?}")
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct DownloadEntry {
    pub id: u64,
    pub url: String,
    pub filename: String,
    pub dest_path: String,
    pub state: DownloadState,
    pub received_bytes: u64,
    pub total_bytes: Option<u64>,
    pub progress: f64,
    pub error_message: Option<String>,
}

/// Pure-Rust download tracker enforcing bounded concurrency, sanitized unique
/// naming, and explicit state transitions (`Pending -> Active -> Completed | Failed | Cancelled`).
#[derive(Debug, Default)]
pub struct DownloadManager {
    next_id: u64,
    entries: HashMap<u64, DownloadEntry>,
    used_filenames: HashSet<String>,
}

impl DownloadManager {
    pub fn new() -> Self {
        Self {
            next_id: 1,
            entries: HashMap::new(),
            used_filenames: HashSet::new(),
        }
    }

    pub fn active_count(&self) -> usize {
        self.entries
            .values()
            .filter(|e| matches!(e.state, DownloadState::Pending | DownloadState::Active))
            .count()
    }

    /// Registers a new download in `Pending` state with a sanitized, collision-free filename.
    pub fn enqueue(
        &mut self,
        url: &str,
        suggested_filename: &str,
        dir: &str,
    ) -> Result<u64, DownloadError> {
        if self.active_count() >= MAX_ACTIVE_DOWNLOADS {
            return Err(DownloadError::CapacityExceeded(MAX_ACTIVE_DOWNLOADS));
        }

        let filename = allocate_unique_filename(suggested_filename, &self.used_filenames)
            .ok_or(DownloadError::CapacityExceeded(MAX_UNIQUE_ATTEMPTS))?;
        let trimmed_dir = dir.trim_end_matches('/');
        let dest_path = if trimmed_dir.is_empty() {
            filename.clone()
        } else {
            format!("{trimmed_dir}/{filename}")
        };

        let id = self.next_id;
        self.next_id = self.next_id.wrapping_add(1).max(1);
        self.used_filenames.insert(filename.clone());

        self.entries.insert(
            id,
            DownloadEntry {
                id,
                url: url.to_string(),
                filename,
                dest_path,
                state: DownloadState::Pending,
                received_bytes: 0,
                total_bytes: None,
                progress: 0.0,
                error_message: None,
            },
        );
        Ok(id)
    }

    fn transition(&mut self, id: u64, next: DownloadState) -> Result<&mut DownloadEntry, DownloadError> {
        let entry = self.entries.get_mut(&id).ok_or(DownloadError::NotFound(id))?;
        if !entry.state.can_transition_to(next) {
            return Err(DownloadError::InvalidTransition {
                id,
                from: entry.state,
                to: next,
            });
        }
        entry.state = next;
        Ok(entry)
    }

    pub fn start(&mut self, id: u64) -> Result<(), DownloadError> {
        self.transition(id, DownloadState::Active)?;
        Ok(())
    }

    pub fn update_progress(
        &mut self,
        id: u64,
        received_bytes: u64,
        total_bytes: Option<u64>,
        estimated_progress: Option<f64>,
    ) -> Result<(), DownloadError> {
        let entry = self.entries.get_mut(&id).ok_or(DownloadError::NotFound(id))?;
        if entry.state != DownloadState::Active {
            return Err(DownloadError::InvalidTransition {
                id,
                from: entry.state,
                to: DownloadState::Active,
            });
        }
        entry.received_bytes = received_bytes;
        entry.total_bytes = total_bytes;
        entry.progress = match estimated_progress {
            Some(p) if p.is_finite() => p.clamp(0.0, 1.0),
            _ => match total_bytes {
                Some(total) if total > 0 => (received_bytes as f64 / total as f64).clamp(0.0, 1.0),
                _ => 0.0,
            },
        };
        Ok(())
    }

    pub fn complete(&mut self, id: u64) -> Result<(), DownloadError> {
        let entry = self.transition(id, DownloadState::Completed)?;
        entry.progress = 1.0;
        if let Some(total) = entry.total_bytes {
            entry.received_bytes = entry.received_bytes.max(total);
        }
        Ok(())
    }

    pub fn fail(&mut self, id: u64, reason: impl Into<String>) -> Result<(), DownloadError> {
        let entry = self.transition(id, DownloadState::Failed)?;
        entry.error_message = Some(reason.into());
        Ok(())
    }

    pub fn cancel(&mut self, id: u64) -> Result<(), DownloadError> {
        self.transition(id, DownloadState::Cancelled)?;
        Ok(())
    }

    pub fn get(&self, id: u64) -> Option<&DownloadEntry> {
        self.entries.get(&id)
    }

    pub fn remove(&mut self, id: u64) -> Option<DownloadEntry> {
        let removed = self.entries.remove(&id)?;
        self.used_filenames.remove(&removed.filename);
        Some(removed)
    }
}

// ============================================================================
// 3. Permission Policy Store
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum PermissionKind {
    Camera,
    Microphone,
    Geolocation,
    Notifications,
    Clipboard,
    MediaKeySystem,
    DeviceInfo,
}

impl PermissionKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Camera => "camera",
            Self::Microphone => "microphone",
            Self::Geolocation => "geolocation",
            Self::Notifications => "notifications",
            Self::Clipboard => "clipboard",
            Self::MediaKeySystem => "media_key_system",
            Self::DeviceInfo => "device_info",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "camera" => Some(Self::Camera),
            "microphone" => Some(Self::Microphone),
            "geolocation" => Some(Self::Geolocation),
            "notifications" => Some(Self::Notifications),
            "clipboard" => Some(Self::Clipboard),
            "media_key_system" => Some(Self::MediaKeySystem),
            "device_info" => Some(Self::DeviceInfo),
            _ => None,
        }
    }
}

/// Maps a WebKit permission request GType name into a `PermissionKind`.
/// Defaults to `Geolocation` for unrecognized names (matching `ui/webview/permissions.zig`).
pub fn classify_permission_type_name(type_name: &str) -> PermissionKind {
    match type_name {
        "WebKitGeolocationPermissionRequest" => PermissionKind::Geolocation,
        "WebKitNotificationPermissionRequest" => PermissionKind::Notifications,
        "WebKitUserMediaPermissionRequest" => PermissionKind::Camera,
        "WebKitClipboardPermissionRequest" => PermissionKind::Clipboard,
        "WebKitMediaKeySystemPermissionRequest" => PermissionKind::MediaKeySystem,
        "WebKitDeviceInfoPermissionRequest" => PermissionKind::DeviceInfo,
        _ => PermissionKind::Geolocation,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PermissionDecision {
    Prompt,
    Allow,
    Deny,
}

impl PermissionDecision {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Prompt => "prompt",
            Self::Allow => "allow",
            Self::Deny => "deny",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "prompt" => Some(Self::Prompt),
            "allow" => Some(Self::Allow),
            "deny" => Some(Self::Deny),
            _ => None,
        }
    }
}

/// Normalizes an origin or full URL into canonical `scheme://host[:port]` form.
///
/// - Lowercases scheme and host.
/// - Drops path, query, fragment, and userinfo.
/// - Strips default ports (`:80` for `http`, `:443` for `https`).
/// - Rejects control chars, tabs, empty hosts, and strings exceeding `MAX_ORIGIN_LEN`.
pub fn normalize_origin(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || has_control_or_tab(trimmed) {
        return None;
    }

    let parsed = split_url(trimmed)?;
    let scheme = parsed.scheme.to_ascii_lowercase();
    let authority = match parsed.host.rfind('@') {
        Some(at) => &parsed.host[at + 1..],
        None => parsed.host,
    };
    if authority.is_empty() {
        return None;
    }

    let (host, port) = if authority.starts_with('[') {
        let close = authority.find(']')?;
        let ipv6 = &authority[..=close];
        let rest = &authority[close + 1..];
        if rest.is_empty() {
            (ipv6.to_ascii_lowercase(), None)
        } else if let Some(port_str) = rest.strip_prefix(':') {
            let p: u16 = port_str.parse().ok()?;
            (ipv6.to_ascii_lowercase(), Some(p))
        } else {
            return None;
        }
    } else if let Some(colon) = authority.rfind(':') {
        let h = &authority[..colon];
        let port_str = &authority[colon + 1..];
        if h.is_empty() {
            return None;
        }
        let p: u16 = port_str.parse().ok()?;
        (h.to_ascii_lowercase(), Some(p))
    } else {
        (authority.to_ascii_lowercase(), None)
    };

    if host.is_empty() {
        return None;
    }

    let include_port = match (scheme.as_str(), port) {
        ("http", Some(80)) | ("https", Some(443)) => false,
        (_, Some(_)) => true,
        (_, None) => false,
    };

    let normalized = if include_port {
        format!("{scheme}://{host}:{}", port.unwrap_or(0))
    } else {
        format!("{scheme}://{host}")
    };

    if normalized.len() > MAX_ORIGIN_LEN {
        return None;
    }
    Some(normalized)
}

/// Origin-scoped `(origin, kind) -> decision` store with deterministic
/// line-based `key=value` serialization (`<origin>|<kind>=<decision>\n`).
#[derive(Debug, Default, Clone)]
pub struct PermissionStore {
    entries: BTreeMap<(String, PermissionKind), PermissionDecision>,
    insertion_order: Vec<(String, PermissionKind)>,
}

impl PermissionStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn lookup(&self, origin: &str, kind: PermissionKind) -> PermissionDecision {
        let Some(norm) = normalize_origin(origin) else {
            return PermissionDecision::Prompt;
        };
        self.entries
            .get(&(norm, kind))
            .copied()
            .unwrap_or(PermissionDecision::Prompt)
    }

    /// Stores or updates `(origin, kind) -> decision`.
    /// Setting `Prompt` removes the stored entry. Returns `false` for invalid origins.
    pub fn set(&mut self, origin: &str, kind: PermissionKind, decision: PermissionDecision) -> bool {
        let Some(norm) = normalize_origin(origin) else {
            return false;
        };
        let key = (norm, kind);

        if decision == PermissionDecision::Prompt {
            if self.entries.remove(&key).is_some() {
                self.insertion_order.retain(|k| k != &key);
            }
            return true;
        }

        if let Some(existing) = self.entries.get_mut(&key) {
            *existing = decision;
            return true;
        }

        if self.entries.len() >= MAX_PERMISSION_ENTRIES
            && let Some(oldest) = self.insertion_order.first().cloned()
        {
            self.insertion_order.remove(0);
            self.entries.remove(&oldest);
        }

        self.entries.insert(key.clone(), decision);
        self.insertion_order.push(key);
        true
    }

    /// Clears all stored decisions for `origin`, returning the count removed.
    pub fn clear_origin(&mut self, origin: &str) -> usize {
        let Some(norm) = normalize_origin(origin) else {
            return 0;
        };
        let before = self.entries.len();
        self.entries.retain(|(o, _), _| o != &norm);
        self.insertion_order.retain(|(o, _)| o != &norm);
        before - self.entries.len()
    }

    pub fn count(&self) -> usize {
        self.entries.len()
    }

    /// Deterministically serializes entries as sorted `<origin>|<kind>=<decision>\n`.
    pub fn serialize(&self) -> String {
        let mut out = String::new();
        for ((origin, kind), decision) in &self.entries {
            out.push_str(origin);
            out.push('|');
            out.push_str(kind.as_str());
            out.push('=');
            out.push_str(decision.as_str());
            out.push('\n');
        }
        out
    }

    /// Replaces store contents from serialized `<origin>|<kind>=<decision>` lines.
    /// Malformed lines, unknown kinds/decisions, and `prompt` entries are safely skipped.
    /// Returns the number of entries loaded.
    pub fn deserialize(&mut self, data: &str) -> usize {
        self.entries.clear();
        self.insertion_order.clear();

        for raw_line in data.split('\n') {
            let line = raw_line.trim_end_matches('\r');
            if line.is_empty() {
                continue;
            }
            let Some((key_part, dec_str)) = line.split_once('=') else {
                continue;
            };
            let Some((origin_raw, kind_str)) = key_part.split_once('|') else {
                continue;
            };
            if kind_str.contains('|') || dec_str.contains('=') {
                continue;
            }
            let Some(kind) = PermissionKind::parse(kind_str) else {
                continue;
            };
            let Some(decision) = PermissionDecision::parse(dec_str) else {
                continue;
            };
            if decision == PermissionDecision::Prompt {
                continue;
            }
            let _ = self.set(origin_raw, kind, decision);
        }

        self.entries.len()
    }
}

// ============================================================================
// 4. Userscript Registry & Pattern Matcher
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScriptKind {
    Js,
    Css,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RunAt {
    DocumentStart,
    DocumentEnd,
}

pub fn classify_script_filename(filename: &str) -> Option<ScriptKind> {
    if filename.ends_with(".user.js") {
        Some(ScriptKind::Js)
    } else if filename.ends_with(".user.css") {
        Some(ScriptKind::Css)
    } else {
        None
    }
}

/// Iterative linear-space `*` wildcard matcher (immune to ReDoS backtracking).
fn wildcard_match(pattern: &str, text: &str, case_insensitive: bool) -> bool {
    let p = pattern.as_bytes();
    let t = text.as_bytes();
    let mut pi = 0usize;
    let mut ti = 0usize;
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0usize;

    while ti < t.len() {
        if pi < p.len() && p[pi] == b'*' {
            star_pi = Some(pi);
            star_ti = ti;
            pi += 1;
        } else if pi < p.len()
            && if case_insensitive {
                p[pi].eq_ignore_ascii_case(&t[ti])
            } else {
                p[pi] == t[ti]
            }
        {
            pi += 1;
            ti += 1;
        } else if let Some(sp) = star_pi {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }

    while pi < p.len() && p[pi] == b'*' {
        pi += 1;
    }
    pi == p.len()
}

fn scheme_matches(pattern_scheme: &str, url_scheme: &str) -> bool {
    if pattern_scheme == "*" {
        return url_scheme.eq_ignore_ascii_case("http")
            || url_scheme.eq_ignore_ascii_case("https");
    }
    if pattern_scheme.contains('*') {
        return wildcard_match(pattern_scheme, url_scheme, true);
    }
    pattern_scheme.eq_ignore_ascii_case(url_scheme)
}

fn host_matches(pattern_host: &str, url_host: &str) -> bool {
    if pattern_host == "*" {
        return true;
    }
    if let Some(suffix) = pattern_host.strip_prefix("*.") {
        if suffix.is_empty() {
            return false;
        }
        if url_host.eq_ignore_ascii_case(suffix) {
            return true;
        }
        if url_host.len() > suffix.len() + 1 {
            let split_idx = url_host.len() - suffix.len();
            if url_host.as_bytes()[split_idx - 1] == b'.'
                && url_host[split_idx..].eq_ignore_ascii_case(suffix)
            {
                return true;
            }
        }
        return false;
    }
    if pattern_host.contains('*') {
        return wildcard_match(pattern_host, url_host, true);
    }
    pattern_host.eq_ignore_ascii_case(url_host)
}

/// Evaluates WebExtension/Greasemonkey `@match` / `@include` patterns against `url`.
///
/// Supports:
/// - `<all_urls>` (`http`, `https`, `ws`, `wss`, `ftp`, `file`)
/// - `*://*.example.com/*`, scheme/host/path wildcards
/// - Glob fallback for `@include` patterns without `://`
pub fn matches_pattern(pattern: &str, url: &str) -> bool {
    if pattern.is_empty() || url.is_empty() {
        return false;
    }

    if pattern == "<all_urls>" {
        let Some(parsed) = split_url(url) else {
            return false;
        };
        return matches!(
            parsed.scheme.to_ascii_lowercase().as_str(),
            "http" | "https" | "ws" | "wss" | "ftp" | "file"
        );
    }

    if let Some(pat) = split_url(pattern) {
        let Some(target) = split_url(url) else {
            return false;
        };
        if !scheme_matches(pat.scheme, target.scheme) {
            return false;
        }
        if !pat.scheme.eq_ignore_ascii_case("file") && !host_matches(pat.host, target.host) {
            return false;
        }
        return wildcard_match(pat.path, target.path, false);
    }

    // Fallback: match pattern starting with "*://" (since `split_url` rejects `*` as scheme).
    if let Some(rest) = pattern.strip_prefix("*://") {
        let Some(target) = split_url(url) else {
            return false;
        };
        if !scheme_matches("*", target.scheme) {
            return false;
        }
        let path_start = rest.find(['/', '?', '#']).unwrap_or(rest.len());
        let pat_host = &rest[..path_start];
        let pat_path = if path_start < rest.len() {
            &rest[path_start..]
        } else {
            "/"
        };
        if !host_matches(pat_host, target.host) {
            return false;
        }
        return wildcard_match(pat_path, target.path, false);
    }

    wildcard_match(pattern, url, false)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UserscriptEntry {
    pub name: String,
    pub kind: ScriptKind,
    pub run_at: RunAt,
    pub match_patterns: Vec<String>,
    pub exclude_patterns: Vec<String>,
    pub source: String,
}

impl UserscriptEntry {
    /// Returns `true` if this script should inject into `url`.
    /// `@exclude` always takes precedence over `@match` / `@include`.
    pub fn should_inject(&self, url: &str) -> bool {
        if self
            .exclude_patterns
            .iter()
            .any(|excl| matches_pattern(excl, url))
        {
            return false;
        }
        self.match_patterns
            .iter()
            .any(|inc| matches_pattern(inc, url))
    }
}

fn trim_comment_prefix(line: &str) -> &str {
    let mut s = line.trim_matches(|c: char| matches!(c, ' ' | '\t' | '\r'));
    if let Some(rest) = s.strip_prefix("//") {
        s = rest;
    } else if let Some(rest) = s.strip_prefix("/*") {
        s = rest;
    } else if let Some(rest) = s.strip_prefix('*') {
        s = rest;
    }
    s = s.trim_start_matches([' ', '\t']);
    if let Some(rest) = s.strip_suffix("*/") {
        s = rest.trim_end_matches([' ', '\t']);
    }
    s
}

fn clamp_utf8(s: &str, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return s.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    s[..end].to_string()
}

/// Parses a `==UserScript==` ... `==/UserScript==` metadata block matching `ui/webview/userscripts.zig`.
pub fn parse_userscript_metadata(source: &str, kind: ScriptKind) -> UserscriptEntry {
    let mut entry = UserscriptEntry {
        name: String::new(),
        kind,
        run_at: RunAt::DocumentEnd,
        match_patterns: Vec::new(),
        exclude_patterns: Vec::new(),
        source: source.to_string(),
    };

    const START: &str = "==UserScript==";
    const END: &str = "==/UserScript==";
    let Some(start_idx) = source.find(START) else {
        return entry;
    };
    let after_start = &source[start_idx + START.len()..];
    let Some(end_idx) = after_start.find(END) else {
        return entry;
    };

    for raw_line in after_start[..end_idx].split('\n') {
        let line = trim_comment_prefix(raw_line);
        if !line.starts_with('@') {
            continue;
        }
        let Some(sep) = line.find([' ', '\t']) else {
            continue;
        };
        let directive = &line[..sep];
        let value = line[sep + 1..].trim_matches(|c: char| matches!(c, ' ' | '\t' | '\r'));
        if value.is_empty() {
            continue;
        }

        match directive {
            "@name" => entry.name = clamp_utf8(value, MAX_NAME_LEN),
            "@match" | "@include" => {
                if entry.match_patterns.len() < MAX_MATCH_PATTERNS {
                    entry.match_patterns.push(clamp_utf8(value, MAX_PATTERN_LEN));
                }
            }
            "@exclude" => {
                if entry.exclude_patterns.len() < MAX_EXCLUDE_PATTERNS {
                    entry
                        .exclude_patterns
                        .push(clamp_utf8(value, MAX_PATTERN_LEN));
                }
            }
            "@run-at" => match value {
                "document-start" => entry.run_at = RunAt::DocumentStart,
                "document-end" => entry.run_at = RunAt::DocumentEnd,
                _ => {}
            },
            _ => {}
        }
    }

    entry
}

/// Bounded registry of userscripts/userCSS evaluated by URL and injection timing.
#[derive(Debug, Default)]
pub struct UserscriptRegistry {
    scripts: Vec<UserscriptEntry>,
}

impl UserscriptRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    /// Registers a script. Returns `false` if `MAX_SCRIPTS` capacity is reached.
    pub fn register(&mut self, entry: UserscriptEntry) -> bool {
        if self.scripts.len() >= MAX_SCRIPTS {
            return false;
        }
        self.scripts.push(entry);
        true
    }

    pub fn len(&self) -> usize {
        self.scripts.len()
    }

    pub fn is_empty(&self) -> bool {
        self.scripts.is_empty()
    }

    pub fn matching_scripts(&self, url: &str, run_at: RunAt) -> Vec<&UserscriptEntry> {
        self.scripts
            .iter()
            .filter(|s| s.run_at == run_at && s.should_inject(url))
            .collect()
    }
}

// ============================================================================
// 5. Context Menu Model & Find-in-Page State
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ContextAction {
    Back,
    Forward,
    Reload,
    OpenLinkNewTab,
    CopyLink,
    SaveImage,
    CopyText,
    Inspect,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ContextMenuItem {
    pub action: ContextAction,
    pub label: &'static str,
    pub enabled: bool,
}

/// Pure-Rust context menu builder and hit-tester mirroring `ui/webview/context_menu.zig`.
#[derive(Debug, Default, Clone)]
pub struct ContextMenuModel {
    pub open: bool,
    pub x: f32,
    pub y: f32,
    pub link_uri: String,
    pub image_uri: String,
    pub has_selection: bool,
    items: Vec<ContextMenuItem>,
}

impl ContextMenuModel {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn active_items(&self) -> &[ContextMenuItem] {
        &self.items
    }

    #[allow(clippy::too_many_arguments)]
    pub fn open_for_hit(
        &mut self,
        x: f32,
        y: f32,
        link_uri: &str,
        image_uri: &str,
        has_selection: bool,
        can_go_back: bool,
        can_go_forward: bool,
    ) {
        self.open = true;
        self.x = x;
        self.y = y;
        self.link_uri = clamp_utf8(link_uri, MAX_URI_LEN);
        self.image_uri = clamp_utf8(image_uri, MAX_URI_LEN);
        self.has_selection = has_selection;
        self.items.clear();

        if !self.link_uri.is_empty() {
            self.push_item(ContextAction::OpenLinkNewTab, "Open Link in New Tab", true);
            self.push_item(ContextAction::CopyLink, "Copy Link Address", true);
        }
        if !self.image_uri.is_empty() {
            self.push_item(ContextAction::SaveImage, "Save Image As", true);
        }
        if has_selection {
            self.push_item(ContextAction::CopyText, "Copy", true);
        }

        self.push_item(ContextAction::Back, "Back", can_go_back);
        self.push_item(ContextAction::Forward, "Forward", can_go_forward);
        self.push_item(ContextAction::Reload, "Reload", true);
        self.push_item(ContextAction::Inspect, "Inspect Element", true);
    }

    fn push_item(&mut self, action: ContextAction, label: &'static str, enabled: bool) {
        if self.items.len() < MAX_MENU_ITEMS {
            self.items.push(ContextMenuItem {
                action,
                label,
                enabled,
            });
        }
    }

    pub fn hit_test_item(&self, px: f32, py: f32, menu_w: f32, row_h: f32) -> Option<ContextAction> {
        if !self.open || self.items.is_empty() || menu_w <= 0.0 || row_h <= 0.0 {
            return None;
        }
        if px < self.x || px >= self.x + menu_w || py < self.y {
            return None;
        }
        let rel_y = py - self.y;
        let total_h = (self.items.len() as f32) * row_h;
        if rel_y >= total_h {
            return None;
        }
        let idx = (rel_y / row_h).floor() as usize;
        let item = self.items.get(idx)?;
        if item.enabled {
            Some(item.action)
        } else {
            None
        }
    }

    pub fn close(&mut self) {
        self.open = false;
        self.link_uri.clear();
        self.image_uri.clear();
        self.has_selection = false;
        self.items.clear();
    }
}

/// Pure-Rust find-in-page query, case-sensitivity, and match navigation state machine.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct FindState {
    pub query: String,
    pub case_sensitive: bool,
    pub total_matches: usize,
    pub current_index: Option<usize>,
}

impl FindState {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn set_query(&mut self, query: impl Into<String>) {
        self.query = query.into();
        self.total_matches = 0;
        self.current_index = None;
    }

    pub fn set_case_sensitive(&mut self, case_sensitive: bool) {
        if self.case_sensitive != case_sensitive {
            self.case_sensitive = case_sensitive;
            self.total_matches = 0;
            self.current_index = None;
        }
    }

    pub fn update_matches(&mut self, total_matches: usize) {
        self.total_matches = total_matches;
        if total_matches == 0 {
            self.current_index = None;
        } else if let Some(idx) = self.current_index {
            if idx >= total_matches {
                self.current_index = Some(0);
            }
        } else {
            self.current_index = Some(0);
        }
    }

    /// Counts non-overlapping occurrences of `self.query` in `haystack` and updates state.
    pub fn count_in_text(&mut self, haystack: &str) -> usize {
        if self.query.is_empty() {
            self.update_matches(0);
            return 0;
        }
        let count = if self.case_sensitive {
            haystack.matches(&self.query).count()
        } else {
            let h = haystack.to_lowercase();
            let q = self.query.to_lowercase();
            h.matches(&q).count()
        };
        self.update_matches(count);
        count
    }

    /// Advances to the next match, wrapping around from the last match to index `0`.
    pub fn next(&mut self) -> Option<usize> {
        if self.total_matches == 0 {
            self.current_index = None;
            return None;
        }
        let next = match self.current_index {
            Some(idx) => (idx + 1) % self.total_matches,
            None => 0,
        };
        self.current_index = Some(next);
        Some(next)
    }

    /// Moves to the previous match, wrapping around from index `0` to `total_matches - 1`.
    pub fn prev(&mut self) -> Option<usize> {
        if self.total_matches == 0 {
            self.current_index = None;
            return None;
        }
        let prev = match self.current_index {
            Some(0) | None => self.total_matches - 1,
            Some(idx) => idx - 1,
        };
        self.current_index = Some(prev);
        Some(prev)
    }

    pub fn clear(&mut self) {
        self.query.clear();
        self.total_matches = 0;
        self.current_index = None;
    }
}

// ============================================================================
// 6. Thin C-ABI Exports (cbindgen / Zig @cImport ready)
// ============================================================================

/// Sanitizes a suggested download filename into `out_buf` (NUL-terminated).
///
/// Returns `NS_OK` (0) on success or `NS_ERROR_FAILURE` (-2147467259) on null
/// pointer, invalid UTF-8, or insufficient buffer capacity.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Ctrl_SanitizeFilename(
    suggested: *const c_char,
    out_buf: *mut c_char,
    out_cap: usize,
) -> i32 {
    if suggested.is_null() || out_buf.is_null() || out_cap == 0 {
        eprintln!(
            "[ZAWRA-CTRL] Z_Ctrl_SanitizeFilename: invalid argument (suggested_null={}, out_buf_null={}, out_cap={}) -> {}",
            suggested.is_null(),
            out_buf.is_null(),
            out_cap,
            NS_ERROR_FAILURE
        );
        return NS_ERROR_FAILURE;
    }

    // SAFETY: Caller guarantees `suggested` is a valid NUL-terminated C string.
    let raw = match unsafe { CStr::from_ptr(suggested) }.to_str() {
        Ok(s) => s,
        Err(err) => {
            eprintln!(
                "[ZAWRA-CTRL] Z_Ctrl_SanitizeFilename: invalid UTF-8 in suggested ({err}) -> {NS_ERROR_FAILURE}"
            );
            return NS_ERROR_FAILURE;
        }
    };

    let sanitized = sanitize_download_filename(raw);
    let bytes = sanitized.as_bytes();
    if bytes.len() + 1 > out_cap {
        eprintln!(
            "[ZAWRA-CTRL] Z_Ctrl_SanitizeFilename: out_cap {} too small for {} bytes + NUL -> {}",
            out_cap,
            bytes.len(),
            NS_ERROR_FAILURE
        );
        return NS_ERROR_FAILURE;
    }

    // SAFETY: Caller guarantees `out_buf` points to writable memory of at least `out_cap` bytes,
    // and we verified `bytes.len() + 1 <= out_cap`.
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf.cast::<u8>(), bytes.len());
        *out_buf.add(bytes.len()) = 0;
    }
    NS_OK
}

/// Evaluates a navigation request and writes `NavigationDecision as u8` to `out_decision`.
/// `mime_type` may be null.
///
/// Returns `NS_OK` (0) on success or `NS_ERROR_FAILURE` (-2147467259) on error.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Ctrl_EvalNavigation(
    uri: *const c_char,
    mime_type: *const c_char,
    is_new_window: bool,
    has_user_gesture: bool,
    has_download_attr: bool,
    out_decision: *mut u8,
) -> i32 {
    if uri.is_null() || out_decision.is_null() {
        eprintln!(
            "[ZAWRA-CTRL] Z_Ctrl_EvalNavigation: invalid null pointer (uri_null={}, out_decision_null={}) -> {}",
            uri.is_null(),
            out_decision.is_null(),
            NS_ERROR_FAILURE
        );
        return NS_ERROR_FAILURE;
    }

    // SAFETY: Caller guarantees `uri` is a valid NUL-terminated C string.
    let uri_str = match unsafe { CStr::from_ptr(uri) }.to_str() {
        Ok(s) => s,
        Err(err) => {
            eprintln!(
                "[ZAWRA-CTRL] Z_Ctrl_EvalNavigation: invalid UTF-8 in uri ({err}) -> {NS_ERROR_FAILURE}"
            );
            return NS_ERROR_FAILURE;
        }
    };

    let mime_opt = if mime_type.is_null() {
        None
    } else {
        // SAFETY: Non-null `mime_type`; caller guarantees NUL-terminated C string.
        match unsafe { CStr::from_ptr(mime_type) }.to_str() {
            Ok(s) => Some(s),
            Err(err) => {
                eprintln!(
                    "[ZAWRA-CTRL] Z_Ctrl_EvalNavigation: invalid UTF-8 in mime_type ({err}) -> {NS_ERROR_FAILURE}"
                );
                return NS_ERROR_FAILURE;
            }
        }
    };

    let req = NavigationRequest {
        uri: uri_str,
        mime_type: mime_opt,
        content_disposition_attachment: false,
        is_new_window,
        has_user_gesture,
        has_download_attr,
    };
    let decision = evaluate_navigation(&req);

    // SAFETY: Caller guarantees `out_decision` is a valid writable pointer to a `u8`.
    unsafe {
        *out_decision = decision as u8;
    }
    NS_OK
}

/// Evaluates whether a userscript `@match`/`@include` pattern matches `url`
/// and writes the boolean result to `out_matched`.
///
/// Returns `NS_OK` (0) on success or `NS_ERROR_FAILURE` (-2147467259) on error.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Ctrl_MatchUserscriptPattern(
    pattern: *const c_char,
    url: *const c_char,
    out_matched: *mut bool,
) -> i32 {
    if pattern.is_null() || url.is_null() || out_matched.is_null() {
        eprintln!(
            "[ZAWRA-CTRL] Z_Ctrl_MatchUserscriptPattern: invalid null pointer (pattern_null={}, url_null={}, out_matched_null={}) -> {}",
            pattern.is_null(),
            url.is_null(),
            out_matched.is_null(),
            NS_ERROR_FAILURE
        );
        return NS_ERROR_FAILURE;
    }

    // SAFETY: Caller guarantees `pattern` is a valid NUL-terminated C string.
    let pat_str = match unsafe { CStr::from_ptr(pattern) }.to_str() {
        Ok(s) => s,
        Err(err) => {
            eprintln!(
                "[ZAWRA-CTRL] Z_Ctrl_MatchUserscriptPattern: invalid UTF-8 in pattern ({err}) -> {NS_ERROR_FAILURE}"
            );
            return NS_ERROR_FAILURE;
        }
    };

    // SAFETY: Caller guarantees `url` is a valid NUL-terminated C string.
    let url_str = match unsafe { CStr::from_ptr(url) }.to_str() {
        Ok(s) => s,
        Err(err) => {
            eprintln!(
                "[ZAWRA-CTRL] Z_Ctrl_MatchUserscriptPattern: invalid UTF-8 in url ({err}) -> {NS_ERROR_FAILURE}"
            );
            return NS_ERROR_FAILURE;
        }
    };

    let matched = matches_pattern(pat_str, url_str);
    // SAFETY: Caller guarantees `out_matched` is a valid writable pointer to a `bool`.
    unsafe {
        *out_matched = matched;
    }
    NS_OK
}

// ============================================================================
// Unit Tests
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    // -- Navigation Policy --

    #[test]
    fn navigation_allows_standard_schemes() {
        for uri in [
            "http://example.com/",
            "HTTPS://example.com/path?a=1",
            "file:///tmp/index.html",
            "about:blank",
            "data:text/html,<h1>Hi</h1>",
            "blob:https://example.com/550e8400",
            "zawra://settings",
        ] {
            assert_eq!(
                evaluate_navigation(&NavigationRequest::simple(uri)),
                NavigationDecision::Allow,
                "expected Allow for {uri}"
            );
        }
    }

    #[test]
    fn navigation_blocks_dangerous_and_malformed_uris() {
        for uri in [
            "",
            "   ",
            "javascript:alert(1)",
            "JavaScript:void(0)",
            "vbscript:msgbox(1)",
            "livescript:foo()",
            "https://example.com/\nfoo",
            "https://example.com/\x00bar",
            "https://example.com/\x7fbaz",
            "not-a-uri",
        ] {
            assert_eq!(
                evaluate_navigation(&NavigationRequest::simple(uri)),
                NavigationDecision::Block,
                "expected Block for {uri:?}"
            );
        }
    }

    #[test]
    fn navigation_handles_external_uris_popups_and_downloads() {
        assert_eq!(
            evaluate_navigation(&NavigationRequest::simple("mailto:user@example.com")),
            NavigationDecision::ExternalUri
        );
        assert_eq!(
            evaluate_navigation(&NavigationRequest::simple("tel:+1234567890")),
            NavigationDecision::ExternalUri
        );

        let popup_blocked = NavigationRequest {
            uri: "https://ads.example/",
            mime_type: None,
            content_disposition_attachment: false,
            is_new_window: true,
            has_user_gesture: false,
            has_download_attr: false,
        };
        assert_eq!(evaluate_navigation(&popup_blocked), NavigationDecision::Block);

        let popup_allowed = NavigationRequest {
            has_user_gesture: true,
            ..popup_blocked
        };
        assert_eq!(
            evaluate_navigation(&popup_allowed),
            NavigationDecision::OpenNewTab
        );

        let dl_mime = NavigationRequest {
            uri: "https://example.com/file",
            mime_type: Some("application/octet-stream; charset=binary"),
            content_disposition_attachment: false,
            is_new_window: false,
            has_user_gesture: true,
            has_download_attr: false,
        };
        assert_eq!(evaluate_navigation(&dl_mime), NavigationDecision::Download);

        let dl_attr = NavigationRequest {
            uri: "https://example.com/image.png",
            mime_type: Some("image/png"),
            content_disposition_attachment: false,
            is_new_window: false,
            has_user_gesture: true,
            has_download_attr: true,
        };
        assert_eq!(evaluate_navigation(&dl_attr), NavigationDecision::Download);
    }

    #[test]
    fn view_source_url_policy() {
        assert_eq!(
            build_view_source_url("https://example.com/a").as_deref(),
            Some("view-source:https://example.com/a")
        );
        assert_eq!(
            build_view_source_url("HTTP://example.com/").as_deref(),
            Some("view-source:HTTP://example.com/")
        );
        assert_eq!(
            build_view_source_url("File:///tmp/a.html").as_deref(),
            Some("view-source:File:///tmp/a.html")
        );
        assert!(build_view_source_url("").is_none());
        assert!(build_view_source_url("https://").is_none());
        assert!(build_view_source_url("view-source:https://example.com").is_none());
        assert!(build_view_source_url("zawra://settings").is_none());
        assert!(build_view_source_url("about:blank").is_none());
        assert!(build_view_source_url("javascript:alert(1)").is_none());
        assert!(build_view_source_url("https://example.com/\nfoo").is_none());
    }

    // -- Downloads --

    #[test]
    fn sanitize_filename_strips_traversal_controls_and_reserved() {
        assert_eq!(sanitize_download_filename("../../etc/report.pdf"), "report.pdf");
        assert_eq!(sanitize_download_filename("/tmp/dir/archive.tar.gz"), "archive.tar.gz");
        assert_eq!(sanitize_download_filename("C:\\Users\\a\\..\\secret.txt"), "secret.txt");
        assert_eq!(sanitize_download_filename("bad\x00\x07\x1f\x7fname.bin"), "badname.bin");
        assert_eq!(sanitize_download_filename("../../.."), "download");
        assert_eq!(sanitize_download_filename("   ...  "), "download");
        assert_eq!(sanitize_download_filename(""), "download");
        assert_eq!(sanitize_download_filename("CON"), "download");
        assert_eq!(sanitize_download_filename("nul.txt"), "download.txt");
        assert_eq!(sanitize_download_filename("LPT9"), "download");
    }

    #[test]
    fn sanitize_filename_preserves_unicode() {
        assert_eq!(sanitize_download_filename("/dl/résumé_日本語.pdf"), "résumé_日本語.pdf");
    }

    #[test]
    fn unique_filename_and_dotfiles() {
        assert_eq!(format_unique_filename("same.txt", 0), "same.txt");
        assert_eq!(format_unique_filename("same.txt", 1), "same (1).txt");
        assert_eq!(format_unique_filename("archive.tar.gz", 2), "archive.tar (2).gz");
        assert_eq!(format_unique_filename(".gitignore", 1), ".gitignore (1)");

        let mut existing = HashSet::new();
        existing.insert("report.pdf".to_string());
        existing.insert("report (1).pdf".to_string());
        assert_eq!(
            allocate_unique_filename("/tmp/report.pdf", &existing).as_deref(),
            Some("report (2).pdf")
        );
    }

    #[test]
    fn download_manager_lifecycle_and_state_machine() {
        let mut mgr = DownloadManager::new();
        let id1 = mgr.enqueue("https://example.com/a.pdf", "../../a.pdf", "/dl").unwrap();
        let id2 = mgr.enqueue("https://example.com/a.pdf", "a.pdf", "/dl").unwrap();

        assert_eq!(mgr.get(id1).unwrap().filename, "a.pdf");
        assert_eq!(mgr.get(id2).unwrap().filename, "a (1).pdf");
        assert_eq!(mgr.get(id1).unwrap().dest_path, "/dl/a.pdf");
        assert_eq!(mgr.active_count(), 2);

        // Cannot complete directly from Pending.
        assert!(matches!(
            mgr.complete(id1),
            Err(DownloadError::InvalidTransition {
                from: DownloadState::Pending,
                to: DownloadState::Completed,
                ..
            })
        ));

        mgr.start(id1).unwrap();
        mgr.update_progress(id1, 50, Some(100), None).unwrap();
        assert_eq!(mgr.get(id1).unwrap().progress, 0.5);
        // NaN falls back to byte ratio.
        mgr.update_progress(id1, 75, Some(100), Some(f64::NAN)).unwrap();
        assert_eq!(mgr.get(id1).unwrap().progress, 0.75);
        mgr.complete(id1).unwrap();
        assert_eq!(mgr.get(id1).unwrap().progress, 1.0);
        assert!(mgr.get(id1).unwrap().state.is_terminal());

        // Cannot cancel after Completed.
        assert!(mgr.cancel(id1).is_err());

        mgr.start(id2).unwrap();
        mgr.cancel(id2).unwrap();
        assert_eq!(mgr.get(id2).unwrap().state, DownloadState::Cancelled);
        assert_eq!(mgr.active_count(), 0);
    }

    #[test]
    fn open_path_and_pdf_export_name() {
        assert!(is_valid_open_path("/home/u/Downloads/a.pdf"));
        assert!(!is_valid_open_path(""));
        assert!(!is_valid_open_path("/tmp/bad\nfile.pdf"));
        assert_eq!(parent_directory("/home/u/a.pdf"), "/home/u");
        assert_eq!(parent_directory("/a.pdf"), "/");
        assert_eq!(parent_directory("a.pdf"), "a.pdf");

        assert_eq!(
            sanitize_pdf_export_name("My Report 2026", "https://example.com"),
            "My_Report_2026.pdf"
        );
        assert_eq!(
            sanitize_pdf_export_name("", "https://docs.example.org:8443/guide"),
            "docs.example.org.pdf"
        );
        assert_eq!(sanitize_pdf_export_name("///...", "about:blank"), "page.pdf");
    }

    // -- Permissions --

    #[test]
    fn permission_origin_normalization_and_store_roundtrip() {
        assert_eq!(
            normalize_origin("HTTPS://Example.COM:443/some/path?q=1#frag").as_deref(),
            Some("https://example.com")
        );
        assert_eq!(
            normalize_origin("http://Example.COM:80/a").as_deref(),
            Some("http://example.com")
        );
        assert_eq!(
            normalize_origin("https://example.com:8443/").as_deref(),
            Some("https://example.com:8443")
        );
        assert!(normalize_origin("").is_none());
        assert!(normalize_origin("https://bad\torigin.example").is_none());
        assert!(normalize_origin("not-a-url").is_none());

        let mut store = PermissionStore::new();
        assert_eq!(
            store.lookup("https://example.com", PermissionKind::Camera),
            PermissionDecision::Prompt
        );
        assert!(store.set("HTTPS://Example.COM:443/chat", PermissionKind::Camera, PermissionDecision::Allow));
        assert!(store.set("https://a.example", PermissionKind::Notifications, PermissionDecision::Deny));
        assert_eq!(
            store.lookup("https://example.com", PermissionKind::Camera),
            PermissionDecision::Allow
        );

        let serialized = store.serialize();
        assert_eq!(
            serialized,
            "https://a.example|notifications=deny\nhttps://example.com|camera=allow\n"
        );

        let mut restored = PermissionStore::new();
        let payload = format!(
            "\nbad_line\nhttps://ok.example|unknown=allow\nhttps://ok.example|camera=maybe\nhttps://ok.example|camera=prompt\n{serialized}"
        );
        assert_eq!(restored.deserialize(&payload), 2);
        assert_eq!(
            restored.lookup("https://example.com", PermissionKind::Camera),
            PermissionDecision::Allow
        );
        assert_eq!(restored.clear_origin("https://example.com"), 1);
        assert_eq!(restored.count(), 1);
    }

    #[test]
    fn permission_gtype_classification() {
        assert_eq!(
            classify_permission_type_name("WebKitUserMediaPermissionRequest"),
            PermissionKind::Camera
        );
        assert_eq!(
            classify_permission_type_name("WebKitClipboardPermissionRequest"),
            PermissionKind::Clipboard
        );
        assert_eq!(
            classify_permission_type_name("WebKitUnknownPermissionRequest"),
            PermissionKind::Geolocation
        );
    }

    // -- Userscripts --

    #[test]
    fn userscript_pattern_matching() {
        assert!(matches_pattern("<all_urls>", "https://example.com/a"));
        assert!(matches_pattern("<all_urls>", "file:///tmp/test.html"));
        assert!(!matches_pattern("<all_urls>", "about:blank"));
        assert!(!matches_pattern("<all_urls>", "zawra://settings"));

        assert!(matches_pattern("*://*.example.com/*", "https://example.com/"));
        assert!(matches_pattern("*://*.example.com/*", "http://sub.example.com/foo/bar"));
        assert!(matches_pattern("*://*.example.com/*", "https://a.b.EXAMPLE.COM/x?y=1"));
        assert!(!matches_pattern("*://*.example.com/*", "https://notexample.com/"));
        assert!(!matches_pattern("*://*.example.com/*", "ftp://example.com/"));

        assert!(matches_pattern("https://example.com/docs/*", "https://example.com/docs/intro"));
        assert!(!matches_pattern("https://example.com/docs/*", "https://example.com/blog/intro"));
        assert!(!matches_pattern("https://example.com/docs/*", "http://example.com/docs/intro"));

        assert!(matches_pattern("*example.org*", "https://www.example.org/page"));
        assert!(!matches_pattern("", "https://example.com/"));
    }

    #[test]
    fn userscript_metadata_and_registry() {
        let src = "\
// ==UserScript==
// @name        Example Enhancer
// @match       *://*.example.com/*
// @exclude     https://admin.example.com/*
// @run-at      document-start
// ==/UserScript==
console.log('hi');";
        let entry = parse_userscript_metadata(src, ScriptKind::Js);
        assert_eq!(entry.name, "Example Enhancer");
        assert_eq!(entry.run_at, RunAt::DocumentStart);
        assert_eq!(classify_script_filename("enhancer.user.js"), Some(ScriptKind::Js));
        assert_eq!(classify_script_filename("dark.user.css"), Some(ScriptKind::Css));
        assert_eq!(classify_script_filename("readme.md"), None);

        let mut reg = UserscriptRegistry::new();
        assert!(reg.register(entry));
        assert_eq!(reg.matching_scripts("https://www.example.com/home", RunAt::DocumentStart).len(), 1);
        assert_eq!(reg.matching_scripts("https://www.example.com/home", RunAt::DocumentEnd).len(), 0);
        assert_eq!(reg.matching_scripts("https://admin.example.com/panel", RunAt::DocumentStart).len(), 0);
    }

    // -- Context Menu & Find-in-Page --

    #[test]
    fn context_menu_builder_and_hit_test() {
        let mut menu = ContextMenuModel::new();
        menu.open_for_hit(100.0, 200.0, "https://example.com", "", false, false, true);
        assert!(menu.open);
        assert_eq!(menu.active_items().len(), 6);
        assert_eq!(
            menu.hit_test_item(110.0, 205.0, 180.0, 28.0),
            Some(ContextAction::OpenLinkNewTab)
        );
        // Back is disabled (row 2).
        assert_eq!(menu.hit_test_item(110.0, 200.0 + 2.0 * 28.0 + 5.0, 180.0, 28.0), None);
        // Forward is enabled (row 3).
        assert_eq!(
            menu.hit_test_item(110.0, 200.0 + 3.0 * 28.0 + 5.0, 180.0, 28.0),
            Some(ContextAction::Forward)
        );
        menu.close();
        assert!(!menu.open);
        assert_eq!(menu.hit_test_item(110.0, 205.0, 180.0, 28.0), None);
    }

    #[test]
    fn find_state_wrap_around_and_case_sensitivity() {
        let mut find = FindState::new();
        find.set_query("foo");
        assert_eq!(find.count_in_text("Foo bar foo baz FOO"), 3);
        assert_eq!(find.current_index, Some(0));
        assert_eq!(find.next(), Some(1));
        assert_eq!(find.next(), Some(2));
        assert_eq!(find.next(), Some(0)); // wraps forward
        assert_eq!(find.prev(), Some(2)); // wraps backward

        find.set_case_sensitive(true);
        assert_eq!(find.count_in_text("Foo bar foo baz FOO"), 1);
        assert_eq!(find.current_index, Some(0));
        assert_eq!(find.next(), Some(0));

        find.clear();
        assert_eq!(find.total_matches, 0);
        assert_eq!(find.next(), None);
        assert_eq!(find.prev(), None);
    }

    // -- C-ABI FFI --

    #[test]
    fn ffi_shims_null_safety_and_happy_path() {
        // Null pointers return NS_ERROR_FAILURE.
        // SAFETY: Passing null pointers explicitly to verify guard branches.
        unsafe {
            assert_eq!(
                Z_Ctrl_SanitizeFilename(std::ptr::null(), std::ptr::null_mut(), 0),
                NS_ERROR_FAILURE
            );
            assert_eq!(
                Z_Ctrl_EvalNavigation(
                    std::ptr::null(),
                    std::ptr::null(),
                    false,
                    true,
                    false,
                    std::ptr::null_mut()
                ),
                NS_ERROR_FAILURE
            );
            assert_eq!(
                Z_Ctrl_MatchUserscriptPattern(
                    std::ptr::null(),
                    std::ptr::null(),
                    std::ptr::null_mut()
                ),
                NS_ERROR_FAILURE
            );
        }

        let suggested = CString::new("../../etc/passwd").unwrap();
        let mut out_buf = [0 as c_char; 64];
        // SAFETY: Valid C string and writable 64-byte buffer.
        let rc = unsafe { Z_Ctrl_SanitizeFilename(suggested.as_ptr(), out_buf.as_mut_ptr(), out_buf.len()) };
        assert_eq!(rc, NS_OK);
        // SAFETY: `Z_Ctrl_SanitizeFilename` NUL-terminates `out_buf` on `NS_OK`.
        assert_eq!(unsafe { CStr::from_ptr(out_buf.as_ptr()) }.to_str().unwrap(), "passwd");

        let uri = CString::new("javascript:alert(1)").unwrap();
        let mut decision: u8 = 99;
        // SAFETY: Valid C string and writable `u8`.
        let rc = unsafe {
            Z_Ctrl_EvalNavigation(uri.as_ptr(), std::ptr::null(), false, true, false, &mut decision)
        };
        assert_eq!(rc, NS_OK);
        assert_eq!(decision, NavigationDecision::Block as u8);

        let pat = CString::new("*://*.example.com/*").unwrap();
        let target = CString::new("https://sub.example.com/ok").unwrap();
        let mut matched = false;
        // SAFETY: Valid C strings and writable `bool`.
        let rc = unsafe { Z_Ctrl_MatchUserscriptPattern(pat.as_ptr(), target.as_ptr(), &mut matched) };
        assert_eq!(rc, NS_OK);
        assert!(matched);
    }
}
