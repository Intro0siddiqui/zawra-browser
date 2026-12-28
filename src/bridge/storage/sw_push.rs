use browserdb::LocalStoreEntry;

use crate::bridge::ffi;

use super::{
    decode_base64, encode_base64_into, GLOBAL_DB, NS_ERROR_FAILURE, NS_ERROR_INVALID_ARG,
    NS_ERROR_NOT_FOUND, NS_OK,
};

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Push API Bridge
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Store a push subscription for an origin.
///
/// # Safety
/// `endpoint`, `p256dh`, and `auth` must point to valid byte slices of the given lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Push_StoreSubscription(
    origin_hi: u64, origin_lo: u64,
    endpoint: *const u8, endpoint_len: u32,
    p256dh: *const u8, p256dh_len: u32,
    auth: *const u8, auth_len: u32,
) -> i32 {
    if endpoint.is_null() || p256dh.is_null() || auth.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    let origin_hash = ((origin_hi as u128) << 64) | (origin_lo as u128);
    // SAFETY: `endpoint` is verified non-null and caller guarantees `endpoint_len` readable bytes.
    let endpoint_data = match unsafe { ffi::c_bytes(endpoint, endpoint_len as usize) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    // SAFETY: `p256dh` is verified non-null and caller guarantees `p256dh_len` readable bytes.
    let p256dh_data = match unsafe { ffi::c_bytes(p256dh, p256dh_len as usize) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    // SAFETY: `auth` is verified non-null and caller guarantees `auth_len` readable bytes.
    let auth_data = match unsafe { ffi::c_bytes(auth, auth_len as usize) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let mut encoded_endpoint = String::with_capacity(endpoint_data.len() * 4 / 3 + 4);
    encode_base64_into(endpoint_data, &mut encoded_endpoint);
    let mut encoded_p256dh = String::with_capacity(p256dh_data.len() * 4 / 3 + 4);
    encode_base64_into(p256dh_data, &mut encoded_p256dh);
    let mut encoded_auth = String::with_capacity(auth_data.len() * 4 / 3 + 4);
    encode_base64_into(auth_data, &mut encoded_auth);
    let key = format!("push:sub:endpoint:{}", origin_hash);
    let val = format!("{}|{}|{}", encoded_endpoint, encoded_p256dh, encoded_auth);
    let entry = LocalStoreEntry { origin_hash, key, value: val };
    match db!().localstore().insert(&entry) {
        Ok(_) => {
            eprintln!("[ZAWRA-RUST] Z_Push_StoreSubscription: stored for origin={}", origin_hash);
            NS_OK
        }
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_Push_StoreSubscription FAILED: {}", e);
            NS_ERROR_FAILURE
        }
    }
}

/// Retrieve a push subscription for an origin.
///
/// On success writes the subscription data into `result_buf` and sets `result_written`.
///
/// # Safety
/// `result_buf` must have `result_buf_len` bytes of capacity.
/// `result_written` must be a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Push_GetSubscription(
    origin_hi: u64, origin_lo: u64,
    result_buf: *mut u8, result_buf_len: u32,
    result_written: *mut u32,
) -> i32 {
    if result_buf.is_null() || result_written.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    let origin_hash = ((origin_hi as u128) << 64) | (origin_lo as u128);
    let key = format!("push:sub:endpoint:{}", origin_hash);
    match db!().localstore().get(origin_hash, &key) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => {
            // SAFETY: `result_written` is verified non-null and caller guarantees writable `u32`.
            unsafe {
                *result_written = 0;
            }
            NS_OK
        }
        Ok(Some(entry)) => {
            let bytes = entry.value.as_bytes();
            let len = std::cmp::min(bytes.len(), result_buf_len as usize);
            // SAFETY: `result_buf` and `result_written` are verified non-null; caller guarantees capacity.
            if unsafe { ffi::write_out_bytes(&bytes[..len], result_buf, result_buf_len as usize, result_written) }.is_err() {
                return NS_ERROR_INVALID_ARG;
            }
            NS_OK
        }
    }
}

/// Delete a push subscription for a specific origin.
///
/// # Safety
/// `origin_hi` and `origin_lo` must form a valid origin hash.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Push_DeleteSubscription(
    origin_hi: u64, origin_lo: u64,
) -> i32 {
    let origin_hash = ((origin_hi as u128) << 64) | (origin_lo as u128);
    let key = format!("push:sub:endpoint:{}", origin_hash);
    match db!().localstore().remove(origin_hash, &key) {
        Ok(_) => {
            eprintln!("[ZAWRA-RUST] Z_Push_DeleteSubscription: deleted for origin={}", origin_hash);
            NS_OK
        }
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Delete all push subscriptions for all origins.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Push_DeleteAll() -> i32 {
    eprintln!("[ZAWRA-RUST] Z_Push_DeleteAll: clearing all push subscriptions");
    match db!().localstore().query()
        .filter(|e| e.key.starts_with("push:sub:"))
        .execute() {
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_Push_DeleteAll scan failed: {}", e);
            NS_ERROR_FAILURE
        }
        Ok(entries) => {
            let mut failed = false;
            for entry in &entries {
                if let Err(e) = db!().localstore().remove(entry.origin_hash, &entry.key) {
                    eprintln!("[ZAWRA-RUST] Z_Push_DeleteAll remove failed for '{}': {}", entry.key, e);
                    failed = true;
                }
            }
            if failed { NS_ERROR_FAILURE } else { NS_OK }
        }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Service Worker Registration Bridge
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Store a service worker registration.
///
/// # Safety
/// `scope` and `data` must point to valid byte slices of the given lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_SWReg_StoreRegistration(
    scope: *const u8, scope_len: u32,
    data: *const u8, data_len: u32,
) -> i32 {
    if scope.is_null() || data.is_null() { return NS_ERROR_INVALID_ARG; }
    // SAFETY: `scope` is verified non-null and caller guarantees `scope_len` readable bytes.
    let scope_data = match unsafe { ffi::c_bytes(scope, scope_len as usize) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    // SAFETY: `data` is verified non-null and caller guarantees `data_len` readable bytes.
    let reg_data = match unsafe { ffi::c_bytes(data, data_len as usize) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let scope_str = match std::str::from_utf8(scope_data) {
        Ok(s) => s.to_owned(),
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    let encoded = {
        let mut s = String::with_capacity(reg_data.len() * 4 / 3 + 4);
        encode_base64_into(reg_data, &mut s);
        s
    };
    let origin_hash: u128 = 0;
    let key = format!("swreg:{}", scope_str);
    let entry = LocalStoreEntry { origin_hash, key, value: encoded };
    match db!().localstore().insert(&entry) {
        Ok(_) => {
            eprintln!("[ZAWRA-RUST] Z_SWReg_StoreRegistration: stored scope={}", scope_str);
            NS_OK
        }
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_SWReg_StoreRegistration FAILED: {}", e);
            NS_ERROR_FAILURE
        }
    }
}

/// Retrieve a service worker registration by scope.
///
/// On success writes serialized data into `result_buf` and sets `result_written`.
///
/// # Safety
/// `result_buf` must have `result_buf_len` bytes of capacity.
/// `result_written` must be a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_SWReg_GetRegistration(
    scope: *const u8, scope_len: u32,
    result_buf: *mut u8, result_buf_len: u32,
    result_written: *mut u32,
) -> i32 {
    if scope.is_null() || result_buf.is_null() || result_written.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    // SAFETY: `scope` is verified non-null and caller guarantees `scope_len` readable bytes.
    let scope_data = match unsafe { ffi::c_bytes(scope, scope_len as usize) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let scope_str = match std::str::from_utf8(scope_data) {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    let origin_hash: u128 = 0;
    let key = format!("swreg:{}", scope_str);
    match db!().localstore().get(origin_hash, &key) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => {
            // SAFETY: `result_written` is verified non-null and caller guarantees writable `u32`.
            unsafe { *result_written = 0; }
            NS_ERROR_NOT_FOUND
        }
        Ok(Some(entry)) => {
            let decoded = match decode_base64(entry.value.as_bytes()) {
                Some(d) => d,
                None => return NS_ERROR_FAILURE,
            };
            if decoded.len() > result_buf_len as usize {
                // SAFETY: `result_written` is verified non-null and caller guarantees writable `u32`.
                unsafe { *result_written = 0; }
                return NS_ERROR_FAILURE;
            }
            // SAFETY: `result_buf` and `result_written` are verified non-null and `decoded.len() <= result_buf_len`.
            if unsafe { ffi::write_out_bytes(&decoded, result_buf, result_buf_len as usize, result_written) }.is_err() {
                return NS_ERROR_INVALID_ARG;
            }
            NS_OK
        }
    }
}

fn escape_json_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                use std::fmt::Write;
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out
}

/// Delete a service worker registration by scope.
///
/// # Safety
/// `scope` must point to `scope_len` valid UTF-8 bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_SWReg_DeleteRegistration(
    scope: *const u8, scope_len: u32,
) -> i32 {
    if scope.is_null() { return NS_ERROR_INVALID_ARG; }
    // SAFETY: `scope` is verified non-null and caller guarantees `scope_len` readable bytes.
    let scope_data = match unsafe { ffi::c_bytes(scope, scope_len as usize) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let scope_str = match std::str::from_utf8(scope_data) {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    let origin_hash: u128 = 0;
    let key = format!("swreg:{}", scope_str);
    match db!().localstore().remove(origin_hash, &key) {
        Ok(_) => {
            eprintln!("[ZAWRA-RUST] Z_SWReg_DeleteRegistration: deleted scope={}", scope_str);
            NS_OK
        }
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Retrieve all service worker registrations.
///
/// On success writes serialized data into `result_buf` and sets `result_written`.
///
/// # Safety
/// `result_buf` must have `result_buf_len` bytes of capacity.
/// `result_written` must be a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_SWReg_GetAll(
    result_buf: *mut u8, result_buf_len: u32,
    result_written: *mut u32,
) -> i32 {
    if result_buf.is_null() || result_written.is_null() { return NS_ERROR_INVALID_ARG; }
    match db!().localstore().query()
        .filter(|e| e.key.starts_with("swreg:"))
        .execute() {
        Err(_) => {
            let empty = b"[]";
            let len = std::cmp::min(empty.len(), result_buf_len as usize);
            // SAFETY: `result_buf` and `result_written` are verified non-null; caller guarantees capacity.
            let _ = unsafe { ffi::write_out_bytes(&empty[..len], result_buf, result_buf_len as usize, result_written) };
            NS_ERROR_FAILURE
        }
        Ok(entries) => {
            let mut items: Vec<String> = Vec::new();
            for entry in &entries {
                if let Some(decoded) = decode_base64(entry.value.as_bytes()) {
                    if let Ok(s) = std::str::from_utf8(&decoded) {
                        items.push(format!("\"{}\"", escape_json_string(s)));
                    }
                }
            }
            let json = format!("[{}]", items.join(","));
            let bytes = json.as_bytes();
            if bytes.len() > result_buf_len as usize {
                // SAFETY: `result_written` is verified non-null and caller guarantees writable `u32`.
                unsafe { *result_written = 0; }
                return NS_ERROR_FAILURE;
            }
            // SAFETY: `result_buf` and `result_written` are verified non-null and `bytes.len() <= result_buf_len`.
            if unsafe { ffi::write_out_bytes(bytes, result_buf, result_buf_len as usize, result_written) }.is_err() {
                return NS_ERROR_INVALID_ARG;
            }
            NS_OK
        }
    }
}

/// Retrieve all service worker registrations into a heap-allocated buffer
/// (no size cap). Free with `Z_Free_Buffer`.
///
/// # Safety
/// `out_ptr` and `out_len` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_SWReg_GetAll_Dynamic(
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    // SAFETY: `out_ptr` and `out_len` are verified non-null and caller guarantees writable.
    unsafe {
        *out_ptr = std::ptr::null_mut();
        *out_len = 0;
    }
    match db!().localstore().query()
        .filter(|e| e.key.starts_with("swreg:"))
        .execute() {
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            let mut items: Vec<String> = Vec::new();
            for entry in &entries {
                if let Some(decoded) = decode_base64(entry.value.as_bytes()) {
                    if let Ok(s) = std::str::from_utf8(&decoded) {
                        items.push(format!("\"{}\"", escape_json_string(s)));
                    }
                }
            }
            let json = format!("[{}]", items.join(","));
            // SAFETY: `out_ptr` and `out_len` are verified non-null and caller guarantees writable.
            match unsafe { ffi::export_boxed_slice(json.into_bytes(), out_ptr, out_len) } {
                Ok(()) => NS_OK,
                Err(code) => code,
            }
        }
    }
}

/// Delete all service worker registrations.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_SWReg_DeleteAll() -> i32 {
    eprintln!("[ZAWRA-RUST] Z_SWReg_DeleteAll: clearing all SW registrations");
    match db!().localstore().query()
        .filter(|e| e.key.starts_with("swreg:"))
        .execute() {
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_SWReg_DeleteAll scan failed: {}", e);
            NS_ERROR_FAILURE
        }
        Ok(entries) => {
            let mut failed = false;
            for entry in &entries {
                if let Err(e) = db!().localstore().remove(entry.origin_hash, &entry.key) {
                    eprintln!("[ZAWRA-RUST] Z_SWReg_DeleteAll remove failed for '{}': {}", entry.key, e);
                    failed = true;
                }
            }
            if failed { NS_ERROR_FAILURE } else { NS_OK }
        }
    }
}

