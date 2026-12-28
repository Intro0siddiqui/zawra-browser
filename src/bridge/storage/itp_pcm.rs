use browserdb::LocalStoreEntry;

use crate::bridge::ffi;

use super::{
    decode_base64, encode_base64_into, GLOBAL_DB, NS_ERROR_FAILURE, NS_ERROR_INVALID_ARG,
    NS_OK,
};

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// PCM (Private Click Measurement) Bridge
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Store unattributed PCM data.
///
/// # Safety
/// `data` must point to `data_len` valid bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PCM_StoreUnattributed(
    data: *const u8, data_len: u32,
) -> i32 {
    if data.is_null() { return NS_ERROR_INVALID_ARG; }
    // SAFETY: `data` is verified non-null and caller guarantees `data_len` readable bytes.
    let raw = match unsafe { ffi::c_bytes(data, data_len as usize) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let encoded = {
        let mut s = String::with_capacity(raw.len() * 4 / 3 + 4);
        encode_base64_into(raw, &mut s);
        s
    };
    let key = format!("pcm:unattributed:{}", encoded.len());
    let origin_hash: u128 = 0;
    let entry = LocalStoreEntry { origin_hash, key, value: encoded };
    match db!().localstore().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Retrieve all unattributed PCM data.
///
/// On success writes JSON data into `result_buf` and sets `result_written`.
///
/// # Safety
/// `result_buf` must have `result_buf_len` bytes of capacity.
/// `result_written` must be a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PCM_GetUnattributed(
    result_buf: *mut u8, result_buf_len: u32,
    result_written: *mut u32,
) -> i32 {
    if result_buf.is_null() || result_written.is_null() { return NS_ERROR_INVALID_ARG; }
    let _origin_hash: u128 = 0;
    match db!().localstore().query()
        .filter(|e| e.key.starts_with("pcm:unattributed:"))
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
                        items.push(format!("\"{}\"", s));
                    }
                }
            }
            let json = format!("[{}]", items.join(","));
            let bytes = json.as_bytes();
            let len = std::cmp::min(bytes.len(), result_buf_len as usize);
            // SAFETY: `result_buf` and `result_written` are verified non-null; caller guarantees capacity.
            if unsafe { ffi::write_out_bytes(&bytes[..len], result_buf, result_buf_len as usize, result_written) }.is_err() {
                return NS_ERROR_INVALID_ARG;
            }
            NS_OK
        }
    }
}

/// Store attributed PCM data.
///
/// # Safety
/// `data` must point to `data_len` valid bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PCM_StoreAttributed(
    data: *const u8, data_len: u32,
) -> i32 {
    if data.is_null() { return NS_ERROR_INVALID_ARG; }
    // SAFETY: `data` is verified non-null and caller guarantees `data_len` readable bytes.
    let raw = match unsafe { ffi::c_bytes(data, data_len as usize) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let encoded = {
        let mut s = String::with_capacity(raw.len() * 4 / 3 + 4);
        encode_base64_into(raw, &mut s);
        s
    };
    let key = format!("pcm:attributed:{}", encoded.len());
    let origin_hash: u128 = 0;
    let entry = LocalStoreEntry { origin_hash, key, value: encoded };
    match db!().localstore().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Retrieve all attributed PCM data.
///
/// On success writes JSON data into `result_buf` and sets `result_written`.
///
/// # Safety
/// `result_buf` must have `result_buf_len` bytes of capacity.
/// `result_written` must be a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PCM_GetAttributed(
    result_buf: *mut u8, result_buf_len: u32,
    result_written: *mut u32,
) -> i32 {
    if result_buf.is_null() || result_written.is_null() { return NS_ERROR_INVALID_ARG; }
    let _origin_hash: u128 = 0;
    match db!().localstore().query()
        .filter(|e| e.key.starts_with("pcm:attributed:"))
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
                        items.push(format!("\"{}\"", s));
                    }
                }
            }
            let json = format!("[{}]", items.join(","));
            let bytes = json.as_bytes();
            let len = std::cmp::min(bytes.len(), result_buf_len as usize);
            // SAFETY: `result_buf` and `result_written` are verified non-null; caller guarantees capacity.
            if unsafe { ffi::write_out_bytes(&bytes[..len], result_buf, result_buf_len as usize, result_written) }.is_err() {
                return NS_ERROR_INVALID_ARG;
            }
            NS_OK
        }
    }
}

/// Delete a specific PCM measurement by its composite ID.
///
/// # Safety
/// `id_hi` and `id_lo` must form a valid measurement identifier.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_PCM_DeleteMeasurement(
    id_hi: u64, id_lo: u64,
) -> i32 {
    let id_hash = ((id_hi as u128) << 64) | (id_lo as u128);
    let key_unattributed = format!("pcm:unattributed:{}", id_hash);
    let key_attributed = format!("pcm:attributed:{}", id_hash);
    let origin_hash: u128 = 0;
    let mut failed = false;
    if let Err(e) = db!().localstore().remove(origin_hash, &key_unattributed) {
        eprintln!("[ZAWRA-RUST] Z_PCM_DeleteMeasurement failed for '{}': {}", key_unattributed, e);
        failed = true;
    }
    if let Err(e) = db!().localstore().remove(origin_hash, &key_attributed) {
        eprintln!("[ZAWRA-RUST] Z_PCM_DeleteMeasurement failed for '{}': {}", key_attributed, e);
        failed = true;
    }
    if failed { NS_ERROR_FAILURE } else { NS_OK }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// ITP (Intelligent Tracking Prevention) Bridge
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Store ITP statistics for an origin.
///
/// # Safety
/// `data` must point to `data_len` valid bytes (JSON-encoded statistics).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_ITP_StoreStatistics(
    origin_hi: u64, origin_lo: u64,
    data: *const u8, data_len: u32,
) -> i32 {
    if data.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hi as u128) << 64) | (origin_lo as u128);
    // SAFETY: `data` is verified non-null and caller guarantees `data_len` readable bytes.
    let stats_data = match unsafe { ffi::c_bytes(data, data_len as usize) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let encoded = {
        let mut s = String::with_capacity(stats_data.len() * 4 / 3 + 4);
        encode_base64_into(stats_data, &mut s);
        s
    };
    let key = format!("itp:stats:{}", origin_hash);
    let entry = LocalStoreEntry { origin_hash, key, value: encoded };
    match db!().localstore().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Retrieve ITP statistics for an origin.
///
/// On success writes JSON data into `result_buf` and sets `result_written`.
///
/// # Safety
/// `result_buf` must have `result_buf_len` bytes of capacity.
/// `result_written` must be a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_ITP_GetStatistics(
    origin_hi: u64, origin_lo: u64,
    result_buf: *mut u8, result_buf_len: u32,
    result_written: *mut u32,
) -> i32 {
    if result_buf.is_null() || result_written.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hi as u128) << 64) | (origin_lo as u128);
    let key = format!("itp:stats:{}", origin_hash);
    match db!().localstore().get(origin_hash, &key) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => {
            let empty = b"[]";
            let len = std::cmp::min(empty.len(), result_buf_len as usize);
            // SAFETY: `result_buf` and `result_written` are verified non-null; caller guarantees capacity.
            if unsafe { ffi::write_out_bytes(&empty[..len], result_buf, result_buf_len as usize, result_written) }.is_err() {
                return NS_ERROR_INVALID_ARG;
            }
            NS_OK
        }
        Ok(Some(entry)) => {
            let decoded = match decode_base64(entry.value.as_bytes()) {
                Some(d) => d,
                None => return NS_ERROR_FAILURE,
            };
            let len = std::cmp::min(decoded.len(), result_buf_len as usize);
            // SAFETY: `result_buf` and `result_written` are verified non-null; caller guarantees capacity.
            if unsafe { ffi::write_out_bytes(&decoded[..len], result_buf, result_buf_len as usize, result_written) }.is_err() {
                return NS_ERROR_INVALID_ARG;
            }
            NS_OK
        }
    }
}

/// Delete ITP statistics for a specific origin.
///
/// # Safety
/// `origin_hi` and `origin_lo` must form a valid origin hash.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_ITP_DeleteStatistics(
    origin_hi: u64, origin_lo: u64,
) -> i32 {
    let origin_hash = ((origin_hi as u128) << 64) | (origin_lo as u128);
    let key = format!("itp:stats:{}", origin_hash);
    match db!().localstore().remove(origin_hash, &key) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Delete all ITP statistics for all origins.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_ITP_DeleteAll() -> i32 {
    eprintln!("[ZAWRA-RUST] Z_ITP_DeleteAll: clearing all ITP statistics");
    match db!().localstore().query()
        .filter(|e| e.key.starts_with("itp:stats:"))
        .execute() {
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_ITP_DeleteAll scan failed: {}", e);
            NS_ERROR_FAILURE
        }
        Ok(entries) => {
            let mut failed = false;
            for entry in &entries {
                if let Err(e) = db!().localstore().remove(entry.origin_hash, &entry.key) {
                    eprintln!("[ZAWRA-RUST] Z_ITP_DeleteAll remove failed for '{}': {}", entry.key, e);
                    failed = true;
                }
            }
            if failed { NS_ERROR_FAILURE } else { NS_OK }
        }
    }
}

/// Get all origins that have ITP statistics stored.
///
/// On success writes a JSON array of origin hashes as strings into `result_buf`.
///
/// # Safety
/// `result_buf` must have `result_buf_len` bytes of capacity.
/// `result_written` must be a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_ITP_GetAllOrigins(
    result_buf: *mut u8, result_buf_len: u32,
    result_written: *mut u32,
) -> i32 {
    if result_buf.is_null() || result_written.is_null() { return NS_ERROR_INVALID_ARG; }
    match db!().localstore().query()
        .filter(|e| e.key.starts_with("itp:stats:"))
        .execute() {
        Err(_) => {
            let empty = b"[]";
            let len = std::cmp::min(empty.len(), result_buf_len as usize);
            // SAFETY: `result_buf` and `result_written` are verified non-null; caller guarantees capacity.
            let _ = unsafe { ffi::write_out_bytes(&empty[..len], result_buf, result_buf_len as usize, result_written) };
            NS_ERROR_FAILURE
        }
        Ok(entries) => {
            let mut origins: Vec<u128> = entries.iter().map(|e| e.origin_hash).collect();
            origins.sort();
            origins.dedup();
            let json = format!("[{}]", origins.iter()
                .map(|h| format!("\"{}\"", h))
                .collect::<Vec<_>>()
                .join(","));
            let bytes = json.as_bytes();
            let len = std::cmp::min(bytes.len(), result_buf_len as usize);
            // SAFETY: `result_buf` and `result_written` are verified non-null; caller guarantees capacity.
            if unsafe { ffi::write_out_bytes(&bytes[..len], result_buf, result_buf_len as usize, result_written) }.is_err() {
                return NS_ERROR_INVALID_ARG;
            }
            NS_OK
        }
    }
}

