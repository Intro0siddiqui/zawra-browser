use std::ffi::{c_char, CStr};

use browserdb::BookmarkEntry;

use crate::wpe_glue::ffi;

use super::{
    strip_url_userinfo, GLOBAL_DB, NS_ERROR_FAILURE, NS_ERROR_INVALID_ARG, NS_OK,
};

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
    // SAFETY: `url` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let url_str = unsafe { CStr::from_ptr(url).to_string_lossy().into_owned() };
    // SAFETY: `title` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let title_str = unsafe { CStr::from_ptr(title).to_string_lossy().into_owned() };
    let folder_str = if folder.is_null() { String::new() } else {
        // SAFETY: `folder` is non-null and caller guarantees a valid NUL-terminated C string.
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
            // SAFETY: `out_buf` is non-null, `copy_len < out_buf_len`, and caller
            // guarantees `out_buf_len` writable bytes non-overlapping with `combined`.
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
            // SAFETY: `copy_len < out_buf_len` so `out_buf.add(copy_len)` is in bounds.
            unsafe {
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
    // SAFETY: `url` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let url_str = match unsafe { ffi::c_str(url) } {
        Some(s) => s.trim(),
        None => return NS_ERROR_INVALID_ARG,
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
        // SAFETY: `title` is non-null and caller guarantees a valid NUL-terminated C string.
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
    // SAFETY: `url` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let url_str = match unsafe { ffi::c_str(url) } {
        Some(s) => s.trim(),
        None => return NS_ERROR_INVALID_ARG,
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
    // SAFETY: `url` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let url_str = match unsafe { ffi::c_str(url) } {
        Some(s) => s.trim(),
        None => return 0,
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
    // SAFETY: `out_buf` and `out_len` are verified non-null and caller guarantees writable.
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
            // SAFETY: `out_buf` and `out_len` are verified non-null and caller guarantees writable.
            match unsafe { ffi::export_boxed_slice(combined.into_bytes(), out_buf, out_len) } {
                Ok(()) => NS_OK,
                Err(code) => code,
            }
        }
    }
}


#[cfg(test)]
mod tests {
    use super::*;
    use crate::wpe_glue::storage::{Z_Free_Buffer, Z_Storage_Init};
    use std::ffi::CString;

    #[test]
    fn test_zawra_bookmarks_crud_and_null_safety() {
        let temp_dir = std::env::temp_dir().join(format!("zawra_bmark_test_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&temp_dir);
        let path_c = CString::new(temp_dir.to_str().unwrap()).unwrap();
        // SAFETY: All pointers passed in this test are valid CStrings, stack locals, or null-safety checks.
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
