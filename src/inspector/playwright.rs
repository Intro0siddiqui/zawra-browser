//! Playwright WebKit protocol dialect layered onto [`InspectorRouter`].
//!
//! All parsing is bounded against frame size, nesting depth, and string field
//! lengths; errors are surfaced via typed [`FfiErrorTuple`] values with zero
//! panics. Outgoing browser-control mutations emit normalized JSON payloads to
//! `on_shell_command` so the Zig host can drive contexts, pages, shutdown, and
//! pure-Vulkan `z-graphics` screenshots without software readback.

use std::collections::HashSet;

use serde_json::{Map, Value, json};

use crate::ffi_error::{FfiErrorTuple, ZawraFfiStatus, ffi_err};
use crate::inspector::{
    ContextInfo, InspectorRouter, MAX_FRAME_BYTES, RouterAction, TargetInfo,
    ZAWRA_INSPECTOR_ABI_VERSION,
};

/// Maximum permitted JSON container nesting depth (`{` / `[`).
pub const MAX_JSON_DEPTH: usize = 64;

/// Maximum permitted byte length for string parameters such as `url` or `proxyServer`.
pub const MAX_STRING_FIELD_BYTES: usize = 8192;

/// Protocol version advertised by `Playwright.getInfo` and `Browser.getVersion`.
pub const PLAYWRIGHT_PROTOCOL_VERSION: &str = "1.0";

/// Product string advertised by `Playwright.getInfo` and `Browser.getVersion`.
pub const ZAWRA_PRODUCT: &str = "Zawra/0.1.0";

/// Underlying engine identifier advertised by `Playwright.getInfo`.
pub const ZAWRA_ENGINE: &str = "WebKit";

/// Build revision identifier advertised by `Playwright.getInfo` and `Browser.getVersion`.
pub const ZAWRA_REVISION: &str = "zawra-wave2";

/// JavaScript runtime identifier advertised by `Browser.getVersion`.
pub const ZAWRA_JS_VERSION: &str = "JavaScriptCore";

/// Default User-Agent string advertised by `Playwright.getInfo` and `Browser.getVersion`.
pub const ZAWRA_USER_AGENT: &str = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/605.1.15 (KHTML, like Gecko) Zawra/0.1.0 Safari/605.1.15";

enum JsonContainer {
    Object {
        expect_key: bool,
        keys: HashSet<String>,
    },
    Array,
}

/// Validates raw JSON frame size, container nesting depth, and uniqueness of object keys.
pub fn check_json_bounds(raw_json: &str) -> Result<(), FfiErrorTuple> {
    if raw_json.len() > MAX_FRAME_BYTES {
        return Err(ffi_err(
            ZawraFfiStatus::FrameTooLarge,
            "playwright::check_json_bounds",
            file!(),
            line!(),
            format!(
                "JSON-RPC payload exceeded MAX_FRAME_BYTES ({} > {MAX_FRAME_BYTES})",
                raw_json.len()
            ),
        ));
    }

    let bytes = raw_json.as_bytes();
    let mut stack: Vec<JsonContainer> = Vec::new();
    let mut i: usize = 0;

    while i < bytes.len() {
        match bytes[i] {
            b'"' => {
                let start = i;
                i += 1;
                let mut escaped = false;
                while i < bytes.len() {
                    let b = bytes[i];
                    if escaped {
                        escaped = false;
                    } else if b == b'\\' {
                        escaped = true;
                    } else if b == b'"' {
                        break;
                    }
                    i += 1;
                }
                if i < bytes.len() {
                    let raw_token = &raw_json[start..=i];
                    if let Some(JsonContainer::Object {
                        expect_key: true,
                        keys,
                    }) = stack.last_mut()
                    {
                        let key = serde_json::from_str::<String>(raw_token)
                            .unwrap_or_else(|_| raw_token.to_owned());
                        if !keys.insert(key.clone()) {
                            return Err(ffi_err(
                                ZawraFfiStatus::InvalidJson,
                                "playwright::check_json_bounds",
                                file!(),
                                line!(),
                                format!("duplicate JSON object key: '{key}'"),
                            ));
                        }
                    }
                    i += 1;
                    continue;
                }
                break;
            }
            b'{' => {
                if stack.len() >= MAX_JSON_DEPTH {
                    return Err(ffi_err(
                        ZawraFfiStatus::InvalidJson,
                        "playwright::check_json_bounds",
                        file!(),
                        line!(),
                        format!("JSON nesting depth exceeded MAX_JSON_DEPTH ({MAX_JSON_DEPTH})"),
                    ));
                }
                stack.push(JsonContainer::Object {
                    expect_key: true,
                    keys: HashSet::new(),
                });
            }
            b'[' => {
                if stack.len() >= MAX_JSON_DEPTH {
                    return Err(ffi_err(
                        ZawraFfiStatus::InvalidJson,
                        "playwright::check_json_bounds",
                        file!(),
                        line!(),
                        format!("JSON nesting depth exceeded MAX_JSON_DEPTH ({MAX_JSON_DEPTH})"),
                    ));
                }
                stack.push(JsonContainer::Array);
            }
            b'}' | b']' => {
                let _ = stack.pop();
            }
            b':' => {
                if let Some(JsonContainer::Object { expect_key, .. }) = stack.last_mut() {
                    *expect_key = false;
                }
            }
            b',' => {
                if let Some(JsonContainer::Object { expect_key, .. }) = stack.last_mut() {
                    *expect_key = true;
                }
            }
            _ => {}
        }
        i += 1;
    }

    Ok(())
}

/// Formats a numeric context ID as Playwright's `"ctx-<id>"` wire identifier.
#[must_use]
pub fn format_context_id(id: u32) -> String {
    format!("ctx-{id}")
}

/// Parses a `browserContextId` from either `"ctx-<id>"`, bare `"<id>"`, or integer `<id>`.
#[must_use]
pub fn parse_context_id(val: &Value) -> Option<u32> {
    if let Some(n) = val.as_u64() {
        return u32::try_from(n).ok();
    }
    let s = val.as_str()?;
    let numeric = s.strip_prefix("ctx-").unwrap_or(s);
    numeric.parse::<u32>().ok()
}

/// Extracts and bounds-checks an optional string field from a JSON params object.
fn parse_optional_bounded_str(
    params: Option<&Value>,
    key: &str,
    default: Option<&str>,
) -> Result<Option<String>, FfiErrorTuple> {
    let Some(val) = params.and_then(|p| p.get(key)) else {
        return Ok(default.map(str::to_owned));
    };
    if val.is_null() {
        return Ok(default.map(str::to_owned));
    }
    let Some(s) = val.as_str() else {
        return Err(ffi_err(
            ZawraFfiStatus::InvalidArg,
            "playwright::parse_optional_bounded_str",
            file!(),
            line!(),
            format!("field '{key}' must be a string"),
        ));
    };
    if s.len() > MAX_STRING_FIELD_BYTES {
        return Err(ffi_err(
            ZawraFfiStatus::InvalidArg,
            "playwright::parse_optional_bounded_str",
            file!(),
            line!(),
            format!(
                "field '{key}' exceeded MAX_STRING_FIELD_BYTES ({} > {MAX_STRING_FIELD_BYTES})",
                s.len()
            ),
        ));
    }
    Ok(Some(s.to_owned()))
}

/// Extracts an optional boolean field from a JSON params object.
fn parse_optional_bool(
    params: Option<&Value>,
    key: &str,
    default: bool,
) -> Result<bool, FfiErrorTuple> {
    let Some(val) = params.and_then(|p| p.get(key)) else {
        return Ok(default);
    };
    val.as_bool().ok_or_else(|| {
        ffi_err(
            ZawraFfiStatus::InvalidArg,
            "playwright::parse_optional_bool",
            file!(),
            line!(),
            format!("field '{key}' must be a boolean"),
        )
    })
}

/// Builds the Playwright/WebKit `targetInfo` object for a registered target.
#[must_use]
pub fn build_target_info(target: &TargetInfo) -> Value {
    json!({
        "targetId": target.target_id,
        "type": "page",
        "title": "",
        "url": target.url,
        "attached": true,
        "browserContextId": format_context_id(target.context_id),
        "isPaused": false,
    })
}

/// Builds a `Target.targetCreated` event envelope.
#[must_use]
pub fn build_target_created_event(target: &TargetInfo) -> Value {
    json!({
        "method": "Target.targetCreated",
        "params": {
            "targetInfo": build_target_info(target),
        },
    })
}

/// Builds a `Target.targetDestroyed` event envelope.
#[must_use]
pub fn build_target_destroyed_event(target_id: &str) -> Value {
    json!({
        "method": "Target.targetDestroyed",
        "params": {
            "targetId": target_id,
        },
    })
}

/// Builds the shell command JSON emitted when `Page.captureScreenshot` is intercepted.
#[must_use]
pub fn build_screenshot_shell_cmd(
    id: Option<&Value>,
    tab_id: u32,
    params: Option<&Value>,
) -> Value {
    let mut map = Map::new();
    map.insert("cmd".to_owned(), Value::String("screenshot".to_owned()));
    map.insert("id".to_owned(), id.cloned().unwrap_or(Value::Null));
    map.insert("tab_id".to_owned(), json!(tab_id));

    if let Some(obj) = params.and_then(Value::as_object) {
        for key in ["format", "quality", "fullPage", "clip"] {
            if let Some(val) = obj.get(key) {
                map.insert(key.to_owned(), val.clone());
            }
        }
    }

    Value::Object(map)
}

/// Builds the response object for `Playwright.getInfo`.
#[must_use]
pub fn build_playwright_info() -> Value {
    json!({
        "engine": ZAWRA_ENGINE,
        "product": ZAWRA_PRODUCT,
        "version": env!("CARGO_PKG_VERSION"),
        "protocolVersion": PLAYWRIGHT_PROTOCOL_VERSION,
        "abiVersion": ZAWRA_INSPECTOR_ABI_VERSION,
        "revision": ZAWRA_REVISION,
        "userAgent": ZAWRA_USER_AGENT,
        "jsVersion": ZAWRA_JS_VERSION,
    })
}

/// Builds the response object for `Browser.getVersion`.
#[must_use]
pub fn build_browser_version() -> Value {
    json!({
        "protocolVersion": PLAYWRIGHT_PROTOCOL_VERSION,
        "product": ZAWRA_PRODUCT,
        "revision": ZAWRA_REVISION,
        "userAgent": ZAWRA_USER_AGENT,
        "jsVersion": ZAWRA_JS_VERSION,
    })
}

/// Attempts to dispatch a Playwright / Browser / Target dialect method.
///
/// Returns `Ok(Some(action))` if handled, `Ok(None)` if the method should fall
/// through to generic routing (`Target.sendMessageToTarget` or page-scoped domains).
pub fn dispatch_dialect_method(
    router: &mut InspectorRouter,
    method: &str,
    req_id: Option<&Value>,
    params: Option<&Value>,
) -> Result<Option<RouterAction>, FfiErrorTuple> {
    match method {
        "Playwright.enable" => {
            router.send_rpc_result(req_id, json!({}));
            Ok(Some(RouterAction::SendPipe))
        }
        "Playwright.createContext" => {
            let proxy_server = parse_optional_bounded_str(params, "proxyServer", None)?;
            let accept_downloads = parse_optional_bool(params, "acceptDownloads", false)?;
            let is_incognito = parse_optional_bool(params, "isIncognito", true)?;
            let name = parse_optional_bounded_str(params, "name", Some("private"))?
                .unwrap_or_else(|| "private".to_owned());

            let id = router.alloc_context_id()?;
            let browser_context_id = format_context_id(id);
            router.contexts.insert(
                id,
                ContextInfo {
                    id,
                    persistent: !is_incognito,
                    name,
                },
            );

            let mut cmd = Map::new();
            cmd.insert("cmd".to_owned(), Value::String("create_context".to_owned()));
            cmd.insert("context_id".to_owned(), json!(id));
            cmd.insert(
                "browserContextId".to_owned(),
                Value::String(browser_context_id.clone()),
            );
            cmd.insert("isIncognito".to_owned(), Value::Bool(is_incognito));
            cmd.insert(
                "acceptDownloads".to_owned(),
                Value::Bool(accept_downloads),
            );
            if let Some(proxy) = proxy_server {
                cmd.insert("proxyServer".to_owned(), Value::String(proxy));
            }
            let cmd_str = Value::Object(cmd).to_string();
            router.emit_shell(&cmd_str);
            router.send_rpc_result(
                req_id,
                json!({ "browserContextId": browser_context_id }),
            );
            Ok(Some(RouterAction::ShellCommand {
                action: "create_context".to_owned(),
            }))
        }
        "Playwright.deleteContext" => {
            let raw_ctx = params
                .and_then(|p| p.get("browserContextId"))
                .ok_or_else(|| {
                    ffi_err(
                        ZawraFfiStatus::InvalidArg,
                        "playwright::deleteContext",
                        file!(),
                        line!(),
                        "Playwright.deleteContext missing browserContextId",
                    )
                })?;
            let ctx_id = parse_context_id(raw_ctx).ok_or_else(|| {
                ffi_err(
                    ZawraFfiStatus::InvalidArg,
                    "playwright::deleteContext",
                    file!(),
                    line!(),
                    format!("invalid browserContextId: {raw_ctx}"),
                )
            })?;
            if ctx_id == 0 {
                return Err(ffi_err(
                    ZawraFfiStatus::InvalidArg,
                    "playwright::deleteContext",
                    file!(),
                    line!(),
                    "cannot delete default persistent context 0",
                ));
            }
            if router.contexts.remove(&ctx_id).is_none() {
                return Err(ffi_err(
                    ZawraFfiStatus::UnknownTarget,
                    "playwright::deleteContext",
                    file!(),
                    line!(),
                    format!("unknown browserContextId: {ctx_id}"),
                ));
            }

            let mut doomed: Vec<u32> = router
                .targets
                .values()
                .filter(|t| t.context_id == ctx_id)
                .map(|t| t.tab_id)
                .collect();
            doomed.sort_unstable();
            for tab_id in doomed {
                router.unregister_target(tab_id);
            }

            let browser_context_id = format_context_id(ctx_id);
            let cmd = json!({
                "cmd": "delete_context",
                "context_id": ctx_id,
                "browserContextId": browser_context_id,
            })
            .to_string();
            router.emit_shell(&cmd);
            router.send_rpc_result(req_id, json!({}));
            Ok(Some(RouterAction::ShellCommand {
                action: "delete_context".to_owned(),
            }))
        }
        "Playwright.createPage" => {
            let ctx_id = match params.and_then(|p| p.get("browserContextId")) {
                Some(v) if !v.is_null() => parse_context_id(v).ok_or_else(|| {
                    ffi_err(
                        ZawraFfiStatus::InvalidArg,
                        "playwright::createPage",
                        file!(),
                        line!(),
                        format!("invalid browserContextId: {v}"),
                    )
                })?,
                _ => 0,
            };
            if !router.contexts.contains_key(&ctx_id) {
                return Err(ffi_err(
                    ZawraFfiStatus::UnknownTarget,
                    "playwright::createPage",
                    file!(),
                    line!(),
                    format!("unknown browserContextId: {ctx_id}"),
                ));
            }
            let url = parse_optional_bounded_str(params, "url", Some("about:blank"))?
                .unwrap_or_else(|| "about:blank".to_owned());
            let tab_id = router.alloc_tab_id()?;
            let target = router.register_target(tab_id, ctx_id, url)?;
            let page_proxy_id = tab_id.to_string();
            let browser_context_id = format_context_id(ctx_id);
            let cmd = json!({
                "cmd": "create_page",
                "tab_id": tab_id,
                "context_id": ctx_id,
                "browserContextId": browser_context_id,
                "targetId": target.target_id,
                "pageProxyId": page_proxy_id,
                "url": target.url,
            })
            .to_string();
            router.emit_shell(&cmd);
            router.send_rpc_result(
                req_id,
                json!({
                    "pageProxyId": page_proxy_id,
                    "targetId": target.target_id,
                }),
            );
            Ok(Some(RouterAction::ShellCommand {
                action: "create_page".to_owned(),
            }))
        }
        "Playwright.close" | "Browser.close" => {
            let cmd = json!({ "cmd": "close_browser" }).to_string();
            router.emit_shell(&cmd);
            router.send_rpc_result(req_id, json!({}));
            Ok(Some(RouterAction::ShellCommand {
                action: "close_browser".to_owned(),
            }))
        }
        "Playwright.getInfo" => {
            router.send_rpc_result(req_id, build_playwright_info());
            Ok(Some(RouterAction::SendPipe))
        }
        "Browser.getVersion" => {
            router.send_rpc_result(req_id, build_browser_version());
            Ok(Some(RouterAction::SendPipe))
        }
        "Target.setAutoAttach" => {
            let enable = parse_optional_bool(params, "autoAttach", false)?;
            router.set_auto_attach(enable);
            router.send_rpc_result(req_id, json!({}));
            if enable {
                router.emit_existing_targets_created();
            }
            Ok(Some(RouterAction::SendPipe))
        }
        "Target.targetCreated" | "Target.targetDestroyed" => {
            // Normally emitted server->client; acknowledge cleanly if sent inbound.
            if req_id.is_some() {
                router.send_rpc_result(req_id, json!({}));
            }
            Ok(Some(RouterAction::SendPipe))
        }
        _ => Ok(None),
    }
}
