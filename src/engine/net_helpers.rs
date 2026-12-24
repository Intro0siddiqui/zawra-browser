//! Zawra Browser — Platform-Neutral Network & File Protocol Helpers
//!
//! Pure safe-Rust (`std`-only, zero external crates) replacements for the
//! security-sensitive parsing and HTML generation helpers previously in C++:
//! - RFC 3986 URL userinfo scanning (`ZawraUrlSanitizer.h`)
//! - HTTP single-range header parsing (`NetworkDataTaskFile.cpp::parseSingleRange`)
//! - Local directory listing HTML generation (`NetworkDataTaskFile.cpp::buildDirectoryListingHtml`)
//!
//! All business logic is 100% safe Rust. `unsafe` is strictly confined to
//! thin C-ABI entry points (`Z_NetHelper_*`) with explicit `// SAFETY:` proofs.

use std::ffi::c_char;
use std::ptr;
use std::slice;
use std::str;

/// Directory entry descriptor passed across the C-ABI boundary to
/// [`Z_NetHelper_BuildDirListingHtml`].
#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct ZDirEntry {
    pub name_ptr: *const c_char,
    pub name_len: usize,
    pub is_dir: u8,
    pub is_symlink: u8,
}

// ---------------------------------------------------------------------------
// RFC 3986 URL Userinfo Scanners (ZawraUrlSanitizer.h)
// ---------------------------------------------------------------------------

#[inline]
fn userinfo_end<T: Copy>(
    len: usize,
    auth_start: usize,
    slash: T,
    question: T,
    hash: T,
    at: T,
    char_at: impl Fn(usize) -> T,
) -> Option<usize>
where
    T: PartialEq,
{
    let mut auth_end = len;
    for i in auth_start..len {
        let ch = char_at(i);
        if ch == slash || ch == question || ch == hash {
            auth_end = i;
            break;
        }
    }
    for i in (auth_start..auth_end).rev() {
        if char_at(i) == at {
            return Some(i);
        }
    }
    None
}

#[inline]
fn find_userinfo<T: Copy + PartialEq>(
    len: usize,
    colon: T,
    slash: T,
    question: T,
    hash: T,
    at: T,
    char_at: impl Fn(usize) -> T,
) -> Option<(usize, usize)> {
    let mut scheme_sep = None;
    let mut i = 0usize;
    while i + 3 <= len {
        if char_at(i) == colon && char_at(i + 1) == slash && char_at(i + 2) == slash {
            scheme_sep = Some(i);
            break;
        }
        i += 1;
    }
    let auth_start = scheme_sep? + 3;
    let at_idx = userinfo_end(len, auth_start, slash, question, hash, at, char_at)?;
    Some((auth_start, at_idx))
}

#[inline]
fn scan_contains_userinfo<T: Copy + PartialEq>(
    len: usize,
    colon: T,
    slash: T,
    question: T,
    hash: T,
    at: T,
    char_at: impl Fn(usize) -> T,
) -> bool {
    let mut offset = 0usize;
    while offset + 3 <= len {
        let mut scheme_sep = None;
        let mut i = offset;
        while i + 3 <= len {
            if char_at(i) == colon && char_at(i + 1) == slash && char_at(i + 2) == slash {
                scheme_sep = Some(i);
                break;
            }
            i += 1;
        }
        let Some(sep) = scheme_sep else {
            return false;
        };
        let auth_start = sep + 3;
        if userinfo_end(len, auth_start, slash, question, hash, at, &char_at).is_some() {
            return true;
        }
        offset = auth_start;
    }
    false
}

/// Locates `(authority_start, at_index)` for the userinfo component of the
/// first `scheme://` URL in an 8-bit byte slice.
///
/// Authority ends at the first `/`, `?`, or `#`; per RFC 3986, the userinfo
/// extends up to the *last* `@` before the authority end.
pub fn find_userinfo_8(bytes: &[u8]) -> Option<(usize, usize)> {
    find_userinfo(
        bytes.len(),
        b':',
        b'/',
        b'?',
        b'#',
        b'@',
        |i| bytes[i],
    )
}

/// Locates `(authority_start, at_index)` for the userinfo component of the
/// first `scheme://` URL in a UTF-16 code-unit slice.
///
/// Authority ends at the first `/`, `?`, or `#`; per RFC 3986, the userinfo
/// extends up to the *last* `@` before the authority end.
pub fn find_userinfo_16(units: &[u16]) -> Option<(usize, usize)> {
    find_userinfo(
        units.len(),
        b':' as u16,
        b'/' as u16,
        b'?' as u16,
        b'#' as u16,
        b'@' as u16,
        |i| units[i],
    )
}

/// Returns `true` when `bytes` contains any `scheme://userinfo@host` URL.
///
/// Probes both raw 8-bit bytes and (when `bytes.len()` is even) native-endian
/// UTF-16 code units decoded with [`u16::from_ne_bytes`].
pub fn contains_url_userinfo(bytes: &[u8]) -> bool {
    if scan_contains_userinfo(
        bytes.len(),
        b':',
        b'/',
        b'?',
        b'#',
        b'@',
        |i| bytes[i],
    ) {
        return true;
    }
    if bytes.len() % 2 != 0 {
        return false;
    }
    scan_contains_userinfo(
        bytes.len() / 2,
        b':' as u16,
        b'/' as u16,
        b'?' as u16,
        b'#' as u16,
        b'@' as u16,
        |i| u16::from_ne_bytes([bytes[i * 2], bytes[i * 2 + 1]]),
    )
}

// ---------------------------------------------------------------------------
// HTTP Single-Range Header Parser (NetworkDataTaskFile.cpp::parseSingleRange)
// ---------------------------------------------------------------------------

#[inline]
fn parse_nonneg_i64(s: &str) -> Option<i64> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse::<i64>().ok()
}

/// Parses a single HTTP `Range` header against `file_size`.
///
/// Supports `"bytes=start-end"`, `"bytes=start-"`, and `"bytes=-suffix"`.
/// Clamps `end` to `file_size - 1`, and rejects multi-range headers containing
/// `,`, invalid/negative/empty/inverted ranges, and non-positive `file_size`.
pub fn parse_single_range(header: &str, file_size: i64) -> Option<(i64, i64)> {
    if file_size <= 0 {
        return None;
    }
    let spec = header.strip_prefix("bytes=")?;
    if spec.contains(',') {
        return None;
    }
    let (start_str, end_str) = spec.split_once('-')?;

    if start_str.is_empty() {
        let suffix_len = parse_nonneg_i64(end_str)?;
        if suffix_len <= 0 {
            return None;
        }
        let start = file_size.saturating_sub(suffix_len).max(0);
        let end = file_size - 1;
        return Some((start, end));
    }

    let start = parse_nonneg_i64(start_str)?;
    if end_str.is_empty() {
        let end = file_size - 1;
        if end < start {
            return None;
        }
        return Some((start, end));
    }

    let raw_end = parse_nonneg_i64(end_str)?;
    let end = raw_end.min(file_size - 1);
    if end < start {
        return None;
    }
    Some((start, end))
}

// ---------------------------------------------------------------------------
// Directory Listing HTML Builder (NetworkDataTaskFile.cpp)
// ---------------------------------------------------------------------------

fn append_html_escaped(out: &mut String, text: &str) {
    for ch in text.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(ch),
        }
    }
}

fn append_url_path_segment_encoded(out: &mut String, text: &str) {
    const HEX_DIGITS: &[u8; 16] = b"0123456789ABCDEF";
    for &ch in text.as_bytes() {
        let is_unreserved = ch.is_ascii_alphanumeric()
            || ch == b'-'
            || ch == b'.'
            || ch == b'_'
            || ch == b'~';
        if is_unreserved {
            out.push(ch as char);
        } else {
            out.push('%');
            out.push(HEX_DIGITS[((ch >> 4) & 0x0F) as usize] as char);
            out.push(HEX_DIGITS[(ch & 0x0F) as usize] as char);
        }
    }
}

/// Builds the HTML directory index page for `path_utf8` and `entries`.
///
/// Each entry tuple is `(name, is_dir, is_symlink)`. Directories are sorted
/// before files, then lexicographically by name (matching C++ `std::sort` on
/// `std::string`). Includes a `../` link when `path_utf8 != "/"`, HTML-escapes
/// `& < > " '`, percent-encodes link path segments per RFC 3986 unreserved
/// characters, and appends `/` for directories and `@` for symlinks.
pub fn build_dir_listing_html(path_utf8: &str, entries: &[(&str, bool, bool)]) -> String {
    let mut sorted: Vec<(&str, bool, bool)> = entries.to_vec();
    sorted.sort_by(|a, b| match (a.1, b.1) {
        (true, false) => std::cmp::Ordering::Less,
        (false, true) => std::cmp::Ordering::Greater,
        _ => a.0.cmp(b.0),
    });

    let mut html = String::with_capacity(256 + sorted.len().saturating_mul(64));
    html.push_str("<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Index of ");
    append_html_escaped(&mut html, path_utf8);
    html.push_str("</title></head><body><h1>Index of ");
    append_html_escaped(&mut html, path_utf8);
    html.push_str("</h1><ul>");
    if path_utf8 != "/" {
        html.push_str("<li><a href=\"../\">../</a></li>");
    }
    for (name, is_dir, is_symlink) in sorted {
        html.push_str("<li><a href=\"");
        append_url_path_segment_encoded(&mut html, name);
        if is_dir {
            html.push('/');
        }
        html.push_str("\">");
        append_html_escaped(&mut html, name);
        if is_dir {
            html.push('/');
        } else if is_symlink {
            html.push('@');
        }
        html.push_str("</a></li>");
    }
    html.push_str("</ul></body></html>");
    html
}

// ---------------------------------------------------------------------------
// Thin C-ABI Exports (locked signatures for cbindgen & C++ callers)
// ---------------------------------------------------------------------------

/// Scans an 8-bit byte buffer for RFC 3986 URL userinfo.
///
/// # Safety
/// When `len > 0`, `ptr` must be valid for reads of `len` bytes.
/// `out_auth_start` and `out_at` must be valid, non-null, aligned writable
/// pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_NetHelper_FindUserinfo8(
    ptr: *const u8,
    len: usize,
    out_auth_start: *mut usize,
    out_at: *mut usize,
) -> bool {
    if out_auth_start.is_null()
        || !out_auth_start.is_aligned()
        || out_at.is_null()
        || !out_at.is_aligned()
        || len == 0
        || ptr.is_null()
    {
        return false;
    }
    if len > isize::MAX as usize {
        return false;
    }
    // SAFETY: `ptr` is non-null and `len` is positive and <= `isize::MAX`;
    // the caller guarantees `ptr` is valid for reads of `len` bytes.
    let bytes = unsafe { slice::from_raw_parts(ptr, len) };
    let Some((auth_start, at)) = find_userinfo_8(bytes) else {
        return false;
    };
    // SAFETY: `out_auth_start` and `out_at` were verified non-null and aligned above,
    // and the caller guarantees valid writable `usize` storage.
    unsafe {
        out_auth_start.write(auth_start);
        out_at.write(at);
    }
    true
}

/// Scans a UTF-16 code-unit buffer for RFC 3986 URL userinfo.
///
/// # Safety
/// When `len > 0`, `ptr` must be properly aligned and valid for reads of `len`
/// `u16` elements. `out_auth_start` and `out_at` must be valid, non-null,
/// aligned writable pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_NetHelper_FindUserinfo16(
    ptr: *const u16,
    len: usize,
    out_auth_start: *mut usize,
    out_at: *mut usize,
) -> bool {
    if out_auth_start.is_null()
        || !out_auth_start.is_aligned()
        || out_at.is_null()
        || !out_at.is_aligned()
        || len == 0
        || ptr.is_null()
    {
        return false;
    }
    if !ptr.is_aligned() {
        return false;
    }
    if len
        .checked_mul(std::mem::size_of::<u16>())
        .is_none_or(|n| n > isize::MAX as usize)
    {
        return false;
    }
    // SAFETY: `ptr` is non-null, aligned for `u16`, and `len * size_of::<u16>()`
    // fits in `isize::MAX`; the caller guarantees `len` readable `u16` elements.
    let units = unsafe { slice::from_raw_parts(ptr, len) };
    let Some((auth_start, at)) = find_userinfo_16(units) else {
        return false;
    };
    // SAFETY: `out_auth_start` and `out_at` were verified non-null and aligned above,
    // and the caller guarantees valid writable `usize` storage.
    unsafe {
        out_auth_start.write(auth_start);
        out_at.write(at);
    }
    true
}

/// Returns `true` if `ptr[..len]` contains any `scheme://userinfo@host` URL in
/// either 8-bit or native-endian UTF-16 representation.
///
/// # Safety
/// When `len > 0`, `ptr` must be valid for reads of `len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_NetHelper_ContainsUrlUserinfo(ptr: *const u8, len: usize) -> bool {
    if ptr.is_null() || len == 0 || len > isize::MAX as usize {
        return false;
    }
    // SAFETY: `ptr` is non-null and `len` is positive and <= `isize::MAX`;
    // the caller guarantees `ptr` is valid for reads of `len` bytes.
    let bytes = unsafe { slice::from_raw_parts(ptr, len) };
    contains_url_userinfo(bytes)
}

/// Parses a single HTTP `Range` header into `[out_start, out_end]`.
///
/// # Safety
/// When `header_len > 0`, `header_ptr` must be valid for reads of `header_len`
/// bytes. `out_start` and `out_end` must be valid, non-null, aligned writable
/// `i64` pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_NetHelper_ParseSingleRange(
    header_ptr: *const c_char,
    header_len: usize,
    file_size: i64,
    out_start: *mut i64,
    out_end: *mut i64,
) -> bool {
    if header_ptr.is_null()
        || header_len == 0
        || header_len > isize::MAX as usize
        || out_start.is_null()
        || !out_start.is_aligned()
        || out_end.is_null()
        || !out_end.is_aligned()
    {
        return false;
    }
    // SAFETY: `header_ptr` is non-null and `header_len` is positive and
    // <= `isize::MAX`; the caller guarantees readable bytes for `header_len`.
    let bytes = unsafe { slice::from_raw_parts(header_ptr.cast::<u8>(), header_len) };
    let Ok(header) = str::from_utf8(bytes) else {
        return false;
    };
    let Some((start, end)) = parse_single_range(header, file_size) else {
        return false;
    };
    // SAFETY: `out_start` and `out_end` were verified non-null above, and the
    // caller guarantees valid, aligned writable `i64` storage.
    unsafe {
        out_start.write(start);
        out_end.write(end);
    }
    true
}

/// Builds a UTF-8 HTML directory listing and returns an owned buffer that must
/// be released with [`Z_NetHelper_FreeBuffer`].
///
/// Returns `0` on success, `-1` on invalid arguments.
///
/// # Safety
/// - `out_ptr` and `out_len` must be valid, non-null, aligned writable pointers.
/// - When `path_len > 0`, `path_ptr` must be valid for reads of `path_len` bytes.
/// - When `entries_len > 0`, `entries_ptr` must be aligned and valid for reads
///   of `entries_len` [`ZDirEntry`] structs, and each entry with `name_len > 0`
///   and non-null `name_ptr` must be valid for reads of `name_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_NetHelper_BuildDirListingHtml(
    path_ptr: *const c_char,
    path_len: usize,
    entries_ptr: *const ZDirEntry,
    entries_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || !out_ptr.is_aligned() || out_len.is_null() || !out_len.is_aligned() {
        return -1;
    }
    if path_len > isize::MAX as usize || (path_ptr.is_null() && path_len > 0) {
        return -1;
    }
    if entries_ptr.is_null() && entries_len > 0 {
        return -1;
    }
    if entries_len > 0 && !entries_ptr.is_aligned() {
        return -1;
    }
    if entries_len
        .checked_mul(std::mem::size_of::<ZDirEntry>())
        .is_none_or(|n| n > isize::MAX as usize)
    {
        return -1;
    }

    let path_cow = if path_len == 0 {
        std::borrow::Cow::Borrowed("")
    } else {
        // SAFETY: `path_ptr` is non-null and `path_len` is positive and
        // <= `isize::MAX`; the caller guarantees readable bytes for `path_len`.
        let path_bytes = unsafe { slice::from_raw_parts(path_ptr.cast::<u8>(), path_len) };
        String::from_utf8_lossy(path_bytes)
    };

    let mut owned_names: Vec<(String, bool, bool)> = Vec::new();
    if owned_names.try_reserve(entries_len).is_err() {
        return -1;
    }
    if entries_len > 0 {
        // SAFETY: `entries_ptr` is non-null, aligned for `ZDirEntry`, and its
        // byte length fits in `isize::MAX`; caller guarantees readable entries.
        let raw_entries = unsafe { slice::from_raw_parts(entries_ptr, entries_len) };
        for entry in raw_entries {
            if entry.name_ptr.is_null() || entry.name_len == 0 {
                continue;
            }
            if entry.name_len > isize::MAX as usize {
                return -1;
            }
            // SAFETY: `entry.name_ptr` is non-null and `entry.name_len` is
            // positive and <= `isize::MAX`; caller guarantees readable bytes.
            let name_bytes =
                unsafe { slice::from_raw_parts(entry.name_ptr.cast::<u8>(), entry.name_len) };
            owned_names.push((
                String::from_utf8_lossy(name_bytes).into_owned(),
                entry.is_dir != 0,
                entry.is_symlink != 0,
            ));
        }
    }

    let borrowed: Vec<(&str, bool, bool)> = owned_names
        .iter()
        .map(|(name, is_dir, is_symlink)| (name.as_str(), *is_dir, *is_symlink))
        .collect();
    let html = build_dir_listing_html(&path_cow, &borrowed);
    let boxed: Box<[u8]> = html.into_bytes().into_boxed_slice();
    let len = boxed.len();
    let raw = Box::into_raw(boxed) as *mut u8;

    // SAFETY: `out_ptr` and `out_len` were verified non-null above, and the
    // caller guarantees valid, aligned writable storage.
    unsafe {
        out_ptr.write(raw);
        out_len.write(len);
    }
    0
}

/// Frees a buffer previously allocated by [`Z_NetHelper_BuildDirListingHtml`].
///
/// # Safety
/// `ptr` and `len` must either be null / `0` (no-op) or match an exact buffer
/// returned by [`Z_NetHelper_BuildDirListingHtml`] that has not yet been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_NetHelper_FreeBuffer(ptr: *mut u8, len: usize) {
    if ptr.is_null() || len == 0 {
        return;
    }
    // SAFETY: The caller guarantees `(ptr, len)` came from
    // `Box::into_raw(Vec::into_boxed_slice())` in `Z_NetHelper_BuildDirListingHtml`
    // and is being freed exactly once.
    unsafe {
        drop(Box::from_raw(ptr::slice_from_raw_parts_mut(ptr, len)));
    }
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    // --- find_userinfo_8 / find_userinfo_16 ---

    #[test]
    fn find_userinfo_8_basic_and_last_at() {
        assert_eq!(find_userinfo_8(b"https://user:pass@example.com/path"), Some((8, 17)));
        assert_eq!(find_userinfo_8(b"http://a@b@host/"), Some((7, 10)));
        assert_eq!(find_userinfo_8(b"https://example.com/@user"), None);
        assert_eq!(find_userinfo_8(b"https://example.com?a=@b"), None);
        assert_eq!(find_userinfo_8(b"https://example.com#@frag"), None);
        assert_eq!(find_userinfo_8(b"no-scheme@example.com"), None);
        assert_eq!(find_userinfo_8(b""), None);
        assert_eq!(find_userinfo_8(b"a://"), None);
    }

    #[test]
    fn find_userinfo_16_basic_and_edges() {
        let u16_url: Vec<u16> = "https://u:p@host/p?q=@x".encode_utf16().collect();
        assert_eq!(find_userinfo_16(&u16_url), Some((8, 11)));

        let u16_multi_at: Vec<u16> = "http://a@b@host/".encode_utf16().collect();
        assert_eq!(find_userinfo_16(&u16_multi_at), Some((7, 10)));

        let u16_no_userinfo: Vec<u16> = "https://example.com/@profile".encode_utf16().collect();
        assert_eq!(find_userinfo_16(&u16_no_userinfo), None);

        assert_eq!(find_userinfo_16(&[]), None);
    }

    // --- contains_url_userinfo ---

    #[test]
    fn contains_url_userinfo_8bit_and_utf16_and_second_url() {
        assert!(contains_url_userinfo(b"prefix https://u:p@example.com/x"));
        assert!(contains_url_userinfo(b"https://clean.example/ https://secret@evil.example/"));
        assert!(!contains_url_userinfo(b"https://clean.example/@notuserinfo"));
        assert!(!contains_url_userinfo(b"plain text without scheme"));

        let utf16_bytes: Vec<u8> = "https://tok@api.example/v1"
            .encode_utf16()
            .flat_map(u16::to_ne_bytes)
            .collect();
        assert!(contains_url_userinfo(&utf16_bytes));

        let mut odd_utf16 = utf16_bytes;
        odd_utf16.push(0x00);
        assert!(!contains_url_userinfo(&odd_utf16));
    }

    // --- parse_single_range ---

    #[test]
    fn parse_single_range_valid_cases() {
        assert_eq!(parse_single_range("bytes=0-99", 1000), Some((0, 99)));
        assert_eq!(parse_single_range("bytes=0-5000", 100), Some((0, 99)));
        assert_eq!(parse_single_range("bytes=10-", 100), Some((10, 99)));
        assert_eq!(parse_single_range("bytes=-25", 100), Some((75, 99)));
        assert_eq!(parse_single_range("bytes=-500", 100), Some((0, 99)));
        assert_eq!(parse_single_range("bytes=5-5", 10), Some((5, 5)));
    }

    #[test]
    fn parse_single_range_rejects_invalid_cases() {
        assert_eq!(parse_single_range("items=0-10", 100), None);
        assert_eq!(parse_single_range("bytes=0-1,2-3", 100), None);
        assert_eq!(parse_single_range("bytes=0", 100), None);
        assert_eq!(parse_single_range("bytes=-", 100), None);
        assert_eq!(parse_single_range("bytes=-0", 100), None);
        assert_eq!(parse_single_range("bytes=--5", 100), None);
        assert_eq!(parse_single_range("bytes=-+5", 100), None);
        assert_eq!(parse_single_range("bytes=+0-5", 100), None);
        assert_eq!(parse_single_range("bytes=10-5", 100), None);
        assert_eq!(parse_single_range("bytes=100-", 100), None);
        assert_eq!(parse_single_range("bytes=0-10", 0), None);
        assert_eq!(parse_single_range("bytes=0-10", -1), None);
        assert_eq!(parse_single_range("bytes=999999999999999999999999-", 100), None);
        assert_eq!(parse_single_range("bytes=abc-def", 100), None);
    }

    // --- build_dir_listing_html ---

    #[test]
    fn build_dir_listing_html_sorting_escaping_encoding() {
        let entries = [
            ("zebra.txt", false, false),
            ("alpha dir", true, false),
            ("link<x>&\"'", false, true),
            ("Alpha.txt", false, false),
            ("beta", true, false),
        ];
        let html = build_dir_listing_html("/tmp/<dir>&\"'", &entries);
        assert!(html.starts_with(
            "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Index of /tmp/&lt;dir&gt;&amp;&quot;&#39;</title></head><body><h1>Index of /tmp/&lt;dir&gt;&amp;&quot;&#39;</h1><ul>"
        ));
        assert!(html.contains("<li><a href=\"../\">../</a></li>"));

        let pos_alpha_dir = html.find("alpha%20dir/").unwrap();
        let pos_beta_dir = html.find("beta/").unwrap();
        let pos_alpha_file = html.find("Alpha.txt").unwrap();
        let pos_link_file = html.find("link%3Cx%3E%26%22%27").unwrap();
        let pos_zebra_file = html.find("zebra.txt").unwrap();
        assert!(pos_alpha_dir < pos_beta_dir);
        assert!(pos_beta_dir < pos_alpha_file);
        assert!(pos_alpha_file < pos_link_file);
        assert!(pos_link_file < pos_zebra_file);
        assert!(html.contains("link&lt;x&gt;&amp;&quot;&#39;@</a></li>"));
        assert!(html.ends_with("</ul></body></html>"));
    }

    #[test]
    fn build_dir_listing_html_root_omits_parent_link() {
        let html = build_dir_listing_html("/", &[("a-b_c.d~1", false, false)]);
        assert!(!html.contains("../"));
        assert!(html.contains("<li><a href=\"a-b_c.d~1\">a-b_c.d~1</a></li>"));
    }

    // --- C-ABI roundtrips and null/edge guards ---

    #[test]
    fn c_abi_userinfo_roundtrips_and_null_guards() {
        let mut auth_start = 0usize;
        let mut at = 0usize;
        let url = b"https://user:pw@example.org/";
        // SAFETY: `url`, `auth_start`, and `at` are valid stack objects.
        assert!(unsafe {
            Z_NetHelper_FindUserinfo8(url.as_ptr(), url.len(), &mut auth_start, &mut at)
        });
        assert_eq!((auth_start, at), (8, 15));

        // Null/empty guards.
        // SAFETY: Null pointers are explicitly handled by the C-ABI shim.
        assert!(!unsafe { Z_NetHelper_FindUserinfo8(ptr::null(), 5, &mut auth_start, &mut at) });
        // SAFETY: Null output pointers are explicitly rejected.
        assert!(!unsafe { Z_NetHelper_FindUserinfo8(url.as_ptr(), url.len(), ptr::null_mut(), &mut at) });

        let url16: Vec<u16> = "ftp://a@b/".encode_utf16().collect();
        // SAFETY: `url16`, `auth_start`, and `at` are valid aligned buffers.
        assert!(unsafe {
            Z_NetHelper_FindUserinfo16(url16.as_ptr(), url16.len(), &mut auth_start, &mut at)
        });
        assert_eq!((auth_start, at), (6, 7));
        // SAFETY: Null pointer guard.
        assert!(!unsafe { Z_NetHelper_FindUserinfo16(ptr::null(), 4, &mut auth_start, &mut at) });

        // SAFETY: Valid slice and null guard.
        assert!(unsafe { Z_NetHelper_ContainsUrlUserinfo(url.as_ptr(), url.len()) });
        // SAFETY: Null pointer guard.
        assert!(!unsafe { Z_NetHelper_ContainsUrlUserinfo(ptr::null(), 10) });
    }

    #[test]
    fn c_abi_parse_single_range_and_guards() {
        let hdr = b"bytes=10-19";
        let mut start = -1i64;
        let mut end = -1i64;
        // SAFETY: All pointers reference valid stack memory for their lengths.
        assert!(unsafe {
            Z_NetHelper_ParseSingleRange(
                hdr.as_ptr().cast::<c_char>(),
                hdr.len(),
                100,
                &mut start,
                &mut end,
            )
        });
        assert_eq!((start, end), (10, 19));

        let bad_utf8 = [0xffu8, 0xfeu8];
        // SAFETY: `bad_utf8` is valid readable memory; invalid UTF-8 returns false.
        assert!(!unsafe {
            Z_NetHelper_ParseSingleRange(
                bad_utf8.as_ptr().cast::<c_char>(),
                bad_utf8.len(),
                100,
                &mut start,
                &mut end,
            )
        });
        // SAFETY: Null pointers are explicitly rejected.
        assert!(!unsafe {
            Z_NetHelper_ParseSingleRange(ptr::null(), 5, 100, &mut start, &mut end)
        });
    }

    #[test]
    fn c_abi_build_dir_listing_html_and_free() {
        let path = b"/data";
        let name1 = b"sub";
        let name2 = b"file.bin";
        let entries = [
            ZDirEntry {
                name_ptr: name2.as_ptr().cast::<c_char>(),
                name_len: name2.len(),
                is_dir: 0,
                is_symlink: 0,
            },
            ZDirEntry {
                name_ptr: ptr::null(),
                name_len: 0,
                is_dir: 0,
                is_symlink: 0,
            },
            ZDirEntry {
                name_ptr: name1.as_ptr().cast::<c_char>(),
                name_len: name1.len(),
                is_dir: 1,
                is_symlink: 0,
            },
        ];
        let mut out_ptr: *mut u8 = ptr::null_mut();
        let mut out_len: usize = 0;
        // SAFETY: All input/output pointers reference valid stack memory.
        let rc = unsafe {
            Z_NetHelper_BuildDirListingHtml(
                path.as_ptr().cast::<c_char>(),
                path.len(),
                entries.as_ptr(),
                entries.len(),
                &mut out_ptr,
                &mut out_len,
            )
        };
        assert_eq!(rc, 0);
        assert!(!out_ptr.is_null());
        assert!(out_len > 0);
        // SAFETY: `out_ptr` and `out_len` were just returned by BuildDirListingHtml.
        let html = str::from_utf8(unsafe { slice::from_raw_parts(out_ptr, out_len) }).unwrap();
        assert!(html.contains("<li><a href=\"../\">../</a></li>"));
        assert!(html.contains("<li><a href=\"sub/\">sub/</a></li>"));
        assert!(html.contains("<li><a href=\"file.bin\">file.bin</a></li>"));
        // SAFETY: Freeing the exact buffer returned by BuildDirListingHtml once.
        unsafe {
            Z_NetHelper_FreeBuffer(out_ptr, out_len);
        }

        // Null/zero-len free must be a safe no-op.
        // SAFETY: Explicitly guarded no-op.
        unsafe {
            Z_NetHelper_FreeBuffer(ptr::null_mut(), 0);
            Z_NetHelper_FreeBuffer(ptr::null_mut(), 42);
        }

        // Invalid args return -1.
        // SAFETY: Null output pointers are explicitly rejected.
        assert_eq!(
            unsafe {
                Z_NetHelper_BuildDirListingHtml(
                    path.as_ptr().cast::<c_char>(),
                    path.len(),
                    ptr::null(),
                    0,
                    ptr::null_mut(),
                    &mut out_len,
                )
            },
            -1
        );
        // SAFETY: Non-zero entries_len with null entries_ptr is rejected.
        assert_eq!(
            unsafe {
                Z_NetHelper_BuildDirListingHtml(
                    path.as_ptr().cast::<c_char>(),
                    path.len(),
                    ptr::null(),
                    1,
                    &mut out_ptr,
                    &mut out_len,
                )
            },
            -1
        );
    }
}
