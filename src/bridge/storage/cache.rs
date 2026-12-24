use std::ffi::{c_char, CStr};

use browserdb::CacheEntry;

use crate::bridge::ffi;

use super::{
    GLOBAL_DB, NS_ERROR_FAILURE, NS_ERROR_INVALID_ARG, NS_ERROR_NOT_FOUND, NS_OK,
};

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// HTTP Cache (RFC 7234)
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Store a cache entry.
///
/// # Safety
/// `headers`, `etag` are NUL-terminated strings; `body_ptr` points to
/// `body_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cache_Put(
    url_hash_hi:  u64,
    url_hash_lo:  u64,
    headers:      *const c_char,
    etag:         *const c_char,
    last_mod:     u64,
    body_ptr:     *const u8,
    body_len:     usize,
) -> i32 {
    let url_hash = ((url_hash_hi as u128) << 64) | (url_hash_lo as u128);

    let headers_str = if headers.is_null() { String::new() } else {
        // SAFETY: `headers` is non-null and caller guarantees a valid NUL-terminated C string.
        unsafe { CStr::from_ptr(headers).to_string_lossy().into_owned() }
    };
    let etag_str = if etag.is_null() { String::new() } else {
        // SAFETY: `etag` is non-null and caller guarantees a valid NUL-terminated C string.
        unsafe { CStr::from_ptr(etag).to_string_lossy().into_owned() }
    };
    // SAFETY: Caller guarantees `body_ptr` is readable for `body_len` bytes when `body_len > 0`.
    let body = match unsafe { ffi::c_bytes(body_ptr, body_len) } {
        Some(slice) => slice.to_vec(),
        None => return NS_ERROR_INVALID_ARG,
    };

    let entry = CacheEntry {
        url_hash,
        headers: headers_str,
        body,
        etag: etag_str,
        last_modified: last_mod as u128,
    };

    match db!().cache().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Retrieve a cached response body.
///
/// On success writes a heap-allocated buffer pointer to `*out_ptr` and its
/// length to `*out_len`. Free with `Z_Free_Buffer`.
///
/// # Safety
/// `out_ptr` and `out_len` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cache_Get(
    url_hash_hi: u64,
    url_hash_lo: u64,
    out_ptr:     *mut *mut u8,
    out_len:     *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    // SAFETY: `out_ptr` and `out_len` are verified non-null and caller guarantees writable.
    unsafe {
        *out_ptr = std::ptr::null_mut();
        *out_len = 0;
    }
    let url_hash = ((url_hash_hi as u128) << 64) | (url_hash_lo as u128);
    match db!().cache().get(url_hash) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => NS_ERROR_NOT_FOUND,
        Ok(Some(entry)) => {
            // SAFETY: `out_ptr` and `out_len` are verified non-null and caller guarantees writable.
            match unsafe { ffi::export_boxed_slice(entry.body, out_ptr, out_len) } {
                Ok(()) => NS_OK,
                Err(code) => code,
            }
        }
    }
}

/// Check whether a URL is present in the cache (fast path — no body copy).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cache_Has(url_hash_hi: u64, url_hash_lo: u64) -> i32 {
    let url_hash = ((url_hash_hi as u128) << 64) | (url_hash_lo as u128);
    match db!().cache().get(url_hash) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => NS_ERROR_NOT_FOUND,
        Ok(Some(_)) => NS_OK,
    }
}


/// are serialized either as raw 8-bit bytes or as native-endian UTF-16 code
/// units, so both interpretations are probed. A false positive merely skips
/// caching one record.
fn contains_url_with_userinfo(data: &[u8]) -> bool {
    fn userinfo_end_units(count: usize, unit: impl Fn(usize) -> u16) -> bool {
        let mut offset = 0;
        while offset + 3 <= count {
            let mut separator = None;
            for i in offset..=count - 3 {
                if unit(i) == b':' as u16 && unit(i + 1) == b'/' as u16 && unit(i + 2) == b'/' as u16 {
                    separator = Some(i);
                    break;
                }
            }
            let Some(separator) = separator else { return false };
            let authority_start = separator + 3;
            let mut authority_end = count;
            for i in authority_start..count {
                let c = unit(i);
                if c == b'/' as u16 || c == b'?' as u16 || c == b'#' as u16 {
                    authority_end = i;
                    break;
                }
            }
            if (authority_start..authority_end).rev().any(|i| unit(i) == b'@' as u16) {
                return true;
            }
            offset = authority_start;
        }
        false
    }

    if userinfo_end_units(data.len(), |i| data[i] as u16) {
        return true;
    }
    if data.len() % 2 != 0 {
        return false;
    }
    userinfo_end_units(data.len() / 2, |i| u16::from_ne_bytes([data[2 * i], data[2 * i + 1]]))
}

/// Header slice of a network-cache record written by
/// `ZawraCacheBridge::storeRecord`:
/// `[f64 timestamp][u32 header_len][header][u32 body_len][body]`.
fn cache_record_header(data: &[u8]) -> Option<&[u8]> {
    if data.len() < 12 {
        return None;
    }
    let header_len = u32::from_ne_bytes(data[8..12].try_into().ok()?) as usize;
    if header_len > data.len() - 12 {
        return None;
    }
    Some(&data[12..12 + header_len])
}


// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// NetworkCache KV Store (via BinaryStore with 0xCA namespace)
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

const CACHE_NAMESPACE: u8 = 0xCA;

fn cache_key(hash: &[u8]) -> Vec<u8> {
    let mut key = Vec::with_capacity(1 + hash.len());
    key.push(CACHE_NAMESPACE);
    key.extend_from_slice(hash);
    key
}

/// Store a cache record by SHA1 hash.
///
/// # Safety
/// `hash_ptr`/`data_ptr` must point to `hash_len`/`data_len` valid bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_CacheStore_Store(
    hash_ptr: *const u8,
    hash_len: usize,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    if hash_ptr.is_null() || data_ptr.is_null() || hash_len != 20 {
        return NS_ERROR_INVALID_ARG;
    }
    // SAFETY: `hash_ptr` is verified non-null and `hash_len == 20`; caller guarantees readable bytes.
    let hash = match unsafe { ffi::c_bytes(hash_ptr, hash_len) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    // SAFETY: `data_ptr` is verified non-null and caller guarantees `data_len` readable bytes.
    let data = match unsafe { ffi::c_bytes(data_ptr, data_len) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    // The cached header embeds request/response URLs (redirect requests). A
    // URL with userinfo would persist credentials into binarystore.wal, so
    // refuse to store such a record: caching is best-effort and the checksum
    // inside the opaque record cannot be repaired after redaction. Only the
    // header is scanned so cached bodies stay cheap and false-positive free.
    let contains_credentials = match cache_record_header(data) {
        Some(header) => contains_url_with_userinfo(header),
        // Unknown layout: fail safe and scan the whole payload.
        None => contains_url_with_userinfo(data),
    };
    if contains_credentials {
        eprintln!(
            "[ZAWRA-RUST] CacheStore_Store: refusing to persist a record containing URL credentials ({} bytes)",
            data_len
        );
        return NS_OK;
    }
    let key = cache_key(hash);
    match db!().binarystore().put(key, data.to_vec()) {
        Ok(_) => NS_OK,
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_CacheStore_Store failed ({data_len} bytes): {e:?}");
            NS_ERROR_FAILURE
        }
    }
}

/// Check whether a cache record exists by SHA1 hash (`1` = present, `0` = absent, `< 0` = error).
///
/// # Safety
/// `hash_ptr` must point to `hash_len` (20) valid readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_CacheStore_Has(
    hash_ptr: *const u8,
    hash_len: usize,
) -> i32 {
    if hash_ptr.is_null() || hash_len != 20 {
        return NS_ERROR_INVALID_ARG;
    }
    // SAFETY: `hash_ptr` is verified non-null and `hash_len == 20`; caller guarantees readable bytes.
    let hash = match unsafe { ffi::c_bytes(hash_ptr, hash_len) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let key = cache_key(hash);
    match db!().binarystore().get(&key) {
        Ok(Some(_)) => 1,
        Ok(None) => 0,
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_CacheStore_Has failed: {e:?}");
            NS_ERROR_FAILURE
        }
    }
}

/// Retrieve a cache record by SHA1 hash.
///
/// On success writes a heap-allocated buffer to `*out_ptr`/`*out_len`.
/// Free with `Z_Free_Buffer`.
///
/// # Safety
/// `out_ptr`/`out_len` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_CacheStore_Retrieve(
    hash_ptr: *const u8,
    hash_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if hash_ptr.is_null() || out_ptr.is_null() || out_len.is_null() || hash_len != 20 {
        return NS_ERROR_INVALID_ARG;
    }
    // SAFETY: `hash_ptr` is verified non-null and `hash_len == 20`; caller guarantees readable bytes.
    let hash = match unsafe { ffi::c_bytes(hash_ptr, hash_len) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let key = cache_key(hash);
    match db!().binarystore().get(&key) {
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_CacheStore_Retrieve failed: {e:?}");
            NS_ERROR_FAILURE
        }
        Ok(None) => NS_ERROR_NOT_FOUND,
        Ok(Some(value)) => {
            // SAFETY: `out_ptr` and `out_len` are verified non-null and caller guarantees writable.
            match unsafe { ffi::export_boxed_slice(value, out_ptr, out_len) } {
                Ok(()) => NS_OK,
                Err(code) => code,
            }
        }
    }
}

/// Delete a cache record by SHA1 hash.
///
/// # Safety
/// `hash_ptr` must point to `hash_len` valid bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_CacheStore_Delete(
    hash_ptr: *const u8,
    hash_len: usize,
) -> i32 {
    if hash_ptr.is_null() || hash_len != 20 {
        return NS_ERROR_INVALID_ARG;
    }
    // SAFETY: `hash_ptr` is verified non-null and `hash_len == 20`; caller guarantees readable bytes.
    let hash = match unsafe { ffi::c_bytes(hash_ptr, hash_len) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let key = cache_key(hash);
    match db!().binarystore().delete(&key) {
        Ok(_) => NS_OK,
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_CacheStore_Delete failed: {e:?}");
            NS_ERROR_FAILURE
        }
    }
}

/// Clear all cache entries.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_CacheStore_Clear() -> i32 {
    let prefix = [CACHE_NAMESPACE];
    match db!().binarystore().scan_prefix(&prefix) {
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_CacheStore_Clear scan failed: {e:?}");
            NS_ERROR_FAILURE
        }
        Ok(entries) => {
            for (key, _) in &entries {
                if let Err(e) = db!().binarystore().delete(key) {
                    eprintln!("[ZAWRA-RUST] Z_CacheStore_Clear delete failed: {e:?}");
                }
            }
            NS_OK
        }
    }
}


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_contains_url_with_userinfo() {
        assert!(!contains_url_with_userinfo(b"https://example.com/"));
        assert!(!contains_url_with_userinfo(b"https://example.com/path@x"));
        assert!(contains_url_with_userinfo(b"\x00prefix http://user:pass@example.com/ \x00"));
        // Serialized 16-bit strings are native-endian UTF-16 code units.
        let utf16: Vec<u8> = "http://user:pass@example.com/"
            .encode_utf16()
            .flat_map(|unit| unit.to_ne_bytes())
            .collect();
        assert!(contains_url_with_userinfo(&utf16));
    }

    #[test]
    fn test_cache_record_header_layout() {
        let mut record = Vec::new();
        record.extend_from_slice(&1.5f64.to_ne_bytes());
        record.extend_from_slice(&4u32.to_ne_bytes());
        record.extend_from_slice(b"http://user@example.com/");
        record.extend_from_slice(&2u32.to_ne_bytes());
        record.extend_from_slice(b"ok");
        assert_eq!(cache_record_header(&record), Some(&b"http"[..]));
        assert_eq!(cache_record_header(&[0, 1, 2]), None);
    }
}
