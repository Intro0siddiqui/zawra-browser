//! Audited C-ABI helper primitives for `wpe_glue`.
//!
//! Centralizes pointer validation, bounded string/byte reads, bounds-checked
//! output buffer writes, and heap buffer export/reclaim so callers across
//! `storage/*`, `settings.rs`, `vault.rs`, and `shield/engine.rs` avoid
//! ad-hoc raw pointer operations and unbounded `CStr::from_ptr` reads.
//!
//! This module is intentionally `std`-only so it can be unit-tested standalone
//! with `rustc --edition=2024 --test src/wpe_glue/ffi.rs`.

use std::ffi::{CStr, c_char};
use std::ptr;
use std::slice;

/// Error code returned for null pointers, out-of-bounds lengths, or invalid
/// UTF-8 (matches `NS_ERROR_INVALID_ARG` in `wpe_glue::storage`).
pub const FFI_ERR_INVALID_ARG: i32 = -2147024809i32;

/// Convert a NUL-terminated C string pointer into a borrowed UTF-8 `&str`.
///
/// Returns `None` if `ptr` is null or the bytes before the terminating NUL are
/// not valid UTF-8.
///
/// # Safety
/// If `ptr` is non-null, it must point to a valid, NUL-terminated byte sequence
/// that remains valid and immutable for the lifetime `'a`, and whose length
/// including the terminating NUL does not exceed `isize::MAX`.
pub unsafe fn c_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    // SAFETY: Caller guarantees non-null `ptr` points to a valid NUL-terminated
    // string that stays live and immutable for `'a`.
    unsafe { CStr::from_ptr(ptr) }.to_str().ok()
}

/// Convert a length-bounded C string buffer into a borrowed UTF-8 `&str`.
///
/// Reads at most `len` bytes from `ptr`, trims at the first NUL byte if one is
/// present within that bound, and validates UTF-8. Unlike [`c_str`], this never
/// scans past `len` bytes, preventing out-of-bounds reads on non-NUL-terminated
/// buffers.
///
/// Returns `None` if `ptr` is null, `len > isize::MAX as usize`, or the
/// resulting slice is not valid UTF-8.
///
/// # Safety
/// If `ptr` is non-null and `len > 0`, `ptr` must be valid for reads of `len`
/// bytes and remain valid and immutable for the lifetime `'a`.
pub unsafe fn c_str_with_len<'a>(ptr: *const c_char, len: usize) -> Option<&'a str> {
    if ptr.is_null() || len > isize::MAX as usize {
        return None;
    }
    if len == 0 {
        return Some("");
    }
    // SAFETY: `ptr` is non-null, `0 < len <= isize::MAX`, `u8` has alignment 1,
    // and caller guarantees `ptr` is readable for `len` bytes for lifetime `'a`.
    let bytes = unsafe { slice::from_raw_parts(ptr as *const u8, len) };
    let trimmed = match bytes.iter().position(|&b| b == 0) {
        Some(nul_idx) => &bytes[..nul_idx],
        None => bytes,
    };
    std::str::from_utf8(trimmed).ok()
}

/// Convert a `(ptr, len)` byte buffer into a borrowed `&[u8]`.
///
/// Handles `len == 0` safely by returning `Some(&[])` even when `ptr` is null.
/// Returns `None` if `ptr` is null with `len > 0`, or if `len > isize::MAX as usize`.
///
/// # Safety
/// When `len > 0`, `ptr` must be valid for reads of `len` bytes and remain
/// valid and immutable for the lifetime `'a`.
pub unsafe fn c_bytes<'a>(ptr: *const u8, len: usize) -> Option<&'a [u8]> {
    if len == 0 {
        return Some(&[]);
    }
    if ptr.is_null() || len > isize::MAX as usize {
        return None;
    }
    // SAFETY: `ptr` is non-null, `0 < len <= isize::MAX`, `u8` has alignment 1,
    // and caller guarantees `ptr` is readable for `len` bytes for lifetime `'a`.
    Some(unsafe { slice::from_raw_parts(ptr, len) })
}

/// Copy `src` into a caller-provided output buffer with bounds and null checks.
///
/// Returns `Err(FFI_ERR_INVALID_ARG)` if:
/// - `out_buf` is null,
/// - `out_cap > isize::MAX as usize`,
/// - `src.len() > out_cap`, or
/// - `src.len() > u32::MAX as usize`.
///
/// If `out_written` is non-null, writes `src.len() as u32` on success.
///
/// # Safety
/// - If `out_buf` is non-null, it must be valid for writes of `out_cap` bytes
///   and must not overlap `src`.
/// - If `out_written` is non-null, it must be properly aligned and valid for
///   writes of one `u32`.
pub unsafe fn write_out_bytes(
    src: &[u8],
    out_buf: *mut u8,
    out_cap: usize,
    out_written: *mut u32,
) -> Result<usize, i32> {
    if out_buf.is_null()
        || out_cap > isize::MAX as usize
        || src.len() > out_cap
        || src.len() > u32::MAX as usize
    {
        return Err(FFI_ERR_INVALID_ARG);
    }
    if !src.is_empty() {
        // SAFETY: `out_buf` is non-null, caller guarantees `out_cap` writable
        // bytes non-overlapping with `src`, and `src.len() <= out_cap`.
        unsafe {
            ptr::copy_nonoverlapping(src.as_ptr(), out_buf, src.len());
        }
    }
    if !out_written.is_null() {
        // SAFETY: Caller guarantees non-null `out_written` is aligned and
        // valid for writing one `u32`; `src.len() <= u32::MAX` was checked above.
        unsafe {
            *out_written = src.len() as u32;
        }
    }
    Ok(src.len())
}

/// Write a UTF-8 `&str` as a NUL-terminated C string into `out_buf`.
///
/// Requires `out_cap > src.len()` so there is always space for the trailing
/// NUL byte. Rejects null `out_buf`, `out_cap == 0`, `out_cap > isize::MAX`,
/// `src.len() >= out_cap`, or strings containing an interior NUL byte.
///
/// Returns the number of bytes written excluding the trailing NUL.
///
/// # Safety
/// If `out_buf` is non-null, it must be valid for writes of `out_cap` bytes
/// and must not overlap `src`.
pub unsafe fn write_out_cstr(
    src: &str,
    out_buf: *mut c_char,
    out_cap: usize,
) -> Result<usize, i32> {
    let bytes = src.as_bytes();
    if out_buf.is_null()
        || out_cap == 0
        || out_cap > isize::MAX as usize
        || bytes.len() >= out_cap
        || bytes.contains(&0)
    {
        return Err(FFI_ERR_INVALID_ARG);
    }
    let dst = out_buf as *mut u8;
    if !bytes.is_empty() {
        // SAFETY: `dst` is non-null, caller guarantees `out_cap` writable bytes
        // non-overlapping with `bytes`, and `bytes.len() < out_cap`.
        unsafe {
            ptr::copy_nonoverlapping(bytes.as_ptr(), dst, bytes.len());
        }
    }
    // SAFETY: `bytes.len() < out_cap <= isize::MAX`, so `dst.add(bytes.len())`
    // is in-bounds within the caller's writable buffer.
    unsafe {
        *dst.add(bytes.len()) = 0;
    }
    Ok(bytes.len())
}

/// Transfer ownership of a `Vec<u8>` to C as a `(ptr, len)` boxed slice.
///
/// Matches [`free_boxed_slice`] and `Z_Free_Buffer`. For empty vectors, writes
/// `(null, 0)` without allocating.
///
/// # Safety
/// If `out_ptr` is non-null, it must be properly aligned and valid for writes
/// of one `*mut u8`. If `out_len` is non-null, it must be properly aligned and
/// valid for writes of one `usize`.
pub unsafe fn export_boxed_slice(
    data: Vec<u8>,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> Result<(), i32> {
    if out_ptr.is_null() || out_len.is_null() {
        return Err(FFI_ERR_INVALID_ARG);
    }
    let boxed: Box<[u8]> = data.into_boxed_slice();
    let len = boxed.len();
    if len == 0 {
        // SAFETY: Both `out_ptr` and `out_len` are verified non-null and caller
        // guarantees they are aligned and writable.
        unsafe {
            *out_ptr = ptr::null_mut();
            *out_len = 0;
        }
        return Ok(());
    }
    let raw: *mut [u8] = Box::into_raw(boxed);
    // SAFETY: Both `out_ptr` and `out_len` are verified non-null and caller
    // guarantees they are aligned and writable.
    unsafe {
        *out_ptr = raw as *mut u8;
        *out_len = len;
    }
    Ok(())
}

/// Reclaim a boxed slice previously exported by [`export_boxed_slice`].
///
/// Safely no-ops when `ptr` is null or `len == 0`.
///
/// # Safety
/// When `ptr` is non-null and `len > 0`, `(ptr, len)` must have been produced
/// by [`export_boxed_slice`] (or an identical `Box<[u8]>::into_raw` conversion)
/// and must not be freed more than once or accessed after this call.
pub unsafe fn free_boxed_slice(ptr: *mut u8, len: usize) {
    if !ptr.is_null() && len > 0 {
        // SAFETY: Caller guarantees `(ptr, len)` matches a live allocation
        // produced by `Box::<[u8]>::into_raw` and is freed exactly once.
        unsafe {
            let _ = Box::from_raw(ptr::slice_from_raw_parts_mut(ptr, len));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn c_str_null_and_valid() {
        // SAFETY: Passing null is explicitly handled and returns `None`.
        assert_eq!(unsafe { c_str(ptr::null()) }, None);

        let s = CString::new("zawra-db").unwrap();
        // SAFETY: `s` is a valid NUL-terminated UTF-8 string alive for this call.
        assert_eq!(unsafe { c_str(s.as_ptr()) }, Some("zawra-db"));

        let bad_utf8 = b"\xff\xfe\0";
        // SAFETY: `bad_utf8` is NUL-terminated and live for this call.
        assert_eq!(unsafe { c_str(bad_utf8.as_ptr() as *const c_char) }, None);
    }

    #[test]
    fn c_str_with_len_handles_null_bounds_and_non_nul() {
        // SAFETY: Null pointer is explicitly handled and returns `None`.
        assert_eq!(unsafe { c_str_with_len(ptr::null(), 0) }, None);
        // SAFETY: Null pointer is explicitly handled and returns `None`.
        assert_eq!(unsafe { c_str_with_len(ptr::null(), 5) }, None);

        // Non-NUL-terminated buffer with trailing garbage beyond `len`.
        let buf = b"mydbGARBAGE_SHOULD_NOT_BE_READ";
        // SAFETY: `buf` is valid for at least 4 bytes.
        assert_eq!(
            unsafe { c_str_with_len(buf.as_ptr() as *const c_char, 4) },
            Some("mydb")
        );

        // Zero-length on non-null pointer returns empty string.
        // SAFETY: `buf` is non-null.
        assert_eq!(
            unsafe { c_str_with_len(buf.as_ptr() as *const c_char, 0) },
            Some("")
        );

        // Embedded NUL inside `len` trims at first NUL.
        let embedded = b"abc\0xyz";
        // SAFETY: `embedded` is valid for 7 bytes.
        assert_eq!(
            unsafe { c_str_with_len(embedded.as_ptr() as *const c_char, 7) },
            Some("abc")
        );

        // Invalid UTF-8 within `len` returns `None`.
        let invalid = [0x61u8, 0x80u8, 0x62u8];
        // SAFETY: `invalid` is valid for 3 bytes.
        assert_eq!(
            unsafe { c_str_with_len(invalid.as_ptr() as *const c_char, 3) },
            None
        );

        // Invalid UTF-8 after NUL inside `len` is ignored because we trim first.
        let valid_before_nul = [b'o', b'k', 0, 0xff];
        // SAFETY: `valid_before_nul` is valid for 4 bytes.
        assert_eq!(
            unsafe { c_str_with_len(valid_before_nul.as_ptr() as *const c_char, 4) },
            Some("ok")
        );

        // Excessive length > isize::MAX is rejected before touching memory.
        // SAFETY: Bounds check rejects `(isize::MAX as usize) + 1` immediately.
        assert_eq!(
            unsafe { c_str_with_len(buf.as_ptr() as *const c_char, (isize::MAX as usize) + 1) },
            None
        );
    }

    #[test]
    fn c_bytes_edge_cases() {
        // SAFETY: `len == 0` with null pointer returns `Some(&[])`.
        assert_eq!(unsafe { c_bytes(ptr::null(), 0) }, Some(&[][..]));
        // SAFETY: Null pointer with `len > 0` returns `None`.
        assert_eq!(unsafe { c_bytes(ptr::null(), 1) }, None);

        let data = [1u8, 2, 3, 4];
        // SAFETY: `data` is valid for 4 bytes.
        assert_eq!(unsafe { c_bytes(data.as_ptr(), 4) }, Some(&data[..]));
        // SAFETY: `data` is valid for 0 bytes.
        assert_eq!(unsafe { c_bytes(data.as_ptr(), 0) }, Some(&[][..]));
        // SAFETY: Bounds check rejects `len > isize::MAX` before creating a slice.
        assert_eq!(
            unsafe { c_bytes(data.as_ptr(), (isize::MAX as usize) + 1) },
            None
        );
    }

    #[test]
    fn write_out_bytes_checks_bounds_and_null() {
        let mut buf = [0u8; 4];
        let mut written: u32 = 99;

        // Null output buffer rejected.
        // SAFETY: Passing null is explicitly handled.
        assert_eq!(
            unsafe { write_out_bytes(b"hi", ptr::null_mut(), 4, &mut written) },
            Err(FFI_ERR_INVALID_ARG)
        );
        assert_eq!(written, 99);

        // Overflow rejected without partial write or updating `written`.
        // SAFETY: `buf` is 4 writable bytes and `written` is a valid `u32`.
        assert_eq!(
            unsafe { write_out_bytes(b"hello", buf.as_mut_ptr(), buf.len(), &mut written) },
            Err(FFI_ERR_INVALID_ARG)
        );
        assert_eq!(buf, [0, 0, 0, 0]);
        assert_eq!(written, 99);

        // Exact-fit copy succeeds and updates `written`.
        // SAFETY: `buf` is 4 writable bytes and `written` is a valid `u32`.
        assert_eq!(
            unsafe { write_out_bytes(b"abcd", buf.as_mut_ptr(), buf.len(), &mut written) },
            Ok(4)
        );
        assert_eq!(&buf, b"abcd");
        assert_eq!(written, 4);

        // Empty copy succeeds and writes 0 to `out_written`.
        // SAFETY: `buf` is valid and `written` is a valid `u32`.
        assert_eq!(
            unsafe { write_out_bytes(b"", buf.as_mut_ptr(), buf.len(), &mut written) },
            Ok(0)
        );
        assert_eq!(written, 0);

        // Null `out_written` is permitted.
        // SAFETY: `buf` is 4 writable bytes; null `out_written` is skipped.
        assert_eq!(
            unsafe { write_out_bytes(b"xy", buf.as_mut_ptr(), buf.len(), ptr::null_mut()) },
            Ok(2)
        );
        assert_eq!(&buf[..2], b"xy");
    }

    #[test]
    fn write_out_cstr_checks_null_capacity_and_interior_nul() {
        let mut buf = [0xAAu8 as c_char; 5];

        // Null buffer rejected.
        // SAFETY: Passing null is explicitly handled.
        assert_eq!(
            unsafe { write_out_cstr("hi", ptr::null_mut(), 5) },
            Err(FFI_ERR_INVALID_ARG)
        );

        // Zero capacity rejected.
        // SAFETY: `buf` is valid; zero capacity is rejected.
        assert_eq!(
            unsafe { write_out_cstr("", buf.as_mut_ptr(), 0) },
            Err(FFI_ERR_INVALID_ARG)
        );

        // Needs space for trailing NUL (`len == out_cap` fails).
        // SAFETY: `buf` has 5 writable bytes.
        assert_eq!(
            unsafe { write_out_cstr("hello", buf.as_mut_ptr(), buf.len()) },
            Err(FFI_ERR_INVALID_ARG)
        );

        // Interior NUL rejected.
        // SAFETY: `buf` has 5 writable bytes.
        assert_eq!(
            unsafe { write_out_cstr("a\0b", buf.as_mut_ptr(), buf.len()) },
            Err(FFI_ERR_INVALID_ARG)
        );

        // Valid write with exact space for NUL.
        // SAFETY: `buf` has 5 writable bytes.
        assert_eq!(
            unsafe { write_out_cstr("hell", buf.as_mut_ptr(), buf.len()) },
            Ok(4)
        );
        // SAFETY: `buf` is now NUL-terminated at index 4.
        assert_eq!(unsafe { c_str(buf.as_ptr()) }, Some("hell"));

        // Empty string writes single NUL byte.
        // SAFETY: `buf` has 5 writable bytes.
        assert_eq!(
            unsafe { write_out_cstr("", buf.as_mut_ptr(), buf.len()) },
            Ok(0)
        );
        assert_eq!(buf[0], 0);
    }

    #[test]
    fn export_and_free_boxed_slice_round_trip() {
        let mut ptr: *mut u8 = ptr::null_mut();
        let mut len: usize = 0;

        // Null out pointers rejected.
        // SAFETY: Passing null is explicitly handled.
        assert_eq!(
            unsafe { export_boxed_slice(vec![1, 2, 3], ptr::null_mut(), &mut len) },
            Err(FFI_ERR_INVALID_ARG)
        );
        // SAFETY: Passing null is explicitly handled.
        assert_eq!(
            unsafe { export_boxed_slice(vec![1, 2, 3], &mut ptr, ptr::null_mut()) },
            Err(FFI_ERR_INVALID_ARG)
        );

        // Empty Vec exports (null, 0) and frees safely.
        // SAFETY: `ptr` and `len` are valid stack variables.
        assert_eq!(unsafe { export_boxed_slice(Vec::new(), &mut ptr, &mut len) }, Ok(()));
        assert!(ptr.is_null());
        assert_eq!(len, 0);
        // SAFETY: No-op for (null, 0).
        unsafe { free_boxed_slice(ptr, len) };

        // Non-empty Vec round-trips and reclaims cleanly.
        let expected = b"zawra-payload".to_vec();
        // SAFETY: `ptr` and `len` are valid stack variables.
        assert_eq!(
            unsafe { export_boxed_slice(expected.clone(), &mut ptr, &mut len) },
            Ok(())
        );
        assert!(!ptr.is_null());
        assert_eq!(len, expected.len());
        // SAFETY: `(ptr, len)` is live and valid until `free_boxed_slice`.
        assert_eq!(unsafe { c_bytes(ptr, len) }, Some(expected.as_slice()));
        // SAFETY: Reclaims the exact boxed slice produced above once.
        unsafe { free_boxed_slice(ptr, len) };
    }
}
