//! Zawra Browser — Platform-Neutral HTTP Authentication & Request Classification Helpers
//!
//! Pure safe-Rust (`std`-only, zero external crates) replacements for the
//! HTTP authentication and Sieve request-type helpers previously in
//! `patches/webkit/Source/WebKit/NetworkProcess/znet/NetworkDataTaskZNet.cpp`:
//! - RFC 1321 MD5 digest (hex)
//! - RFC 4648 / RFC 7617 Basic `Authorization` header generation
//! - RFC 7235 / RFC 2617 / RFC 7616 `WWW-Authenticate` / `Proxy-Authenticate`
//!   challenge parsing, selection, parameter quoting/unquoting, and Digest
//!   `Authorization` header generation (`MD5` and `MD5-sess`, optional `qop=auth`)
//! - Zawra Sieve request-type inference from `Sec-Fetch-Dest`, `Accept`, and URL path
//!
//! All business logic is 100% safe Rust. `unsafe` is strictly confined to
//! thin C-ABI entry points (`Z_HttpAuth_*`) with explicit `// SAFETY:` proofs.

use std::collections::HashMap;
use std::ffi::{CStr, c_char};
use std::ptr;
use std::slice;
use std::str;

/// Authentication scheme identifier returned by [`Z_HttpAuth_SelectChallenge`].
pub const Z_AUTH_SCHEME_NONE: u32 = 0;
/// HTTP Basic authentication scheme (RFC 7617).
pub const Z_AUTH_SCHEME_BASIC: u32 = 1;
/// HTTP Digest authentication scheme (RFC 2617 / RFC 7616).
pub const Z_AUTH_SCHEME_DIGEST: u32 = 2;

/// Parsed and selected HTTP authentication challenge backed by a single owned
/// byte buffer (`buf_ptr[..buf_len]`). Every string field is stored as an
/// `(offset, len)` slice into that buffer so copying the struct by value never
/// creates dangling interior pointers.
///
/// Release `buf_ptr` with [`Z_HttpAuth_FreeBuffer`].
#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct ZHttpAuthChallenge {
    pub buf_ptr: *mut u8,
    pub buf_len: usize,
    pub scheme: u32,
    pub has_qop: u8,
    pub is_md5_sess: u8,
    pub realm_offset: usize,
    pub realm_len: usize,
    pub nonce_offset: usize,
    pub nonce_len: usize,
    pub opaque_offset: usize,
    pub opaque_len: usize,
    pub algorithm_offset: usize,
    pub algorithm_len: usize,
}

impl Default for ZHttpAuthChallenge {
    fn default() -> Self {
        Self {
            buf_ptr: ptr::null_mut(),
            buf_len: 0,
            scheme: Z_AUTH_SCHEME_NONE,
            has_qop: 0,
            is_md5_sess: 0,
            realm_offset: 0,
            realm_len: 0,
            nonce_offset: 0,
            nonce_len: 0,
            opaque_offset: 0,
            opaque_len: 0,
            algorithm_offset: 0,
            algorithm_len: 0,
        }
    }
}

// ---------------------------------------------------------------------------
// RFC 1321 MD5 Implementation
// ---------------------------------------------------------------------------

const MD5_SHIFTS: [u32; 64] = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, // Round 1
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, // Round 2
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, // Round 3
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, // Round 4
];

const MD5_K: [u32; 64] = [
    0xd76a_a478, 0xe8c7_b756, 0x2420_70db, 0xc1bd_ceee, 0xf57c_0faf, 0x4787_c62a, 0xa830_4613,
    0xfd46_9501, 0x6980_98d8, 0x8b44_f7af, 0xffff_5bb1, 0x895c_d7be, 0x6b90_1122, 0xfd98_7193,
    0xa679_438e, 0x49b4_0821, 0xf61e_2562, 0xc040_b340, 0x265e_5a51, 0xe9b6_c7aa, 0xd62f_105d,
    0x0244_1453, 0xd8a1_e681, 0xe7d3_fbc8, 0x21e1_cde6, 0xc337_07d6, 0xf4d5_0d87, 0x455a_14ed,
    0xa9e3_e905, 0xfcef_a3f8, 0x676f_02d9, 0x8d2a_4c8a, 0xfffa_3942, 0x8771_f681, 0x6d9d_6122,
    0xfde5_380c, 0xa4be_ea44, 0x4bde_cfa9, 0xf6bb_4b60, 0xbebf_bc70, 0x289b_7ec6, 0xeaa1_27fa,
    0xd4ef_3085, 0x0488_1d05, 0xd9d4_d039, 0xe6db_99e5, 0x1fa2_7cf8, 0xc4ac_5665, 0xf429_2244,
    0x432a_ff97, 0xab94_23a7, 0xfc93_a039, 0x655b_59c3, 0x8f0c_cc92, 0xffef_f47d, 0x8584_5dd1,
    0x6fa8_7e4f, 0xfe2c_e6e0, 0xa301_4314, 0x4e08_11a1, 0xf753_7e82, 0xbd3a_f235, 0x2ad7_d2bb,
    0xeb86_d391,
];

/// Computes the 16-byte RFC 1321 MD5 digest of `input`.
pub fn md5_digest(input: &[u8]) -> [u8; 16] {
    let mut a0: u32 = 0x6745_2301;
    let mut b0: u32 = 0xefcd_ab89;
    let mut c0: u32 = 0x98ba_dcfe;
    let mut d0: u32 = 0x1032_5476;

    let bit_len = (input.len() as u64).wrapping_mul(8);
    let mut chunks = input.chunks_exact(64);
    let mut m = [0u32; 16];

    let mut compress_block = |chunk: &[u8]| {
        for (i, word) in m.iter_mut().enumerate() {
            let off = i * 4;
            *word = u32::from_le_bytes([chunk[off], chunk[off + 1], chunk[off + 2], chunk[off + 3]]);
        }

        let mut a = a0;
        let mut b = b0;
        let mut c = c0;
        let mut d = d0;

        for i in 0..64 {
            let (f, g) = match i {
                0..=15 => ((b & c) | ((!b) & d), i),
                16..=31 => ((d & b) | ((!d) & c), (5 * i + 1) % 16),
                32..=47 => (b ^ c ^ d, (3 * i + 5) % 16),
                _ => (c ^ (b | (!d)), (7 * i) % 16),
            };
            let temp = d;
            d = c;
            c = b;
            let sum = a.wrapping_add(f).wrapping_add(MD5_K[i]).wrapping_add(m[g]);
            b = b.wrapping_add(sum.rotate_left(MD5_SHIFTS[i]));
            a = temp;
        }

        a0 = a0.wrapping_add(a);
        b0 = b0.wrapping_add(b);
        c0 = c0.wrapping_add(c);
        d0 = d0.wrapping_add(d);
    };

    for chunk in &mut chunks {
        compress_block(chunk);
    }

    let rem = chunks.remainder();
    let mut tail = [0u8; 128];
    tail[..rem.len()].copy_from_slice(rem);
    tail[rem.len()] = 0x80;
    let tail_len = if rem.len() < 56 { 64 } else { 128 };
    tail[tail_len - 8..tail_len].copy_from_slice(&bit_len.to_le_bytes());
    for chunk in tail[..tail_len].chunks_exact(64) {
        compress_block(chunk);
    }

    let mut out = [0u8; 16];
    out[0..4].copy_from_slice(&a0.to_le_bytes());
    out[4..8].copy_from_slice(&b0.to_le_bytes());
    out[8..12].copy_from_slice(&c0.to_le_bytes());
    out[12..16].copy_from_slice(&d0.to_le_bytes());
    out
}

/// Computes the lowercase 32-character hexadecimal RFC 1321 MD5 digest of `input`.
pub fn md5_hex(input: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let digest = md5_digest(input);
    let mut out = String::with_capacity(32);
    for byte in digest {
        out.push(HEX[(byte >> 4) as usize] as char);
        out.push(HEX[(byte & 0x0f) as usize] as char);
    }
    out
}

// ---------------------------------------------------------------------------
// RFC 4648 Base64 & RFC 7617 Basic Authorization Header
// ---------------------------------------------------------------------------

/// Encodes `input` using the standard RFC 4648 Base64 alphabet with `=` padding.
pub fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    let mut chunks = input.chunks_exact(3);
    for chunk in &mut chunks {
        let n = ((chunk[0] as u32) << 16) | ((chunk[1] as u32) << 8) | (chunk[2] as u32);
        out.push(TABLE[((n >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3f) as usize] as char);
        out.push(TABLE[((n >> 6) & 0x3f) as usize] as char);
        out.push(TABLE[(n & 0x3f) as usize] as char);
    }
    match chunks.remainder() {
        [a] => {
            let n = (*a as u32) << 16;
            out.push(TABLE[((n >> 18) & 0x3f) as usize] as char);
            out.push(TABLE[((n >> 12) & 0x3f) as usize] as char);
            out.push('=');
            out.push('=');
        }
        [a, b] => {
            let n = ((*a as u32) << 16) | ((*b as u32) << 8);
            out.push(TABLE[((n >> 18) & 0x3f) as usize] as char);
            out.push(TABLE[((n >> 12) & 0x3f) as usize] as char);
            out.push(TABLE[((n >> 6) & 0x3f) as usize] as char);
            out.push('=');
        }
        _ => {}
    }
    out
}

/// Builds an RFC 7617 `Basic <base64(user:password)>` header value.
pub fn build_basic_authorization(user: &str, password: &str) -> String {
    let mut creds = String::with_capacity(user.len() + 1 + password.len());
    creds.push_str(user);
    creds.push(':');
    creds.push_str(password);
    let mut header = String::with_capacity(6 + creds.len().div_ceil(3) * 4);
    header.push_str("Basic ");
    header.push_str(&base64_encode(creds.as_bytes()));
    header
}

// ---------------------------------------------------------------------------
// HTTP Auth Header Parsing & RFC 2617 / RFC 7616 Digest Generation
// ---------------------------------------------------------------------------

/// Parsed `WWW-Authenticate` or `Proxy-Authenticate` challenge.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedAuthChallenge {
    pub scheme: String,
    /// Parameter keys are stored lowercased (ASCII) for case-insensitive lookup.
    pub parameters: HashMap<String, String>,
}

/// Splits `value` on `separator`, ignoring occurrences inside double quotes
/// while respecting backslash escapes inside quoted strings.
pub fn split_auth_header_value(value: &str, separator: char) -> Vec<String> {
    let mut result = Vec::new();
    let mut current = String::new();
    let mut in_quotes = false;
    let mut escaped = false;

    for ch in value.chars() {
        if escaped {
            current.push(ch);
            escaped = false;
            continue;
        }
        if ch == '\\' && in_quotes {
            current.push(ch);
            escaped = true;
            continue;
        }
        if ch == '"' {
            in_quotes = !in_quotes;
        }
        if ch == separator && !in_quotes {
            result.push(std::mem::take(&mut current));
            continue;
        }
        current.push(ch);
    }
    result.push(current);
    result
}

/// Trims ASCII whitespace and removes surrounding double quotes and backslash
/// escapes from an HTTP auth parameter value.
pub fn unquote_auth_parameter(value: &str) -> String {
    let trimmed = value.trim_matches(|c: char| c.is_ascii_whitespace());
    if trimmed.len() >= 2 && trimmed.starts_with('"') && trimmed.ends_with('"') {
        let inner = &trimmed[1..trimmed.len() - 1];
        let mut out = String::with_capacity(inner.len());
        let mut escaped = false;
        for ch in inner.chars() {
            if escaped {
                out.push(ch);
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else {
                out.push(ch);
            }
        }
        out
    } else {
        trimmed.to_string()
    }
}

/// Quotes an HTTP auth parameter value per RFC 9110 `quoted-string`, escaping
/// `"` and `\` with a leading backslash.
pub fn quote_auth_parameter(value: &str) -> String {
    let mut out = String::with_capacity(value.len() + 2);
    out.push('"');
    for ch in value.chars() {
        if ch == '"' || ch == '\\' {
            out.push('\\');
        }
        out.push(ch);
    }
    out.push('"');
    out
}

fn insert_auth_param(params: &mut HashMap<String, String>, raw: &str) {
    let Some(eq_pos) = raw.find('=') else {
        return;
    };
    let name = raw[..eq_pos]
        .trim_matches(|c: char| c.is_ascii_whitespace())
        .to_ascii_lowercase();
    if name.is_empty() {
        return;
    }
    let value = unquote_auth_parameter(&raw[eq_pos + 1..]);
    params.insert(name, value);
}

/// Parses one or more HTTP authentication challenges from a `WWW-Authenticate`
/// or `Proxy-Authenticate` header value.
///
/// Correctly groups comma-separated `name=value` parameters with their owning
/// challenge scheme and supports multiple challenges in a single header line.
pub fn parse_auth_challenges(header_value: &str) -> Vec<ParsedAuthChallenge> {
    let mut challenges: Vec<ParsedAuthChallenge> = Vec::new();

    for segment in split_auth_header_value(header_value, ',') {
        let trimmed = segment.trim_matches(|c: char| c.is_ascii_whitespace());
        if trimmed.is_empty() {
            continue;
        }

        let eq_pos = trimmed.find('=');
        let ws_pos = trimmed.find(|c: char| c.is_ascii_whitespace());

        // Continuation parameter (e.g. `nonce="abc"` after `Digest realm="x"`):
        // either no whitespace at all, or `=` appears before any whitespace.
        let is_continuation = match (eq_pos, ws_pos) {
            (Some(_), None) => true,
            (Some(eq), Some(ws)) => eq < ws,
            _ => false,
        };

        if is_continuation && let Some(last) = challenges.last_mut() {
            insert_auth_param(&mut last.parameters, trimmed);
            continue;
        }

        let (scheme, rest) = match ws_pos {
            Some(ws) => (&trimmed[..ws], trimmed[ws..].trim_matches(|c: char| c.is_ascii_whitespace())),
            None => (trimmed, ""),
        };

        let mut parameters = HashMap::new();
        if !rest.is_empty() {
            insert_auth_param(&mut parameters, rest);
        }
        challenges.push(ParsedAuthChallenge {
            scheme: scheme.to_string(),
            parameters,
        });
    }

    challenges
}

/// Returns `true` if `parameters` describe a supported Digest challenge:
/// - non-empty `nonce`
/// - `algorithm` omitted or `MD5` / `MD5-sess` (case-insensitive)
/// - `qop` omitted or contains token `auth` (case-insensitive)
pub fn digest_parameters_supported(parameters: &HashMap<String, String>) -> bool {
    let nonce = parameters.get("nonce").map(String::as_str).unwrap_or("");
    if nonce.is_empty() {
        return false;
    }
    let algorithm = parameters
        .get("algorithm")
        .map(String::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or("MD5");
    if !algorithm.eq_ignore_ascii_case("md5") && !algorithm.eq_ignore_ascii_case("md5-sess") {
        return false;
    }
    if let Some(qop) = parameters.get("qop")
        && !qop.is_empty()
    {
        let has_auth = qop
            .split(',')
            .any(|tok| tok.trim_matches(|c: char| c.is_ascii_whitespace()).eq_ignore_ascii_case("auth"));
        if !has_auth {
            return false;
        }
    }
    true
}

/// Selects the preferred challenge from `header_value`: supported `Digest`
/// first, falling back to `Basic` only when no supported `Digest` challenge is
/// present. Unsupported schemes (`NTLM`, `Negotiate`, `Bearer`, etc.) are
/// ignored and yield `None`.
pub fn select_auth_challenge(header_value: &str) -> Option<ParsedAuthChallenge> {
    let challenges = parse_auth_challenges(header_value);
    if let Some(digest) = challenges.iter().find(|c| {
        c.scheme.eq_ignore_ascii_case("digest") && digest_parameters_supported(&c.parameters)
    }) {
        return Some(digest.clone());
    }
    challenges
        .into_iter()
        .find(|c| c.scheme.eq_ignore_ascii_case("basic"))
}

/// Builds an RFC 2617 / RFC 7616 `Digest` `Authorization` header value.
///
/// Supports `MD5` (default) and `MD5-sess`, with optional `qop=auth` (`nc=00000001`).
/// Returns `None` if `nonce` is empty, `algorithm` is unsupported, or `cnonce`
/// is empty when `MD5-sess` or `qop=auth` is used.
#[allow(clippy::too_many_arguments)]
pub fn build_digest_authorization(
    user: &str,
    password: &str,
    method: &str,
    uri: &str,
    realm: &str,
    nonce: &str,
    opaque: &str,
    algorithm: &str,
    cnonce: &str,
    has_qop: bool,
) -> Option<String> {
    if nonce.is_empty() {
        return None;
    }
    let alg = if algorithm.is_empty() {
        "MD5"
    } else {
        algorithm
    };
    let is_md5 = alg.eq_ignore_ascii_case("md5");
    let is_md5_sess = alg.eq_ignore_ascii_case("md5-sess");
    if !is_md5 && !is_md5_sess {
        return None;
    }
    if (is_md5_sess || has_qop) && cnonce.is_empty() {
        return None;
    }

    let eff_method = if method.is_empty() { "GET" } else { method };
    let eff_uri = if uri.is_empty() { "/" } else { uri };

    let mut ha1 = md5_hex(format!("{user}:{realm}:{password}").as_bytes());
    if is_md5_sess {
        ha1 = md5_hex(format!("{ha1}:{nonce}:{cnonce}").as_bytes());
    }
    let ha2 = md5_hex(format!("{eff_method}:{eff_uri}").as_bytes());
    let response_digest = if has_qop {
        md5_hex(format!("{ha1}:{nonce}:00000001:{cnonce}:auth:{ha2}").as_bytes())
    } else {
        md5_hex(format!("{ha1}:{nonce}:{ha2}").as_bytes())
    };

    let mut out = String::with_capacity(192);
    out.push_str("Digest username=");
    out.push_str(&quote_auth_parameter(user));
    out.push_str(", realm=");
    out.push_str(&quote_auth_parameter(realm));
    out.push_str(", nonce=");
    out.push_str(&quote_auth_parameter(nonce));
    out.push_str(", uri=");
    out.push_str(&quote_auth_parameter(eff_uri));
    out.push_str(", response=");
    out.push_str(&quote_auth_parameter(&response_digest));
    if !opaque.is_empty() {
        out.push_str(", opaque=");
        out.push_str(&quote_auth_parameter(opaque));
    }
    if !is_md5 {
        out.push_str(", algorithm=");
        out.push_str(alg);
    }
    if has_qop {
        out.push_str(", qop=auth, nc=00000001, cnonce=");
        out.push_str(&quote_auth_parameter(cnonce));
    }
    Some(out)
}

// ---------------------------------------------------------------------------
// Zawra Sieve Request-Type Inference
// ---------------------------------------------------------------------------

fn ends_with_ignore_ascii_case(haystack: &str, suffix: &str) -> bool {
    let h = haystack.as_bytes();
    let s = suffix.as_bytes();
    h.len() >= s.len() && h[h.len() - s.len()..].eq_ignore_ascii_case(s)
}

/// Infers the Zawra Sieve resource type from `Sec-Fetch-Dest`, `Accept`, and
/// URL path, returning a static NUL-terminated ASCII string.
pub fn infer_sieve_request_type(sec_fetch_dest: &str, accept: &str, path: &str) -> &'static CStr {
    if !sec_fetch_dest.is_empty() {
        if sec_fetch_dest.eq_ignore_ascii_case("document") {
            return c"document";
        }
        if sec_fetch_dest.eq_ignore_ascii_case("iframe")
            || sec_fetch_dest.eq_ignore_ascii_case("frame")
        {
            return c"subdocument";
        }
        if sec_fetch_dest.eq_ignore_ascii_case("script")
            || sec_fetch_dest.eq_ignore_ascii_case("worker")
        {
            return c"script";
        }
        if sec_fetch_dest.eq_ignore_ascii_case("style") {
            return c"stylesheet";
        }
        if sec_fetch_dest.eq_ignore_ascii_case("image") {
            return c"image";
        }
        if sec_fetch_dest.eq_ignore_ascii_case("font") {
            return c"font";
        }
        if sec_fetch_dest.eq_ignore_ascii_case("video")
            || sec_fetch_dest.eq_ignore_ascii_case("audio")
        {
            return c"media";
        }
        if sec_fetch_dest.eq_ignore_ascii_case("empty") {
            return c"xmlhttprequest";
        }
    }

    if !accept.is_empty() {
        if accept.contains("text/html") {
            return c"document";
        }
        if accept.contains("text/css") {
            return c"stylesheet";
        }
        if accept.contains("image/") {
            return c"image";
        }
    }

    if ends_with_ignore_ascii_case(path, ".js") || ends_with_ignore_ascii_case(path, ".mjs") {
        return c"script";
    }
    if ends_with_ignore_ascii_case(path, ".css") {
        return c"stylesheet";
    }
    if ends_with_ignore_ascii_case(path, ".png")
        || ends_with_ignore_ascii_case(path, ".jpg")
        || ends_with_ignore_ascii_case(path, ".jpeg")
        || ends_with_ignore_ascii_case(path, ".gif")
        || ends_with_ignore_ascii_case(path, ".webp")
        || ends_with_ignore_ascii_case(path, ".svg")
    {
        return c"image";
    }
    if ends_with_ignore_ascii_case(path, ".woff2")
        || ends_with_ignore_ascii_case(path, ".woff")
        || ends_with_ignore_ascii_case(path, ".ttf")
    {
        return c"font";
    }

    c"other"
}

// ---------------------------------------------------------------------------
// Internal C-ABI helpers
// ---------------------------------------------------------------------------

/// Converts a raw `(ptr, len)` pair into a UTF-8 `&str`, accepting empty slices
/// with null pointers.
///
/// # Safety
/// - When `len > 0`, `ptr` must be non-null and valid for reads of `len` bytes.
unsafe fn raw_bytes_to_str<'a>(ptr: *const c_char, len: usize) -> Option<&'a str> {
    if len == 0 {
        return Some("");
    }
    if ptr.is_null() || len > isize::MAX as usize {
        return None;
    }
    // SAFETY: Caller guarantees `ptr` is valid for reads of `len` bytes and we
    // verified `ptr` is non-null and `0 < len <= isize::MAX`.
    let bytes = unsafe { slice::from_raw_parts(ptr.cast::<u8>(), len) };
    str::from_utf8(bytes).ok()
}

/// Hands a Rust-allocated byte vector to C across the FFI boundary.
///
/// # Safety
/// - `out_ptr` and `out_len` must be valid, non-null, aligned writable pointers.
unsafe fn write_owned_buffer(bytes: Vec<u8>, out_ptr: *mut *mut u8, out_len: *mut usize) {
    let mut boxed = bytes.into_boxed_slice();
    let len = boxed.len();
    let raw = if len == 0 {
        ptr::null_mut()
    } else {
        boxed.as_mut_ptr()
    };
    if len > 0 {
        std::mem::forget(boxed);
    }
    // SAFETY: Caller verified `out_ptr` and `out_len` are valid, non-null, and
    // aligned for writes.
    unsafe {
        out_ptr.write(raw);
        out_len.write(len);
    }
}

// ---------------------------------------------------------------------------
// C-ABI Entry Points (`Z_HttpAuth_*`)
// ---------------------------------------------------------------------------

/// Infers the Zawra Sieve request type from HTTP request metadata.
///
/// Returns a pointer to a static NUL-terminated ASCII string (do not free).
///
/// # Safety
/// - Each `(ptr, len)` pair with `len > 0` must be non-null and valid for reads
///   of `len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_HttpAuth_InferSieveRequestType(
    sec_fetch_dest_ptr: *const c_char,
    sec_fetch_dest_len: usize,
    accept_ptr: *const c_char,
    accept_len: usize,
    path_ptr: *const c_char,
    path_len: usize,
) -> *const c_char {
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(sec_fetch_dest) = (unsafe { raw_bytes_to_str(sec_fetch_dest_ptr, sec_fetch_dest_len) })
    else {
        return c"other".as_ptr();
    };
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(accept) = (unsafe { raw_bytes_to_str(accept_ptr, accept_len) }) else {
        return c"other".as_ptr();
    };
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(path) = (unsafe { raw_bytes_to_str(path_ptr, path_len) }) else {
        return c"other".as_ptr();
    };
    infer_sieve_request_type(&sec_fetch_dest, &accept, &path).as_ptr()
}

/// Computes the 32-byte lowercase hexadecimal MD5 digest of `input_ptr[..input_len]`
/// and writes it into `out_buf[..out_cap]`.
///
/// Returns `0` on success, `-1` on invalid arguments or insufficient `out_cap` (< 32).
///
/// # Safety
/// - When `input_len > 0`, `input_ptr` must be valid for reads of `input_len` bytes.
/// - `out_buf` must be non-null and valid for writes of `out_cap` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_HttpAuth_Md5Hex(
    input_ptr: *const u8,
    input_len: usize,
    out_buf: *mut u8,
    out_cap: usize,
) -> i32 {
    if out_buf.is_null() || out_cap < 32 {
        return -1;
    }
    if input_len > isize::MAX as usize || (input_ptr.is_null() && input_len > 0) {
        return -1;
    }
    let input = if input_len == 0 {
        &[]
    } else {
        // SAFETY: `input_ptr` is non-null, `0 < input_len <= isize::MAX`, and the
        // caller guarantees readable bytes for `input_len`.
        unsafe { slice::from_raw_parts(input_ptr, input_len) }
    };
    let hex = md5_hex(input);
    // SAFETY: `out_buf` is non-null and caller guarantees at least `out_cap >= 32`
    // writable bytes.
    unsafe {
        ptr::copy_nonoverlapping(hex.as_ptr(), out_buf, 32);
    }
    0
}

/// Parses a `WWW-Authenticate` or `Proxy-Authenticate` header value and selects
/// the preferred supported challenge (`Basic` first, then supported `Digest`).
///
/// Returns `true` and populates `*out_challenge` when a supported challenge is
/// found; caller must release `out_challenge->buf_ptr` with [`Z_HttpAuth_FreeBuffer`].
/// Returns `false` if arguments are invalid or no supported challenge is present.
///
/// # Safety
/// - `out_challenge` must be a valid, non-null, aligned writable pointer.
/// - When `header_len > 0`, `header_ptr` must be valid for reads of `header_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_HttpAuth_SelectChallenge(
    header_ptr: *const c_char,
    header_len: usize,
    out_challenge: *mut ZHttpAuthChallenge,
) -> bool {
    if out_challenge.is_null() || !out_challenge.is_aligned() {
        return false;
    }
    // SAFETY: Precondition requires `header_ptr` to be readable for `header_len` bytes.
    let Some(header) = (unsafe { raw_bytes_to_str(header_ptr, header_len) }) else {
        return false;
    };
    if header.is_empty() {
        return false;
    }
    let Some(selected) = select_auth_challenge(&header) else {
        return false;
    };

    let scheme_id = if selected.scheme.eq_ignore_ascii_case("basic") {
        Z_AUTH_SCHEME_BASIC
    } else if selected.scheme.eq_ignore_ascii_case("digest") {
        Z_AUTH_SCHEME_DIGEST
    } else {
        return false;
    };

    let realm = selected
        .parameters
        .get("realm")
        .map(String::as_str)
        .unwrap_or("");
    let nonce = selected
        .parameters
        .get("nonce")
        .map(String::as_str)
        .unwrap_or("");
    let opaque = selected
        .parameters
        .get("opaque")
        .map(String::as_str)
        .unwrap_or("");
    let algorithm = selected
        .parameters
        .get("algorithm")
        .map(String::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or("MD5");
    let has_qop = selected
        .parameters
        .get("qop")
        .is_some_and(|q| !q.is_empty());
    let is_md5_sess = algorithm.eq_ignore_ascii_case("md5-sess");

    let total_len = realm.len() + nonce.len() + opaque.len() + algorithm.len();
    let mut backing = Vec::with_capacity(total_len);
    let mut push_slice = |s: &str| -> (usize, usize) {
        let off = backing.len();
        backing.extend_from_slice(s.as_bytes());
        (off, s.len())
    };
    let (realm_offset, realm_len) = push_slice(realm);
    let (nonce_offset, nonce_len) = push_slice(nonce);
    let (opaque_offset, opaque_len) = push_slice(opaque);
    let (algorithm_offset, algorithm_len) = push_slice(algorithm);

    let mut boxed = backing.into_boxed_slice();
    let buf_len = boxed.len();
    let buf_ptr = if buf_len == 0 {
        ptr::null_mut()
    } else {
        boxed.as_mut_ptr()
    };
    if buf_len > 0 {
        std::mem::forget(boxed);
    }

    // SAFETY: `out_challenge` was verified non-null and aligned above, and the
    // caller guarantees valid writable storage for `ZHttpAuthChallenge`.
    unsafe {
        out_challenge.write(ZHttpAuthChallenge {
            buf_ptr,
            buf_len,
            scheme: scheme_id,
            has_qop: u8::from(has_qop),
            is_md5_sess: u8::from(is_md5_sess),
            realm_offset,
            realm_len,
            nonce_offset,
            nonce_len,
            opaque_offset,
            opaque_len,
            algorithm_offset,
            algorithm_len,
        });
    }
    true
}

/// Builds an RFC 7617 `Basic <base64(user:password)>` header value and returns
/// an owned UTF-8 byte buffer (not NUL-terminated) that must be released with
/// [`Z_HttpAuth_FreeBuffer`].
///
/// Returns `0` on success, `-1` on invalid arguments.
///
/// # Safety
/// - `out_ptr` and `out_len` must be valid, non-null, aligned writable pointers.
/// - Each `(ptr, len)` pair with `len > 0` must be valid for reads of `len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_HttpAuth_BuildBasicHeader(
    user_ptr: *const c_char,
    user_len: usize,
    pass_ptr: *const c_char,
    pass_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() || !out_ptr.is_aligned() || !out_len.is_aligned() {
        return -1;
    }
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(user) = (unsafe { raw_bytes_to_str(user_ptr, user_len) }) else {
        return -1;
    };
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(pass) = (unsafe { raw_bytes_to_str(pass_ptr, pass_len) }) else {
        return -1;
    };
    let header = build_basic_authorization(&user, &pass);
    // SAFETY: `out_ptr` and `out_len` were validated non-null and aligned above.
    unsafe { write_owned_buffer(header.into_bytes(), out_ptr, out_len) };
    0
}

/// Builds an RFC 2617 / RFC 7616 `Digest` `Authorization` header value and
/// returns an owned UTF-8 byte buffer (not NUL-terminated) that must be released
/// with [`Z_HttpAuth_FreeBuffer`].
///
/// Returns `0` on success, `-1` on invalid arguments or unsupported parameters.
///
/// # Safety
/// - `out_ptr` and `out_len` must be valid, non-null, aligned writable pointers.
/// - Each `(ptr, len)` pair with `len > 0` must be valid for reads of `len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_HttpAuth_BuildDigestHeader(
    user_ptr: *const c_char,
    user_len: usize,
    pass_ptr: *const c_char,
    pass_len: usize,
    method_ptr: *const c_char,
    method_len: usize,
    uri_ptr: *const c_char,
    uri_len: usize,
    realm_ptr: *const c_char,
    realm_len: usize,
    nonce_ptr: *const c_char,
    nonce_len: usize,
    opaque_ptr: *const c_char,
    opaque_len: usize,
    algorithm_ptr: *const c_char,
    algorithm_len: usize,
    cnonce_ptr: *const c_char,
    cnonce_len: usize,
    has_qop: bool,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() || !out_ptr.is_aligned() || !out_len.is_aligned() {
        return -1;
    }
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(user) = (unsafe { raw_bytes_to_str(user_ptr, user_len) }) else {
        return -1;
    };
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(pass) = (unsafe { raw_bytes_to_str(pass_ptr, pass_len) }) else {
        return -1;
    };
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(method) = (unsafe { raw_bytes_to_str(method_ptr, method_len) }) else {
        return -1;
    };
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(uri) = (unsafe { raw_bytes_to_str(uri_ptr, uri_len) }) else {
        return -1;
    };
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(realm) = (unsafe { raw_bytes_to_str(realm_ptr, realm_len) }) else {
        return -1;
    };
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(nonce) = (unsafe { raw_bytes_to_str(nonce_ptr, nonce_len) }) else {
        return -1;
    };
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(opaque) = (unsafe { raw_bytes_to_str(opaque_ptr, opaque_len) }) else {
        return -1;
    };
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(algorithm) = (unsafe { raw_bytes_to_str(algorithm_ptr, algorithm_len) }) else {
        return -1;
    };
    // SAFETY: Precondition requires each non-empty slice to be readable for `len` bytes.
    let Some(cnonce) = (unsafe { raw_bytes_to_str(cnonce_ptr, cnonce_len) }) else {
        return -1;
    };

    let Some(header) = build_digest_authorization(
        &user, &pass, &method, &uri, &realm, &nonce, &opaque, &algorithm, &cnonce, has_qop,
    ) else {
        return -1;
    };
    // SAFETY: `out_ptr` and `out_len` were validated non-null and aligned above.
    unsafe { write_owned_buffer(header.into_bytes(), out_ptr, out_len) };
    0
}

/// Frees a byte buffer previously returned by [`Z_HttpAuth_SelectChallenge`],
/// [`Z_HttpAuth_BuildBasicHeader`], or [`Z_HttpAuth_BuildDigestHeader`].
///
/// Passing a null pointer or `len == 0` is a safe no-op.
///
/// # Safety
/// - `(ptr, len)` must come from an allocation returned by a `Z_HttpAuth_*`
///   function in this module and must not be freed more than once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_HttpAuth_FreeBuffer(ptr: *mut u8, len: usize) {
    if ptr.is_null() || len == 0 {
        return;
    }
    // SAFETY: `ptr` and `len` were created via `Vec::into_boxed_slice` followed
    // by `std::mem::forget` in this module; reconstructing the slice box once
    // releases the exact original allocation.
    unsafe {
        let slice_ptr = ptr::slice_from_raw_parts_mut(ptr, len);
        drop(Box::from_raw(slice_ptr));
    }
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rfc1321_md5_test_vectors() {
        let cases = [
            ("", "d41d8cd98f00b204e9800998ecf8427e"),
            ("a", "0cc175b9c0f1b6a831c399e269772661"),
            ("abc", "900150983cd24fb0d6963f7d28e17f72"),
            ("message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
            (
                "abcdefghijklmnopqrstuvwxyz",
                "c3fcd3d76192e4007dfb496cca67e13b",
            ),
            (
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789",
                "d174ab98d277d9f5a5611c2c9f419d9f",
            ),
            (
                "12345678901234567890123456789012345678901234567890123456789012345678901234567890",
                "57edf4a22be3c955ac49da2e2107b67a",
            ),
        ];
        for (input, expected) in cases {
            assert_eq!(md5_hex(input.as_bytes()), expected, "MD5 mismatch for {input:?}");
        }
    }

    #[test]
    fn rfc7617_basic_auth() {
        assert_eq!(
            build_basic_authorization("Aladdin", "open sesame"),
            "Basic QWxhZGRpbjpvcGVuIHNlc2FtZQ=="
        );
        assert_eq!(base64_encode(b""), "");
        assert_eq!(base64_encode(b"f"), "Zg==");
        assert_eq!(base64_encode(b"fo"), "Zm8=");
        assert_eq!(base64_encode(b"foo"), "Zm9v");
        assert_eq!(
            build_basic_authorization("user", "p:a:s:s"),
            "Basic dXNlcjpwOmE6czpz"
        );
    }

    #[test]
    fn rfc2617_digest_auth_vector() {
        // RFC 2617 Section 3.5 canonical example.
        let header = build_digest_authorization(
            "Mufasa",
            "Circle Of Life",
            "GET",
            "/dir/index.html",
            "testrealm@host.com",
            "dcd98b7102dd2f0e8b11d0f600bfb0c093",
            "5ccc069c403ebaf9f0171e9517f40e41",
            "MD5",
            "0a4f113b",
            true,
        )
        .expect("valid digest header");
        assert!(header.contains(r#"username="Mufasa""#), "{header}");
        assert!(header.contains(r#"realm="testrealm@host.com""#), "{header}");
        assert!(
            header.contains(r#"nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093""#),
            "{header}"
        );
        assert!(header.contains(r#"uri="/dir/index.html""#), "{header}");
        assert!(
            header.contains(r#"response="6629fae49393a05397450978507c4ef1""#),
            "{header}"
        );
        assert!(
            header.contains(r#"opaque="5ccc069c403ebaf9f0171e9517f40e41""#),
            "{header}"
        );
        assert!(
            header.contains(r#"qop=auth, nc=00000001, cnonce="0a4f113b""#),
            "{header}"
        );
        assert!(!header.contains("algorithm="), "{header}");
    }

    #[test]
    fn digest_md5_sess_and_legacy_no_qop() {
        let ha1_base = md5_hex(b"alice:realm:secret");
        let ha1_sess = md5_hex(format!("{ha1_base}:nonce1:cnonce1").as_bytes());
        let ha2 = md5_hex(b"POST:/api/items");
        let expected_sess = md5_hex(format!("{ha1_sess}:nonce1:00000001:cnonce1:auth:{ha2}").as_bytes());

        let header = build_digest_authorization(
            "alice",
            "secret",
            "POST",
            "/api/items",
            "realm",
            "nonce1",
            "",
            "MD5-sess",
            "cnonce1",
            true,
        )
        .expect("valid md5-sess header");
        assert!(header.contains(&format!(r#"response="{expected_sess}""#)));
        assert!(header.contains("algorithm=MD5-sess"));
        assert!(!header.contains("opaque="));

        // Legacy RFC 2617 without qop.
        let ha2_get = md5_hex(b"GET:/");
        let expected_legacy = md5_hex(format!("{ha1_base}:nonce2:{ha2_get}").as_bytes());
        let legacy = build_digest_authorization(
            "alice", "secret", "", "", "realm", "nonce2", "", "", "", false,
        )
        .expect("valid legacy digest header");
        assert!(legacy.contains(r#"uri="/""#));
        assert!(legacy.contains(&format!(r#"response="{expected_legacy}""#)));
        assert!(!legacy.contains("qop="));
        assert!(!legacy.contains("nc="));
        assert!(!legacy.contains("cnonce="));

        // Invalid: empty nonce, unsupported algorithm, or empty cnonce with qop/MD5-sess.
        assert!(build_digest_authorization("u", "p", "GET", "/", "r", "", "", "MD5", "c", true).is_none());
        assert!(build_digest_authorization("u", "p", "GET", "/", "r", "n", "", "SHA-256", "c", true).is_none());
        assert!(build_digest_authorization("u", "p", "GET", "/", "r", "n", "", "MD5", "", true).is_none());
        assert!(build_digest_authorization("u", "p", "GET", "/", "r", "n", "", "MD5-sess", "", false).is_none());
    }

    #[test]
    fn quote_unquote_and_split_auth_params() {
        assert_eq!(quote_auth_parameter(r#"a"b\c"#), r#""a\"b\\c""#);
        assert_eq!(unquote_auth_parameter(r#"  "a\"b\\c"  "#), r#"a"b\c"#);
        assert_eq!(unquote_auth_parameter("  plain_token "), "plain_token");

        let parts = split_auth_header_value(r#"realm="a, \"b\"", nonce="xyz", qop=auth"#, ',');
        assert_eq!(
            parts,
            vec![r#"realm="a, \"b\"""#, r#" nonce="xyz""#, r#" qop=auth"#]
        );
    }

    #[test]
    fn parse_and_select_auth_challenges() {
        let digest_hdr = r#"Digest realm="testrealm@host.com", qop="auth, auth-int", nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", opaque="5ccc069c403ebaf9f0171e9517f40e41""#;
        let selected = select_auth_challenge(digest_hdr).expect("should select Digest");
        assert_eq!(selected.scheme, "Digest");
        assert_eq!(selected.parameters.get("realm").map(String::as_str), Some("testrealm@host.com"));
        assert_eq!(
            selected.parameters.get("nonce").map(String::as_str),
            Some("dcd98b7102dd2f0e8b11d0f600bfb0c093")
        );
        assert_eq!(
            selected.parameters.get("opaque").map(String::as_str),
            Some("5ccc069c403ebaf9f0171e9517f40e41")
        );
        assert!(digest_parameters_supported(&selected.parameters));

        // Multiple challenges: supported Digest preferred over Basic.
        let multi = r#"NTLM, Basic realm="b", Digest realm="r", nonce="n""#;
        let chosen = select_auth_challenge(multi).expect("should prefer Digest");
        assert_eq!(chosen.scheme, "Digest");
        assert_eq!(chosen.parameters.get("realm").map(String::as_str), Some("r"));

        // Falls back to Basic when Digest is unsupported.
        let fallback = r#"Digest realm="r", nonce="n", algorithm=SHA-256, Basic realm="b""#;
        let fb = select_auth_challenge(fallback).expect("should fall back to Basic");
        assert_eq!(fb.scheme, "Basic");
        assert_eq!(fb.parameters.get("realm").map(String::as_str), Some("b"));

        // Unsupported Digest variants rejected.
        assert!(select_auth_challenge(r#"Digest realm="r""#).is_none());
        assert!(select_auth_challenge(r#"Digest realm="r", nonce="n", algorithm=SHA-256"#).is_none());
        assert!(select_auth_challenge(r#"Digest realm="r", nonce="n", qop="auth-int""#).is_none());
        assert!(select_auth_challenge("Negotiate").is_none());
        assert!(select_auth_challenge("Bearer realm=\"api\"").is_none());
    }

    #[test]
    fn sieve_request_type_inference() {
        assert_eq!(infer_sieve_request_type("document", "", ""), c"document");
        assert_eq!(infer_sieve_request_type("IFRAME", "", ""), c"subdocument");
        assert_eq!(infer_sieve_request_type("frame", "", ""), c"subdocument");
        assert_eq!(infer_sieve_request_type("worker", "", ""), c"script");
        assert_eq!(infer_sieve_request_type("style", "", ""), c"stylesheet");
        assert_eq!(infer_sieve_request_type("image", "", ""), c"image");
        assert_eq!(infer_sieve_request_type("font", "", ""), c"font");
        assert_eq!(infer_sieve_request_type("video", "", ""), c"media");
        assert_eq!(infer_sieve_request_type("audio", "", ""), c"media");
        assert_eq!(infer_sieve_request_type("empty", "", ""), c"xmlhttprequest");

        assert_eq!(infer_sieve_request_type("", "text/html,*/*", ""), c"document");
        assert_eq!(infer_sieve_request_type("", "text/css", ""), c"stylesheet");
        assert_eq!(infer_sieve_request_type("", "image/webp", ""), c"image");

        assert_eq!(infer_sieve_request_type("", "", "/static/app.MJS"), c"script");
        assert_eq!(infer_sieve_request_type("", "", "/a.css"), c"stylesheet");
        assert_eq!(infer_sieve_request_type("", "", "/img.svg"), c"image");
        assert_eq!(infer_sieve_request_type("", "", "/f.woff2"), c"font");
        assert_eq!(infer_sieve_request_type("", "", "/data.json"), c"other");
    }

    #[test]
    fn ffi_roundtrip_and_guards() {
        let mut md5_out = [0u8; 32];
        // SAFETY: `md5_out` is a valid 32-byte writable buffer and `b"abc"` is valid.
        let rc = unsafe { Z_HttpAuth_Md5Hex(b"abc".as_ptr(), 3, md5_out.as_mut_ptr(), 32) };
        assert_eq!(rc, 0);
        assert_eq!(&md5_out, b"900150983cd24fb0d6963f7d28e17f72");

        // Insufficient output buffer rejected.
        // SAFETY: `md5_out` is valid for 31 bytes and function returns -1 before writing.
        assert_eq!(unsafe { Z_HttpAuth_Md5Hex(b"abc".as_ptr(), 3, md5_out.as_mut_ptr(), 31) }, -1);

        // SelectChallenge round-trip.
        let hdr = br#"Digest realm="r1", nonce="n1", opaque="o1", algorithm=MD5-sess, qop="auth""#;
        let mut ch = ZHttpAuthChallenge::default();
        // SAFETY: `hdr` and `ch` are valid stack objects.
        let ok = unsafe { Z_HttpAuth_SelectChallenge(hdr.as_ptr().cast(), hdr.len(), &mut ch) };
        assert!(ok);
        assert_eq!(ch.scheme, Z_AUTH_SCHEME_DIGEST);
        assert_eq!(ch.has_qop, 1);
        assert_eq!(ch.is_md5_sess, 1);
        // SAFETY: `ch.buf_ptr` holds `ch.buf_len` initialized bytes returned by `Z_HttpAuth_SelectChallenge`.
        let backing = unsafe { slice::from_raw_parts(ch.buf_ptr, ch.buf_len) };
        assert_eq!(&backing[ch.realm_offset..ch.realm_offset + ch.realm_len], b"r1");
        assert_eq!(&backing[ch.nonce_offset..ch.nonce_offset + ch.nonce_len], b"n1");
        assert_eq!(&backing[ch.opaque_offset..ch.opaque_offset + ch.opaque_len], b"o1");
        assert_eq!(
            &backing[ch.algorithm_offset..ch.algorithm_offset + ch.algorithm_len],
            b"MD5-sess"
        );
        // SAFETY: `ch.buf_ptr`/`ch.buf_len` were allocated by `Z_HttpAuth_SelectChallenge`.
        unsafe { Z_HttpAuth_FreeBuffer(ch.buf_ptr, ch.buf_len) };

        // Basic FFI round-trip.
        let mut b_ptr: *mut u8 = ptr::null_mut();
        let mut b_len: usize = 0;
        // SAFETY: All pointers and lengths reference valid stack storage.
        let b_rc = unsafe {
            Z_HttpAuth_BuildBasicHeader(
                b"Aladdin".as_ptr().cast(),
                7,
                b"open sesame".as_ptr().cast(),
                11,
                &mut b_ptr,
                &mut b_len,
            )
        };
        assert_eq!(b_rc, 0);
        // SAFETY: `b_ptr` holds `b_len` bytes returned by `Z_HttpAuth_BuildBasicHeader`.
        let b_bytes = unsafe { slice::from_raw_parts(b_ptr, b_len) };
        assert_eq!(b_bytes, b"Basic QWxhZGRpbjpvcGVuIHNlc2FtZQ==");
        // SAFETY: `b_ptr`/`b_len` were allocated by `Z_HttpAuth_BuildBasicHeader`.
        unsafe { Z_HttpAuth_FreeBuffer(b_ptr, b_len) };

        // Digest FFI round-trip (RFC 2617 vector).
        let mut d_ptr: *mut u8 = ptr::null_mut();
        let mut d_len: usize = 0;
        // SAFETY: All pointers and lengths reference valid stack/static storage.
        let d_rc = unsafe {
            Z_HttpAuth_BuildDigestHeader(
                b"Mufasa".as_ptr().cast(),
                6,
                b"Circle Of Life".as_ptr().cast(),
                14,
                b"GET".as_ptr().cast(),
                3,
                b"/dir/index.html".as_ptr().cast(),
                15,
                b"testrealm@host.com".as_ptr().cast(),
                18,
                b"dcd98b7102dd2f0e8b11d0f600bfb0c093".as_ptr().cast(),
                34,
                b"5ccc069c403ebaf9f0171e9517f40e41".as_ptr().cast(),
                32,
                b"MD5".as_ptr().cast(),
                3,
                b"0a4f113b".as_ptr().cast(),
                8,
                true,
                &mut d_ptr,
                &mut d_len,
            )
        };
        assert_eq!(d_rc, 0);
        // SAFETY: `d_ptr` holds `d_len` UTF-8 bytes returned by `Z_HttpAuth_BuildDigestHeader`.
        let d_str = unsafe { str::from_utf8_unchecked(slice::from_raw_parts(d_ptr, d_len)) };
        assert!(d_str.contains(r#"response="6629fae49393a05397450978507c4ef1""#));
        // SAFETY: `d_ptr`/`d_len` were allocated by `Z_HttpAuth_BuildDigestHeader`.
        unsafe { Z_HttpAuth_FreeBuffer(d_ptr, d_len) };

        // FreeBuffer null/zero is a safe no-op.
        // SAFETY: Null pointer is explicitly permitted as a no-op.
        unsafe { Z_HttpAuth_FreeBuffer(ptr::null_mut(), 0) };
    }
}
