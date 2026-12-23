use std::ffi::c_char;

use browserdb::LocalStoreEntry;

use crate::wpe_glue::ffi;

use super::{GLOBAL_DB, NS_ERROR_FAILURE, NS_ERROR_INVALID_ARG, NS_ERROR_NOT_FOUND, NS_OK};

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// localStorage / sessionStorage
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Get all localStorage items for an origin.
///
/// Wire format (binary, length-prefixed — keys/values may contain '|', '\n', NUL):
///   u32le total_len, then entries of (u32le key_len, key, u32le value_len, value).
/// Entries that do not fit entirely are omitted.
///
/// # Safety
/// `out_buf` must be valid and `out_buf_len` must be its capacity.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_LocalStorage_GetAll(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    out_buf:        *mut c_char,
    out_buf_len:    usize,
) -> i32 {
    if out_buf.is_null() || out_buf_len < 4 { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hash_hi as u128) << 64) | origin_hash_lo as u128;
    match db!().localstore().get_by_origin(origin_hash) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            let capacity = out_buf_len - 4;
            let mut payload: Vec<u8> = Vec::new();
            for e in entries {
                let klen = e.key.len();
                let vlen = e.value.len();
                if payload.len() + 4 + klen + 4 + vlen > capacity {
                    break;
                }
                payload.extend_from_slice(&(klen as u32).to_le_bytes());
                payload.extend_from_slice(e.key.as_bytes());
                payload.extend_from_slice(&(vlen as u32).to_le_bytes());
                payload.extend_from_slice(e.value.as_bytes());
            }
            let total = payload.len() as u32;
            let mut frame = Vec::with_capacity(4 + payload.len());
            frame.extend_from_slice(&total.to_le_bytes());
            frame.extend_from_slice(&payload);
            // SAFETY: `out_buf` is verified non-null, `frame.len() <= out_buf_len`,
            // and caller guarantees `out_buf_len` writable bytes.
            if unsafe {
                ffi::write_out_bytes(&frame, out_buf as *mut u8, out_buf_len, std::ptr::null_mut())
            }
            .is_err()
            {
                return NS_ERROR_INVALID_ARG;
            }
            if out_buf_len > frame.len() {
                // SAFETY: `frame.len() < out_buf_len`, so `out_buf.add(frame.len())` is in bounds.
                unsafe {
                    *out_buf.add(frame.len()) = 0;
                }
            }
            NS_OK
        }
    }
}

/// Get all localStorage items for an origin (dynamically allocated).
///
/// Same wire format as `Z_LocalStorage_GetAll` —
///   u32le total_len, then entries of (u32le key_len, key, u32le value_len, value)
/// — but returned in a heap-allocated buffer via `*out_ptr`/`*out_len`
/// with no size cap, so origins larger than a fixed caller buffer are
/// not silently truncated. Free with `Z_Free_Buffer`.
///
/// # Safety
/// `out_ptr` and `out_len` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_LocalStorage_GetAll_Dynamic(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    out_ptr:        *mut *mut c_char,
    out_len:        *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() { return NS_ERROR_INVALID_ARG; }
    // SAFETY: `out_ptr` and `out_len` are verified non-null and caller guarantees writable.
    unsafe {
        *out_ptr = std::ptr::null_mut();
        *out_len = 0;
    }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    match db!().localstore().get_by_origin(origin_hash) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            let mut payload: Vec<u8> = Vec::new();
            for e in entries {
                payload.extend_from_slice(&(e.key.len() as u32).to_le_bytes());
                payload.extend_from_slice(e.key.as_bytes());
                payload.extend_from_slice(&(e.value.len() as u32).to_le_bytes());
                payload.extend_from_slice(e.value.as_bytes());
            }
            let total = payload.len() as u32;
            let mut buf: Vec<u8> = Vec::with_capacity(4 + payload.len());
            buf.extend_from_slice(&total.to_le_bytes());
            buf.extend_from_slice(&payload);
            // SAFETY: `out_ptr` and `out_len` are verified non-null and caller guarantees writable.
            match unsafe { ffi::export_boxed_slice(buf, out_ptr as *mut *mut u8, out_len) } {
                Ok(()) => NS_OK,
                Err(code) => code,
            }
        }
    }
}

/// Write a localStorage item.
///
/// Length-based (not NUL-terminated): keys/values may contain embedded
/// NUL (U+0000), which is valid UTF-8 and preserved by `from_utf8_lossy`.
///
/// # Safety
/// `key` must point to `key_len` bytes and `value` to `value_len` bytes
/// (a null pointer is allowed only when the corresponding length is 0).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_LocalStorage_Put(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    key:            *const c_char,
    key_len:        usize,
    value:          *const c_char,
    value_len:      usize,
) -> i32 {
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    // SAFETY: Caller guarantees `key` is readable for `key_len` bytes when `key_len > 0`.
    let key_bytes = match unsafe { ffi::c_bytes(key as *const u8, key_len) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    // SAFETY: Caller guarantees `value` is readable for `value_len` bytes when `value_len > 0`.
    let value_bytes = match unsafe { ffi::c_bytes(value as *const u8, value_len) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let key_str = String::from_utf8_lossy(key_bytes).into_owned();
    let value_str = String::from_utf8_lossy(value_bytes).into_owned();


    let entry = LocalStoreEntry {
        origin_hash,
        key:   key_str,
        value: value_str,
    };
    match db!().localstore().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Read a localStorage item, copying the value bytes into `out_buf`.
///
/// Length-based: the key is `key_len` bytes (may contain embedded NUL).
/// On success (`NS_OK`, including for a legitimately empty value) writes
/// the value bytes to `out_buf`, NUL-terminates after them when space
/// allows, and sets `*out_len_used` to the number of bytes written.
/// `NS_ERROR_NOT_FOUND` distinguishes a missing key from an empty value.
///
/// # Safety
/// `key` must point to `key_len` bytes (null only if `key_len == 0`);
/// `out_buf`/`out_len_used` must be valid; `out_buf_len` is its capacity.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_LocalStorage_Get(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    key:            *const c_char,
    key_len:        usize,
    out_buf:        *mut c_char,
    out_buf_len:    usize,
    out_len_used:   *mut usize,
) -> i32 {
    if (key_len > 0 && key.is_null()) || out_buf.is_null() || out_buf_len == 0 {
        return NS_ERROR_INVALID_ARG;
    }
    if !out_len_used.is_null() {
        // SAFETY: `out_len_used` is verified non-null and caller guarantees writable `usize`.
        unsafe { *out_len_used = 0 };
    }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    // SAFETY: Caller guarantees `key` is readable for `key_len` bytes when `key_len > 0`.
    let key_bytes = match unsafe { ffi::c_bytes(key as *const u8, key_len) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let key_str = String::from_utf8_lossy(key_bytes).into_owned();

    match db!().localstore().get(origin_hash, &key_str) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => NS_ERROR_NOT_FOUND,
        Ok(Some(entry)) => {
            let bytes = entry.value.as_bytes();
            let copy_len = bytes.len().min(out_buf_len - 1);
            // SAFETY: `out_buf` is non-null, `copy_len < out_buf_len`, and caller
            // guarantees `out_buf_len` writable bytes non-overlapping with `entry.value`.
            if unsafe {
                ffi::write_out_bytes(
                    &bytes[..copy_len],
                    out_buf as *mut u8,
                    out_buf_len,
                    std::ptr::null_mut(),
                )
            }
            .is_err()
            {
                return NS_ERROR_INVALID_ARG;
            }
            // SAFETY: `copy_len < out_buf_len` and non-null `out_len_used` is writable.
            unsafe {
                *out_buf.add(copy_len) = 0;
                if !out_len_used.is_null() {
                    *out_len_used = copy_len;
                }
            }
            NS_OK
        }
    }
}

/// Read a localStorage item into a heap-allocated buffer (no size cap).
///
/// Length-based: the key is `key_len` bytes (may contain embedded NUL).
/// On success (`NS_OK`, including for a legitimately empty value) sets
/// `*out_ptr`/`*out_len` to a heap-allocated buffer of the raw UTF-8 value
/// bytes (null/0 when empty). Free with `Z_Free_Buffer`.
/// `NS_ERROR_NOT_FOUND` distinguishes a missing key from an empty value.
///
/// # Safety
/// `key` must point to `key_len` bytes (null only if `key_len == 0`);
/// `out_ptr` and `out_len` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_LocalStorage_Get_Dynamic(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    key:            *const c_char,
    key_len:        usize,
    out_ptr:        *mut *mut c_char,
    out_len:        *mut usize,
) -> i32 {
    if (key_len > 0 && key.is_null()) || out_ptr.is_null() || out_len.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    // SAFETY: `out_ptr` and `out_len` are verified non-null and caller guarantees writable.
    unsafe {
        *out_ptr = std::ptr::null_mut();
        *out_len = 0;
    }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    // SAFETY: Caller guarantees `key` is readable for `key_len` bytes when `key_len > 0`.
    let key_bytes = match unsafe { ffi::c_bytes(key as *const u8, key_len) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let key_str = String::from_utf8_lossy(key_bytes).into_owned();

    match db!().localstore().get(origin_hash, &key_str) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => NS_ERROR_NOT_FOUND,
        Ok(Some(entry)) => {
            // SAFETY: `out_ptr` and `out_len` are verified non-null and caller guarantees writable.
            match unsafe {
                ffi::export_boxed_slice(entry.value.into_bytes(), out_ptr as *mut *mut u8, out_len)
            } {
                Ok(()) => NS_OK,
                Err(code) => code,
            }
        }
    }
}

/// Delete a localStorage item. Length-based key (may contain embedded NUL).
///
/// # Safety
/// `key` must point to `key_len` bytes (null only if `key_len == 0`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_LocalStorage_Delete(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    key:            *const c_char,
    key_len:        usize,
) -> i32 {
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    // SAFETY: Caller guarantees `key` is readable for `key_len` bytes when `key_len > 0`.
    let key_bytes = match unsafe { ffi::c_bytes(key as *const u8, key_len) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };
    let key_str = String::from_utf8_lossy(key_bytes).into_owned();

    match db!().localstore().remove(origin_hash, &key_str) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_LocalStorage_Clear(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
) -> i32 {
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);

    match db!().localstore().clear_origin(origin_hash) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

