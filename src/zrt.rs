//! Safe Rust wrapper over the `z-runtime` C-ABI (`libz_runtime.a`).
//!
//! Centralizes OS-level primitives (environment variables, standard directories,
//! dynamic library loading, virtual memory protection, and process/time queries)
//! so Zawra's Rust modules do not duplicate raw `libc` or `dirs` calls.

use std::ffi::{c_char, c_void};
use std::path::{Path, PathBuf};

pub const ZRT_OK: i32 = 0;
pub const ZRT_ERR_INVALID_ARG: i32 = -1;
pub const ZRT_ERR_BUFFER_TOO_SMALL: i32 = -2;
pub const ZRT_ERR_NOT_FOUND: i32 = -3;
pub const ZRT_ERR_ACCESS_DENIED: i32 = -4;
pub const ZRT_ERR_ALREADY_EXISTS: i32 = -5;
pub const ZRT_ERR_IS_SYMLINK: i32 = -6;
pub const ZRT_ERR_BAD_HANDLE: i32 = -7;
pub const ZRT_ERR_OUT_OF_MEMORY: i32 = -8;
pub const ZRT_ERR_UNSUPPORTED: i32 = -9;
pub const ZRT_ERR_IO: i32 = -10;

pub const ZRT_PROT_NONE: u32 = 0;
pub const ZRT_PROT_READ: u32 = 1 << 0;
pub const ZRT_PROT_WRITE: u32 = 1 << 1;
pub const ZRT_PROT_EXEC: u32 = 1 << 2;

#[repr(C)]
pub struct ZrtDynLib {
    _private: [u8; 0],
}

unsafe extern "C" {
    fn zrt_abi_version() -> u32;
    fn zrt_time_monotonic_ns() -> u64;
    fn zrt_time_realtime_secs() -> u64;
    fn zrt_time_sleep_ns(ns: u64);
    fn zrt_process_pid() -> u32;
    fn zrt_process_tid() -> u64;

    fn zrt_env_get(
        key_ptr: *const c_char,
        key_len: usize,
        out_buf: *mut c_char,
        out_cap: usize,
        out_len: *mut usize,
    ) -> i32;
    fn zrt_env_get_non_empty(
        key_ptr: *const c_char,
        key_len: usize,
        out_buf: *mut c_char,
        out_cap: usize,
        out_len: *mut usize,
    ) -> i32;
    fn zrt_env_is_truthy(key_ptr: *const c_char, key_len: usize) -> bool;
    fn zrt_env_set(
        key_ptr: *const c_char,
        key_len: usize,
        val_ptr: *const c_char,
        val_len: usize,
    ) -> i32;
    fn zrt_env_unset(key_ptr: *const c_char, key_len: usize) -> i32;

    fn zrt_dirs_profile(
        app_ptr: *const c_char,
        app_len: usize,
        out_buf: *mut c_char,
        out_cap: usize,
        out_len: *mut usize,
    ) -> i32;
    fn zrt_dirs_cache(
        app_ptr: *const c_char,
        app_len: usize,
        out_buf: *mut c_char,
        out_cap: usize,
        out_len: *mut usize,
    ) -> i32;
    fn zrt_dirs_data(
        app_ptr: *const c_char,
        app_len: usize,
        out_buf: *mut c_char,
        out_cap: usize,
        out_len: *mut usize,
    ) -> i32;
    fn zrt_dirs_temp(out_buf: *mut c_char, out_cap: usize, out_len: *mut usize) -> i32;
    fn zrt_dirs_current(out_buf: *mut c_char, out_cap: usize, out_len: *mut usize) -> i32;

    fn zrt_dynlib_shared_ext(out_buf: *mut c_char, out_cap: usize, out_len: *mut usize) -> i32;
    fn zrt_dynlib_open(
        path_ptr: *const c_char,
        path_len: usize,
        out_lib: *mut *mut ZrtDynLib,
    ) -> i32;
    fn zrt_dynlib_close(lib: *mut ZrtDynLib);
    fn zrt_dynlib_lookup(
        lib: *mut ZrtDynLib,
        sym_ptr: *const c_char,
        sym_len: usize,
    ) -> *mut c_void;
    fn zrt_dynlib_lookup_global(sym_ptr: *const c_char, sym_len: usize) -> *mut c_void;

    fn zrt_mem_page_size() -> usize;
    fn zrt_mem_protect(ptr: *mut c_void, len: usize, prot_flags: u32) -> i32;

    fn zrt_fs_create_dir_all(path_ptr: *const c_char, path_len: usize) -> i32;
}

fn read_zrt_string<F>(mut f: F) -> Result<String, i32>
where
    F: FnMut(*mut c_char, usize, *mut usize) -> i32,
{
    let mut cap = 512usize;
    for _ in 0..4 {
        let mut buf = vec![0u8; cap];
        let mut out_len = 0usize;
        let rc = f(buf.as_mut_ptr() as *mut c_char, buf.len(), &mut out_len);
        if rc == ZRT_OK {
            buf.truncate(out_len);
            return String::from_utf8(buf).map_err(|_| ZRT_ERR_IO);
        }
        if rc == ZRT_ERR_BUFFER_TOO_SMALL {
            cap = out_len.saturating_add(1).max(cap.saturating_mul(2));
            continue;
        }
        return Err(rc);
    }
    Err(ZRT_ERR_BUFFER_TOO_SMALL)
}

#[inline]
pub fn abi_version() -> u32 {
    // SAFETY: Stateless C-ABI query taking no pointers.
    unsafe { zrt_abi_version() }
}

#[inline]
pub fn monotonic_ns() -> u64 {
    // SAFETY: Stateless C-ABI clock query taking no pointers.
    unsafe { zrt_time_monotonic_ns() }
}

#[inline]
pub fn realtime_secs() -> u64 {
    // SAFETY: Stateless C-ABI clock query taking no pointers.
    unsafe { zrt_time_realtime_secs() }
}

#[inline]
pub fn sleep_ns(ns: u64) {
    // SAFETY: C-ABI sleep taking a plain integer duration.
    unsafe { zrt_time_sleep_ns(ns) }
}

#[inline]
pub fn pid() -> u32 {
    // SAFETY: Stateless C-ABI process ID query taking no pointers.
    unsafe { zrt_process_pid() }
}

#[inline]
pub fn tid() -> u64 {
    // SAFETY: Stateless C-ABI thread ID query taking no pointers.
    unsafe { zrt_process_tid() }
}

pub fn env_get(key: &str) -> Option<String> {
    // SAFETY: `key` is a valid live byte slice; `read_zrt_string` supplies a
    // writable buffer of length `cap` and a valid aligned `out_len` pointer.
    read_zrt_string(|buf, cap, out_len| unsafe {
        zrt_env_get(key.as_ptr() as *const c_char, key.len(), buf, cap, out_len)
    })
    .ok()
}

pub fn env_get_non_empty(key: &str) -> Option<String> {
    // SAFETY: `key` is a valid live byte slice; `read_zrt_string` supplies a
    // writable buffer of length `cap` and a valid aligned `out_len` pointer.
    read_zrt_string(|buf, cap, out_len| unsafe {
        zrt_env_get_non_empty(key.as_ptr() as *const c_char, key.len(), buf, cap, out_len)
    })
    .ok()
}

#[inline]
pub fn env_is_truthy(key: &str) -> bool {
    // SAFETY: `key` is a valid live byte slice passed as `(ptr, len)`.
    unsafe { zrt_env_is_truthy(key.as_ptr() as *const c_char, key.len()) }
}

pub fn env_set(key: &str, val: &str) -> Result<(), i32> {
    // SAFETY: `key` and `val` are valid live byte slices passed as `(ptr, len)`.
    let rc = unsafe {
        zrt_env_set(
            key.as_ptr() as *const c_char,
            key.len(),
            val.as_ptr() as *const c_char,
            val.len(),
        )
    };
    if rc == ZRT_OK { Ok(()) } else { Err(rc) }
}

pub fn env_unset(key: &str) -> Result<(), i32> {
    // SAFETY: `key` is a valid live byte slice passed as `(ptr, len)`.
    let rc = unsafe { zrt_env_unset(key.as_ptr() as *const c_char, key.len()) };
    if rc == ZRT_OK { Ok(()) } else { Err(rc) }
}

pub fn dirs_profile(app: &str) -> Option<PathBuf> {
    // SAFETY: `app` is a valid live byte slice; `read_zrt_string` supplies a
    // writable buffer of length `cap` and a valid aligned `out_len` pointer.
    read_zrt_string(|buf, cap, out_len| unsafe {
        zrt_dirs_profile(app.as_ptr() as *const c_char, app.len(), buf, cap, out_len)
    })
    .ok()
    .map(PathBuf::from)
}

pub fn dirs_cache(app: &str) -> Option<PathBuf> {
    // SAFETY: `app` is a valid live byte slice; `read_zrt_string` supplies a
    // writable buffer of length `cap` and a valid aligned `out_len` pointer.
    read_zrt_string(|buf, cap, out_len| unsafe {
        zrt_dirs_cache(app.as_ptr() as *const c_char, app.len(), buf, cap, out_len)
    })
    .ok()
    .map(PathBuf::from)
}

pub fn dirs_data(app: &str) -> Option<PathBuf> {
    // SAFETY: `app` is a valid live byte slice; `read_zrt_string` supplies a
    // writable buffer of length `cap` and a valid aligned `out_len` pointer.
    read_zrt_string(|buf, cap, out_len| unsafe {
        zrt_dirs_data(app.as_ptr() as *const c_char, app.len(), buf, cap, out_len)
    })
    .ok()
    .map(PathBuf::from)
}

pub fn dirs_temp() -> Option<PathBuf> {
    // SAFETY: `read_zrt_string` supplies a writable buffer of length `cap` and
    // a valid aligned `out_len` pointer.
    read_zrt_string(|buf, cap, out_len| unsafe { zrt_dirs_temp(buf, cap, out_len) })
        .ok()
        .map(PathBuf::from)
}

pub fn dirs_current() -> Option<PathBuf> {
    // SAFETY: `read_zrt_string` supplies a writable buffer of length `cap` and
    // a valid aligned `out_len` pointer.
    read_zrt_string(|buf, cap, out_len| unsafe { zrt_dirs_current(buf, cap, out_len) })
        .ok()
        .map(PathBuf::from)
}

pub fn home_dir() -> Option<PathBuf> {
    #[cfg(target_os = "windows")]
    {
        env_get_non_empty("USERPROFILE")
            .or_else(|| env_get_non_empty("HOME"))
            .map(PathBuf::from)
    }
    #[cfg(not(target_os = "windows"))]
    {
        env_get_non_empty("HOME").map(PathBuf::from)
    }
}

pub fn create_dir_all(path: &Path) -> Result<(), i32> {
    let s = path.to_str().ok_or(ZRT_ERR_INVALID_ARG)?;
    // SAFETY: `s` is a valid live UTF-8 byte slice passed as `(ptr, len)`.
    let rc = unsafe { zrt_fs_create_dir_all(s.as_ptr() as *const c_char, s.len()) };
    if rc == ZRT_OK { Ok(()) } else { Err(rc) }
}

pub fn absolutize_path(path: &Path) -> PathBuf {
    if path.is_absolute() {
        return path.to_path_buf();
    }
    match dirs_current() {
        Some(cwd) => cwd.join(path),
        None => path.to_path_buf(),
    }
}

/// Resolves the Zawra profile directory path without creating it on disk:
/// 1. `ZAWRA_PROFILE_DIR` (if set and non-empty; absolutized)
/// 2. `ZAWRA_PROFILE` (if set and non-empty; absolutized)
/// 3. `ZAWRA_ANDROID_DATA_DIR/profile` (if set and non-empty)
/// 4. Platform default (`$HOME/.zawra/profile` on Linux/Unix,
///    `~/Library/Application Support/Zawra/profile` on macOS,
///    `zrt_dirs_profile("zawra")/profile` on Windows,
///    `/data/data/com.zawra.browser/files/profile` on Android,
///    or temp directory fallback).
pub fn resolve_zawra_profile_path() -> PathBuf {
    if let Some(p) = env_get_non_empty("ZAWRA_PROFILE_DIR") {
        return absolutize_path(Path::new(&p));
    }
    if let Some(p) = env_get_non_empty("ZAWRA_PROFILE") {
        return absolutize_path(Path::new(&p));
    }
    if let Some(p) = env_get_non_empty("ZAWRA_ANDROID_DATA_DIR") {
        return PathBuf::from(p).join("profile");
    }

    #[cfg(target_os = "android")]
    {
        return PathBuf::from("/data/data/com.zawra.browser/files/profile");
    }

    #[cfg(target_os = "macos")]
    {
        if let Some(home) = home_dir() {
            return home
                .join("Library")
                .join("Application Support")
                .join("Zawra")
                .join("profile");
        }
    }

    #[cfg(target_os = "windows")]
    {
        if let Some(prof) = dirs_profile("zawra") {
            return prof.join("profile");
        }
        if let Some(home) = home_dir() {
            return home.join(".zawra").join("profile");
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "macos", target_os = "windows")))]
    {
        if let Some(home) = home_dir() {
            return home.join(".zawra").join("profile");
        }
        if let Some(prof) = dirs_profile("zawra") {
            return prof.join("profile");
        }
    }

    dirs_temp()
        .unwrap_or_else(std::env::temp_dir)
        .join("zawra-profile")
}

/// Resolves the Zawra profile directory and ensures it exists on disk.
pub fn resolve_zawra_profile_dir() -> PathBuf {
    let path = resolve_zawra_profile_path();
    #[cfg(target_os = "android")]
    {
        if create_dir_all(&path).is_ok() {
            return path;
        }
        let fallback = PathBuf::from("/data/local/tmp/zawra_profile");
        let _ = create_dir_all(&fallback);
        return fallback;
    }
    #[cfg(not(target_os = "android"))]
    {
        let _ = create_dir_all(&path);
        path
    }
}

/// Returns the platform's canonical shared library extension (e.g. `".so"`, `".dylib"`, `".dll"`).
pub fn dynlib_shared_ext() -> String {
    // SAFETY: `read_zrt_string` supplies a writable buffer of length `cap` and
    // a valid aligned `out_len` pointer.
    read_zrt_string(|buf, cap, out_len| unsafe { zrt_dynlib_shared_ext(buf, cap, out_len) })
        .unwrap_or_else(|_| {
            #[cfg(target_os = "macos")]
            {
                ".dylib".to_string()
            }
            #[cfg(target_os = "windows")]
            {
                ".dll".to_string()
            }
            #[cfg(not(any(target_os = "macos", target_os = "windows")))]
            {
                ".so".to_string()
            }
        })
}

/// Owned dynamic library handle backed by `zrt_dynlib_*`.
pub struct DynLib {
    ptr: *mut ZrtDynLib,
}

// SAFETY: OS dynamic library handles (dlopen/LoadLibrary) are process-global
// and safe to share across threads for symbol lookup; closing occurs only in
// `Drop` with exclusive `&mut self` access.
unsafe impl Send for DynLib {}
unsafe impl Sync for DynLib {}

impl DynLib {
    pub fn open(path: &str) -> Option<Self> {
        let mut handle: *mut ZrtDynLib = std::ptr::null_mut();
        // SAFETY: `path` is a valid live byte slice passed as `(ptr, len)` and
        // `handle` is a valid aligned out-pointer.
        let rc = unsafe { zrt_dynlib_open(path.as_ptr() as *const c_char, path.len(), &mut handle) };
        if rc == ZRT_OK && !handle.is_null() {
            Some(Self { ptr: handle })
        } else {
            None
        }
    }

    pub fn open_first(candidates: &[&str]) -> Option<Self> {
        for path in candidates {
            if let Some(lib) = Self::open(path) {
                return Some(lib);
            }
        }
        None
    }

    pub fn lookup(&self, sym: &str) -> Option<*mut c_void> {
        if self.ptr.is_null() {
            return None;
        }
        // SAFETY: `self.ptr` is verified non-null and owned by this `DynLib`;
        // `sym` is a valid live byte slice passed as `(ptr, len)`.
        let ptr = unsafe { zrt_dynlib_lookup(self.ptr, sym.as_ptr() as *const c_char, sym.len()) };
        if ptr.is_null() { None } else { Some(ptr) }
    }
}

impl Drop for DynLib {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            // SAFETY: `self.ptr` is verified non-null and exclusively owned by
            // this `DynLib`, so it is closed exactly once.
            unsafe { zrt_dynlib_close(self.ptr) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

pub fn dynlib_lookup_global(sym: &str) -> Option<*mut c_void> {
    // SAFETY: `sym` is a valid live byte slice passed as `(ptr, len)`.
    let ptr = unsafe { zrt_dynlib_lookup_global(sym.as_ptr() as *const c_char, sym.len()) };
    if ptr.is_null() { None } else { Some(ptr) }
}

#[inline]
pub fn mem_page_size() -> usize {
    // SAFETY: Stateless C-ABI page-size query taking no pointers.
    unsafe { zrt_mem_page_size() }
}

/// Updates memory protection on `[ptr, ptr + len)` via `zrt_mem_protect`.
///
/// # Safety
/// `ptr` must be non-null and page-aligned; `len` must be > 0.
pub unsafe fn mem_protect(
    ptr: *mut c_void,
    len: usize,
    read: bool,
    write: bool,
    exec: bool,
) -> Result<(), i32> {
    if ptr.is_null() || len == 0 {
        return Err(ZRT_ERR_INVALID_ARG);
    }
    let mut flags = ZRT_PROT_NONE;
    if read {
        flags |= ZRT_PROT_READ;
    }
    if write {
        flags |= ZRT_PROT_WRITE;
    }
    if exec {
        flags |= ZRT_PROT_EXEC;
    }
    // SAFETY: `ptr` is verified non-null, `len > 0`, and caller guarantees page
    // alignment and a valid mapped region covering `[ptr, ptr + len)`.
    let rc = unsafe { zrt_mem_protect(ptr, len, flags) };
    if rc == ZRT_OK { Ok(()) } else { Err(rc) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_zrt_abi_and_basics() {
        assert_eq!(abi_version(), 1);
        assert!(pid() > 0);
        assert!(mem_page_size() >= 4096);
        let t1 = monotonic_ns();
        let t2 = monotonic_ns();
        assert!(t2 >= t1);
        assert!(matches!(dynlib_shared_ext().as_str(), ".so" | ".dylib" | ".dll"));
    }

    #[test]
    fn test_zrt_env_roundtrip() {
        let key = "ZAWRA_ZRT_TEST_KEY";
        env_set(key, "hello_zrt").expect("env_set failed");
        assert_eq!(env_get(key).as_deref(), Some("hello_zrt"));
        assert_eq!(env_get_non_empty(key).as_deref(), Some("hello_zrt"));
        env_set(key, "true").expect("env_set truthy failed");
        assert!(env_is_truthy(key));
        env_unset(key).expect("env_unset failed");
        assert_eq!(env_get(key), None);
    }

    #[test]
    fn test_zrt_dirs() {
        assert!(dirs_current().is_some());
        assert!(dirs_temp().is_some());
        assert!(dirs_data("zawra").is_some());
    }
}
