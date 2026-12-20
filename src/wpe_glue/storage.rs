//! Zawra Storage Bypass — BrowserDB ↔ WPE Storage / WebsiteData Glue
//!
//! This module replaces WPE's SQLite-backed storage engines with BrowserDB.
//! It exposes a flat C-ABI that WPE's layer calls instead of its own
//! storage / WebsiteData SQLite bindings.
//!
//! ## Subsystems covered
//!
//! | WPE subsystem                 | BrowserDB backing           |
//! |-------------------------------|-----------------------------|
//! | IndexedDB blobs               | `LocalStoreTable`           |
//! | localStorage / sessionStorage | `LocalStoreTable`           |
//! | Cookies (state manager)       | `CookiesTable`              |
//! | HTTP Cache (RFC 7234)         | `CacheTable`                |
//! | Navigation history            | `HistoryTable`              |
//! | Browser settings              | `SettingsTable`             |

use std::borrow::Cow;
use std::ffi::{c_char, CStr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::OnceLock;

use browserdb::{
    BrowserDB, BookmarkEntry, CookieEntry, CacheEntry, HistoryEntry, LocalStoreEntry,
};

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Global BrowserDB singleton
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

static GLOBAL_DB: OnceLock<BrowserDB> = OnceLock::new();

/// True only if this process acquired the BrowserDB exclusive writer lock
/// via a successful `BrowserDB::open` (kind 3, kind 0, or
/// `Z_Storage_Init_Writer`). Never set by reader/unlocked opens
/// (`open_without_locking`, kind 1 / `Z_Storage_Init_Reader`), so a second
/// instance on the same profile cannot flush memtables over the owner's
/// WAL/SSTables.
static WRITER_OWNS_LOCK: AtomicBool = AtomicBool::new(false);

/// Ensures the flush-guard skip is logged only once per process.
static FLUSH_GUARD_LOGGED: AtomicBool = AtomicBool::new(false);

macro_rules! db {
    () => {
        match GLOBAL_DB.get() {
            Some(db) => db,
            None => return NS_ERROR_FAILURE,
        }
    };
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// nsresult constants (mirror WPE/XPCOM)
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

const NS_OK:              i32 = 0;
const NS_ERROR_FAILURE:   i32 = -2147467259i32;
const NS_ERROR_NOT_FOUND: i32 = -2147023878i32;
const NS_ERROR_INVALID_ARG: i32 = -2147024809i32;

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Statistics struct (C-ABI safe)
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// C-ABI layout for storage stats returned to WPE's quota reporter.
#[repr(C)]
pub struct ZawraStorageStats {
    pub total_entries:      u64,
    pub history_entries:    u64,
    pub cookie_entries:     u64,
    pub cache_entries:      u64,
    pub localstore_entries: u64,
    pub settings_entries:   u64,
    pub memory_usage_mb:    u64,
    pub disk_usage_mb:      u64,
}

fn hajr_trace_get_process_kind() -> u8 {
    if let Some(sym) = crate::zrt::dynlib_lookup_global("hajr_trace_get_process_kind") {
        let func: extern "C" fn() -> u8 = unsafe { std::mem::transmute(sym) };
        func()
    } else {
        0
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Initialisation
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Open (or create) the BrowserDB at `profile_path`.
///
/// In a multi-process browser architecture:
/// - NetworkProcess (kind 3) acquires the primary exclusive write lock.
/// - UIProcess (kind 1) opens shared read-only storage without lock contention.
/// - WebProcess (kind 2) and GPUProcess (kind 4) skip direct DB opens.
///
/// # Safety
/// `profile_path` must be a valid NUL-terminated UTF-8 path string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Storage_Init(profile_path: *const c_char) -> i32 {
    if profile_path.is_null() { return NS_ERROR_INVALID_ARG; }
    let path_str = match unsafe { CStr::from_ptr(profile_path).to_str() } {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
    };

    if GLOBAL_DB.get().is_some() {
        return NS_OK;
    }

    let process_kind = hajr_trace_get_process_kind();
    match process_kind {
        // WebProcess (2) and GPUProcess (4): Aux processes do not own local DB files
        2 | 4 => {
            NS_OK
        }
        // UIProcess (1): Open in read-only mode without lock contention
        1 => {
            eprintln!("[ZAWRA-RUST] Storage_Init (UIProcess / Reader): {}", path_str);
            match BrowserDB::open_without_locking(path_str) {
                Ok(db_instance) => {
                    let _ = GLOBAL_DB.set(db_instance);
                    NS_OK
                }
                Err(e) => {
                    eprintln!("[ZAWRA-RUST] Storage_Init (UIProcess) failed: {}", e);
                    NS_ERROR_FAILURE
                }
            }
        }
        // NetworkProcess (3): Primary writer holding the exclusive lock.
        // No unlocked fallback: a second writer on the same profile would
        // corrupt WAL/SSTables under concurrent memtable flushes. On lock
        // failure leave GLOBAL_DB unset (all FFI paths then return
        // NS_ERROR_FAILURE via `db!()`) and report failure; the
        // NetworkProcess caller ignores the return value.
        3 => {
            eprintln!("[ZAWRA-RUST] Storage_Init (NetworkProcess / Writer): {}", path_str);
            match BrowserDB::open(path_str) {
                Ok(db_instance) => {
                    if GLOBAL_DB.set(db_instance).is_ok() {
                        WRITER_OWNS_LOCK.store(true, Ordering::SeqCst);
                    }
                    NS_OK
                }
                Err(e) => {
                    eprintln!("[ZAWRA-RUST] Storage_Init (NetworkProcess) lock failed: {} — another instance owns this profile; storage writes disabled in this process (no unlocked fallback)", e);
                    NS_ERROR_FAILURE
                }
            }
        }
        // Standalone / test harnesses / CLI (0 or unspecified): writer path
        // must own the lock or fail — same no-fallback rule as kind 3.
        _ => {
            eprintln!("[ZAWRA-RUST] Storage_Init (Default): {}", path_str);
            match BrowserDB::open(path_str) {
                Ok(db_instance) => {
                    if GLOBAL_DB.set(db_instance).is_ok() {
                        WRITER_OWNS_LOCK.store(true, Ordering::SeqCst);
                    }
                    NS_OK
                }
                Err(e) => {
                    eprintln!("[ZAWRA-RUST] Storage_Init (Default) lock failed: {} — another process owns this profile; storage writes disabled in this process (no unlocked fallback)", e);
                    NS_ERROR_FAILURE
                }
            }
        }
    }
}

/// Explicit initialisation for writers (NetworkProcess).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Storage_Init_Writer(profile_path: *const c_char) -> i32 {
    if profile_path.is_null() { return NS_ERROR_INVALID_ARG; }
    let path_str = match unsafe { CStr::from_ptr(profile_path).to_str() } {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    if GLOBAL_DB.get().is_some() { return NS_OK; }
    match BrowserDB::open(path_str) {
        Ok(db_instance) => {
            if GLOBAL_DB.set(db_instance).is_ok() {
                WRITER_OWNS_LOCK.store(true, Ordering::SeqCst);
            }
            NS_OK
        }
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Storage_Init_Writer failed: {}", e);
            NS_ERROR_FAILURE
        }
    }
}

/// Explicit initialisation for readers (UIProcess).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Storage_Init_Reader(profile_path: *const c_char) -> i32 {
    if profile_path.is_null() { return NS_ERROR_INVALID_ARG; }
    let path_str = match unsafe { CStr::from_ptr(profile_path).to_str() } {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    if GLOBAL_DB.get().is_some() { return NS_OK; }
    match BrowserDB::open_without_locking(path_str) {
        Ok(db_instance) => {
            let _ = GLOBAL_DB.set(db_instance);
            NS_OK
        }
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Storage_Init_Reader failed: {}", e);
            NS_ERROR_FAILURE
        }
    }
}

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
        unsafe { CStr::from_ptr(headers).to_string_lossy().into_owned() }
    };
    let etag_str = if etag.is_null() { String::new() } else {
        unsafe { CStr::from_ptr(etag).to_string_lossy().into_owned() }
    };
    let body = unsafe { std::slice::from_raw_parts(body_ptr, body_len).to_vec() };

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
    unsafe {
        *out_ptr = std::ptr::null_mut();
        *out_len = 0;
    }
    let url_hash = ((url_hash_hi as u128) << 64) | (url_hash_lo as u128);
    match db!().cache().get(url_hash) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => NS_ERROR_NOT_FOUND,
        Ok(Some(entry)) => {
            let mut body = entry.body.into_boxed_slice();
            unsafe {
                *out_len = body.len();
                *out_ptr = body.as_mut_ptr();
            }
            std::mem::forget(body);
            NS_OK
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

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// IndexedDB / QuotaManager blob storage
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Store a structured-clone blob (IndexedDB PUT / QuotaManager write).
///
/// # Safety
/// `key` is NUL-terminated; `data_ptr` points to `data_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Storage_PutBlob(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    key:            *const c_char,
    data_ptr:       *const u8,
    data_len:       usize,
) -> i32 {
    if key.is_null() || data_ptr.is_null() { return NS_ERROR_INVALID_ARG; }

    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    let key_str = unsafe { CStr::from_ptr(key).to_string_lossy().into_owned() };
    let data = unsafe { std::slice::from_raw_parts(data_ptr, data_len) };

    // Encode the blob as base64 to fit in LocalStoreEntry.value
    let mut encoded = String::with_capacity(data_len * 4 / 3 + 4);
    encode_base64_into(data, &mut encoded);

    let entry = LocalStoreEntry { origin_hash, key: key_str, value: encoded };
    match db!().localstore().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Retrieve a structured-clone blob (IndexedDB GET).
///
/// On success writes a heap-allocated buffer to `*out_ptr`/`*out_len`.
/// Free with `Z_Free_Buffer`.
///
/// # Safety
/// `key`, `out_ptr`, `out_len` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Storage_GetBlob(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    key:            *const c_char,
    out_ptr:        *mut *mut u8,
    out_len:        *mut usize,
) -> i32 {
    if key.is_null() || out_ptr.is_null() || out_len.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    let key_str = unsafe { CStr::from_ptr(key).to_string_lossy().into_owned() };

    match db!().localstore().get(origin_hash, &key_str) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => NS_ERROR_NOT_FOUND,
        Ok(Some(entry)) => {
            let decoded = match decode_base64(entry.value.as_bytes()) {
                Some(d) => d,
                None => return NS_ERROR_FAILURE,
            };
            let mut boxed = decoded.into_boxed_slice();
            unsafe {
                *out_len = boxed.len();
                *out_ptr = boxed.as_mut_ptr();
            }
            std::mem::forget(boxed);
            NS_OK
        }
    }
}

/// Delete a structured-clone blob (IndexedDB DELETE).
///
/// # Safety
/// `key` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Storage_DeleteBlob(
    origin_hash_hi: u64,
    origin_hash_lo: u64,
    key:            *const c_char,
) -> i32 {
    if key.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    let key_str = unsafe { CStr::from_ptr(key).to_string_lossy().into_owned() };
    match db!().localstore().remove(origin_hash, &key_str) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Bookmarks Store
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Bookmark_Put(
    url_hash_hi: u64,
    url_hash_lo: u64,
    url:         *const c_char,
    title:       *const c_char,
    folder:      *const c_char,
) -> i32 {
    if url.is_null() || title.is_null() { return NS_ERROR_INVALID_ARG; }
    let url_hash = ((url_hash_hi as u128) << 64) | (url_hash_lo as u128);
    let url_str = unsafe { CStr::from_ptr(url).to_string_lossy().into_owned() };
    let title_str = unsafe { CStr::from_ptr(title).to_string_lossy().into_owned() };
    let folder_str = if folder.is_null() { String::new() } else {
        unsafe { CStr::from_ptr(folder).to_string_lossy().into_owned() }
    };
    eprintln!("[ZAWRA-RUST] Bookmark_Put: {} ({})", strip_url_userinfo(&url_str), title_str);
    let entry = BookmarkEntry {
        url_hash,
        url: url_str,
        title: title_str,
        folder: folder_str,
        created_at: std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_secs(),
    };
    match db!().bookmarks().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Bookmark_Delete(
    url_hash_hi: u64,
    url_hash_lo: u64,
) -> i32 {
    let url_hash = ((url_hash_hi as u128) << 64) | (url_hash_lo as u128);
    match db!().bookmarks().delete(url_hash) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Bookmark_GetAll(
    out_buf:        *mut c_char,
    out_buf_len:    usize,
) -> i32 {
    if out_buf.is_null() || out_buf_len == 0 { return NS_ERROR_INVALID_ARG; }
    match db!().bookmarks().get_all() {
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            let mut combined = String::new();
            for e in entries {
                combined.push_str(&format!("{}|{}|{}\n", e.url, e.title, e.folder));
            }
            let bytes = combined.as_bytes();
            let copy_len = bytes.len().min(out_buf_len - 1);
            unsafe {
                std::ptr::copy_nonoverlapping(bytes.as_ptr() as *const c_char, out_buf, copy_len);
                *out_buf.add(copy_len) = 0;
            }
            NS_OK
        }
    }
}

fn hash_url_fnv1a(url: &str) -> u128 {
    let mut hash: u128 = 0x6c62272e07bb014262b821756295c58d;
    for &byte in url.as_bytes() {
        hash ^= byte as u128;
        hash = hash.wrapping_mul(0x1000000000000000000013b);
    }
    hash
}

fn sanitize_tsv_field(input: &str) -> String {
    input
        .chars()
        .map(|c| match c {
            '\t' | '\r' | '\n' => ' ',
            _ => c,
        })
        .collect()
}

/// Add (or update) a bookmark in BrowserDB by URL and title.
///
/// # Safety
/// `url` must be a valid NUL-terminated UTF-8 string; `title` may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_Bookmark_Add(
    url: *const c_char,
    title: *const c_char,
) -> std::ffi::c_int {
    if url.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    let url_str = match unsafe { CStr::from_ptr(url).to_str() } {
        Ok(s) => s.trim(),
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    if url_str.is_empty()
        || url_str.starts_with("zawra://")
        || url_str.starts_with("about:")
    {
        return NS_ERROR_INVALID_ARG;
    }

    let title_str = if title.is_null() {
        String::new()
    } else {
        unsafe { CStr::from_ptr(title) }
            .to_string_lossy()
            .trim()
            .to_string()
    };
    let effective_title = if title_str.is_empty() {
        url_str.to_string()
    } else {
        title_str
    };

    let created_at = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();

    let entry = BookmarkEntry {
        url_hash: hash_url_fnv1a(url_str),
        url: url_str.to_string(),
        title: effective_title,
        folder: String::new(),
        created_at,
    };

    match db!().bookmarks().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Remove a bookmark from BrowserDB by URL.
///
/// # Safety
/// `url` must be a valid NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_Bookmark_Remove(url: *const c_char) -> std::ffi::c_int {
    if url.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    let url_str = match unsafe { CStr::from_ptr(url).to_str() } {
        Ok(s) => s.trim(),
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    if url_str.is_empty() {
        return NS_ERROR_INVALID_ARG;
    }

    match db!().bookmarks().delete(hash_url_fnv1a(url_str)) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Check whether `url` is bookmarked in BrowserDB.
/// Returns `1` if bookmarked, `0` otherwise.
///
/// # Safety
/// `url` must be a valid NUL-terminated UTF-8 string (null safely returns `0`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_Bookmark_IsBookmarked(url: *const c_char) -> std::ffi::c_int {
    if url.is_null() {
        return 0;
    }
    let url_str = match unsafe { CStr::from_ptr(url).to_str() } {
        Ok(s) => s.trim(),
        Err(_) => return 0,
    };
    if url_str.is_empty() {
        return 0;
    }
    let db = match GLOBAL_DB.get() {
        Some(db) => db,
        None => return 0,
    };
    let target_hash = hash_url_fnv1a(url_str);
    match db.bookmarks().get_all() {
        Ok(entries) => {
            if entries.iter().any(|e| e.url_hash == target_hash || e.url == url_str) {
                1
            } else {
                0
            }
        }
        Err(_) => 0,
    }
}

/// List all bookmarks as newline-delimited `url\ttitle\tcreated_at\n` UTF-8 bytes
/// in a heap-allocated buffer returned via `*out_buf` and `*out_len`.
/// Free with `Z_Free_Buffer(*out_buf, *out_len)` when `*out_len > 0`.
///
/// # Safety
/// `out_buf` and `out_len` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_Bookmark_List(
    out_buf: *mut *mut u8,
    out_len: *mut usize,
) -> std::ffi::c_int {
    if out_buf.is_null() || out_len.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    unsafe {
        *out_buf = std::ptr::null_mut();
        *out_len = 0;
    }
    let db = match GLOBAL_DB.get() {
        Some(db) => db,
        None => return NS_OK,
    };
    match db.bookmarks().get_all() {
        Err(_) => NS_ERROR_FAILURE,
        Ok(mut entries) => {
            entries.sort_by(|a, b| b.created_at.cmp(&a.created_at).then_with(|| a.url.cmp(&b.url)));
            let mut combined = String::new();
            for e in &entries {
                let safe_url = sanitize_tsv_field(&e.url);
                let safe_title = sanitize_tsv_field(&e.title);
                combined.push_str(&format!("{}\t{}\t{}\n", safe_url, safe_title, e.created_at));
            }
            if combined.is_empty() {
                return NS_OK;
            }
            let mut boxed = combined.into_bytes().into_boxed_slice();
            unsafe {
                *out_buf = boxed.as_mut_ptr();
                *out_len = boxed.len();
            }
            std::mem::forget(boxed);
            NS_OK
        }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Cookie Store
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Store a single cookie.
///
/// # Safety
/// `name`, `value`, `path`, and `domain` must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_Put(
    domain_hash_hi: u64,
    domain_hash_lo: u64,
    name:           *const c_char,
    value:          *const c_char,
    path:           *const c_char,
    domain:         *const c_char,
    expiry:         u64,
    flags:          u8,
) -> i32 {
    if name.is_null() || value.is_null() { return NS_ERROR_INVALID_ARG; }
    let domain_hash = ((domain_hash_hi as u128) << 64) | (domain_hash_lo as u128);
    let name_str  = unsafe { CStr::from_ptr(name).to_string_lossy().into_owned() };
    let value_str = unsafe { CStr::from_ptr(value).to_string_lossy().into_owned() };
    let path_str = if path.is_null() { String::new() } else {
        unsafe { CStr::from_ptr(path).to_string_lossy().into_owned() }
    };
    let domain_str = if domain.is_null() { String::new() } else {
        unsafe { CStr::from_ptr(domain).to_string_lossy().into_owned() }
    };
    let entry = CookieEntry {
        domain_hash,
        name: name_str,
        value: value_str,
        path: path_str,
        domain: domain_str,
        expiry,
        flags,
    };
    match db!().cookies().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Retrieve a cookie by domain hash and name.
///
/// On success copies the NUL-terminated value into `out_buf`.
///
/// # Safety
/// `name`, `out_buf` must be valid; `out_buf_len` must be its allocated capacity.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_Get(
    domain_hash_hi: u64,
    domain_hash_lo: u64,
    name:           *const c_char,
    out_buf:        *mut c_char,
    out_buf_len:    usize,
) -> i32 {
    if name.is_null() || out_buf.is_null() || out_buf_len == 0 {
        return NS_ERROR_INVALID_ARG;
    }
    let domain_hash = ((domain_hash_hi as u128) << 64) | (domain_hash_lo as u128);
    let name_str = match unsafe { CStr::from_ptr(name).to_str() } {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
    };

    match db!().cookies().get(domain_hash, &name_str) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => NS_ERROR_NOT_FOUND,
        Ok(Some(entry)) => {
            let bytes = entry.value.as_bytes();
            let copy_len = bytes.len().min(out_buf_len - 1);
            unsafe {
                std::ptr::copy_nonoverlapping(
                    bytes.as_ptr() as *const c_char,
                    out_buf,
                    copy_len,
                );
                *out_buf.add(copy_len) = 0;
            }
            NS_OK
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_GetForDomain(
    domain_hash_hi: u64,
    domain_hash_lo: u64,
    path:           *const c_char,
    out_buf:        *mut c_char,
    out_buf_len:    usize,
) -> i32 {
    if out_buf.is_null() || out_buf_len == 0 { return NS_ERROR_INVALID_ARG; }
    let domain_hash = ((domain_hash_hi as u128) << 64) | (domain_hash_lo as u128);
    let path_str = if path.is_null() { String::new() } else {
        unsafe { CStr::from_ptr(path).to_string_lossy().into_owned() }
    };
    match db!().cookies().get_by_domain(domain_hash) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            let filtered: Vec<&CookieEntry> = if path_str.is_empty() {
                entries.iter().collect()
            } else {
                entries.iter().filter(|e| {
                    e.path.is_empty() || e.path == "/" || path_str.starts_with(&e.path)
                }).collect()
            };
            if filtered.is_empty() { return NS_ERROR_NOT_FOUND; }
            let combined: String = filtered.iter()
                .map(|e| format!("{}={}", e.name, e.value))
                .collect::<Vec<_>>()
                .join("; ");
            let bytes = combined.as_bytes();
            let copy_len = bytes.len().min(out_buf_len - 1);
            unsafe {
                std::ptr::copy_nonoverlapping(bytes.as_ptr() as *const c_char, out_buf, copy_len);
                *out_buf.add(copy_len) = 0;
            }
            NS_OK
        }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
/// Delete all cookies for a domain.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_DeleteForDomain(
    domain_hash_hi: u64,
    domain_hash_lo: u64,
) -> i32 {
    let domain_hash = ((domain_hash_hi as u128) << 64) | (domain_hash_lo as u128);
    match db!().cookies().get_by_domain(domain_hash) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            for entry in entries {
                let _ = db!().cookies().delete(domain_hash, &entry.name);
            }
            NS_OK
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_Delete(
    domain_hash_hi: u64,
    domain_hash_lo: u64,
    name: *const c_char,
) -> i32 {
    if name.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    let domain_hash = ((domain_hash_hi as u128) << 64) | (domain_hash_lo as u128);
    let name_str = match unsafe { CStr::from_ptr(name) }.to_str() {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    match db!().cookies().delete(domain_hash, name_str) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_DeleteAll() -> i32 {
    match db!().cookies().get_all() {
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            for entry in &entries {
                let _ = db!().cookies().delete(entry.domain_hash, &entry.name);
            }
            NS_OK
        }
    }
}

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
            unsafe {
                let total = payload.len() as u32;
                std::ptr::copy_nonoverlapping(
                    total.to_le_bytes().as_ptr() as *const c_char,
                    out_buf,
                    4,
                );
                std::ptr::copy_nonoverlapping(
                    payload.as_ptr() as *const c_char,
                    out_buf.add(4),
                    payload.len(),
                );
                if out_buf_len > 4 + payload.len() {
                    *out_buf.add(4 + payload.len()) = 0;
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
            let mut boxed = buf.into_boxed_slice();
            unsafe {
                *out_len = boxed.len();
                *out_ptr = boxed.as_mut_ptr() as *mut c_char;
            }
            std::mem::forget(boxed);
            NS_OK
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
    if (key_len > 0 && key.is_null()) || (value_len > 0 && value.is_null()) {
        return NS_ERROR_INVALID_ARG;
    }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    let key_bytes: &[u8] = if key_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(key as *const u8, key_len) }
    };
    let value_bytes: &[u8] = if value_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(value as *const u8, value_len) }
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
        unsafe { *out_len_used = 0 };
    }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    let key_bytes: &[u8] = if key_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(key as *const u8, key_len) }
    };
    let key_str = String::from_utf8_lossy(key_bytes).into_owned();

    match db!().localstore().get(origin_hash, &key_str) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => NS_ERROR_NOT_FOUND,
        Ok(Some(entry)) => {
            let bytes = entry.value.as_bytes();
            let copy_len = bytes.len().min(out_buf_len - 1);
            unsafe {
                std::ptr::copy_nonoverlapping(
                    bytes.as_ptr() as *const c_char,
                    out_buf,
                    copy_len,
                );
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
    unsafe {
        *out_ptr = std::ptr::null_mut();
        *out_len = 0;
    }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    let key_bytes: &[u8] = if key_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(key as *const u8, key_len) }
    };
    let key_str = String::from_utf8_lossy(key_bytes).into_owned();

    match db!().localstore().get(origin_hash, &key_str) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(None) => NS_ERROR_NOT_FOUND,
        Ok(Some(entry)) => {
            let bytes = entry.value.into_bytes();
            if !bytes.is_empty() {
                let mut boxed = bytes.into_boxed_slice();
                unsafe {
                    *out_len = boxed.len();
                    *out_ptr = boxed.as_mut_ptr() as *mut c_char;
                }
                std::mem::forget(boxed);
            }
            NS_OK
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
    if key_len > 0 && key.is_null() { return NS_ERROR_INVALID_ARG; }
    let origin_hash = ((origin_hash_hi as u128) << 64) | (origin_hash_lo as u128);
    let key_bytes: &[u8] = if key_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(key as *const u8, key_len) }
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


// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// URL credential sanitisation
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Byte offset of the '@' terminating the RFC 3986 userinfo component of
/// `url`, or `None` when it has none.
///
/// The authority starts after the first "://" and ends at the first '/',
/// '?' or '#'. Per RFC 3986 the userinfo is everything before the *last*
/// '@' in that authority (`http://a@b@host/` drops `a@b`). Byte-oriented so
/// it is also safe to probe opaque binary buffers for embedded URLs.
fn userinfo_end(url: &[u8]) -> Option<usize> {
    let scheme_end = url.windows(3).position(|w| w == b"://")? + 3;
    let rest = &url[scheme_end..];
    let authority_len = rest
        .iter()
        .position(|&b| b == b'/' || b == b'?' || b == b'#')
        .unwrap_or(rest.len());
    let authority = &rest[..authority_len];
    authority.iter().rposition(|&b| b == b'@').map(|at| scheme_end + at)
}

/// Strip the RFC 3986 userinfo component (credentials) from `url`.
///
/// Returns `Cow::Borrowed(url)` unchanged (no allocation) when there is no
/// userinfo, and for non-URL strings without "://". Otherwise only the
/// userinfo and its '@' are dropped; the rest of the URL is preserved byte
/// for byte (no re-encoding or normalisation).
fn strip_url_userinfo(url: &str) -> Cow<'_, str> {
    match userinfo_end(url.as_bytes()) {
        None => Cow::Borrowed(url),
        Some(at) => {
            let scheme_end = url.find("://").expect("userinfo implies a scheme") + 3;
            let mut out = String::with_capacity(url.len() - (at + 1 - scheme_end));
            out.push_str(&url[..scheme_end]);
            out.push_str(&url[at + 1..]);
            Cow::Owned(out)
        }
    }
}

/// True when `data` contains any `scheme://userinfo@host` URL.
///
/// Opaque network-cache headers embed request/response URLs. WebKit strings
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
// Navigation History
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Increment the visit count for a history entry by `delta`.
///
/// # Safety
/// Caller must ensure hi/lo form a valid URL hash.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_History_Increment(
    url_hash_hi: u64,
    url_hash_lo: u64,
    delta:       i64,
) -> i32 {
    let url_hash = ((url_hash_hi as u128) << 64) | (url_hash_lo as u128);
    match db!().history().increment(url_hash, delta) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Record a navigation history entry.
///
/// # Safety
/// `url` and `title` must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_History_Put(
    url_hash_hi: u64,
    url_hash_lo: u64,
    url:         *const c_char,
    title:       *const c_char,
    timestamp:   u64,
) -> i32 {
    if url.is_null() { return NS_ERROR_INVALID_ARG; }
    let url_hash  = ((url_hash_hi as u128) << 64) | (url_hash_lo as u128);
    let raw_url   = unsafe { CStr::from_ptr(url).to_string_lossy() };
    let url_str   = strip_url_userinfo(&raw_url).into_owned();
    let title_str = if title.is_null() { String::new() } else {
        unsafe { CStr::from_ptr(title).to_string_lossy().into_owned() }
    };
    eprintln!("[ZAWRA-RUST] History_Put: {} -> {}", url_str, title_str);
    let entry = HistoryEntry {
        timestamp: timestamp as u128,
        url: url_str,
        url_hash,
        title: title_str,
        visit_count: 1,
    };
    match db!().history().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

const HISTORY_CHANNEL_CAPACITY: usize = 256;

enum HistoryMsg {
    Record(HistoryEntry),
    Flush(std::sync::mpsc::SyncSender<()>),
}

static HISTORY_TX: OnceLock<std::sync::mpsc::SyncSender<HistoryMsg>> = OnceLock::new();

fn get_history_tx() -> &'static std::sync::mpsc::SyncSender<HistoryMsg> {
    HISTORY_TX.get_or_init(|| {
        let (tx, rx) = std::sync::mpsc::sync_channel::<HistoryMsg>(HISTORY_CHANNEL_CAPACITY);
        let _ = std::thread::Builder::new()
            .name("zawra-history-writer".to_string())
            .spawn(move || {
                while let Ok(msg) = rx.recv() {
                    match msg {
                        HistoryMsg::Record(entry) => {
                            if let Some(db) = GLOBAL_DB.get() {
                                match db.history().insert(&entry) {
                                    Ok(_) => {
                                        eprintln!(
                                            "[ZAWRA-HISTORY] Recorded visit: {} - {}",
                                            strip_url_userinfo(&entry.url), entry.title
                                        );
                                    }
                                    Err(e) => {
                                        eprintln!(
                                            "[ZAWRA-HISTORY] Failed to record visit {}: {}",
                                            strip_url_userinfo(&entry.url), e
                                        );
                                    }
                                }
                            } else {
                                eprintln!(
                                    "[ZAWRA-HISTORY] Global DB not initialized, ignoring visit: {}",
                                    strip_url_userinfo(&entry.url)
                                );
                            }
                        }
                        HistoryMsg::Flush(ack) => {
                            let _ = ack.send(());
                        }
                    }
                }
            });
        tx
    })
}

fn flush_history_worker() {
    if let Some(tx) = HISTORY_TX.get() {
        let (ack_tx, ack_rx) = std::sync::mpsc::sync_channel(1);
        if tx.send(HistoryMsg::Flush(ack_tx)).is_ok() {
            let _ = ack_rx.recv();
        }
    }
}

/// Record a navigation history entry directly with URL and title.
///
/// Offloads BrowserDB writes to a bounded background worker thread via `try_send`
/// so the UI thread never blocks during compaction or WAL flushes.
///
/// # Safety
/// `url` and `title` must be valid NUL-terminated strings (or title can be null).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_History_Record(
    url: *const c_char,
    title: *const c_char,
) -> i32 {
    if url.is_null() {
        return NS_OK;
    }
    let raw_url = match unsafe { CStr::from_ptr(url).to_str() } {
        Ok(s) => s.trim(),
        Err(_) => return NS_OK,
    };
    // Never let URL credentials reach BrowserDB (history WAL) or stderr.
    let url_str = strip_url_userinfo(raw_url);
    if url_str.is_empty()
        || url_str.starts_with("zawra://")
        || url_str.starts_with("about:")
    {
        return NS_OK;
    }

    let title_str = if title.is_null() {
        String::new()
    } else {
        unsafe { CStr::from_ptr(title) }.to_string_lossy().trim().to_string()
    };
    let effective_title = if title_str.is_empty() {
        url_str.to_string()
    } else {
        title_str
    };

    let mut hash: u128 = 0x6c62272e07bb014262b821756295c58d;
    for &byte in url_str.as_bytes() {
        hash ^= byte as u128;
        hash = hash.wrapping_mul(0x1000000000000000000013b);
    }

    let timestamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();

    let entry = HistoryEntry {
        timestamp: timestamp as u128,
        url: url_str.to_string(),
        url_hash: hash,
        title: effective_title,
        visit_count: 1,
    };

    match get_history_tx().try_send(HistoryMsg::Record(entry)) {
        Ok(()) => NS_OK,
        Err(std::sync::mpsc::TrySendError::Full(_)) => {
            eprintln!(
                "[ZAWRA-HISTORY] History queue full (cap {}), dropping visit: {}",
                HISTORY_CHANNEL_CAPACITY, url_str
            );
            NS_OK
        }
        Err(std::sync::mpsc::TrySendError::Disconnected(_)) => {
            eprintln!(
                "[ZAWRA-HISTORY] History worker disconnected, dropping visit: {}",
                url_str
            );
            NS_ERROR_FAILURE
        }
    }
}

/// Clear all browsing history in BrowserDB.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_History_Clear() -> i32 {
    flush_history_worker();
    if let Some(db) = GLOBAL_DB.get() {
        let _ = db.history().delete_since(0);
    }
    NS_OK
}

/// Clear browsing history from the last 1 hour (3600 seconds) in BrowserDB.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_History_Clear_Last_Hour() -> i32 {
    flush_history_worker();
    if let Some(db) = GLOBAL_DB.get() {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        let cutoff = now.saturating_sub(3600) as u128;
        let _ = db.history().delete_since(cutoff);
    }
    NS_OK
}

/// Delete a single URL from BrowserDB browsing history.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_History_Delete_Url(url: *const c_char) -> i32 {
    if url.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    let url_str = unsafe { CStr::from_ptr(url) }.to_string_lossy();
    flush_history_worker();
    if let Some(db) = GLOBAL_DB.get() {
        let deleted = db.history().delete_url(&url_str).unwrap_or(0);
        // 4-byte UTF-8 sequences at byte 253 in Zawra_GetRecentHistoryEntries
        // truncate url_end to 253 bytes, so trigger the fallback at >= 253.
        if deleted == 0 && url_str.len() >= 253 {
            let _ = db.history().wipe_domain(&url_str);
        }
    }
    NS_OK
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ZawraHistoryEntry {
    pub title: [u8; 128],
    pub title_len: u32,
    pub url: [u8; 256],
    pub url_len: u32,
    pub visit_time: u64,
}

const _: () = assert!(std::mem::size_of::<ZawraHistoryEntry>() == 400);

/// Query BrowserDB's history table and return recent visits as a flat C struct array.
///
/// # Safety
/// `entries_out` must point to valid memory for at least `max_count` `ZawraHistoryEntry` items.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_GetRecentHistoryEntries(
    entries_out: *mut ZawraHistoryEntry,
    max_count: u32,
) -> u32 {
    if entries_out.is_null() || max_count == 0 {
        return 0;
    }

    let entries = if let Some(db) = GLOBAL_DB.get() {
        match db.history().hot_search("", max_count as usize) {
            Ok(e) => e,
            Err(_) => Vec::new(),
        }
    } else {
        Vec::new()
    };

    let count = entries.len().min(max_count as usize);
    for (i, entry) in entries.iter().take(count).enumerate() {
        let mut h_entry = ZawraHistoryEntry {
            title: [0u8; 128],
            title_len: 0,
            url: [0u8; 256],
            url_len: 0,
            visit_time: entry.timestamp as u64,
        };

        // Truncate title safely on UTF-8 char boundary up to 128 bytes
        let title_bytes = entry.title.as_bytes();
        let mut title_end = title_bytes.len().min(128);
        while title_end > 0 && !entry.title.is_char_boundary(title_end) {
            title_end -= 1;
        }
        h_entry.title[..title_end].copy_from_slice(&title_bytes[..title_end]);
        h_entry.title_len = title_end as u32;

        // Truncate url safely on UTF-8 char boundary up to 256 bytes
        let url_bytes = entry.url.as_bytes();
        let mut url_end = url_bytes.len().min(256);
        while url_end > 0 && !entry.url.is_char_boundary(url_end) {
            url_end -= 1;
        }
        h_entry.url[..url_end].copy_from_slice(&url_bytes[..url_end]);
        h_entry.url_len = url_end as u32;

        unsafe {
            *entries_out.add(i) = h_entry;
        }
    }

    count as u32
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Quota Reporter
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Fill `*stats` with current database statistics.
///
/// # Safety
/// `stats` must be a valid non-null pointer to a `ZawraStorageStats`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Storage_Stats(stats: *mut ZawraStorageStats) -> i32 {
    if stats.is_null() { return NS_ERROR_INVALID_ARG; }
    match db!().stats() {
        Err(_) => NS_ERROR_FAILURE,
        Ok(s) => {
            unsafe {
                (*stats) = ZawraStorageStats {
                    total_entries:      s.total_entries,
                    history_entries:    s.history_entries,
                    cookie_entries:     s.cookie_entries,
                    cache_entries:      s.cache_entries,
                    localstore_entries: s.localstore_entries,
                    settings_entries:   s.settings_entries,
                    memory_usage_mb:    s.memory_usage_mb,
                    disk_usage_mb:      s.disk_usage_mb,
                };
            }
            NS_OK
        }
    }
}

/// Wipe ALL storage (panic-mode / "clear site data").
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Storage_Wipe() -> i32 {
    match db!().wipe() {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Flush all pending BrowserDB memtable writes to disk across all tables.
///
/// Belt-and-braces guard: only the process that acquired the exclusive
/// writer lock (`BrowserDB::open` success) may flush. Reader/unlocked
/// opens and processes that failed to acquire the lock are a no-op
/// (logged once) returning `NS_OK`, so a second instance on the same
/// profile cannot flush over the owner's WAL/SSTables on exit.
#[unsafe(no_mangle)]
pub extern "C" fn Z_Storage_Flush() -> i32 {
    if !WRITER_OWNS_LOCK.load(Ordering::SeqCst) {
        if !FLUSH_GUARD_LOGGED.swap(true, Ordering::SeqCst) {
            eprintln!("[ZAWRA-RUST] Storage_Flush skipped: this process does not own the BrowserDB writer lock (reader/unlocked/no DB); flush is a no-op");
        }
        return NS_OK;
    }
    let db = match GLOBAL_DB.get() {
        Some(db) => db,
        None => return NS_OK,
    };
    match db.flush() {
        Ok(_) => NS_OK,
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Storage_Flush error: {}", e);
            NS_ERROR_FAILURE
        }
    }
}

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

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Hashing utility
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Hash_String(
    input: *const c_char,
    out_hi: *mut u64,
    out_lo: *mut u64,
) {
    if input.is_null() || out_hi.is_null() || out_lo.is_null() { return; }
    let s = unsafe { CStr::from_ptr(input).to_bytes() };
    let mut hash: u128 = 0x6c62272e07bb014262b821756295c58d;
    for &b in s {
        hash ^= b as u128;
        hash = hash.wrapping_mul(0x1000000000000000000013b);
    }
    unsafe {
        *out_hi = (hash >> 64) as u64;
        *out_lo = hash as u64;
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Memory management
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Free a buffer previously returned by `Zawra_Cache_Get` or
/// `Zawra_Storage_GetBlob`.
///
/// # Safety
/// `ptr` and `len` must match a previously returned buffer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Free_Buffer(ptr: *mut u8, len: usize) {
    if !ptr.is_null() && len > 0 {
        unsafe {
            let _ = Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len));
        }
    }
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
    let hash = unsafe { std::slice::from_raw_parts(hash_ptr, hash_len) };
    let data = unsafe { std::slice::from_raw_parts(data_ptr, data_len) };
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
        Err(_) => NS_ERROR_FAILURE,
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
    let hash = unsafe { std::slice::from_raw_parts(hash_ptr, hash_len) };
    let key = cache_key(hash);
    match db!().binarystore().get(&key) {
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
    let hash = unsafe { std::slice::from_raw_parts(hash_ptr, hash_len) };
    let key = cache_key(hash);
    match db!().binarystore().delete(&key) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Clear all cache entries.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_CacheStore_Clear() -> i32 {
    let prefix = [CACHE_NAMESPACE];
    match db!().binarystore().scan_prefix(&prefix) {
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            for (key, _) in &entries {
                let _ = db!().binarystore().delete(key);
            }
            NS_OK
        }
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
    let raw = unsafe { std::slice::from_raw_parts(data, data_len as usize) };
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
            unsafe {
                std::ptr::copy_nonoverlapping(empty.as_ptr(), result_buf, len);
                *result_written = len as u32;
            }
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
            unsafe {
                std::ptr::copy_nonoverlapping(bytes.as_ptr(), result_buf, len);
                *result_written = len as u32;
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
    let raw = unsafe { std::slice::from_raw_parts(data, data_len as usize) };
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
            unsafe {
                std::ptr::copy_nonoverlapping(empty.as_ptr(), result_buf, len);
                *result_written = len as u32;
            }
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
            unsafe {
                std::ptr::copy_nonoverlapping(bytes.as_ptr(), result_buf, len);
                *result_written = len as u32;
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
    let _ = db!().localstore().remove(origin_hash, &key_unattributed);
    let _ = db!().localstore().remove(origin_hash, &key_attributed);
    NS_OK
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
    let stats_data = unsafe { std::slice::from_raw_parts(data, data_len as usize) };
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
            unsafe {
                std::ptr::copy_nonoverlapping(empty.as_ptr(), result_buf, len);
                *result_written = len as u32;
            }
            NS_OK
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
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            for entry in &entries {
                let _ = db!().localstore().remove(entry.origin_hash, &entry.key);
            }
            NS_OK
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
            unsafe {
                std::ptr::copy_nonoverlapping(empty.as_ptr(), result_buf, len);
                *result_written = len as u32;
            }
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
            unsafe {
                std::ptr::copy_nonoverlapping(bytes.as_ptr(), result_buf, len);
                *result_written = len as u32;
            }
            NS_OK
        }
    }
}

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
    let endpoint_data = unsafe { std::slice::from_raw_parts(endpoint, endpoint_len as usize) };
    let p256dh_data = unsafe { std::slice::from_raw_parts(p256dh, p256dh_len as usize) };
    let auth_data = unsafe { std::slice::from_raw_parts(auth, auth_len as usize) };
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
            unsafe {
                *result_written = 0;
            }
            NS_OK
        }
        Ok(Some(entry)) => {
            let bytes = entry.value.as_bytes();
            let len = std::cmp::min(bytes.len(), result_buf_len as usize);
            unsafe {
                std::ptr::copy_nonoverlapping(bytes.as_ptr(), result_buf, len);
                *result_written = len as u32;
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
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            for entry in &entries {
                let _ = db!().localstore().remove(entry.origin_hash, &entry.key);
            }
            NS_OK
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
    let scope_data = unsafe { std::slice::from_raw_parts(scope, scope_len as usize) };
    let reg_data = unsafe { std::slice::from_raw_parts(data, data_len as usize) };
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
    let scope_data = unsafe { std::slice::from_raw_parts(scope, scope_len as usize) };
    let scope_str = match std::str::from_utf8(scope_data) {
        Ok(s) => s,
        Err(_) => return NS_ERROR_INVALID_ARG,
    };
    let origin_hash: u128 = 0;
    let key = format!("swreg:{}", scope_str);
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
            if decoded.len() > result_buf_len as usize {
                unsafe { *result_written = 0; }
                return NS_ERROR_FAILURE;
            }
            let len = decoded.len();
            unsafe {
                std::ptr::copy_nonoverlapping(decoded.as_ptr(), result_buf, len);
                *result_written = len as u32;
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
    let scope_data = unsafe { std::slice::from_raw_parts(scope, scope_len as usize) };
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
            unsafe {
                std::ptr::copy_nonoverlapping(empty.as_ptr(), result_buf, len);
                *result_written = len as u32;
            }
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
                unsafe { *result_written = 0; }
                return NS_ERROR_FAILURE;
            }
            let len = bytes.len();
            unsafe {
                std::ptr::copy_nonoverlapping(bytes.as_ptr(), result_buf, len);
                *result_written = len as u32;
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
            let bytes = json.into_bytes();
            let mut boxed = bytes.into_boxed_slice();
            unsafe {
                *out_len = boxed.len();
                *out_ptr = boxed.as_mut_ptr();
            }
            std::mem::forget(boxed);
            NS_OK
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
        Err(_) => NS_ERROR_FAILURE,
        Ok(entries) => {
            for entry in &entries {
                let _ = db!().localstore().remove(entry.origin_hash, &entry.key);
            }
            NS_OK
        }
    }
}


// Internal: minimal base64 (no external dependency)
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

const BASE64_CHARS: &[u8] =
    b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

fn encode_base64_into(data: &[u8], out: &mut String) {
    for chunk in data.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let c = (b0 << 16) | (b1 << 8) | b2;
        out.push(BASE64_CHARS[((c >> 18) & 63) as usize] as char);
        out.push(BASE64_CHARS[((c >> 12) & 63) as usize] as char);
        out.push(if chunk.len() > 1 { BASE64_CHARS[((c >> 6) & 63) as usize] as char } else { '=' });
        out.push(if chunk.len() > 2 { BASE64_CHARS[(c & 63) as usize] as char } else { '=' });
    }
}

fn decode_base64(data: &[u8]) -> Option<Vec<u8>> {
    fn v(c: u8) -> Option<u32> {
        match c {
            b'A'..=b'Z' => Some((c - b'A') as u32),
            b'a'..=b'z' => Some((c - b'a' + 26) as u32),
            b'0'..=b'9' => Some((c - b'0' + 52) as u32),
            b'+' => Some(62),
            b'/' => Some(63),
            b'=' => Some(0),
            _ => None,
        }
    }
    if data.len() % 4 != 0 { return None; }
    let mut out = Vec::with_capacity(data.len() * 3 / 4);
    for chunk in data.chunks(4) {
        let a = v(chunk[0])? ; let b = v(chunk[1])?;
        let c = v(chunk[2])? ; let d = v(chunk[3])?;
        let w = (a << 18) | (b << 12) | (c << 6) | d;
        out.push(((w >> 16) & 0xff) as u8);
        if chunk[2] != b'=' { out.push(((w >> 8) & 0xff) as u8); }
        if chunk[3] != b'=' { out.push((w & 0xff) as u8); }
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn test_zawra_history_record_and_query() {
        let temp_dir = std::env::temp_dir().join(format!("zawra_hist_test_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&temp_dir);
        let path_c = CString::new(temp_dir.to_str().unwrap()).unwrap();
        unsafe {
            let init_res = Z_Storage_Init(path_c.as_ptr());
            assert_eq!(init_res, NS_OK);

            // Record ignore for internal / empty
            let internal_url = CString::new("zawra://history").unwrap();
            let internal_title = CString::new("History").unwrap();
            assert_eq!(Zawra_History_Record(internal_url.as_ptr(), internal_title.as_ptr()), NS_OK);

            let about_url = CString::new("about:blank").unwrap();
            assert_eq!(Zawra_History_Record(about_url.as_ptr(), std::ptr::null()), NS_OK);

            // Record real visits
            let url1 = CString::new("https://rust-lang.org").unwrap();
            let title1 = CString::new("Rust Programming Language").unwrap();
            assert_eq!(Zawra_History_Record(url1.as_ptr(), title1.as_ptr()), NS_OK);

            let url2 = CString::new("https://ziglang.org").unwrap();
            let title2 = CString::new("Zig Programming Language").unwrap();
            assert_eq!(Zawra_History_Record(url2.as_ptr(), title2.as_ptr()), NS_OK);

            // Wait for background history worker to drain before querying
            flush_history_worker();

            // Query recent history entries
            let mut entries: [ZawraHistoryEntry; 16] = [ZawraHistoryEntry {
                title: [0u8; 128],
                title_len: 0,
                url: [0u8; 256],
                url_len: 0,
                visit_time: 0,
            }; 16];

            let count = Zawra_GetRecentHistoryEntries(entries.as_mut_ptr(), 16);
            assert!(count >= 2);

            // Selective delete of url1 only
            assert_eq!(Zawra_History_Delete_Url(url1.as_ptr()), NS_OK);
            let count_after_sel = Zawra_GetRecentHistoryEntries(entries.as_mut_ptr(), 16);
            assert_eq!(count_after_sel, 1);

            // Clear last 1 hour (removes url2 just inserted)
            assert_eq!(Zawra_History_Clear_Last_Hour(), NS_OK);
            let count_after_1h = Zawra_GetRecentHistoryEntries(entries.as_mut_ptr(), 16);
            assert_eq!(count_after_1h, 0);

            // Re-insert and verify full clear
            assert_eq!(Zawra_History_Record(url1.as_ptr(), title1.as_ptr()), NS_OK);
            flush_history_worker();
            assert_eq!(Zawra_History_Clear(), NS_OK);
            let count_after_clear = Zawra_GetRecentHistoryEntries(entries.as_mut_ptr(), 16);
            assert_eq!(count_after_clear, 0, "Expected 0 history entries after Zawra_History_Clear");
        }
        let _ = std::fs::remove_dir_all(&temp_dir);
    }

    #[test]
    fn test_strip_url_userinfo() {
        // No userinfo: unchanged, and no allocation.
        assert_eq!(strip_url_userinfo("https://example.com/path?q=1#f"), "https://example.com/path?q=1#f");
        assert!(matches!(strip_url_userinfo("https://example.com"), std::borrow::Cow::Borrowed(_)));
        // Userinfo (with and without password) is dropped with its '@'.
        assert_eq!(strip_url_userinfo("https://user:pass@example.com/path"), "https://example.com/path");
        assert_eq!(strip_url_userinfo("http://user@example.com"), "http://example.com");
        // RFC 3986: everything before the *last* '@' in the authority.
        assert_eq!(strip_url_userinfo("http://a@b@example.com/x"), "http://example.com/x");
        assert!(matches!(strip_url_userinfo("https://u:p@example.com"), std::borrow::Cow::Owned(_)));
        // '@' outside the authority is not userinfo.
        assert_eq!(strip_url_userinfo("https://example.com/path@x"), "https://example.com/path@x");
        // Non-URL strings are returned defensively unchanged.
        assert_eq!(strip_url_userinfo("mailto:user@example.com"), "mailto:user@example.com");
        assert_eq!(strip_url_userinfo("not a url @ all"), "not a url @ all");
    }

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

    #[test]
    fn test_zawra_bookmarks_crud_and_null_safety() {
        let temp_dir = std::env::temp_dir().join(format!("zawra_bmark_test_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&temp_dir);
        let path_c = CString::new(temp_dir.to_str().unwrap()).unwrap();
        unsafe {
            assert_eq!(Z_Storage_Init(path_c.as_ptr()), NS_OK);

            // Null-pointer safety checks
            assert_eq!(Zawra_Bookmark_Add(std::ptr::null(), std::ptr::null()), NS_ERROR_INVALID_ARG);
            assert_eq!(Zawra_Bookmark_Remove(std::ptr::null()), NS_ERROR_INVALID_ARG);
            assert_eq!(Zawra_Bookmark_IsBookmarked(std::ptr::null()), 0);
            let mut dummy_ptr: *mut u8 = std::ptr::null_mut();
            let mut dummy_len: usize = 0;
            assert_eq!(Zawra_Bookmark_List(std::ptr::null_mut(), &mut dummy_len), NS_ERROR_INVALID_ARG);
            assert_eq!(Zawra_Bookmark_List(&mut dummy_ptr, std::ptr::null_mut()), NS_ERROR_INVALID_ARG);

            // Internal URLs rejected
            let internal_url = CString::new("zawra://bookmarks").unwrap();
            assert_eq!(Zawra_Bookmark_Add(internal_url.as_ptr(), std::ptr::null()), NS_ERROR_INVALID_ARG);

            // Add two bookmarks (one with title, one with null title)
            let url1 = CString::new("https://zawra.dev/docs").unwrap();
            let title1 = CString::new("Zawra Docs").unwrap();
            let url2 = CString::new("https://ziglang.org/documentation/").unwrap();
            assert_eq!(Zawra_Bookmark_Add(url1.as_ptr(), title1.as_ptr()), NS_OK);
            assert_eq!(Zawra_Bookmark_Add(url2.as_ptr(), std::ptr::null()), NS_OK);

            // Check bookmarked state
            assert_eq!(Zawra_Bookmark_IsBookmarked(url1.as_ptr()), 1);
            assert_eq!(Zawra_Bookmark_IsBookmarked(url2.as_ptr()), 1);
            let other = CString::new("https://example.org/not-saved").unwrap();
            assert_eq!(Zawra_Bookmark_IsBookmarked(other.as_ptr()), 0);

            // List and verify serialized TSV buffer + Z_Free_Buffer
            let mut buf_ptr: *mut u8 = std::ptr::null_mut();
            let mut buf_len: usize = 0;
            assert_eq!(Zawra_Bookmark_List(&mut buf_ptr, &mut buf_len), NS_OK);
            assert!(!buf_ptr.is_null());
            assert!(buf_len > 0);
            let listed = std::str::from_utf8(std::slice::from_raw_parts(buf_ptr, buf_len)).unwrap().to_string();
            Z_Free_Buffer(buf_ptr, buf_len);
            assert!(listed.contains("https://zawra.dev/docs\tZawra Docs\t"));
            assert!(listed.contains("https://ziglang.org/documentation/\thttps://ziglang.org/documentation/\t"));

            // Remove first bookmark and re-verify
            assert_eq!(Zawra_Bookmark_Remove(url1.as_ptr()), NS_OK);
            assert_eq!(Zawra_Bookmark_IsBookmarked(url1.as_ptr()), 0);
            assert_eq!(Zawra_Bookmark_IsBookmarked(url2.as_ptr()), 1);

            let mut buf_ptr2: *mut u8 = std::ptr::null_mut();
            let mut buf_len2: usize = 0;
            assert_eq!(Zawra_Bookmark_List(&mut buf_ptr2, &mut buf_len2), NS_OK);
            assert!(!buf_ptr2.is_null());
            let listed2 = std::str::from_utf8(std::slice::from_raw_parts(buf_ptr2, buf_len2)).unwrap().to_string();
            Z_Free_Buffer(buf_ptr2, buf_len2);
            assert!(!listed2.contains("https://zawra.dev/docs"));
            assert!(listed2.contains("https://ziglang.org/documentation/"));

            // Clean up second bookmark
            assert_eq!(Zawra_Bookmark_Remove(url2.as_ptr()), NS_OK);
            assert_eq!(Zawra_Bookmark_IsBookmarked(url2.as_ptr()), 0);
        }
        let _ = std::fs::remove_dir_all(&temp_dir);
    }
}
