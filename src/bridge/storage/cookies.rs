use std::ffi::{c_char, CStr};

use browserdb::CookieEntry;

use crate::bridge::ffi;

use super::{GLOBAL_DB, NS_ERROR_FAILURE, NS_ERROR_INVALID_ARG, NS_ERROR_NOT_FOUND, NS_OK};

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Cookie Store
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Cookie flag bit layout shared across `Z_Cookie_Put`, `Z_Cookie_GetAll`, and C++ `ZawraStorageBridge`:
/// - Bit 0 (`0x01`): Secure
/// - Bit 1 (`0x02`): HttpOnly
/// - Bit 2 (`0x04`): SameSite=Strict
/// - Bit 3 (`0x08`): SameSite=Lax
/// - Neither `0x04` nor `0x08`: SameSite=None
pub const COOKIE_FLAG_SECURE: u8 = 0x01;
pub const COOKIE_FLAG_HTTP_ONLY: u8 = 0x02;
pub const COOKIE_FLAG_SAME_SITE_STRICT: u8 = 0x04;
pub const COOKIE_FLAG_SAME_SITE_LAX: u8 = 0x08;

/// Serialize `CookieEntry` records into the shared little-endian binary wire format:
/// per record:
///   - `expiry_secs: i64` (8B LE, Unix epoch seconds; 0 = session)
///   - `flags: u8`        (1B: bit 0 Secure, bit 1 HttpOnly, bit 2 Strict, bit 3 Lax)
///   - `domain_len: u32`  (4B LE) + `domain` UTF-8 bytes
///   - `path_len: u32`    (4B LE) + `path` UTF-8 bytes
///   - `name_len: u32`    (4B LE) + `name` UTF-8 bytes
///   - `value_len: u32`   (4B LE) + `value` UTF-8 bytes
pub(crate) fn serialize_cookies_wire(entries: &[CookieEntry]) -> Result<Vec<u8>, String> {
    if entries.is_empty() {
        return Ok(Vec::new());
    }
    let total_cap: usize = entries
        .iter()
        .map(|e| 8 + 1 + 16 + e.domain.len() + e.path.len() + e.name.len() + e.value.len())
        .sum();
    let mut out = Vec::with_capacity(total_cap);

    let push_str = |buf: &mut Vec<u8>, field: &str, s: &str| -> Result<(), String> {
        let len = u32::try_from(s.len())
            .map_err(|_| format!("cookie {field} length {} exceeds u32::MAX", s.len()))?;
        buf.extend_from_slice(&len.to_le_bytes());
        buf.extend_from_slice(s.as_bytes());
        Ok(())
    };

    for entry in entries {
        let expiry_secs = i64::try_from(entry.expiry).unwrap_or(i64::MAX);
        out.extend_from_slice(&expiry_secs.to_le_bytes());
        out.push(entry.flags);
        push_str(&mut out, "domain", &entry.domain)?;
        push_str(&mut out, "path", &entry.path)?;
        push_str(&mut out, "name", &entry.name)?;
        push_str(&mut out, "value", &entry.value)?;
    }
    Ok(out)
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
/// Store a cookie.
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
    // SAFETY: `name` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let name_str  = unsafe { CStr::from_ptr(name).to_string_lossy().into_owned() };
    // SAFETY: `value` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let value_str = unsafe { CStr::from_ptr(value).to_string_lossy().into_owned() };
    let path_str = if path.is_null() { String::new() } else {
        // SAFETY: `path` is non-null and caller guarantees a valid NUL-terminated C string.
        unsafe { CStr::from_ptr(path).to_string_lossy().into_owned() }
    };
    let domain_str = if domain.is_null() { String::new() } else {
        // SAFETY: `domain` is non-null and caller guarantees a valid NUL-terminated C string.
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
        Err(e) => {
            eprintln!(
                "[ZAWRA-RUST] Z_Cookie_Put failed (domain='{}', name='{}'): {}",
                entry.domain, entry.name, e
            );
            NS_ERROR_FAILURE
        }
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
    // SAFETY: `name` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let name_str = match unsafe { ffi::c_str(name) } {
        Some(s) => s,
        None => return NS_ERROR_INVALID_ARG,
    };

    match db!().cookies().get(domain_hash, &name_str) {
        Err(e) => {
            eprintln!(
                "[ZAWRA-RUST] Z_Cookie_Get failed (domain_hash={:#x}, name='{}'): {}",
                domain_hash, name_str, e
            );
            NS_ERROR_FAILURE
        }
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
            // SAFETY: `copy_len < out_buf_len` so `out_buf.add(copy_len)` is in bounds.
            unsafe {
                *out_buf.add(copy_len) = 0;
            }
            NS_OK
        }
    }
}

pub(crate) fn path_matches_rfc6265(cookie_path: &str, request_path: &str) -> bool {
    cookie_path.is_empty()
        || cookie_path == "/"
        || request_path == cookie_path
        || (request_path.starts_with(cookie_path)
            && (cookie_path.ends_with('/')
                || request_path.as_bytes().get(cookie_path.len()) == Some(&b'/')))
}

/// SameSite request context values for `Z_Cookie_GetForDomainEx`.
pub const COOKIE_SAME_SITE_CTX_CROSS_SITE: u8 = 0;
pub const COOKIE_SAME_SITE_CTX_LAX_TOP_LEVEL: u8 = 1;
pub const COOKIE_SAME_SITE_CTX_SAME_SITE: u8 = 2;

pub(crate) fn cookie_matches_security_context(
    flags: u8,
    is_secure_transport: bool,
    same_site_context: u8,
) -> bool {
    if !is_secure_transport && (flags & COOKIE_FLAG_SECURE) != 0 {
        return false;
    }
    let is_strict = (flags & COOKIE_FLAG_SAME_SITE_STRICT) != 0;
    let is_lax = (flags & COOKIE_FLAG_SAME_SITE_LAX) != 0;
    match same_site_context {
        COOKIE_SAME_SITE_CTX_CROSS_SITE => !is_strict && !is_lax,
        COOKIE_SAME_SITE_CTX_LAX_TOP_LEVEL => !is_strict,
        _ => true,
    }
}

pub(crate) fn join_cookies_bounded(entries: &[&CookieEntry], max_len: usize) -> (String, usize) {
    let mut combined = String::new();
    let mut omitted = 0usize;
    for entry in entries {
        let sep = if combined.is_empty() { 0 } else { 2 }; // "; "
        let pair_len = entry.name.len() + 1 + entry.value.len(); // "name=value"
        if combined.len().saturating_add(sep).saturating_add(pair_len) > max_len {
            omitted += 1;
            continue;
        }
        if sep != 0 {
            combined.push_str("; ");
        }
        combined.push_str(&entry.name);
        combined.push('=');
        combined.push_str(&entry.value);
    }
    (combined, omitted)
}

unsafe fn get_for_domain_impl(
    domain_hash_hi: u64,
    domain_hash_lo: u64,
    path: *const c_char,
    filter_security: Option<(bool, u8)>,
    out_buf: *mut c_char,
    out_buf_len: usize,
    fn_name: &str,
) -> i32 {
    if out_buf.is_null() || out_buf_len == 0 {
        return NS_ERROR_INVALID_ARG;
    }
    let domain_hash = ((domain_hash_hi as u128) << 64) | (domain_hash_lo as u128);
    let path_str = if path.is_null() {
        String::new()
    } else {
        // SAFETY: `path` is non-null and caller guarantees a valid NUL-terminated C string.
        unsafe { CStr::from_ptr(path).to_string_lossy().into_owned() }
    };
    let now_secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    match db!().cookies().get_by_domain(domain_hash) {
        Err(e) => {
            eprintln!(
                "[ZAWRA-RUST] {} failed (domain_hash={:#x}, path='{}'): {}",
                fn_name, domain_hash, path_str, e
            );
            NS_ERROR_FAILURE
        }
        Ok(entries) => {
            let filtered: Vec<&CookieEntry> = entries
                .iter()
                .filter(|e| {
                    if e.expiry > 0 && e.expiry <= now_secs {
                        return false;
                    }
                    if !path_str.is_empty() && !path_matches_rfc6265(&e.path, &path_str) {
                        return false;
                    }
                    if let Some((is_secure, same_site_ctx)) = filter_security {
                        if !cookie_matches_security_context(e.flags, is_secure, same_site_ctx) {
                            return false;
                        }
                    }
                    true
                })
                .collect();
            if filtered.is_empty() {
                return NS_ERROR_NOT_FOUND;
            }
            let max_len = out_buf_len - 1;
            let (combined, omitted) = join_cookies_bounded(&filtered, max_len);
            if omitted > 0 {
                eprintln!(
                    "[ZAWRA-STORAGE] {} omitted {} of {} cookie(s) to preserve whole-cookie boundaries (domain_hash={:#x}, path='{}', written={} bytes, capacity={} bytes)",
                    fn_name,
                    omitted,
                    filtered.len(),
                    domain_hash,
                    path_str,
                    combined.len(),
                    out_buf_len
                );
            }
            if combined.is_empty() {
                return NS_ERROR_FAILURE;
            }
            let bytes = combined.as_bytes();
            let copy_len = bytes.len();
            // SAFETY: `out_buf` is non-null, `copy_len <= max_len == out_buf_len - 1`, and caller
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

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_GetForDomain(
    domain_hash_hi: u64,
    domain_hash_lo: u64,
    path:           *const c_char,
    out_buf:        *mut c_char,
    out_buf_len:    usize,
) -> i32 {
    // SAFETY: Caller upholds the same contract as `Z_Cookie_GetForDomain`.
    unsafe {
        get_for_domain_impl(
            domain_hash_hi,
            domain_hash_lo,
            path,
            None,
            out_buf,
            out_buf_len,
            "Z_Cookie_GetForDomain",
        )
    }
}

/// Non-ABI-breaking extended variant of `Z_Cookie_GetForDomain` adding
/// `Secure` and `SameSite` filtering.
///
/// - `is_secure`: non-zero for HTTPS / secure transport; `0` omits `Secure` cookies.
/// - `same_site_context`: `0` = cross-site subresource (`None` only),
///   `1` = top-level safe cross-site navigation (`Lax` and `None`),
///   `2` = same-site (`Strict`, `Lax`, and `None`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_GetForDomainEx(
    domain_hash_hi:    u64,
    domain_hash_lo:    u64,
    path:              *const c_char,
    is_secure:         u8,
    same_site_context: u8,
    out_buf:           *mut c_char,
    out_buf_len:       usize,
) -> i32 {
    // SAFETY: Caller upholds the same pointer/buffer validity guarantees.
    unsafe {
        get_for_domain_impl(
            domain_hash_hi,
            domain_hash_lo,
            path,
            Some((is_secure != 0, same_site_context)),
            out_buf,
            out_buf_len,
            "Z_Cookie_GetForDomainEx",
        )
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
        Err(e) => {
            eprintln!(
                "[ZAWRA-RUST] Z_Cookie_DeleteForDomain failed during lookup (domain_hash={:#x}): {}",
                domain_hash, e
            );
            NS_ERROR_FAILURE
        }
        Ok(entries) => {
            let mut rc = NS_OK;
            for entry in entries {
                if let Err(e) = db!().cookies().delete(domain_hash, &entry.name) {
                    eprintln!(
                        "[ZAWRA-RUST] Z_Cookie_DeleteForDomain failed deleting cookie (domain_hash={:#x}, name='{}'): {}",
                        domain_hash, entry.name, e
                    );
                    rc = NS_ERROR_FAILURE;
                }
            }
            rc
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
    // SAFETY: `name` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let name_str = match unsafe { ffi::c_str(name) } {
        Some(s) => s,
        None => return NS_ERROR_INVALID_ARG,
    };
    match db!().cookies().delete(domain_hash, name_str) {
        Ok(_) => NS_OK,
        Err(e) => {
            eprintln!(
                "[ZAWRA-RUST] Z_Cookie_Delete failed (domain_hash={:#x}, name='{}'): {}",
                domain_hash, name_str, e
            );
            NS_ERROR_FAILURE
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_DeleteAll() -> i32 {
    match db!().cookies().get_all() {
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_Cookie_DeleteAll failed during lookup: {}", e);
            NS_ERROR_FAILURE
        }
        Ok(entries) => {
            let mut rc = NS_OK;
            for entry in &entries {
                if let Err(e) = db!().cookies().delete(entry.domain_hash, &entry.name) {
                    eprintln!(
                        "[ZAWRA-RUST] Z_Cookie_DeleteAll failed deleting cookie (domain_hash={:#x}, name='{}'): {}",
                        entry.domain_hash, entry.name, e
                    );
                    rc = NS_ERROR_FAILURE;
                }
            }
            rc
        }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
/// Retrieve all cookies from `BrowserDB` serialized in the shared little-endian
/// binary wire format.
///
/// On success writes a heap-allocated buffer to `*out_ptr` / `*out_len`.
/// If the cookie store is empty, writes `(null, 0)` and returns `NS_OK`.
/// Non-empty buffers must be freed with `Z_Free_Buffer`.
///
/// # Safety
/// `out_ptr` and `out_len` must be valid, properly aligned, non-null writable pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_GetAll(
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        eprintln!("[ZAWRA-RUST] Z_Cookie_GetAll failed: out_ptr or out_len is null");
        return NS_ERROR_INVALID_ARG;
    }
    // SAFETY: `out_ptr` and `out_len` are verified non-null and caller guarantees
    // aligned writable memory for one `*mut u8` and one `usize`.
    unsafe {
        *out_ptr = std::ptr::null_mut();
        *out_len = 0;
    }

    let entries = match db!().cookies().get_all() {
        Ok(list) => list,
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_Cookie_GetAll failed reading cookie store: {}", e);
            return NS_ERROR_FAILURE;
        }
    };

    if entries.is_empty() {
        return NS_OK;
    }

    let payload = match serialize_cookies_wire(&entries) {
        Ok(bytes) => bytes,
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_Cookie_GetAll serialization failed: {}", e);
            return NS_ERROR_FAILURE;
        }
    };

    // SAFETY: `out_ptr` and `out_len` are verified non-null and caller guarantees
    // aligned writable memory; `export_boxed_slice` transfers ownership for `Z_Free_Buffer`.
    match unsafe { ffi::export_boxed_slice(payload, out_ptr, out_len) } {
        Ok(()) => NS_OK,
        Err(code) => {
            eprintln!("[ZAWRA-RUST] Z_Cookie_GetAll export_boxed_slice failed: {}", code);
            code
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn decode_cookies_wire(mut buf: &[u8]) -> Vec<CookieEntry> {
        let mut out = Vec::new();
        while !buf.is_empty() {
            let expiry_secs = i64::from_le_bytes(buf[..8].try_into().unwrap());
            buf = &buf[8..];
            let flags = buf[0];
            buf = &buf[1..];
            let mut take_str = || -> String {
                let len = u32::from_le_bytes(buf[..4].try_into().unwrap()) as usize;
                buf = &buf[4..];
                let s = std::str::from_utf8(&buf[..len]).unwrap().to_owned();
                buf = &buf[len..];
                s
            };
            let domain = take_str();
            let path = take_str();
            let name = take_str();
            let value = take_str();
            out.push(CookieEntry {
                domain_hash: 0,
                name,
                value,
                path,
                domain,
                expiry: expiry_secs.max(0) as u64,
                flags,
            });
        }
        out
    }

    #[test]
    fn test_serialize_cookies_wire_round_trip() {
        assert!(serialize_cookies_wire(&[]).unwrap().is_empty());

        let sample = vec![
            CookieEntry {
                domain_hash: 1,
                domain: ".example.com".into(),
                path: "/".into(),
                name: "sid".into(),
                value: "abc=123".into(),
                expiry: 1_750_000_000,
                flags: COOKIE_FLAG_SECURE | COOKIE_FLAG_HTTP_ONLY | COOKIE_FLAG_SAME_SITE_LAX,
            },
            CookieEntry {
                domain_hash: 2,
                domain: "localhost".into(),
                path: "/app".into(),
                name: "sess".into(),
                value: "".into(),
                expiry: 0,
                flags: COOKIE_FLAG_SAME_SITE_STRICT,
            },
        ];

        let wire = serialize_cookies_wire(&sample).unwrap();
        let decoded = decode_cookies_wire(&wire);
        assert_eq!(decoded.len(), 2);
        for (orig, dec) in sample.iter().zip(decoded.iter()) {
            assert_eq!(dec.domain, orig.domain);
            assert_eq!(dec.path, orig.path);
            assert_eq!(dec.name, orig.name);
            assert_eq!(dec.value, orig.value);
            assert_eq!(dec.expiry, orig.expiry);
            assert_eq!(dec.flags, orig.flags);
        }
    }

    #[test]
    fn test_rfc6265_path_boundary_matching() {
        assert!(path_matches_rfc6265("/api", "/api"));
        assert!(path_matches_rfc6265("/api", "/api/v1"));
        assert!(path_matches_rfc6265("/api", "/api/"));
        assert!(!path_matches_rfc6265("/api", "/api2"));
        assert!(!path_matches_rfc6265("/api", "/apiv1"));
        assert!(path_matches_rfc6265("/api/", "/api/v1"));
        assert!(!path_matches_rfc6265("/api/", "/api"));
        assert!(path_matches_rfc6265("/", "/anything"));
        assert!(path_matches_rfc6265("", "/anything"));
    }

    #[test]
    fn test_cookie_matches_security_context() {
        let secure_strict = COOKIE_FLAG_SECURE | COOKIE_FLAG_SAME_SITE_STRICT;
        let secure_lax = COOKIE_FLAG_SECURE | COOKIE_FLAG_SAME_SITE_LAX;
        let secure_none = COOKIE_FLAG_SECURE;
        let plain_none = 0u8;

        // Secure cookie withheld on non-secure transport.
        assert!(!cookie_matches_security_context(secure_none, false, COOKIE_SAME_SITE_CTX_SAME_SITE));
        assert!(cookie_matches_security_context(plain_none, false, COOKIE_SAME_SITE_CTX_SAME_SITE));
        assert!(cookie_matches_security_context(secure_none, true, COOKIE_SAME_SITE_CTX_CROSS_SITE));

        // SameSite gating.
        assert!(!cookie_matches_security_context(secure_strict, true, COOKIE_SAME_SITE_CTX_CROSS_SITE));
        assert!(!cookie_matches_security_context(secure_strict, true, COOKIE_SAME_SITE_CTX_LAX_TOP_LEVEL));
        assert!(cookie_matches_security_context(secure_strict, true, COOKIE_SAME_SITE_CTX_SAME_SITE));

        assert!(!cookie_matches_security_context(secure_lax, true, COOKIE_SAME_SITE_CTX_CROSS_SITE));
        assert!(cookie_matches_security_context(secure_lax, true, COOKIE_SAME_SITE_CTX_LAX_TOP_LEVEL));
        assert!(cookie_matches_security_context(secure_lax, true, COOKIE_SAME_SITE_CTX_SAME_SITE));
    }

    #[test]
    fn test_join_cookies_bounded_preserves_whole_pairs() {
        let a = CookieEntry {
            domain_hash: 1,
            domain: "example.com".into(),
            path: "/".into(),
            name: "a".into(),
            value: "111".into(),
            expiry: 0,
            flags: 0,
        };
        let b = CookieEntry {
            domain_hash: 1,
            domain: "example.com".into(),
            path: "/".into(),
            name: "b".into(),
            value: "éé".into(), // 4 UTF-8 bytes
            expiry: 0,
            flags: 0,
        };
        let c = CookieEntry {
            domain_hash: 1,
            domain: "example.com".into(),
            path: "/".into(),
            name: "c".into(),
            value: "2".into(),
            expiry: 0,
            flags: 0,
        };
        let refs = vec![&a, &b, &c];

        // "a=111" is 5 bytes; "; b=éé" is 8 bytes (total 13); "; c=2" is 5 bytes (total 18).
        // With max_len = 12, `b` must be omitted cleanly rather than sliced mid-UTF-8;
        // `c` ("; c=2" = 5 bytes, total 10) still fits as a complete pair.
        let (joined, omitted) = join_cookies_bounded(&refs, 12);
        assert_eq!(joined, "a=111; c=2");
        assert_eq!(omitted, 1);

        // When only `c=2` (3 bytes) fits within max_len = 4, earlier oversized pairs are omitted.
        let (only_c, omitted_two) = join_cookies_bounded(&refs, 4);
        assert_eq!(only_c, "c=2");
        assert_eq!(omitted_two, 2);

        // If no complete pair fits within max_len, nothing is emitted.
        let (empty, omitted_all) = join_cookies_bounded(&refs, 2);
        assert_eq!(empty, "");
        assert_eq!(omitted_all, 3);
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
