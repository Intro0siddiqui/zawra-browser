pub enum JSContext {}
pub enum JSObject {}
pub type JSExternalArrayBufferContentsDeleter =
    unsafe extern "C" fn(*mut std::ffi::c_void, *mut std::ffi::c_void);

#[allow(non_snake_case)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn JS_NewExternalArrayBuffer(
    cx: *mut JSContext,
    size: usize,
    contents: *mut std::ffi::c_void,
    deleter: Option<JSExternalArrayBufferContentsDeleter>,
    user_data: *mut std::ffi::c_void,
) -> *mut JSObject {
    if cx.is_null() || contents.is_null() || size == 0 || size > isize::MAX as usize {
        return std::ptr::null_mut();
    }

    type JSObjectMakeArrayBufferWithBytesNoCopyFn = unsafe extern "C" fn(
        ctx: *mut JSContext,
        bytes: *mut std::ffi::c_void,
        byte_length: usize,
        bytes_deallocator: Option<JSExternalArrayBufferContentsDeleter>,
        deallocator_context: *mut std::ffi::c_void,
        exception: *mut *mut std::ffi::c_void,
    ) -> *mut JSObject;

    static RESOLVED_FN: std::sync::OnceLock<Option<JSObjectMakeArrayBufferWithBytesNoCopyFn>> =
        std::sync::OnceLock::new();

    let make_fn = RESOLVED_FN.get_or_init(|| {
        crate::zrt::dynlib_lookup_global("JSObjectMakeArrayBufferWithBytesNoCopy").map(|sym| {
            // SAFETY: `sym` is a non-null symbol pointer resolved for the C
            // function `JSObjectMakeArrayBufferWithBytesNoCopy`, whose ABI
            // matches `JSObjectMakeArrayBufferWithBytesNoCopyFn`.
            unsafe {
                std::mem::transmute::<
                    *mut std::ffi::c_void,
                    JSObjectMakeArrayBufferWithBytesNoCopyFn,
                >(sym)
            }
        })
    });

    if let Some(f) = make_fn {
        let mut exception: *mut std::ffi::c_void = std::ptr::null_mut();
        // SAFETY: `cx`, `contents`, and `size` (non-zero, <= `isize::MAX`) were
        // validated above; `exception` is a valid aligned out-pointer; and the
        // caller guarantees `contents` stays valid until `deleter` runs.
        unsafe { f(cx, contents, size, deleter, user_data, &mut exception) }
    } else {
        std::ptr::null_mut()
    }
}

// A Rust function defined elsewhere that manages the lifecycle of BrowserDB pins.
unsafe extern "Rust" {
    fn release_browserdb_pin(blob_id: u64);
}

/// Custom deleter for external array buffers.
/// Standardized on `blob_id` approach to avoid Rust ABI issues and safely
/// manage memory reclamation across the FFI boundary.
unsafe extern "C" fn browserdb_buffer_deleter(
    _contents: *mut std::ffi::c_void,
    user_data: *mut std::ffi::c_void,
) {
    if !user_data.is_null() {
        // Fix for Problem 1: Reclaim the Box from the raw pointer.
        // This ensures that the memory allocated by Rust's Box is freed
        // using Rust's allocator, not libc::free, preventing heap corruption.
        let blob_id_ptr = user_data as *mut u64;

        // SAFETY: We previously allocated this as a Box<u64>
        let blob_id = unsafe { *Box::from_raw(blob_id_ptr) };

        // Fix for Problem 2: Call the Rust registry function to release the pin.
        // We use the raw u64 blob_id for simplicity and ABI safety.
        // SAFETY: `release_browserdb_pin` is linked via `extern "Rust"` and takes
        // a plain `u64` value with no pointer aliasing requirements.
        unsafe { release_browserdb_pin(blob_id) };
    }
}

/// Surgical function to map BrowserDB memory directly to JS.
///
/// # Arguments
/// * `cx` - The JS context.
/// * `data_ptr` - Pointer to the raw BrowserDB memory.
/// * `size` - Size of the memory region.
/// * `blob_id` - Unique identifier for the blob in BrowserDB, used for pinning.
pub unsafe fn create_zero_copy_buffer(
    cx: *mut JSContext,
    data_ptr: *mut u8,
    size: usize,
    blob_id: u64,
) -> *mut JSObject {
    if cx.is_null() || data_ptr.is_null() || size == 0 || size > isize::MAX as usize {
        // SAFETY: `release_browserdb_pin` is linked via `extern "Rust"` and takes
        // a plain `u64` value; releasing here prevents leaking the pin on invalid args.
        unsafe { release_browserdb_pin(blob_id) };
        return std::ptr::null_mut();
    }

    // We box the blob_id to pass it as user_data. This memory will be
    // managed by our browserdb_buffer_deleter to ensure allocator consistency.
    let user_data = Box::into_raw(Box::new(blob_id)) as *mut std::ffi::c_void;

    // Map BrowserDB memory directly to JS via an ExternalArrayBuffer.
    // This eliminates copying overhead but requires careful lifecycle management.
    // SAFETY: JS_NewExternalArrayBuffer expects a valid data pointer and deleter.
    let obj = unsafe {
        JS_NewExternalArrayBuffer(
            cx,
            size,
            data_ptr as *mut std::ffi::c_void,
            Some(browserdb_buffer_deleter),
            user_data,
        )
    };
    if obj.is_null() {
        // Reclaim the Box<u64> and release the BrowserDB pin when allocation/binding fails.
        // SAFETY: `obj` is null, so JS did not take ownership of `user_data`, which
        // was allocated via `Box::into_raw(Box::new(blob_id))` above.
        let blob_id = unsafe { *Box::from_raw(user_data as *mut u64) };
        // SAFETY: `release_browserdb_pin` is linked via `extern "Rust"` and releases
        // the pin once when array buffer creation fails.
        unsafe { release_browserdb_pin(blob_id) };
    }
    obj
}
