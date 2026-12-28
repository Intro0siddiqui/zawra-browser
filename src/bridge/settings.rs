//! Settings, Session Restore, and Cookie Import C-ABI Bridge
//!
//! Persists browser settings under `setting:<key>` and open-tab session state
//! under `session:open_tabs` in BrowserDB via `storage::Z_IDBStore_*`, and
//! dispatches browser cookie imports to `crate::cookie_importer`.
//!
//! Buffers returned by `Zawra_Setting_Get` and `Zawra_Session_Load` are
//! allocated via `Z_IDBStore_Get` (`into_boxed_slice`) and must be freed by
//! callers using `Z_Free_Buffer(ptr as *mut u8, len)`.

use std::ffi::{c_char, c_int};
use std::ptr::null_mut;

use crate::cookie_importer::Zawra_Import_Cookies;
use crate::bridge::ffi::c_str;
use crate::bridge::storage::{Z_IDBStore_Get, Z_IDBStore_Put};

const SETTING_KEY_PREFIX: &str = "setting:";
const SESSION_OPEN_TABS_KEY: &[u8] = b"session:open_tabs";

/// Browser ID constants for `Zawra_Import_Cookies_From_Browser`.
const BROWSER_ID_BRAVE: u32 = 1;
const BROWSER_ID_FIREFOX: u32 = 2;

/// Return code for unsupported browser IDs in `Zawra_Import_Cookies_From_Browser`.
const ERR_UNSUPPORTED_BROWSER: i32 = -2;

fn browser_id_to_source(browser_id: u32) -> Option<&'static [u8]> {
    match browser_id {
        BROWSER_ID_BRAVE => Some(b"brave\0"),
        BROWSER_ID_FIREFOX => Some(b"firefox\0"),
        _ => None,
    }
}

/// Persist a browser setting under `setting:<key>` in BrowserDB.
///
/// Returns `0` on success, or `-1` on invalid arguments / storage error.
///
/// # Safety
/// `key` and `value` must be valid, NUL-terminated UTF-8 C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_Setting_Set(
    key: *const c_char,
    value: *const c_char,
) -> c_int {
    // SAFETY: Caller guarantees non-null `key` points to a valid NUL-terminated C string.
    let Some(key_str) = (unsafe { c_str(key) }).filter(|s| !s.is_empty()) else {
        return -1;
    };

    // SAFETY: Caller guarantees non-null `value` points to a valid NUL-terminated C string.
    let Some(value_str) = (unsafe { c_str(value) }) else {
        return -1;
    };

    let mut full_key = String::with_capacity(SETTING_KEY_PREFIX.len() + key_str.len());
    full_key.push_str(SETTING_KEY_PREFIX);
    full_key.push_str(key_str);

    let val_bytes = value_str.as_bytes();
    // SAFETY: `full_key` and `val_bytes` are live slices valid for the duration of the call.
    let rc = unsafe {
        Z_IDBStore_Put(
            full_key.as_ptr(),
            full_key.len(),
            val_bytes.as_ptr(),
            val_bytes.len(),
        )
    };
    if rc == 0 { 0 } else { -1 }
}

/// Read a browser setting stored under `setting:<key>` from BrowserDB.
///
/// On success, writes the byte length to `*out_len` and returns a heap buffer
/// compatible with `Z_Free_Buffer(ptr as *mut u8, len)`.
/// Returns `NULL` (with `*out_len = 0` when non-null) if the key is missing,
/// arguments are invalid, or a storage error occurs.
///
/// # Safety
/// `key` must be a valid NUL-terminated UTF-8 C string and `out_len` must be a
/// valid writable pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_Setting_Get(
    key: *const c_char,
    out_len: *mut usize,
) -> *mut c_char {
    if !out_len.is_null() {
        // SAFETY: Caller guarantees non-null `out_len` is aligned and writable.
        unsafe {
            *out_len = 0;
        }
    }
    if out_len.is_null() {
        return null_mut();
    }

    // SAFETY: Caller guarantees non-null `key` points to a valid NUL-terminated C string.
    let Some(key_str) = (unsafe { c_str(key) }).filter(|s| !s.is_empty()) else {
        return null_mut();
    };

    let mut full_key = String::with_capacity(SETTING_KEY_PREFIX.len() + key_str.len());
    full_key.push_str(SETTING_KEY_PREFIX);
    full_key.push_str(key_str);

    let mut out_ptr: *mut u8 = null_mut();
    let mut len: usize = 0;
    // SAFETY: `full_key` is readable and `out_ptr`/`len` are valid stack out-pointers.
    let rc = unsafe {
        Z_IDBStore_Get(
            full_key.as_ptr(),
            full_key.len(),
            &mut out_ptr,
            &mut len,
        )
    };

    if rc != 0 {
        if rc != 0x80520012u32 as i32 {
            eprintln!("[ZAWRA-SETTINGS] Zawra_Setting_Get('{}') failed with rc={}", key_str, rc);
        }
        return null_mut();
    }

    if out_ptr.is_null() {
        if len == 0 {
            // export_boxed_slice returns NULL for stored 0-byte values ("");
            // return a non-null empty boxed slice so callers can distinguish
            // stored "" from a missing key (NS_ERROR_NOT_FOUND -> NULL).
            let empty_raw: *mut [u8] = Box::into_raw(Vec::<u8>::new().into_boxed_slice());
            // SAFETY: `out_len` was checked non-null above and caller guarantees it is writable.
            unsafe {
                *out_len = 0;
            }
            return empty_raw as *mut c_char;
        }
        eprintln!("[ZAWRA-SETTINGS] Zawra_Setting_Get('{}') returned null ptr with len={}", key_str, len);
        return null_mut();
    }

    // SAFETY: `out_len` was checked non-null above and caller guarantees it is writable.
    unsafe {
        *out_len = len;
    }
    out_ptr as *mut c_char
}

/// Persist the current session's open tab URLs (TSV-encoded) under
/// `session:open_tabs` in BrowserDB.
///
/// Returns `0` on success, or `-1` on invalid arguments / storage error.
///
/// # Safety
/// `urls_tsv` must be a valid, NUL-terminated UTF-8 C string.
fn session_file_path() -> Option<std::path::PathBuf> {
    let profile = std::env::var_os("ZAWRA_PROFILE_DIR")?;
    if profile.is_empty() {
        return None;
    }
    Some(std::path::PathBuf::from(profile).join("session_open_tabs.tsv"))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_Session_Save(urls_tsv: *const c_char) -> c_int {
    // SAFETY: Caller guarantees non-null `urls_tsv` points to a valid NUL-terminated C string.
    let Some(tsv_str) = (unsafe { c_str(urls_tsv) }) else {
        return -1;
    };

    let bytes = tsv_str.as_bytes();
    if let Some(path) = session_file_path() {
        if let Some(parent) = path.parent() {
            if let Err(e) = std::fs::create_dir_all(parent) {
                eprintln!("[ZAWRA-SETTINGS] Zawra_Session_Save mkdir '{}' failed: {}", parent.display(), e);
                return -1;
            }
        }
        let tmp = path.with_extension(format!("{}.tsv.tmp", std::process::id()));
        if let Err(e) = std::fs::write(&tmp, bytes) {
            eprintln!("[ZAWRA-SETTINGS] Zawra_Session_Save write '{}' failed: {}", tmp.display(), e);
            let _ = std::fs::remove_file(&tmp);
            return -1;
        }
        if let Err(e) = std::fs::rename(&tmp, &path) {
            eprintln!("[ZAWRA-SETTINGS] Zawra_Session_Save rename '{}' -> '{}' failed: {}", tmp.display(), path.display(), e);
            let _ = std::fs::remove_file(&tmp);
            return -1;
        }
        return 0;
    }

    // SAFETY: `SESSION_OPEN_TABS_KEY` and `bytes` are live slices valid for this call.
    let rc = unsafe {
        Z_IDBStore_Put(
            SESSION_OPEN_TABS_KEY.as_ptr(),
            SESSION_OPEN_TABS_KEY.len(),
            bytes.as_ptr(),
            bytes.len(),
        )
    };
    if rc == 0 { 0 } else { -1 }
}

/// Load the saved open-tab session from `session:open_tabs` in BrowserDB.
///
/// On success, writes the byte length to `*out_len` and returns a heap buffer
/// compatible with `Z_Free_Buffer(ptr as *mut u8, len)`.
/// Returns `NULL` (with `*out_len = 0` when non-null) if no session is stored
/// or on error.
///
/// # Safety
/// `out_len` must be a valid writable pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_Session_Load(out_len: *mut usize) -> *mut c_char {
    if out_len.is_null() {
        return null_mut();
    }
    // SAFETY: `out_len` was checked non-null above and caller guarantees it is writable.
    unsafe {
        *out_len = 0;
    }

    if let Some(path) = session_file_path() {
        match std::fs::read(&path) {
            Ok(data) if !data.is_empty() => {
                let len = data.len();
                let mut boxed = data.into_boxed_slice();
                let ptr = boxed.as_mut_ptr();
                std::mem::forget(boxed);
                // SAFETY: `out_len` was checked non-null above.
                unsafe {
                    *out_len = len;
                }
                return ptr as *mut c_char;
            }
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => {
                eprintln!("[ZAWRA-SETTINGS] Zawra_Session_Load read '{}' failed: {}", path.display(), e);
            }
        }
    }

    let mut out_ptr: *mut u8 = null_mut();
    let mut len: usize = 0;
    // SAFETY: `SESSION_OPEN_TABS_KEY` is static and `out_ptr`/`len` are valid stack out-pointers.
    let rc = unsafe {
        Z_IDBStore_Get(
            SESSION_OPEN_TABS_KEY.as_ptr(),
            SESSION_OPEN_TABS_KEY.len(),
            &mut out_ptr,
            &mut len,
        )
    };

    if rc != 0 || out_ptr.is_null() {
        return null_mut();
    }

    // SAFETY: `out_len` was checked non-null above and caller guarantees it is writable.
    unsafe {
        *out_len = len;
    }
    out_ptr as *mut c_char
}

/// Import cookies from a supported browser by numeric ID.
///
/// - `1` = Brave
/// - `2` = Firefox
/// - any other ID = `-2` (unsupported)
///
/// For supported browsers, returns the number of imported cookies (`>= 0`) or
/// `-1` on import failure.
#[unsafe(no_mangle)]
pub extern "C" fn Zawra_Import_Cookies_From_Browser(browser_id: u32) -> i32 {
    let Some(source) = browser_id_to_source(browser_id) else {
        return ERR_UNSUPPORTED_BROWSER;
    };
    // SAFETY: `source` is a static NUL-terminated ASCII C string literal (`b"brave\0"` / `b"firefox\0"`).
    unsafe { Zawra_Import_Cookies(source.as_ptr() as *const c_char) as i32 }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;
    use std::sync::Once;

    use crate::bridge::ffi::c_bytes;
    use crate::bridge::storage::{Z_Free_Buffer, Z_Storage_Init};

    static INIT_TEST_DB: Once = Once::new();

    fn ensure_test_db() {
        INIT_TEST_DB.call_once(|| {
            let dir = std::env::temp_dir().join(format!(
                "zawra_settings_test_{}",
                std::process::id()
            ));
            let _ = std::fs::create_dir_all(&dir);
            let c_path = CString::new(dir.to_string_lossy().as_ref())
                .expect("temp dir path must not contain NUL");
            // SAFETY: `c_path` is a valid NUL-terminated UTF-8 CString alive for this call.
            let rc = unsafe { Z_Storage_Init(c_path.as_ptr()) };
            assert_eq!(rc, 0, "Z_Storage_Init should succeed");
        });
    }

    #[test]
    fn test_setting_set_get_and_overwrite() {
        ensure_test_db();

        let key = CString::new("test_settings_search_engine").unwrap();
        let val1 = CString::new("duckduckgo").unwrap();
        let val2 = CString::new("kagi").unwrap();

        // SAFETY: `key` and `val1` are valid NUL-terminated CStrings alive for this call.
        let rc = unsafe { Zawra_Setting_Set(key.as_ptr(), val1.as_ptr()) };
        assert_eq!(rc, 0);

        let mut len: usize = 0;
        // SAFETY: `key` is a valid CString and `len` is a valid stack `usize`.
        let ptr = unsafe { Zawra_Setting_Get(key.as_ptr(), &mut len) };
        assert!(!ptr.is_null());
        // SAFETY: `ptr` is a live buffer of `len` bytes returned by `Zawra_Setting_Get`.
        let got = unsafe { c_bytes(ptr as *const u8, len) }.unwrap();
        assert_eq!(got, b"duckduckgo");
        // SAFETY: Reclaims the buffer returned by `Zawra_Setting_Get` exactly once.
        unsafe { Z_Free_Buffer(ptr as *mut u8, len) };

        // Overwrite with a new value
        // SAFETY: `key` and `val2` are valid NUL-terminated CStrings alive for this call.
        let rc2 = unsafe { Zawra_Setting_Set(key.as_ptr(), val2.as_ptr()) };
        assert_eq!(rc2, 0);

        let mut len2: usize = 0;
        // SAFETY: `key` is a valid CString and `len2` is a valid stack `usize`.
        let ptr2 = unsafe { Zawra_Setting_Get(key.as_ptr(), &mut len2) };
        assert!(!ptr2.is_null());
        // SAFETY: `ptr2` is a live buffer of `len2` bytes returned by `Zawra_Setting_Get`.
        let got2 = unsafe { c_bytes(ptr2 as *const u8, len2) }.unwrap();
        assert_eq!(got2, b"kagi");
        // SAFETY: Reclaims the buffer returned by `Zawra_Setting_Get` exactly once.
        unsafe { Z_Free_Buffer(ptr2 as *mut u8, len2) };
    }

    #[test]
    fn test_setting_empty_value_and_missing_key() {
        ensure_test_db();

        let key = CString::new("test_settings_empty_val").unwrap();
        let empty = CString::new("").unwrap();
        // SAFETY: `key` and `empty` are valid NUL-terminated CStrings alive for this call.
        assert_eq!(unsafe { Zawra_Setting_Set(key.as_ptr(), empty.as_ptr()) }, 0);

        let mut len: usize = 99;
        // SAFETY: `key` is a valid CString and `len` is a valid stack `usize`.
        let ptr = unsafe { Zawra_Setting_Get(key.as_ptr(), &mut len) };
        assert!(!ptr.is_null());
        assert_eq!(len, 0);
        // SAFETY: Reclaims the buffer returned by `Zawra_Setting_Get` exactly once.
        unsafe { Z_Free_Buffer(ptr as *mut u8, len) };

        let missing = CString::new("test_settings_definitely_missing_key_948271").unwrap();
        let mut missing_len: usize = 42;
        // SAFETY: `missing` is a valid CString and `missing_len` is a valid stack `usize`.
        let missing_ptr = unsafe { Zawra_Setting_Get(missing.as_ptr(), &mut missing_len) };
        assert!(missing_ptr.is_null());
        assert_eq!(missing_len, 0);
    }

    #[test]
    fn test_setting_null_and_empty_key_guards() {
        let key = CString::new("valid_key").unwrap();
        let val = CString::new("valid_val").unwrap();
        let empty = CString::new("").unwrap();

        // SAFETY: Null pointers are explicitly rejected by `Zawra_Setting_Set`.
        assert_eq!(unsafe { Zawra_Setting_Set(std::ptr::null(), val.as_ptr()) }, -1);
        // SAFETY: Null pointers are explicitly rejected by `Zawra_Setting_Set`.
        assert_eq!(unsafe { Zawra_Setting_Set(key.as_ptr(), std::ptr::null()) }, -1);
        // SAFETY: Null pointers are explicitly rejected by `Zawra_Setting_Set`.
        assert_eq!(unsafe { Zawra_Setting_Set(std::ptr::null(), std::ptr::null()) }, -1);
        // SAFETY: `empty` and `val` are valid NUL-terminated CStrings.
        assert_eq!(unsafe { Zawra_Setting_Set(empty.as_ptr(), val.as_ptr()) }, -1);

        let mut len: usize = 77;
        // SAFETY: Null key is explicitly rejected while `len` is a valid stack `usize`.
        assert!(unsafe { Zawra_Setting_Get(std::ptr::null(), &mut len) }.is_null());
        assert_eq!(len, 0);

        // SAFETY: Null `out_len` is explicitly rejected by `Zawra_Setting_Get`.
        assert!(unsafe { Zawra_Setting_Get(key.as_ptr(), null_mut()) }.is_null());

        let mut empty_len: usize = 77;
        // SAFETY: `empty` is a valid CString and `empty_len` is a valid stack `usize`.
        assert!(unsafe { Zawra_Setting_Get(empty.as_ptr(), &mut empty_len) }.is_null());
        assert_eq!(empty_len, 0);
    }

    #[test]
    fn test_session_save_load_and_null_guards() {
        ensure_test_db();

        // SAFETY: Null pointer is explicitly rejected by `Zawra_Session_Save`.
        assert_eq!(unsafe { Zawra_Session_Save(std::ptr::null()) }, -1);
        // SAFETY: Null pointer is explicitly rejected by `Zawra_Session_Load`.
        assert!(unsafe { Zawra_Session_Load(null_mut()) }.is_null());

        let tsv1 = CString::new("https://example.com\thttps://rust-lang.org").unwrap();
        // SAFETY: `tsv1` is a valid NUL-terminated CString alive for this call.
        assert_eq!(unsafe { Zawra_Session_Save(tsv1.as_ptr()) }, 0);

        let mut len1: usize = 0;
        // SAFETY: `len1` is a valid stack `usize`.
        let ptr1 = unsafe { Zawra_Session_Load(&mut len1) };
        assert!(!ptr1.is_null());
        // SAFETY: `ptr1` is a live buffer of `len1` bytes returned by `Zawra_Session_Load`.
        let got1 = unsafe { c_bytes(ptr1 as *const u8, len1) }.unwrap();
        assert_eq!(got1, b"https://example.com\thttps://rust-lang.org");
        // SAFETY: Reclaims the buffer returned by `Zawra_Session_Load` exactly once.
        unsafe { Z_Free_Buffer(ptr1 as *mut u8, len1) };

        let tsv2 = CString::new("https://zawra.dev").unwrap();
        // SAFETY: `tsv2` is a valid NUL-terminated CString alive for this call.
        assert_eq!(unsafe { Zawra_Session_Save(tsv2.as_ptr()) }, 0);

        let mut len2: usize = 0;
        // SAFETY: `len2` is a valid stack `usize`.
        let ptr2 = unsafe { Zawra_Session_Load(&mut len2) };
        assert!(!ptr2.is_null());
        // SAFETY: `ptr2` is a live buffer of `len2` bytes returned by `Zawra_Session_Load`.
        let got2 = unsafe { c_bytes(ptr2 as *const u8, len2) }.unwrap();
        assert_eq!(got2, b"https://zawra.dev");
        // SAFETY: Reclaims the buffer returned by `Zawra_Session_Load` exactly once.
        unsafe { Z_Free_Buffer(ptr2 as *mut u8, len2) };
    }

    #[test]
    fn test_import_cookies_browser_id_dispatch() {
        assert_eq!(browser_id_to_source(1), Some(b"brave\0".as_slice()));
        assert_eq!(browser_id_to_source(2), Some(b"firefox\0".as_slice()));
        assert_eq!(browser_id_to_source(0), None);
        assert_eq!(browser_id_to_source(3), None);
        assert_eq!(browser_id_to_source(u32::MAX), None);

        assert_eq!(Zawra_Import_Cookies_From_Browser(0), -2);
        assert_eq!(Zawra_Import_Cookies_From_Browser(3), -2);
        assert_eq!(Zawra_Import_Cookies_From_Browser(u32::MAX), -2);

        // Supported IDs dispatch to Zawra_Import_Cookies (never return -2)
        assert_ne!(Zawra_Import_Cookies_From_Browser(1), -2);
        assert_ne!(Zawra_Import_Cookies_From_Browser(2), -2);
    }
}
