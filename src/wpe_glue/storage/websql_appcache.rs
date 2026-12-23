use std::ffi::{c_char, CStr};

use browserdb::LocalStoreEntry;

use super::{
    decode_base64, encode_base64_into, GLOBAL_DB, NS_ERROR_FAILURE, NS_ERROR_INVALID_ARG,
    NS_ERROR_NOT_FOUND, NS_OK,
};

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// WebSQL BrowserDB bridge
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Open (or create) a WebSQL database via BrowserDB localstore.
///
/// Stores database metadata at key "ws:meta:<origin>:<db_name>".
///
/// # Safety
/// `db_name` must point to `db_name_len` valid UTF-8 bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WebSQL_Open(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    db_name: *const c_char,
    _db_name_len: u32,
    version: i32,
) -> i32 {
    if db_name.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    let name = match unsafe { CStr::from_ptr(db_name).to_str() } {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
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
    unsafe {
        std::ptr::copy_nonoverlapping(empty.as_ptr(), result_buf, len);
        *result_written = len as u32;
    }
    NS_OK
}

/// Get the stored version for a WebSQL database.
///
/// Returns the version as an i32, or -1 if not found.
///
/// # Safety
/// `db_name` must point to `db_name_len` valid UTF-8 bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WebSQL_GetVersion(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    db_name: *const c_char,
    _db_name_len: u32,
) -> i32 {
    if db_name.is_null() { return -1; }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    let name = match unsafe { CStr::from_ptr(db_name).to_str() } {
        Ok(s) => s,
        Err(_) => return -1,
    };
    let key = format!("ws:meta:{}:{}", origin_hash, name);
    match db!().localstore().get(origin_hash, &key) {
        Ok(Some(entry)) => {
            entry.value.parse::<i32>().unwrap_or(-1)
        }
        _ => -1,
    }
}

/// Set the version for a WebSQL database.
///
/// # Safety
/// `db_name` must point to `db_name_len` valid UTF-8 bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WebSQL_SetVersion(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    db_name: *const c_char,
    _db_name_len: u32,
    version: i32,
) -> i32 {
    if db_name.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    let name = match unsafe { CStr::from_ptr(db_name).to_str() } {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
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
/// `db_name` must point to `db_name_len` valid UTF-8 bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_WebSQL_DeleteDatabase(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    db_name: *const c_char,
    _db_name_len: u32,
) -> i32 {
    if db_name.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    let name = match unsafe { CStr::from_ptr(db_name).to_str() } {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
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
    let url = match std::str::from_utf8(unsafe { std::slice::from_raw_parts(manifest_url, manifest_url_len as usize) }) {
        Ok(s) => s.to_owned(),
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    let data = unsafe { std::slice::from_raw_parts(manifest_data, manifest_data_len as usize) };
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
    let url = match std::str::from_utf8(unsafe { std::slice::from_raw_parts(manifest_url, manifest_url_len as usize) }) {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    let key = format!("ac:manifest:{}", url);
    match db!().localstore().get(origin_hash, &key) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => {
            unsafe { *result_written = 0; }
            NS_ERROR_NOT_FOUND
        }
        Ok(Some(entry)) => {
            let decoded = match decode_base64(entry.value.as_bytes()) {
                Some(d) => d,
                None => return NS_ERROR_FAILURE,
            };
            let len = std::cmp::min(decoded.len(), result_buf_len as usize);
            unsafe {
                std::ptr::copy_nonoverlapping(decoded.as_ptr(), result_buf, len);
                *result_written = len as u32;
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
    let url = match std::str::from_utf8(unsafe { std::slice::from_raw_parts(resource_url, resource_url_len as usize) }) {
        Ok(s) => s.to_owned(),
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    let data = unsafe { std::slice::from_raw_parts(resource_data, resource_data_len as usize) };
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
    let url = match std::str::from_utf8(unsafe { std::slice::from_raw_parts(resource_url, resource_url_len as usize) }) {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    let key = format!("ac:resource:{}", url);
    match db!().localstore().get(origin_hash, &key) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => {
            unsafe { *result_written = 0; }
            NS_ERROR_NOT_FOUND
        }
        Ok(Some(entry)) => {
            let decoded = match decode_base64(entry.value.as_bytes()) {
                Some(d) => d,
                None => return NS_ERROR_FAILURE,
            };
            let len = std::cmp::min(decoded.len(), result_buf_len as usize);
            unsafe {
                std::ptr::copy_nonoverlapping(decoded.as_ptr(), result_buf, len);
                *result_written = len as u32;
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
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            for entry in entries {
                if entry.key.starts_with("ac:manifest:") || entry.key.starts_with("ac:resource:") {
                    let _ = db!().localstore().remove(origin_hash, &entry.key);
                }
            }
            NS_OK
        }
    }
}

