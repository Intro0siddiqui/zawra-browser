//! Explicit FFI error boundary and panic firewall for Zawra C-ABI entrypoints.
//!
//! All C-ABI functions exported by the inspector router (and future FFI modules)
//! run inside [`ffi_guard`] so no Rust panic can ever unwind across the C ABI.
//! Detailed diagnostics are captured in a thread-local [`LastFfiError`] slot and
//! copied out by callers via [`zawra_ffi_last_error_copy`].

use std::cell::RefCell;
use std::panic::{AssertUnwindSafe, UnwindSafe, catch_unwind};
use std::ptr;

/// Canonical FFI status code returned across the Rust <-> Zig/C boundary.
#[repr(i32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ZawraFfiStatus {
    /// Operation completed successfully.
    Ok = 0,
    /// Caller supplied an invalid argument value.
    InvalidArg = 1,
    /// A required pointer or opaque handle was null.
    NullHandle = 2,
    /// Incoming protocol frame exceeded `MAX_FRAME_BYTES`.
    FrameTooLarge = 3,
    /// Input bytes were not valid UTF-8.
    InvalidUtf8 = 4,
    /// Input string was not valid JSON or missed required JSON-RPC fields.
    InvalidJson = 5,
    /// Referenced target/tab identifier is not registered.
    UnknownTarget = 6,
    /// Target subsystem or callback is not ready.
    NotReady = 7,
    /// Caller ABI version or callback struct size does not match Rust build.
    AbiMismatch = 8,
    /// A Rust panic was caught at the FFI boundary.
    InternalPanic = 9,
}

impl ZawraFfiStatus {
    /// Returns the stable symbolic name for diagnostics formatting.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Ok => "Ok",
            Self::InvalidArg => "InvalidArg",
            Self::NullHandle => "NullHandle",
            Self::FrameTooLarge => "FrameTooLarge",
            Self::InvalidUtf8 => "InvalidUtf8",
            Self::InvalidJson => "InvalidJson",
            Self::UnknownTarget => "UnknownTarget",
            Self::NotReady => "NotReady",
            Self::AbiMismatch => "AbiMismatch",
            Self::InternalPanic => "InternalPanic",
        }
    }

    /// Converts the status code to its C-ABI `i32` representation.
    #[must_use]
    pub const fn as_i32(self) -> i32 {
        self as i32
    }
}

/// Tuple error representation accepted by [`ffi_guard`].
pub type FfiErrorTuple = (ZawraFfiStatus, &'static str, &'static str, u32, String);

/// Structured diagnostic stored in thread-local storage after an FFI failure.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LastFfiError {
    pub status: ZawraFfiStatus,
    pub layer: &'static str,
    pub func: &'static str,
    pub file: &'static str,
    pub line: u32,
    pub message: String,
}

impl LastFfiError {
    /// Formats the error as `[status] layer::func (file:line): message`.
    #[must_use]
    pub fn format_detail(&self) -> String {
        if self.status == ZawraFfiStatus::Ok && self.message.is_empty() {
            return String::new();
        }
        format!(
            "[{}] {}::{} ({}:{}): {}",
            self.status.as_str(),
            self.layer,
            self.func,
            self.file,
            self.line,
            self.message
        )
    }

    const fn empty() -> Self {
        Self {
            status: ZawraFfiStatus::Ok,
            layer: "rust",
            func: "",
            file: "",
            line: 0,
            message: String::new(),
        }
    }
}

thread_local! {
    static LAST_FFI_ERROR: RefCell<LastFfiError> = const { RefCell::new(LastFfiError::empty()) };
}

/// Records the most recent FFI error on the calling thread.
pub fn set_last_error(
    status: ZawraFfiStatus,
    func: &'static str,
    file: &'static str,
    line: u32,
    msg: impl Into<String>,
) {
    let message = msg.into();
    let _ = LAST_FFI_ERROR.try_with(|slot| {
        if let Ok(mut err) = slot.try_borrow_mut() {
            err.status = status;
            err.layer = "rust";
            err.func = func;
            err.file = file;
            err.line = line;
            err.message = message;
        }
    });
}

/// Clears the calling thread's last FFI error slot.
pub fn clear_last_error() {
    let _ = LAST_FFI_ERROR.try_with(|slot| {
        if let Ok(mut err) = slot.try_borrow_mut() {
            *err = LastFfiError::empty();
        }
    });
}

/// Returns the calling thread's formatted last FFI error string.
#[must_use]
pub fn last_error_formatted() -> String {
    LAST_FFI_ERROR
        .try_with(|slot| {
            slot.try_borrow()
                .map(|err| err.format_detail())
                .unwrap_or_default()
        })
        .unwrap_or_default()
}

/// Convenience helper for constructing an [`FfiErrorTuple`].
#[must_use]
pub fn ffi_err(
    status: ZawraFfiStatus,
    func: &'static str,
    file: &'static str,
    line: u32,
    msg: impl Into<String>,
) -> FfiErrorTuple {
    (status, func, file, line, msg.into())
}

fn extract_panic_message(payload: Box<dyn std::any::Any + Send>) -> String {
    if let Some(s) = payload.downcast_ref::<&'static str>() {
        (*s).to_owned()
    } else if let Some(s) = payload.downcast_ref::<String>() {
        s.clone()
    } else {
        "non-string panic payload".to_owned()
    }
}

/// Executes a fallible FFI body behind a panic firewall.
///
/// * On `Ok(())`: clears the thread-local error slot and returns `ZawraFfiStatus::Ok`.
/// * On `Err((status, err_func, file, line, msg))`: records the error and returns `status`.
/// * On panic: records `InternalPanic` with the panic message and returns `InternalPanic`.
pub fn ffi_guard<F>(func: &'static str, f: F) -> i32
where
    F: FnOnce() -> Result<(), FfiErrorTuple> + UnwindSafe,
{
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(())) => {
            clear_last_error();
            ZawraFfiStatus::Ok.as_i32()
        }
        Ok(Err((status, err_func, file, line, msg))) => {
            let effective_func = if err_func.is_empty() { func } else { err_func };
            set_last_error(status, effective_func, file, line, msg);
            status.as_i32()
        }
        Err(payload) => {
            let panic_msg = extract_panic_message(payload);
            set_last_error(
                ZawraFfiStatus::InternalPanic,
                func,
                file!(),
                line!(),
                format!("panic caught at FFI boundary: {panic_msg}"),
            );
            ZawraFfiStatus::InternalPanic.as_i32()
        }
    }
}

/// Finds the largest byte index `<= max_len` that lies on a UTF-8 char boundary.
fn floor_utf8_boundary(s: &str, max_len: usize) -> usize {
    if max_len >= s.len() {
        return s.len();
    }
    let mut idx = max_len;
    while idx > 0 && !s.is_char_boundary(idx) {
        idx -= 1;
    }
    idx
}

/// Copies the calling thread's formatted last error into `out_buf` as a
/// NUL-terminated UTF-8 string.
///
/// Format: `[status] layer::func (file:line): message`
///
/// Returns the number of bytes written **excluding** the trailing NUL byte.
/// If `out_buf` is null or `cap == 0`, returns `0` without writing memory.
///
/// # Safety
/// If `out_buf` is non-null and `cap > 0`, the caller must guarantee that
/// `out_buf` points to writable memory of at least `cap` bytes that does not
/// overlap with Rust's thread-local error storage.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zawra_ffi_last_error_copy(out_buf: *mut u8, cap: usize) -> usize {
    catch_unwind(AssertUnwindSafe(|| {
        if out_buf.is_null() || cap == 0 {
            return 0;
        }

        let formatted = last_error_formatted();
        let max_copy = cap - 1;
        let copy_len = floor_utf8_boundary(&formatted, max_copy);
        let src = formatted.as_bytes();

        // SAFETY: Caller guarantees `out_buf` is valid for writes of `cap` bytes.
        // `copy_len <= cap - 1`, so copying `copy_len` bytes and writing the NUL
        // terminator at `out_buf.add(copy_len)` both stay strictly within bounds.
        // `formatted` is a fresh heap/local `String`, so it cannot overlap `out_buf`.
        unsafe {
            if copy_len > 0 {
                ptr::copy_nonoverlapping(src.as_ptr(), out_buf, copy_len);
            }
            *out_buf.add(copy_len) = 0;
        }
        copy_len
    }))
    .unwrap_or(0)
}

/// Verifies that the caller's compiled `ZAWRA_INSPECTOR_ABI_VERSION` and
/// `sizeof(ZawraInspectorCallbacks)` match this Rust staticlib build.
#[unsafe(no_mangle)]
pub extern "C" fn zawra_ffi_abi_verify(abi_version: u32, callbacks_size: usize) -> i32 {
    ffi_guard("zawra_ffi_abi_verify", || {
        let expected_version = crate::inspector::ZAWRA_INSPECTOR_ABI_VERSION;
        let expected_size = std::mem::size_of::<crate::inspector::ZawraInspectorCallbacks>();
        if abi_version != expected_version || callbacks_size != expected_size {
            return Err(ffi_err(
                ZawraFfiStatus::AbiMismatch,
                "zawra_ffi_abi_verify",
                file!(),
                line!(),
                format!(
                    "ABI mismatch: expected version={expected_version} size={expected_size}, got version={abi_version} size={callbacks_size}"
                ),
            ));
        }
        Ok(())
    })
}
