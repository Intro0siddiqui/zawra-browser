use std::ffi::c_char;

use browserdb::LocalStoreEntry;

use crate::bridge::ffi;

use super::{
    decode_base64, encode_base64_into, GLOBAL_DB, NS_ERROR_FAILURE, NS_ERROR_INVALID_ARG,
    NS_ERROR_NOT_FOUND, NS_OK,
};

/// Resolve a WebSQL database name from `(db_name, db_name_len)`.
///
/// When `db_name_len > 0`, reads strictly within `db_name_len` bytes via
/// [`ffi::c_str_with_len`] to avoid out-of-bounds reads on non-NUL-terminated
/// buffers. When `db_name_len == 0`, falls back to NUL-terminated
/// [`ffi::c_str`] for legacy callers.
///
/// # Safety
/// If `db_name_len > 0`, `db_name` must be valid for reads of `db_name_len`
/// bytes for `'a`. Otherwise, if non-null, `db_name` must point to a valid
/// NUL-terminated string live for `'a`.
#[inline]
unsafe fn read_db_name<'a>(db_name: *const c_char, db_name_len: u32) -> Option<&'a str> {
    if db_name.is_null() {
        return None;
    }
    if db_name_len > 0 {
        // SAFETY: `db_name` is non-null and caller guarantees `db_name_len`
        // readable bytes for `'a`.
        unsafe { ffi::c_str_with_len(db_name, db_name_len as usize) }
    } else {
        // SAFETY: `db_name` is non-null and caller guarantees a valid
        // NUL-terminated string live for `'a`.
        unsafe { ffi::c_str(db_name) }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// WebSQL BrowserDB bridge
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Open (or create) a WebSQL database via BrowserDB localstore.
///
/// Stores database metadata at key "ws:meta:<origin>:<db_name>".
///
/// # Safety
/// `db_name` must point to `db_name_len` valid UTF-8 bytes (or a valid
/// NUL-terminated UTF-8 string when `db_name_len == 0`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WebSQL_Open(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    db_name: *const c_char,
    db_name_len: u32,
    version: i32,
) -> i32 {
    if db_name.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    // SAFETY: Caller guarantees `db_name` is valid for `db_name_len` bytes (or
    // NUL-terminated when `db_name_len == 0`) for the duration of this call.
    let name = match unsafe { read_db_name(db_name, db_name_len) } {
        Some(s) => s,
        None => return NS_ERROR_INVALID_ARG,
    };
    let key = format!("ws:meta:{}:{}", origin_hash, name);
    let value = version.to_string();
    let entry = LocalStoreEntry {
        origin_hash,
        key,
        value,
    };
    match db!().localstore().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Close a WebSQL database (no-op, data persists in BrowserDB).
///
/// # Safety
/// `db_name` must point to `db_name_len` valid UTF-8 bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WebSQL_Close(
    _origin_hash_hi: u64,
    _origin_hash_lo: u64,
    _db_name: *const c_char,
    _db_name_len: u32,
) -> i32 {
    NS_OK
}

/// Execute SQL against a WebSQL database.
///
/// For now, returns an empty JSON array `[]` as the result.
/// Full SQL execution would require a SQL parser.
///
/// # Safety
/// `db_name` and `sql` must point to valid UTF-8 bytes.
/// `result_buf` must have `result_buf_len` bytes of capacity.
/// `result_written` must be a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WebSQL_ExecSQL(
    _origin_hash_hi: u64,
    _origin_hash_lo: u64,
    _db_name: *const c_char,
    _db_name_len: u32,
    _sql: *const c_char,
    _sql_len: u32,
    result_buf: *mut u8,
    result_buf_len: u32,
    result_written: *mut u32,
) -> i32 {
    if result_buf.is_null() || result_written.is_null() { return NS_ERROR_INVALID_ARG; }
    let empty = b"[]";
    let len = std::cmp::min(empty.len(), result_buf_len as usize);
    // SAFETY: `result_buf` and `result_written` are verified non-null, caller
    // guarantees `result_buf_len` writable bytes and aligned `result_written`.
    if unsafe { ffi::write_out_bytes(&empty[..len], result_buf, result_buf_len as usize, result_written) }.is_err() {
        return NS_ERROR_INVALID_ARG;
    }
    NS_OK
}

/// Get the stored version for a WebSQL database.
///
/// Returns the version as an i32, or -1 if not found.
///
/// # Safety
/// `db_name` must point to `db_name_len` valid UTF-8 bytes (or a valid
/// NUL-terminated UTF-8 string when `db_name_len == 0`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WebSQL_GetVersion(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    db_name: *const c_char,
    db_name_len: u32,
) -> i32 {
    if db_name.is_null() { return -1; }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    // SAFETY: Caller guarantees `db_name` is valid for `db_name_len` bytes (or
    // NUL-terminated when `db_name_len == 0`) for the duration of this call.
    let name = match unsafe { read_db_name(db_name, db_name_len) } {
        Some(s) => s,
        None => return -1,
    };
    let key = format!("ws:meta:{}:{}", origin_hash, name);
    match db!().localstore().get(origin_hash, &key) {
        Ok(Some(entry)) => match entry.value.parse::<i32>() {
            Ok(v) => v,
            Err(e) => {
                eprintln!("[ZAWRA-RUST] Z_WebSQL_GetVersion invalid version '{}' for '{}': {}", entry.value, key, e);
                -1
            }
        },
        Ok(None) => -1,
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_WebSQL_GetVersion DB error for '{}': {}", key, e);
            -1
        }
    }
}

/// Set the version for a WebSQL database.
///
/// # Safety
/// `db_name` must point to `db_name_len` valid UTF-8 bytes (or a valid
/// NUL-terminated UTF-8 string when `db_name_len == 0`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WebSQL_SetVersion(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    db_name: *const c_char,
    db_name_len: u32,
    version: i32,
) -> i32 {
    if db_name.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    // SAFETY: Caller guarantees `db_name` is valid for `db_name_len` bytes (or
    // NUL-terminated when `db_name_len == 0`) for the duration of this call.
    let name = match unsafe { read_db_name(db_name, db_name_len) } {
        Some(s) => s,
        None => return NS_ERROR_INVALID_ARG,
    };
    let key = format!("ws:meta:{}:{}", origin_hash, name);
    let value = version.to_string();
    let entry = LocalStoreEntry {
        origin_hash,
        key,
        value,
    };
    match db!().localstore().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Delete a WebSQL database and all its data.
///
/// # Safety
/// `db_name` must point to `db_name_len` valid UTF-8 bytes (or a valid
/// NUL-terminated UTF-8 string when `db_name_len == 0`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WebSQL_DeleteDatabase(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    db_name: *const c_char,
    db_name_len: u32,
) -> i32 {
    if db_name.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    // SAFETY: Caller guarantees `db_name` is valid for `db_name_len` bytes (or
    // NUL-terminated when `db_name_len == 0`) for the duration of this call.
    let name = match unsafe { read_db_name(db_name, db_name_len) } {
        Some(s) => s,
        None => return NS_ERROR_INVALID_ARG,
    };
    let key = format!("ws:meta:{}:{}", origin_hash, name);
    match db!().localstore().remove(origin_hash, &key) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// ApplicationCache Bridge (deprecated window.applicationCache API)
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Store an application cache manifest.
///
/// # Safety
/// `manifest_url` must point to `manifest_url_len` valid UTF-8 bytes.
/// `manifest_data` must point to `manifest_data_len` valid bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_AppCache_StoreManifest(
    origin_hi: u64, origin_lo: u64,
    manifest_url: *const u8, manifest_url_len: u32,
    manifest_data: *const u8, manifest_data_len: u32,
) -> i32 {
    if manifest_url.is_null() || manifest_data.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hi as u128) << 64) | (origin_lo as u128);
    // SAFETY: Caller guarantees `manifest_url` is readable for `manifest_url_len` bytes.
    let url_bytes = match unsafe { ffi::c_bytes(manifest_url, manifest_url_len as usize) } {
        Some(b) => b,
        None => return NS_ERROR_INVALID_ARG,
    };
    let url = match std::str::from_utf8(url_bytes) {
        Ok(s) => s.to_owned(),
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    // SAFETY: Caller guarantees `manifest_data` is readable for `manifest_data_len` bytes.
    let data = match unsafe { ffi::c_bytes(manifest_data, manifest_data_len as usize) } {
        Some(b) => b,
        None => return NS_ERROR_INVALID_ARG,
    };
    let encoded = {
        let mut s = String::with_capacity(data.len() * 4 / 3 + 4);
        encode_base64_into(data, &mut s);
        s
    };
    let key = format!("ac:manifest:{}", url);
    let entry = LocalStoreEntry { origin_hash, key, value: encoded };
    match db!().localstore().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Retrieve an application cache manifest.
///
/// On success copies the manifest data into `result_buf`.
///
/// # Safety
/// `manifest_url` must point to `manifest_url_len` valid UTF-8 bytes.
/// `result_buf` must have `result_buf_len` bytes of capacity.
/// `result_written` must be a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_AppCache_GetManifest(
    origin_hi: u64, origin_lo: u64,
    manifest_url: *const u8, manifest_url_len: u32,
    result_buf: *mut u8, result_buf_len: u32,
    result_written: *mut u32,
) -> i32 {
    if manifest_url.is_null() || result_buf.is_null() || result_written.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hi as u128) << 64) | (origin_lo as u128);
    // SAFETY: Caller guarantees `manifest_url` is readable for `manifest_url_len` bytes.
    let url_bytes = match unsafe { ffi::c_bytes(manifest_url, manifest_url_len as usize) } {
        Some(b) => b,
        None => return NS_ERROR_INVALID_ARG,
    };
    let url = match std::str::from_utf8(url_bytes) {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    let key = format!("ac:manifest:{}", url);
    match db!().localstore().get(origin_hash, &key) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => {
            // SAFETY: `result_buf` and `result_written` are verified non-null
            // and caller guarantees they are valid for writes.
            let _ = unsafe { ffi::write_out_bytes(&[], result_buf, result_buf_len as usize, result_written) };
            NS_ERROR_NOT_FOUND
        }
        Ok(Some(entry)) => {
            let decoded = match decode_base64(entry.value.as_bytes()) {
                Some(d) => d,
                None => return NS_ERROR_FAILURE,
            };
            let len = std::cmp::min(decoded.len(), result_buf_len as usize);
            // SAFETY: `result_buf` and `result_written` are verified non-null,
            // caller guarantees `result_buf_len` writable bytes and aligned `result_written`.
            if unsafe { ffi::write_out_bytes(&decoded[..len], result_buf, result_buf_len as usize, result_written) }.is_err() {
                return NS_ERROR_INVALID_ARG;
            }
            NS_OK
        }
    }
}

/// Store an application cache resource.
///
/// # Safety
/// `resource_url` must point to `resource_url_len` valid UTF-8 bytes.
/// `resource_data` must point to `resource_data_len` valid bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_AppCache_StoreResource(
    origin_hi: u64, origin_lo: u64,
    resource_url: *const u8, resource_url_len: u32,
    resource_data: *const u8, resource_data_len: u32,
) -> i32 {
    if resource_url.is_null() || resource_data.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hi as u128) << 64) | (origin_lo as u128);
    // SAFETY: Caller guarantees `resource_url` is readable for `resource_url_len` bytes.
    let url_bytes = match unsafe { ffi::c_bytes(resource_url, resource_url_len as usize) } {
        Some(b) => b,
        None => return NS_ERROR_INVALID_ARG,
    };
    let url = match std::str::from_utf8(url_bytes) {
        Ok(s) => s.to_owned(),
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    // SAFETY: Caller guarantees `resource_data` is readable for `resource_data_len` bytes.
    let data = match unsafe { ffi::c_bytes(resource_data, resource_data_len as usize) } {
        Some(b) => b,
        None => return NS_ERROR_INVALID_ARG,
    };
    let encoded = {
        let mut s = String::with_capacity(data.len() * 4 / 3 + 4);
        encode_base64_into(data, &mut s);
        s
    };
    let key = format!("ac:resource:{}", url);
    let entry = LocalStoreEntry { origin_hash, key, value: encoded };
    match db!().localstore().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Retrieve an application cache resource.
///
/// On success copies the resource data into `result_buf`.
///
/// # Safety
/// `resource_url` must point to `resource_url_len` valid UTF-8 bytes.
/// `result_buf` must have `result_buf_len` bytes of capacity.
/// `result_written` must be a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_AppCache_GetResource(
    origin_hi: u64, origin_lo: u64,
    resource_url: *const u8, resource_url_len: u32,
    result_buf: *mut u8, result_buf_len: u32,
    result_written: *mut u32,
) -> i32 {
    if resource_url.is_null() || result_buf.is_null() || result_written.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hi as u128) << 64) | (origin_lo as u128);
    // SAFETY: Caller guarantees `resource_url` is readable for `resource_url_len` bytes.
    let url_bytes = match unsafe { ffi::c_bytes(resource_url, resource_url_len as usize) } {
        Some(b) => b,
        None => return NS_ERROR_INVALID_ARG,
    };
    let url = match std::str::from_utf8(url_bytes) {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    let key = format!("ac:resource:{}", url);
    match db!().localstore().get(origin_hash, &key) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => {
            // SAFETY: `result_buf` and `result_written` are verified non-null
            // and caller guarantees they are valid for writes.
            let _ = unsafe { ffi::write_out_bytes(&[], result_buf, result_buf_len as usize, result_written) };
            NS_ERROR_NOT_FOUND
        }
        Ok(Some(entry)) => {
            let decoded = match decode_base64(entry.value.as_bytes()) {
                Some(d) => d,
                None => return NS_ERROR_FAILURE,
            };
            let len = std::cmp::min(decoded.len(), result_buf_len as usize);
            // SAFETY: `result_buf` and `result_written` are verified non-null,
            // caller guarantees `result_buf_len` writable bytes and aligned `result_written`.
            if unsafe { ffi::write_out_bytes(&decoded[..len], result_buf, result_buf_len as usize, result_written) }.is_err() {
                return NS_ERROR_INVALID_ARG;
            }
            NS_OK
        }
    }
}

/// Delete all application cache data for an origin.
///
/// # Safety
/// `origin_hi` and `origin_lo` must form a valid origin hash.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_AppCache_DeleteOrigin(
    origin_hi: u64, origin_lo: u64,
) -> i32 {
    let origin_hash = ((origin_hi as u128) << 64) | (origin_lo as u128);
    match db!().localstore().get_by_origin(origin_hash) {
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_AppCache_DeleteOrigin scan failed: {}", e);
            NS_ERROR_FAILURE
        },
        Ok(entries) => {
            let mut failed = false;
            for entry in entries {
                if entry.key.starts_with("ac:manifest:") || entry.key.starts_with("ac:resource:") {
                    if let Err(e) = db!().localstore().remove(origin_hash, &entry.key) {
                        eprintln!("[ZAWRA-RUST] Z_AppCache_DeleteOrigin remove failed for '{}': {}", entry.key, e);
                        failed = true;
                    }
                }
            }
            if failed { NS_ERROR_FAILURE } else { NS_OK }
        }
    }
}
