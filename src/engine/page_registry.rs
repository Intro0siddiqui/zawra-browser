//! Safe Rust registry, protocol validation, and value-normalization helpers
//! extracted from `WebSocketTaskZawra.cpp` and `ZawraPageAPI.cpp`.
//!
//! Standalone (`std`-only) so it compiles cleanly under:
//! `rustc --edition=2024 --test -D warnings src/engine/page_registry.rs`
//!
//! Buffer ownership contract:
//! Any `Z_WS_*` or `Z_PageReg_*` function that writes an allocated buffer into
//! `(*out_ptr, *out_len)` transfers ownership of a `Box<[u8]>` slice to the
//! caller, which must release it via `Z_PageReg_FreeBuffer(ptr, len)`.

#![allow(non_snake_case)]

use std::collections::HashMap;
use std::slice;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

pub const Z_OK: i32 = 0;
pub const Z_ERR_INVALID_ARG: i32 = -1;
pub const Z_ERR_INVALID_FORMAT: i32 = -2;
pub const Z_ERR_TOO_LARGE: i32 = -3;

pub const WS_MAX_HANDSHAKE_BYTES: usize = 64 * 1024;
pub const WS_MAX_CLOSE_REASON_BYTES: usize = 123;
pub const WS_DEFAULT_PORT_PLAIN: u16 = 80;
pub const WS_DEFAULT_PORT_SECURE: u16 = 443;

pub const WS_STATE_CONNECTING: u8 = 0;
pub const WS_STATE_HANDSHAKING: u8 = 1;
pub const WS_STATE_OPEN: u8 = 2;
pub const WS_STATE_CLOSING: u8 = 3;
pub const WS_STATE_CLOSED: u8 = 4;

pub const WS_CLOSE_NO_STATUS_RCVD: u16 = 1005;
pub const WS_CLOSE_ABNORMAL_CLOSURE: u16 = 1006;

pub const ACTIVITY_IS_VISIBLE: u32 = 1 << 0;
pub const ACTIVITY_IS_IN_WINDOW: u32 = 1 << 1;
pub const ACTIVITY_IS_FOCUSED: u32 = 1 << 2;
pub const ACTIVITY_WINDOW_IS_ACTIVE: u32 = 1 << 3;

pub const ZAWRA_FIND_BACKWARDS: u32 = 1 << 3;
pub const ZAWRA_POINTER_BUTTON_UP: u32 = 2;

/* ============================================================================
 * Internal Helpers
 * ============================================================================ */

fn write_owned_bytes(bytes: Vec<u8>, out_ptr: *mut *mut u8, out_len: *mut usize) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return Z_ERR_INVALID_ARG;
    }
    let boxed = bytes.into_boxed_slice();
    let len = boxed.len();
    let raw = if len == 0 {
        std::ptr::null_mut()
    } else {
        Box::into_raw(boxed) as *mut u8
    };
    // SAFETY: Caller must provide valid non-null writable pointers for out_ptr and out_len.
    unsafe {
        *out_ptr = raw;
        *out_len = len;
    }
    Z_OK
}

/// SAFETY: Caller guarantees that when `len > 0`, `ptr` is non-null and valid
/// for reads of `len` bytes for the duration of the call.
unsafe fn bytes_from_raw<'a>(ptr: *const u8, len: usize) -> Option<&'a [u8]> {
    if len == 0 {
        return Some(&[]);
    }
    if ptr.is_null() || len > isize::MAX as usize {
        return None;
    }
    // SAFETY: Verified non-null and `len <= isize::MAX`; caller guarantees validity for `len` bytes.
    Some(unsafe { slice::from_raw_parts(ptr, len) })
}

fn trim_ascii_whitespace(mut s: &[u8]) -> &[u8] {
    while let Some(&b) = s.first() {
        if b.is_ascii_whitespace() {
            s = &s[1..];
        } else {
            break;
        }
    }
    while let Some(&b) = s.last() {
        if b.is_ascii_whitespace() {
            s = &s[..s.len() - 1];
        } else {
            break;
        }
    }
    s
}

fn has_header_ctl(bytes: &[u8]) -> bool {
    bytes.iter().any(|&b| b == b'\r' || b == b'\n' || b == 0)
}

fn truncate_utf8_bytes(s: &str, max_bytes: usize) -> &[u8] {
    if s.len() <= max_bytes {
        return s.as_bytes();
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s.as_bytes()[..end]
}

fn normalize_ws_host_header(host: &str, port: u16, is_secure: bool) -> String {
    let default_port = if is_secure {
        WS_DEFAULT_PORT_SECURE
    } else {
        WS_DEFAULT_PORT_PLAIN
    };
    if port == 0 || port == default_port {
        host.to_string()
    } else if host.contains(':') && !host.starts_with('[') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    }
}

fn normalize_ws_request_path(path: &str, query: &str) -> String {
    let base = if path.is_empty() { "/" } else { path };
    if query.is_empty() {
        base.to_string()
    } else {
        format!("{base}?{query}")
    }
}

fn normalize_ws_subprotocols(raw: &[u8]) -> Result<Vec<u8>, i32> {
    if has_header_ctl(raw) {
        return Err(Z_ERR_INVALID_FORMAT);
    }
    let mut out = Vec::new();
    for part in raw.split(|&b| b == b',') {
        let trimmed = trim_ascii_whitespace(part);
        if trimmed.is_empty() {
            continue;
        }
        if !out.is_empty() {
            out.extend_from_slice(b", ");
        }
        out.extend_from_slice(trimmed);
    }
    Ok(out)
}

fn is_reserved_ws_header(name: &[u8]) -> bool {
    matches!(
        name.to_ascii_lowercase().as_slice(),
        b"host"
            | b"connection"
            | b"upgrade"
            | b"sec-websocket-key"
            | b"sec-websocket-version"
            | b"sec-websocket-protocol"
            | b"content-length"
    )
}

fn header_contains_token(value: &[u8], token: &[u8]) -> bool {
    let token_trimmed = trim_ascii_whitespace(token);
    if token_trimmed.is_empty() {
        return false;
    }
    value.split(|&b| b == b',').any(|part| {
        trim_ascii_whitespace(part).eq_ignore_ascii_case(token_trimmed)
    })
}

fn is_valid_ws_close_code(code: u16) -> bool {
    matches!(code, 1000..=1003 | 1007..=1014 | 3000..=4999)
}

fn find_header_end(buf: &[u8]) -> isize {
    if buf.len() >= 4 {
        for i in 0..=buf.len() - 4 {
            if &buf[i..i + 4] == b"\r\n\r\n" {
                return i as isize;
            }
        }
    }
    if buf.len() > WS_MAX_HANDSHAKE_BYTES {
        -2
    } else {
        -1
    }
}

fn parse_status_line(line: &[u8]) -> Result<(Vec<u8>, i32, Vec<u8>), i32> {
    if line.is_empty() || has_header_ctl(line) {
        return Err(Z_ERR_INVALID_FORMAT);
    }
    let Some(first_space) = line.iter().position(|&b| b == b' ') else {
        return Ok((b"HTTP/1.1".to_vec(), 0, Vec::new()));
    };
    let version = line[..first_space].to_vec();
    let rest = &line[first_space + 1..];
    let (status_bytes, reason_bytes) = if let Some(second_space) = rest.iter().position(|&b| b == b' ') {
        (&rest[..second_space], &rest[second_space + 1..])
    } else {
        (rest, &[][..])
    };
    let status_code = std::str::from_utf8(status_bytes)
        .ok()
        .and_then(|s| s.parse::<i32>().ok())
        .unwrap_or(0);
    Ok((version, status_code, reason_bytes.to_vec()))
}

/* ============================================================================
 * Handle Registry State (thread-safe)
 * ============================================================================ */

#[derive(Default)]
struct RegistryState {
    downloads: HashMap<u64, u64>,   // download_id -> page_key
    permissions: HashMap<u64, u64>, // handle_key -> page_key
    auths: HashMap<u64, u64>,       // handle_key -> page_key
}

fn registry() -> &'static Mutex<RegistryState> {
    static REGISTRY: OnceLock<Mutex<RegistryState>> = OnceLock::new();
    REGISTRY.get_or_init(|| Mutex::new(RegistryState::default()))
}

fn next_download_id() -> u64 {
    static NEXT_DOWNLOAD_ID: AtomicU64 = AtomicU64::new(1);
    NEXT_DOWNLOAD_ID.fetch_add(1, Ordering::Relaxed)
}

fn next_handle_id() -> u64 {
    static NEXT_HANDLE_ID: AtomicU64 = AtomicU64::new(1);
    NEXT_HANDLE_ID.fetch_add(1, Ordering::Relaxed)
}

/* ============================================================================
 * Pure Value-Normalization Helpers
 * ============================================================================ */

fn normalize_scale_factor(scale: f64) -> f64 {
    if scale.is_finite() && scale > 0.0 {
        scale
    } else {
        1.0
    }
}

fn normalize_zoom_level(zoom: f64) -> f64 {
    if zoom.is_finite() && zoom > 0.0 {
        zoom
    } else {
        0.0
    }
}

fn should_update_scale(new_scale: f64, current_scale: f64) -> bool {
    new_scale.is_finite() && new_scale > 0.0 && (new_scale - current_scale).abs() > 1e-6
}

fn compute_activity_state_mask(visible: bool, focused: bool) -> u32 {
    let mut mask = 0u32;
    if visible {
        mask |= ACTIVITY_IS_VISIBLE | ACTIVITY_IS_IN_WINDOW;
    }
    if focused {
        mask |= ACTIVITY_IS_FOCUSED | ACTIVITY_WINDOW_IS_ACTIVE;
    }
    mask
}

fn map_mouse_button(button: u32) -> u8 {
    match button {
        1 => 1, // Left
        2 => 2, // Middle
        3 => 3, // Right
        _ => 0, // None
    }
}

fn map_mouse_buttons(button: u32, kind: u32) -> u16 {
    if kind == ZAWRA_POINTER_BUTTON_UP {
        return 0;
    }
    match button {
        1 => 1, // Left
        2 => 4, // Middle
        3 => 2, // Right
        _ => 0,
    }
}

/* ============================================================================
 * C-ABI Exports — Buffer Management
 * ============================================================================ */

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_FreeBuffer(ptr: *mut u8, len: usize) {
    if ptr.is_null() || len == 0 {
        return;
    }
    // SAFETY: Caller passes a pointer and exact length previously returned by
    // a `Z_WS_*` or `Z_PageReg_*` allocation function (created via Box<[u8]>).
    unsafe {
        let slice_ptr = std::ptr::slice_from_raw_parts_mut(ptr, len);
        drop(Box::from_raw(slice_ptr));
    }
}

/* ============================================================================
 * C-ABI Exports — WebSocket Protocol Helpers (`Z_WS_*`)
 * ============================================================================ */

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_DefaultPort(is_secure: bool) -> u16 {
    if is_secure {
        WS_DEFAULT_PORT_SECURE
    } else {
        WS_DEFAULT_PORT_PLAIN
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_NormalizeHostHeader(
    host_ptr: *const u8,
    host_len: usize,
    port: u16,
    is_secure: bool,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: Caller guarantees `host_ptr` is valid for `host_len` bytes.
    let Some(host_bytes) = (unsafe { bytes_from_raw(host_ptr, host_len) }) else {
        return Z_ERR_INVALID_ARG;
    };
    let Ok(host) = std::str::from_utf8(host_bytes) else {
        return Z_ERR_INVALID_FORMAT;
    };
    if host.is_empty() || has_header_ctl(host_bytes) {
        return Z_ERR_INVALID_FORMAT;
    }
    let formatted = normalize_ws_host_header(host, port, is_secure);
    write_owned_bytes(formatted.into_bytes(), out_ptr, out_len)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_NormalizeRequestPath(
    path_ptr: *const u8,
    path_len: usize,
    query_ptr: *const u8,
    query_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: Caller guarantees `path_ptr`/`query_ptr` are valid for their lengths.
    let Some(path_bytes) = (unsafe { bytes_from_raw(path_ptr, path_len) }) else {
        return Z_ERR_INVALID_ARG;
    };
    // SAFETY: Caller guarantees `query_ptr` is valid for `query_len` bytes.
    let Some(query_bytes) = (unsafe { bytes_from_raw(query_ptr, query_len) }) else {
        return Z_ERR_INVALID_ARG;
    };
    if has_header_ctl(path_bytes) || has_header_ctl(query_bytes) {
        return Z_ERR_INVALID_FORMAT;
    }
    let (Ok(path), Ok(query)) = (std::str::from_utf8(path_bytes), std::str::from_utf8(query_bytes)) else {
        return Z_ERR_INVALID_FORMAT;
    };
    let formatted = normalize_ws_request_path(path, query);
    write_owned_bytes(formatted.into_bytes(), out_ptr, out_len)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_NormalizeSubprotocols(
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: Caller guarantees `raw_ptr` is valid for `raw_len` bytes.
    let Some(raw_bytes) = (unsafe { bytes_from_raw(raw_ptr, raw_len) }) else {
        return Z_ERR_INVALID_ARG;
    };
    match normalize_ws_subprotocols(raw_bytes) {
        Ok(normalized) => write_owned_bytes(normalized, out_ptr, out_len),
        Err(rc) => rc,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_IsReservedHandshakeHeader(
    name_ptr: *const u8,
    name_len: usize,
) -> bool {
    // SAFETY: Caller guarantees `name_ptr` is valid for `name_len` bytes.
    let Some(name_bytes) = (unsafe { bytes_from_raw(name_ptr, name_len) }) else {
        return false;
    };
    is_reserved_ws_header(name_bytes)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_FormatExtraHeader(
    name_ptr: *const u8,
    name_len: usize,
    val_ptr: *const u8,
    val_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: Caller guarantees `name_ptr` is valid for `name_len` bytes.
    let Some(name) = (unsafe { bytes_from_raw(name_ptr, name_len) }) else {
        return Z_ERR_INVALID_ARG;
    };
    // SAFETY: Caller guarantees `val_ptr` is valid for `val_len` bytes.
    let Some(val) = (unsafe { bytes_from_raw(val_ptr, val_len) }) else {
        return Z_ERR_INVALID_ARG;
    };
    if name.is_empty() || has_header_ctl(name) || has_header_ctl(val) {
        return Z_ERR_INVALID_FORMAT;
    }
    let mut buf = Vec::with_capacity(name.len() + 2 + val.len() + 2);
    buf.extend_from_slice(name);
    buf.extend_from_slice(b": ");
    buf.extend_from_slice(val);
    buf.extend_from_slice(b"\r\n");
    write_owned_bytes(buf, out_ptr, out_len)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_HeaderContainsToken(
    value_ptr: *const u8,
    value_len: usize,
    token_ptr: *const u8,
    token_len: usize,
) -> bool {
    // SAFETY: Caller guarantees `value_ptr` is valid for `value_len` bytes.
    let Some(value) = (unsafe { bytes_from_raw(value_ptr, value_len) }) else {
        return false;
    };
    // SAFETY: Caller guarantees `token_ptr` is valid for `token_len` bytes.
    let Some(token) = (unsafe { bytes_from_raw(token_ptr, token_len) }) else {
        return false;
    };
    header_contains_token(value, token)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_ValidateCloseCode(code: u16) -> bool {
    is_valid_ws_close_code(code)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_ValidateUtf8(ptr: *const u8, len: usize) -> bool {
    // SAFETY: Caller guarantees `ptr` is valid for `len` bytes.
    let Some(bytes) = (unsafe { bytes_from_raw(ptr, len) }) else {
        return false;
    };
    std::str::from_utf8(bytes).is_ok()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_FindHeaderEnd(buf_ptr: *const u8, buf_len: usize) -> isize {
    // SAFETY: Caller guarantees `buf_ptr` is valid for `buf_len` bytes.
    let Some(bytes) = (unsafe { bytes_from_raw(buf_ptr, buf_len) }) else {
        return -1;
    };
    find_header_end(bytes)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_ParseStatusLine(
    line_ptr: *const u8,
    line_len: usize,
    out_status_code: *mut i32,
    out_ver_ptr: *mut *mut u8,
    out_ver_len: *mut usize,
    out_reason_ptr: *mut *mut u8,
    out_reason_len: *mut usize,
) -> i32 {
    if out_status_code.is_null()
        || out_ver_ptr.is_null()
        || out_ver_len.is_null()
        || out_reason_ptr.is_null()
        || out_reason_len.is_null()
    {
        return Z_ERR_INVALID_ARG;
    }
    // SAFETY: Caller guarantees `line_ptr` is valid for `line_len` bytes.
    let Some(line) = (unsafe { bytes_from_raw(line_ptr, line_len) }) else {
        return Z_ERR_INVALID_ARG;
    };
    match parse_status_line(line) {
        Ok((ver, code, reason)) => {
            // SAFETY: Checked non-null above.
            unsafe {
                *out_status_code = code;
            }
            let rc = write_owned_bytes(ver, out_ver_ptr, out_ver_len);
            if rc != Z_OK {
                return rc;
            }
            write_owned_bytes(reason, out_reason_ptr, out_reason_len)
        }
        Err(rc) => rc,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_ValidateUpgradeResponse(
    status_code: i32,
    upgrade_ptr: *const u8,
    upgrade_len: usize,
    conn_ptr: *const u8,
    conn_len: usize,
    accept_result: i32,
) -> bool {
    if status_code != 101 || accept_result != 1 {
        return false;
    }
    // SAFETY: Caller guarantees `upgrade_ptr` is valid for `upgrade_len` bytes.
    let Some(upgrade) = (unsafe { bytes_from_raw(upgrade_ptr, upgrade_len) }) else {
        return false;
    };
    // SAFETY: Caller guarantees `conn_ptr` is valid for `conn_len` bytes.
    let Some(conn) = (unsafe { bytes_from_raw(conn_ptr, conn_len) }) else {
        return false;
    };
    header_contains_token(upgrade, b"websocket") && header_contains_token(conn, b"upgrade")
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_BuildClosePayload(
    code: u16,
    reason_ptr: *const u8,
    reason_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: Caller guarantees `reason_ptr` is valid for `reason_len` bytes.
    let Some(reason_bytes) = (unsafe { bytes_from_raw(reason_ptr, reason_len) }) else {
        return Z_ERR_INVALID_ARG;
    };
    let truncated: &[u8] = match std::str::from_utf8(reason_bytes) {
        Ok(s) => truncate_utf8_bytes(s, WS_MAX_CLOSE_REASON_BYTES),
        Err(_) => &reason_bytes[..reason_bytes.len().min(WS_MAX_CLOSE_REASON_BYTES)],
    };
    let mut payload = Vec::with_capacity(2 + truncated.len());
    payload.push(((code >> 8) & 0xFF) as u8);
    payload.push((code & 0xFF) as u8);
    payload.extend_from_slice(truncated);
    write_owned_bytes(payload, out_ptr, out_len)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WS_MapCloseCodeOnEof(
    state: u8,
    sent_close_code: u16,
    is_error: bool,
) -> u16 {
    if state == WS_STATE_CLOSING {
        if sent_close_code != 0 {
            sent_close_code
        } else if is_error {
            WS_CLOSE_NO_STATUS_RCVD
        } else {
            WS_CLOSE_ABNORMAL_CLOSURE
        }
    } else {
        WS_CLOSE_ABNORMAL_CLOSURE
    }
}

/* ============================================================================
 * C-ABI Exports — Page Registry & Value Normalization (`Z_PageReg_*`)
 * ============================================================================ */

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_AllocDownloadId() -> u64 {
    next_download_id()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_AllocHandleId() -> u64 {
    next_handle_id()
}

fn lock_registry() -> Option<std::sync::MutexGuard<'static, RegistryState>> {
    match registry().lock() {
        Ok(guard) => Some(guard),
        Err(e) => {
            eprintln!("[zawra-pagereg] Registry mutex poisoned: {}", e);
            None
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_RegisterDownload(download_id: u64, page_key: u64) -> i32 {
    if download_id == 0 {
        return Z_ERR_INVALID_ARG;
    }
    let Some(mut reg) = lock_registry() else {
        return Z_ERR_INVALID_ARG;
    };
    reg.downloads.insert(download_id, page_key);
    Z_OK
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_UnregisterDownload(download_id: u64) -> bool {
    let Some(mut reg) = lock_registry() else {
        return false;
    };
    reg.downloads.remove(&download_id).is_some()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_ContainsDownload(download_id: u64) -> bool {
    let Some(reg) = lock_registry() else {
        return false;
    };
    reg.downloads.contains_key(&download_id)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_RemoveDownloadsForPage(page_key: u64) -> usize {
    let Some(mut reg) = lock_registry() else {
        return 0;
    };
    let before = reg.downloads.len();
    reg.downloads.retain(|_, v| *v != page_key);
    before.saturating_sub(reg.downloads.len())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_RegisterPermission(handle_key: u64, page_key: u64) -> i32 {
    if handle_key == 0 {
        return Z_ERR_INVALID_ARG;
    }
    let Some(mut reg) = lock_registry() else {
        return Z_ERR_INVALID_ARG;
    };
    reg.permissions.insert(handle_key, page_key);
    Z_OK
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_TakePermission(handle_key: u64) -> bool {
    let Some(mut reg) = lock_registry() else {
        return false;
    };
    reg.permissions.remove(&handle_key).is_some()
}

#[unsafe(no_mangle)]
pub extern "C" fn Z_PageReg_RemovePermissionsForPage(page_key: usize) -> usize {
    let Some(mut reg) = lock_registry() else {
        return 0;
    };
    let key = page_key as u64;
    let before = reg.permissions.len();
    reg.permissions.retain(|_, v| *v != key);
    before.saturating_sub(reg.permissions.len())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_RegisterAuth(handle_key: u64, page_key: u64) -> i32 {
    if handle_key == 0 {
        return Z_ERR_INVALID_ARG;
    }
    let Some(mut reg) = lock_registry() else {
        return Z_ERR_INVALID_ARG;
    };
    reg.auths.insert(handle_key, page_key);
    Z_OK
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_TakeAuth(handle_key: u64) -> bool {
    let Some(mut reg) = lock_registry() else {
        return false;
    };
    reg.auths.remove(&handle_key).is_some()
}

#[unsafe(no_mangle)]
pub extern "C" fn Z_PageReg_RemoveAuthsForPage(page_key: usize) -> usize {
    let Some(mut reg) = lock_registry() else {
        return 0;
    };
    let key = page_key as u64;
    let before = reg.auths.len();
    reg.auths.retain(|_, v| *v != key);
    before.saturating_sub(reg.auths.len())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_NormalizeScaleFactor(scale: f64) -> f64 {
    normalize_scale_factor(scale)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_NormalizeZoomLevel(zoom: f64) -> f64 {
    normalize_zoom_level(zoom)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_ShouldUpdateScale(new_scale: f64, current_scale: f64) -> bool {
    should_update_scale(new_scale, current_scale)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_ComputeActivityStateMask(visible: bool, focused: bool) -> u32 {
    compute_activity_state_mask(visible, focused)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_DiffActivityStateMask(
    prev_visible: bool,
    prev_focused: bool,
    new_visible: bool,
    new_focused: bool,
) -> u32 {
    compute_activity_state_mask(prev_visible, prev_focused)
        ^ compute_activity_state_mask(new_visible, new_focused)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_MapMouseButton(button: u32) -> u8 {
    map_mouse_button(button)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_MapMouseButtons(button: u32, kind: u32) -> u16 {
    map_mouse_buttons(button, kind)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_MapKeyEventType(state: u32) -> i32 {
    match state {
        0 => 0, // KeyUp
        1 => 1, // KeyDown
        _ => -1,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_IsPrintableAsciiKey(state: u32, keycode: u32) -> bool {
    state == 1 && (0x20..=0x7E).contains(&keycode)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_MapNavPolicyDecision(decision: i32) -> i32 {
    match decision {
        0..=2 => decision,
        _ => -1,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_MapPermissionDecision(decision: i32) -> i32 {
    match decision {
        0..=2 => decision,
        _ => -1,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_AdjustFindOptions(base_options: u32, backwards: bool) -> u32 {
    if backwards {
        base_options | ZAWRA_FIND_BACKWARDS
    } else {
        base_options & !ZAWRA_FIND_BACKWARDS
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PageReg_ClampPort(port: i32) -> u16 {
    if port > 0 && port <= u16::MAX as i32 {
        port as u16
    } else {
        0
    }
}

/* ============================================================================
 * Unit Tests
 * ============================================================================ */

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ws_default_port_and_host_header() {
        assert_eq!(normalize_ws_host_header("example.com", 80, false), "example.com");
        assert_eq!(normalize_ws_host_header("example.com", 8080, false), "example.com:8080");
        assert_eq!(normalize_ws_host_header("example.com", 443, true), "example.com");
        assert_eq!(normalize_ws_host_header("example.com", 8443, true), "example.com:8443");
        assert_eq!(normalize_ws_host_header("example.com", 0, true), "example.com");
        assert_eq!(normalize_ws_host_header("::1", 8080, false), "[::1]:8080");
        assert_eq!(normalize_ws_host_header("[::1]", 8080, false), "[::1]:8080");
        assert_eq!(normalize_ws_host_header("::1", 80, false), "::1");
    }

    #[test]
    fn ws_request_path_normalization() {
        assert_eq!(normalize_ws_request_path("", ""), "/");
        assert_eq!(normalize_ws_request_path("/ws", ""), "/ws");
        assert_eq!(normalize_ws_request_path("/ws", "token=abc"), "/ws?token=abc");
        assert_eq!(normalize_ws_request_path("", "v=1"), "/?v=1");
    }

    #[test]
    fn ws_subprotocol_normalization_and_injection_guard() {
        assert_eq!(
            normalize_ws_subprotocols(b"  chat , , superchat\t,json ").unwrap(),
            b"chat, superchat, json"
        );
        assert_eq!(normalize_ws_subprotocols(b" , ").unwrap(), b"");
        assert_eq!(normalize_ws_subprotocols(b"chat\r\nX-Bad: 1"), Err(Z_ERR_INVALID_FORMAT));
        assert_eq!(normalize_ws_subprotocols(b"chat\0null"), Err(Z_ERR_INVALID_FORMAT));
    }

    #[test]
    fn ws_reserved_headers_case_insensitive() {
        assert!(is_reserved_ws_header(b"Host"));
        assert!(is_reserved_ws_header(b"SEC-WEBSOCKET-KEY"));
        assert!(is_reserved_ws_header(b"Content-Length"));
        assert!(!is_reserved_ws_header(b"Origin"));
        assert!(!is_reserved_ws_header(b"User-Agent"));
    }

    #[test]
    fn ws_header_contains_token() {
        assert!(header_contains_token(b"keep-alive, Upgrade", b"upgrade"));
        assert!(header_contains_token(b" WebSocket ", b"websocket"));
        assert!(!header_contains_token(b"upgraded", b"upgrade"));
        assert!(!header_contains_token(b"", b"upgrade"));
    }

    #[test]
    fn ws_close_code_validation_rfc6455() {
        assert!(is_valid_ws_close_code(1000));
        assert!(is_valid_ws_close_code(1001));
        assert!(is_valid_ws_close_code(1002));
        assert!(is_valid_ws_close_code(1003));
        assert!(!is_valid_ws_close_code(1004));
        assert!(!is_valid_ws_close_code(1005));
        assert!(!is_valid_ws_close_code(1006));
        assert!(is_valid_ws_close_code(1007));
        assert!(is_valid_ws_close_code(1011));
        assert!(is_valid_ws_close_code(1012));
        assert!(is_valid_ws_close_code(1014));
        assert!(!is_valid_ws_close_code(1015));
        assert!(!is_valid_ws_close_code(999));
        assert!(!is_valid_ws_close_code(2999));
        assert!(is_valid_ws_close_code(3000));
        assert!(is_valid_ws_close_code(4999));
        assert!(!is_valid_ws_close_code(5000));
    }

    #[test]
    fn ws_find_header_end_and_overflow() {
        let buf = b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\nrest";
        assert_eq!(find_header_end(buf), 52);
        assert_eq!(find_header_end(b"HTTP/1.1 101"), -1);
        let huge = vec![b'A'; WS_MAX_HANDSHAKE_BYTES + 1];
        assert_eq!(find_header_end(&huge), -2);
    }

    #[test]
    fn ws_parse_status_line() {
        let (ver, code, reason) = parse_status_line(b"HTTP/1.1 101 Switching Protocols").unwrap();
        assert_eq!(ver, b"HTTP/1.1");
        assert_eq!(code, 101);
        assert_eq!(reason, b"Switching Protocols");

        let (ver2, code2, reason2) = parse_status_line(b"HTTP/1.0 403").unwrap();
        assert_eq!(ver2, b"HTTP/1.0");
        assert_eq!(code2, 403);
        assert_eq!(reason2, b"");

        assert!(parse_status_line(b"").is_err());
        assert!(parse_status_line(b"HTTP/1.1 101\r\n").is_err());
    }

    #[test]
    fn ws_build_close_payload_truncates_utf8_boundary() {
        // 41 * 3 = 123 bytes of 3-byte UTF-8 char '€'. Adding one more would hit 126 bytes.
        let mut reason = String::new();
        for _ in 0..42 {
            reason.push('€');
        }
        let mut out_ptr: *mut u8 = std::ptr::null_mut();
        let mut out_len: usize = 0;
        // SAFETY: Passing valid pointers for test buffer allocation.
        let rc = unsafe {
            Z_WS_BuildClosePayload(1000, reason.as_ptr(), reason.len(), &mut out_ptr, &mut out_len)
        };
        assert_eq!(rc, Z_OK);
        assert_eq!(out_len, 2 + 123);
        // SAFETY: Buffer allocated by Z_WS_BuildClosePayload with exact length out_len.
        unsafe {
            let payload = slice::from_raw_parts(out_ptr, out_len);
            assert_eq!(payload[0], 0x03);
            assert_eq!(payload[1], 0xE8);
            assert!(std::str::from_utf8(&payload[2..]).is_ok());
            Z_PageReg_FreeBuffer(out_ptr, out_len);
        }
    }

    #[test]
    fn ws_upgrade_validation_and_eof_mapping() {
        // SAFETY: Passing valid static string slices for FFI test.
        unsafe {
            assert!(Z_WS_ValidateUpgradeResponse(
                101,
                b"websocket".as_ptr(),
                9,
                b"keep-alive, Upgrade".as_ptr(),
                19,
                1
            ));
            assert!(!Z_WS_ValidateUpgradeResponse(
                400,
                b"websocket".as_ptr(),
                9,
                b"Upgrade".as_ptr(),
                7,
                1
            ));
            assert!(!Z_WS_ValidateUpgradeResponse(
                101,
                b"websocket".as_ptr(),
                9,
                b"Upgrade".as_ptr(),
                7,
                0
            ));
            assert_eq!(Z_WS_MapCloseCodeOnEof(WS_STATE_CLOSING, 1000, true), 1000);
            assert_eq!(Z_WS_MapCloseCodeOnEof(WS_STATE_CLOSING, 0, true), WS_CLOSE_NO_STATUS_RCVD);
            assert_eq!(Z_WS_MapCloseCodeOnEof(WS_STATE_CLOSING, 0, false), WS_CLOSE_ABNORMAL_CLOSURE);
            assert_eq!(Z_WS_MapCloseCodeOnEof(WS_STATE_OPEN, 1000, false), WS_CLOSE_ABNORMAL_CLOSURE);
        }
    }

    #[test]
    fn page_registry_download_permission_auth_lifecycle() {
        let dl1 = next_download_id();
        let dl2 = next_download_id();
        assert!(dl2 > dl1 && dl1 >= 1);

        let page_a = 0x1000_0001u64;
        let page_b = 0x1000_0002u64;
        // SAFETY: Pure integer keys, no raw pointers dereferenced.
        unsafe {
            assert_eq!(Z_PageReg_RegisterDownload(dl1, page_a), Z_OK);
            assert_eq!(Z_PageReg_RegisterDownload(dl2, page_b), Z_OK);
            assert_eq!(Z_PageReg_RegisterDownload(0, page_a), Z_ERR_INVALID_ARG);
            assert!(Z_PageReg_ContainsDownload(dl1));
            assert_eq!(Z_PageReg_RemoveDownloadsForPage(page_a), 1);
            assert!(!Z_PageReg_ContainsDownload(dl1));
            assert!(Z_PageReg_ContainsDownload(dl2));
            assert!(Z_PageReg_UnregisterDownload(dl2));
            assert!(!Z_PageReg_UnregisterDownload(dl2));

            let p = next_handle_id();
            assert_eq!(Z_PageReg_RegisterPermission(p, page_a), Z_OK);
            assert!(Z_PageReg_TakePermission(p));
            assert!(!Z_PageReg_TakePermission(p));

            let p2 = next_handle_id();
            let p3 = next_handle_id();
            assert_eq!(Z_PageReg_RegisterPermission(p2, page_a), Z_OK);
            assert_eq!(Z_PageReg_RegisterPermission(p3, page_b), Z_OK);
            assert_eq!(Z_PageReg_RemovePermissionsForPage(page_a as usize), 1);
            assert!(!Z_PageReg_TakePermission(p2));
            assert!(Z_PageReg_TakePermission(p3));

            let a = next_handle_id();
            assert_eq!(Z_PageReg_RegisterAuth(a, page_b), Z_OK);
            assert!(Z_PageReg_TakeAuth(a));
            assert!(!Z_PageReg_TakeAuth(a));

            let a2 = next_handle_id();
            let a3 = next_handle_id();
            assert_eq!(Z_PageReg_RegisterAuth(a2, page_b), Z_OK);
            assert_eq!(Z_PageReg_RegisterAuth(a3, page_a), Z_OK);
            assert_eq!(Z_PageReg_RemoveAuthsForPage(page_b as usize), 1);
            assert!(!Z_PageReg_TakeAuth(a2));
            assert!(Z_PageReg_TakeAuth(a3));
        }
    }

    #[test]
    fn page_value_normalization_helpers() {
        assert_eq!(normalize_scale_factor(2.0), 2.0);
        assert_eq!(normalize_scale_factor(0.0), 1.0);
        assert_eq!(normalize_scale_factor(-1.5), 1.0);
        assert_eq!(normalize_scale_factor(f64::NAN), 1.0);
        assert_eq!(normalize_scale_factor(f64::INFINITY), 1.0);

        assert_eq!(normalize_zoom_level(1.25), 1.25);
        assert_eq!(normalize_zoom_level(0.0), 0.0);
        assert_eq!(normalize_zoom_level(-2.0), 0.0);

        assert!(should_update_scale(2.0, 1.0));
        assert!(!should_update_scale(1.0 + 1e-9, 1.0));
        assert!(!should_update_scale(-1.0, 1.0));

        assert_eq!(
            compute_activity_state_mask(true, false),
            ACTIVITY_IS_VISIBLE | ACTIVITY_IS_IN_WINDOW
        );
        assert_eq!(
            compute_activity_state_mask(true, true),
            ACTIVITY_IS_VISIBLE | ACTIVITY_IS_IN_WINDOW | ACTIVITY_IS_FOCUSED | ACTIVITY_WINDOW_IS_ACTIVE
        );
        // SAFETY: Pure scalar arguments.
        unsafe {
            assert_eq!(
                Z_PageReg_DiffActivityStateMask(true, false, true, true),
                ACTIVITY_IS_FOCUSED | ACTIVITY_WINDOW_IS_ACTIVE
            );
            assert_eq!(Z_PageReg_MapMouseButton(1), 1);
            assert_eq!(Z_PageReg_MapMouseButton(2), 2);
            assert_eq!(Z_PageReg_MapMouseButton(3), 3);
            assert_eq!(Z_PageReg_MapMouseButton(9), 0);
            assert_eq!(Z_PageReg_MapMouseButtons(1, 1), 1);
            assert_eq!(Z_PageReg_MapMouseButtons(2, 1), 4);
            assert_eq!(Z_PageReg_MapMouseButtons(3, 1), 2);
            assert_eq!(Z_PageReg_MapMouseButtons(1, ZAWRA_POINTER_BUTTON_UP), 0);
            assert_eq!(Z_PageReg_MapKeyEventType(0), 0);
            assert_eq!(Z_PageReg_MapKeyEventType(1), 1);
            assert_eq!(Z_PageReg_MapKeyEventType(42), -1);
            assert!(Z_PageReg_IsPrintableAsciiKey(1, b'A' as u32));
            assert!(!Z_PageReg_IsPrintableAsciiKey(0, b'A' as u32));
            assert!(!Z_PageReg_IsPrintableAsciiKey(1, 0x1F));
            assert_eq!(Z_PageReg_MapNavPolicyDecision(2), 2);
            assert_eq!(Z_PageReg_MapNavPolicyDecision(9), -1);
            assert_eq!(Z_PageReg_MapPermissionDecision(1), 1);
            assert_eq!(Z_PageReg_MapPermissionDecision(-5), -1);
            assert_eq!(Z_PageReg_AdjustFindOptions(1, true), 1 | ZAWRA_FIND_BACKWARDS);
            assert_eq!(Z_PageReg_AdjustFindOptions(1 | ZAWRA_FIND_BACKWARDS, false), 1);
            assert_eq!(Z_PageReg_ClampPort(443), 443);
            assert_eq!(Z_PageReg_ClampPort(-1), 0);
            assert_eq!(Z_PageReg_ClampPort(70000), 0);
        }
    }

    #[test]
    fn ws_ffi_roundtrip_format_and_utf8() {
        let mut out_ptr: *mut u8 = std::ptr::null_mut();
        let mut out_len: usize = 0;
        // SAFETY: Valid input slices and writable output pointers.
        unsafe {
            assert_eq!(
                Z_WS_FormatExtraHeader(
                    b"Origin".as_ptr(),
                    6,
                    b"https://example.com".as_ptr(),
                    19,
                    &mut out_ptr,
                    &mut out_len
                ),
                Z_OK
            );
            let s = slice::from_raw_parts(out_ptr, out_len);
            assert_eq!(s, b"Origin: https://example.com\r\n");
            Z_PageReg_FreeBuffer(out_ptr, out_len);

            assert_eq!(
                Z_WS_FormatExtraHeader(
                    b"Bad\rHeader".as_ptr(),
                    10,
                    b"val".as_ptr(),
                    3,
                    &mut out_ptr,
                    &mut out_len
                ),
                Z_ERR_INVALID_FORMAT
            );

            assert!(Z_WS_ValidateUtf8(b"hello".as_ptr(), 5));
            assert!(!Z_WS_ValidateUtf8([0xFFu8, 0xFEu8].as_ptr(), 2));
        }
    }
}
