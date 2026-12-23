use super::{GLOBAL_DB, NS_ERROR_FAILURE, NS_ERROR_INVALID_ARG, NS_ERROR_NOT_FOUND, NS_OK};

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Binary Key-Value Store (IndexedDB backing)
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Store a binary value by key.
///
/// # Safety
/// `key` and `value` point to `key_len`/`value_len` valid bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBStore_Put(
    key_ptr:    *const u8,
    key_len:    usize,
    value_ptr:  *const u8,
    value_len:  usize,
) -> i32 {
    if key_ptr.is_null() || value_ptr.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    let key = unsafe { std::slice::from_raw_parts(key_ptr, key_len) }.to_vec();
    let value = unsafe { std::slice::from_raw_parts(value_ptr, value_len) }.to_vec();
    match db!().binarystore().put(key, value) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Retrieve a binary value by key.
///
/// On success writes a heap-allocated buffer to `*out_ptr`/`*out_len`.
/// Free with `Z_Free_Buffer`.
///
/// # Safety
/// `out_ptr` and `out_len` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBStore_Get(
    key_ptr:    *const u8,
    key_len:    usize,
    out_ptr:    *mut *mut u8,
    out_len:    *mut usize,
) -> i32 {
    if key_ptr.is_null() || out_ptr.is_null() || out_len.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    let key = unsafe { std::slice::from_raw_parts(key_ptr, key_len) };
    match db!().binarystore().get(key) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => NS_ERROR_NOT_FOUND,
        Ok(Some(value)) => {
            let mut boxed = value.into_boxed_slice();
            unsafe {
                *out_len = boxed.len();
                *out_ptr = boxed.as_mut_ptr();
            }
            std::mem::forget(boxed);
            NS_OK
        }
    }
}

/// Delete a binary value by key.
///
/// # Safety
/// `key` points to `key_len` valid bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBStore_Delete(
    key_ptr:    *const u8,
    key_len:    usize,
) -> i32 {
    if key_ptr.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    let key = unsafe { std::slice::from_raw_parts(key_ptr, key_len) };
    match db!().binarystore().delete(key) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Scan all keys/values matching a prefix.
///
/// Serializes results as flat buffer:
///   [key_len:4][key...][value_len:4][value...]
/// repeated for each matching entry.
/// If output buffer overflows, returns NS_ERROR_FAILURE.
///
/// # Safety
/// `prefix` points to `prefix_len` bytes; `out_buf`/`out_buf_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBStore_ScanPrefix(
    prefix_ptr: *const u8,
    prefix_len: usize,
    out_buf:    *mut u8,
    out_buf_len: usize,
) -> i32 {
    if prefix_ptr.is_null() || out_buf.is_null() || out_buf_len == 0 {
        return NS_ERROR_INVALID_ARG;
    }
    let prefix = unsafe { std::slice::from_raw_parts(prefix_ptr, prefix_len) };
    match db!().binarystore().scan_prefix(prefix) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            let mut cursor: usize = 0;
            let buf = unsafe { std::slice::from_raw_parts_mut(out_buf, out_buf_len) };
            for (key, value) in &entries {
                let remaining = out_buf_len - cursor;
                let needed = 8 + key.len() + value.len(); // 4+4 for lengths
                if remaining < needed {
                    return NS_ERROR_FAILURE;
                }
                let key_len_32 = key.len() as u32;
                let val_len_32 = value.len() as u32;
                buf[cursor..cursor+4].copy_from_slice(&key_len_32.to_le_bytes());
                cursor += 4;
                buf[cursor..cursor+key.len()].copy_from_slice(key);
                cursor += key.len();
                buf[cursor..cursor+4].copy_from_slice(&val_len_32.to_le_bytes());
                cursor += 4;
                buf[cursor..cursor+value.len()].copy_from_slice(value);
                cursor += value.len();
            }
            NS_OK
        }
    }
}

/// Scan all keys/values matching a prefix, dynamically allocating the output buffer.
///
/// Serializes results as flat buffer:
///   [key_len:4][key...][value_len:4][value...]
/// repeated for each matching entry.
/// Free with `Z_Free_Buffer`.
///
/// # Safety
/// `prefix_ptr` points to `prefix_len` bytes; `out_ptr` and `out_len` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBStore_ScanPrefix_Dynamic(
    prefix_ptr: *const u8,
    prefix_len: usize,
    out_ptr:    *mut *mut u8,
    out_len:    *mut usize,
) -> i32 {
    if prefix_ptr.is_null() || out_ptr.is_null() || out_len.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    unsafe {
        *out_ptr = std::ptr::null_mut();
        *out_len = 0;
    }
    let prefix = unsafe { std::slice::from_raw_parts(prefix_ptr, prefix_len) };
    match db!().binarystore().scan_prefix(prefix) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            let total_size: usize = entries.iter().map(|(k, v)| 8 + k.len() + v.len()).sum();
            if total_size == 0 {
                return NS_OK;
            }
            let mut buf = Vec::with_capacity(total_size);
            for (key, value) in &entries {
                let key_len_32 = key.len() as u32;
                let val_len_32 = value.len() as u32;
                buf.extend_from_slice(&key_len_32.to_le_bytes());
                buf.extend_from_slice(key);
                buf.extend_from_slice(&val_len_32.to_le_bytes());
                buf.extend_from_slice(value);
            }
            let mut boxed = buf.into_boxed_slice();
            unsafe {
                *out_ptr = boxed.as_mut_ptr();
                *out_len = boxed.len();
            }
            std::mem::forget(boxed);
            NS_OK
        }
    }
}

/// List registered IndexedDB databases for a specific ClientOrigin.
///
/// Scans the exact binarystore prefix
/// `zawra_idb_registry:<topOrigin>|<clientOrigin>|` so only databases
/// belonging to the calling ClientOrigin are returned, and strips that
/// exact prefix so database names containing `|` are preserved intact.
/// Values are the database version as u64le (see `Z_IDBStore`).
/// Returns a heap-allocated buffer of repeated
/// `(u32le name_len, name, u64le version)` tuples via `*out_ptr`/`*out_len`
/// (null/0 when no databases are registered). Free with `Z_Free_Buffer`.
///
/// # Safety
/// `top_origin` and `client_origin` must point to valid byte slices of the
/// given lengths; `out_ptr` and `out_len` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDB_ListDatabases(
    top_origin: *const u8,
    top_origin_len: usize,
    client_origin: *const u8,
    client_origin_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    unsafe {
        *out_ptr = std::ptr::null_mut();
        *out_len = 0;
    }
    if top_origin.is_null() || top_origin_len == 0 || client_origin.is_null() || client_origin_len == 0 {
        return NS_ERROR_INVALID_ARG;
    }
    let top_slice = unsafe { std::slice::from_raw_parts(top_origin, top_origin_len) };
    let client_slice = unsafe { std::slice::from_raw_parts(client_origin, client_origin_len) };
    let base_prefix = b"zawra_idb_registry:";
    let mut prefix = Vec::with_capacity(base_prefix.len() + top_slice.len() + 1 + client_slice.len() + 1);
    prefix.extend_from_slice(base_prefix);
    prefix.extend_from_slice(top_slice);
    prefix.push(b'|');
    prefix.extend_from_slice(client_slice);
    prefix.push(b'|');

    match db!().binarystore().scan_prefix(&prefix) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            let mut buf: Vec<u8> = Vec::new();
            for (key, value) in &entries {
                let Some(name) = key.strip_prefix(prefix.as_slice()) else {
                    continue;
                };
                let version = if value.len() >= 8 {
                    u64::from_le_bytes(value[..8].try_into().unwrap())
                } else {
                    0
                };
                buf.extend_from_slice(&(name.len() as u32).to_le_bytes());
                buf.extend_from_slice(name);
                buf.extend_from_slice(&version.to_le_bytes());
            }
            if buf.is_empty() {
                return NS_OK;
            }
            let mut boxed = buf.into_boxed_slice();
            unsafe {
                *out_ptr = boxed.as_mut_ptr();
                *out_len = boxed.len();
            }
            std::mem::forget(boxed);
            NS_OK
        }
    }
}

/// Clear ALL entries in the binary store.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBStore_Clear() -> i32 {
    // Clear all entries by iterating and deleting each one
    match db!().binarystore().all_entries() {
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            for (key, _) in &entries {
                let _ = db!().binarystore().delete(key);
            }
            NS_OK
        }
    }
}

