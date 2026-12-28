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

use browserdb::{BrowserDB, LocalStoreEntry};

use crate::bridge::ffi;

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

/// Ensures the uninitialized-DB error is logged only once per process.
static DB_UNINIT_LOGGED: AtomicBool = AtomicBool::new(false);

/// Ensures a missing `hajr_trace_get_process_kind` symbol warning is logged only once per process.
static PROCESS_KIND_MISSING_LOGGED: AtomicBool = AtomicBool::new(false);

pub(super) fn log_global_db_uninitialized() {
    if !DB_UNINIT_LOGGED.swap(true, Ordering::SeqCst) {
        let process_kind = hajr_trace_get_process_kind();
        eprintln!(
            "[ZAWRA-RUST] GLOBAL_DB is not initialized (process_kind={}) — returning NS_ERROR_FAILURE",
            process_kind
        );
    }
}

macro_rules! db {
    () => {
        match GLOBAL_DB.get() {
            Some(db) => db,
            None => {
                $crate::bridge::storage::log_global_db_uninitialized();
                return NS_ERROR_FAILURE;
            }
        }
    };
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Status codes (legacy numeric values kept for C-ABI compatibility)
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
        // SAFETY: `hajr_trace_get_process_kind` is exported with C ABI `fn() -> u8`.
        let func: extern "C" fn() -> u8 = unsafe { std::mem::transmute(sym) };
        func()
    } else {
        if !PROCESS_KIND_MISSING_LOGGED.swap(true, Ordering::SeqCst) {
            eprintln!(
                "[ZAWRA-RUST] WARNING: dynlib_lookup_global(\"hajr_trace_get_process_kind\") returned None — falling back to process_kind=0 (default writer)"
            );
        }
        0
    }
}

fn ensure_db_dir(path_str: &str, context: &str) -> Result<(), i32> {
    if path_str.is_empty() {
        eprintln!("[ZAWRA-RUST] {} failed: empty database path", context);
        return Err(NS_ERROR_INVALID_ARG);
    }
    if let Err(e) = std::fs::create_dir_all(path_str) {
        eprintln!(
            "[ZAWRA-RUST] {} failed: could not create database directory '{}': {}",
            context, path_str, e
        );
        return Err(NS_ERROR_FAILURE);
    }
    Ok(())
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
    if profile_path.is_null() {
        eprintln!("[ZAWRA-RUST] Storage_Init failed: profile_path is null");
        return NS_ERROR_INVALID_ARG;
    }
    // SAFETY: `profile_path` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let path_str = match unsafe { ffi::c_str(profile_path) } {
        Some(s) => s,
        None => {
            eprintln!("[ZAWRA-RUST] Storage_Init failed: profile_path is not valid UTF-8");
            return NS_ERROR_INVALID_ARG;
        }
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
            if let Err(rc) = ensure_db_dir(path_str, "Storage_Init (UIProcess)") {
                return rc;
            }
            match BrowserDB::open_without_locking(path_str) {
                Ok(db_instance) => {
                    if GLOBAL_DB.set(db_instance).is_err() {
                        eprintln!("[ZAWRA-RUST] Warning: GLOBAL_DB already initialized; ignoring duplicate init at '{}'", path_str);
                    }
                    NS_OK
                }
                Err(e) => {
                    eprintln!(
                        "[ZAWRA-RUST] Storage_Init (UIProcess) failed at '{}': {}",
                        path_str, e
                    );
                    NS_ERROR_FAILURE
                }
            }
        }
        // NetworkProcess (3): Primary writer holding the exclusive lock.
        // No unlocked fallback: a second writer on the same profile would
        // corrupt WAL/SSTables under concurrent memtable flushes. On lock
        // failure leave GLOBAL_DB unset (all FFI paths then return
        // NS_ERROR_FAILURE via `db!()`) and report failure.
        3 => {
            eprintln!("[ZAWRA-RUST] Storage_Init (NetworkProcess / Writer): {}", path_str);
            if let Err(rc) = ensure_db_dir(path_str, "Storage_Init (NetworkProcess)") {
                return rc;
            }
            match BrowserDB::open(path_str) {
                Ok(db_instance) => {
                    if GLOBAL_DB.set(db_instance).is_ok() {
                        WRITER_OWNS_LOCK.store(true, Ordering::SeqCst);
                        if let Ok(source) = std::env::var("ZAWRA_IMPORT_COOKIES") {
                            let source = source.trim();
                            if !source.is_empty() {
                                if let Some(db) = GLOBAL_DB.get() {
                                    match crate::cookie_importer::import_cookies_into_db(source, db) {
                                        Ok((imported, skipped)) => {
                                            eprintln!(
                                                "[ZAWRA-IMPORT] NetworkProcess imported {} cookie(s) from '{}' into BrowserDB ({} skipped/failed)",
                                                imported, source, skipped
                                            );
                                        }
                                        Err(e) => {
                                            eprintln!(
                                                "[ZAWRA-IMPORT] NetworkProcess import from '{}' failed: {}",
                                                source, e
                                            );
                                        }
                                    }
                                }
                            }
                        }
                    }
                    NS_OK
                }
                Err(e) => {
                    eprintln!(
                        "[ZAWRA-RUST] Storage_Init (NetworkProcess) lock failed at '{}': {} — another instance owns this profile; storage writes disabled in this process (no unlocked fallback)",
                        path_str, e
                    );
                    NS_ERROR_FAILURE
                }
            }
        }
        // Standalone / test harnesses / CLI (0 or unspecified): writer path
        // must own the lock or fail — same no-fallback rule as kind 3.
        _ => {
            eprintln!(
                "[ZAWRA-RUST] Storage_Init (Default, process_kind={}): {}",
                process_kind, path_str
            );
            if let Err(rc) = ensure_db_dir(path_str, "Storage_Init (Default)") {
                return rc;
            }
            match BrowserDB::open(path_str) {
                Ok(db_instance) => {
                    if GLOBAL_DB.set(db_instance).is_ok() {
                        WRITER_OWNS_LOCK.store(true, Ordering::SeqCst);
                    }
                    NS_OK
                }
                Err(e) => {
                    eprintln!(
                        "[ZAWRA-RUST] Storage_Init (Default, process_kind={}) lock failed at '{}': {} — another process owns this profile; storage writes disabled in this process (no unlocked fallback)",
                        process_kind, path_str, e
                    );
                    NS_ERROR_FAILURE
                }
            }
        }
    }
}

/// Explicit initialisation for writers (NetworkProcess).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Storage_Init_Writer(profile_path: *const c_char) -> i32 {
    if profile_path.is_null() {
        eprintln!("[ZAWRA-RUST] Storage_Init_Writer failed: profile_path is null");
        return NS_ERROR_INVALID_ARG;
    }
    // SAFETY: `profile_path` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let path_str = match unsafe { ffi::c_str(profile_path) } {
        Some(s) => s,
        None => {
            eprintln!("[ZAWRA-RUST] Storage_Init_Writer failed: profile_path is not valid UTF-8");
            return NS_ERROR_INVALID_ARG;
        }
    };
    if GLOBAL_DB.get().is_some() { return NS_OK; }
    if let Err(rc) = ensure_db_dir(path_str, "Storage_Init_Writer") {
        return rc;
    }
    match BrowserDB::open(path_str) {
        Ok(db_instance) => {
            if GLOBAL_DB.set(db_instance).is_ok() {
                WRITER_OWNS_LOCK.store(true, Ordering::SeqCst);
            }
            NS_OK
        }
        Err(e) => {
            eprintln!(
                "[ZAWRA-RUST] Storage_Init_Writer failed at '{}': {}",
                path_str, e
            );
            NS_ERROR_FAILURE
        }
    }
}

/// Explicit initialisation for readers (UIProcess).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Storage_Init_Reader(profile_path: *const c_char) -> i32 {
    if profile_path.is_null() {
        eprintln!("[ZAWRA-RUST] Storage_Init_Reader failed: profile_path is null");
        return NS_ERROR_INVALID_ARG;
    }
    // SAFETY: `profile_path` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let path_str = match unsafe { ffi::c_str(profile_path) } {
        Some(s) => s,
        None => {
            eprintln!("[ZAWRA-RUST] Storage_Init_Reader failed: profile_path is not valid UTF-8");
            return NS_ERROR_INVALID_ARG;
        }
    };
    if GLOBAL_DB.get().is_some() { return NS_OK; }
    if let Err(rc) = ensure_db_dir(path_str, "Storage_Init_Reader") {
        return rc;
    }
    match BrowserDB::open_without_locking(path_str) {
        Ok(db_instance) => {
            if GLOBAL_DB.set(db_instance).is_err() {
                        eprintln!("[ZAWRA-RUST] Warning: GLOBAL_DB already initialized; ignoring duplicate init at '{}'", path_str);
                    }
            NS_OK
        }
        Err(e) => {
            eprintln!(
                "[ZAWRA-RUST] Storage_Init_Reader failed at '{}': {}",
                path_str, e
            );
            NS_ERROR_FAILURE
        }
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
    // SAFETY: `key` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let key_str = unsafe { CStr::from_ptr(key).to_string_lossy().into_owned() };
    // SAFETY: `data_ptr` is verified non-null and caller guarantees `data_len` readable bytes.
    let data = match unsafe { ffi::c_bytes(data_ptr, data_len) } {
        Some(slice) => slice,
        None => return NS_ERROR_INVALID_ARG,
    };

    // Encode the blob as base64 to fit in LocalStoreEntry.value
    let mut encoded = String::with_capacity(data_len * 4 / 3 + 4);
    encode_base64_into(data, &mut encoded);

    let entry = LocalStoreEntry { origin_hash, key: key_str, value: encoded };
    match db!().localstore().insert(&entry) {
        Ok(_) => NS_OK,
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_Storage_PutBlob failed for key={}: {e:?}", entry.key);
            NS_ERROR_FAILURE
        }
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
    // SAFETY: `key` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let key_str = unsafe { CStr::from_ptr(key).to_string_lossy().into_owned() };

    match db!().localstore().get(origin_hash, &key_str) {
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_Storage_GetBlob failed for key={key_str}: {e:?}");
            NS_ERROR_FAILURE
        }
        Ok(None) => NS_ERROR_NOT_FOUND,
        Ok(Some(entry)) => {
            let decoded = match decode_base64(entry.value.as_bytes()) {
                Some(d) => d,
                None => {
                    eprintln!("[ZAWRA-RUST] Z_Storage_GetBlob base64 decode failed for key={key_str}");
                    return NS_ERROR_FAILURE;
                }
            };
            // SAFETY: `out_ptr` and `out_len` are verified non-null and caller guarantees writable.
            match unsafe { ffi::export_boxed_slice(decoded, out_ptr, out_len) } {
                Ok(()) => NS_OK,
                Err(code) => code,
            }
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
    // SAFETY: `key` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let key_str = unsafe { CStr::from_ptr(key).to_string_lossy().into_owned() };
    match db!().localstore().remove(origin_hash, &key_str) {
        Ok(_) => NS_OK,
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_Storage_DeleteBlob failed for key={key_str}: {e:?}");
            NS_ERROR_FAILURE
        }
    }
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
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_Storage_Stats failed: {e:?}");
            NS_ERROR_FAILURE
        }
        Ok(s) => {
            // SAFETY: `stats` is verified non-null and caller guarantees aligned writable memory.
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
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_Storage_Wipe failed: {e:?}");
            NS_ERROR_FAILURE
        }
    }
}

/// Flush all pending BrowserDB memtable writes to disk across all tables.
///
/// Belt-and-braces guard: only the process that acquired the exclusive
/// writer lock (`BrowserDB::open` success) may flush. Reader/unlocked
/// opens and processes that failed to acquire the lock are a no-op
/// (logged once) returning `NS_OK`, so a second instance on the same
/// profile cannot flush over the owner's WAL/SSTables on exit.
/// Returns `1` when the current process owns the writable BrowserDB handle
/// (`process_kind == 3` NetworkProcess or `0` default writer), `0` otherwise
/// (e.g. UIProcess `1` or WebProcess `2`).
#[unsafe(no_mangle)]
pub extern "C" fn Z_Storage_IsWriterProcess() -> u8 {
    match hajr_trace_get_process_kind() {
        0 | 3 => 1,
        _ => 0,
    }
}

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
// Crate-internal DB / hashing helpers
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

pub(crate) fn global_db() -> Option<&'static BrowserDB> {
    GLOBAL_DB.get()
}

pub(crate) fn writer_owns_lock() -> bool {
    WRITER_OWNS_LOCK.load(Ordering::Acquire)
}

pub(crate) fn fnv1a_128(bytes: &[u8]) -> u128 {
    let mut hash: u128 = 0x6c62272e07bb014262b821756295c58d;
    for &b in bytes {
        hash ^= b as u128;
        hash = hash.wrapping_mul(0x1000000000000000000013b);
    }
    hash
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
    // SAFETY: `input` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let s = unsafe { CStr::from_ptr(input).to_bytes() };
    let hash = fnv1a_128(s);
    // SAFETY: `out_hi` and `out_lo` are verified non-null and caller guarantees writable `u64`s.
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
    // SAFETY: Caller guarantees `(ptr, len)` matches a live boxed slice allocation (or is null/0).
    unsafe { ffi::free_boxed_slice(ptr, len) };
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

pub mod cache;
pub mod bookmarks;
pub mod cookies;
pub mod local_storage;
pub mod history;
pub mod idb;
pub mod websql_appcache;
pub mod itp_pcm;
pub mod sw_push;

pub use cache::*;
pub use bookmarks::*;
pub use cookies::*;
pub use local_storage::*;
pub use history::*;
pub use idb::*;
pub use websql_appcache::*;
pub use itp_pcm::*;
pub use sw_push::*;

#[cfg(test)]
mod tests {
    use super::*;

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
}
