//! Zawra Subsystem Initialisation
//!
//! Single entry point that WPE calls at startup to initialise all
//! Zawra subsystems: `z-net` (WPE Networking bypass) and `BrowserDB` (storage bypass).
//!
//! # Startup Sequence
//!
//! 1. WPE calls `Zawra_Init_Subsystems(profile_path)`.
//! 2. We open BrowserDB at `<profile_path>/zawra_db/`.
//! 3. We create the global `NetEngine` and start its I/O poll thread.
//! 4. We return NS_OK (0) if both succeed, NS_ERROR_FAILURE otherwise.

use std::ffi::{CStr, CString, c_char};
use std::path::PathBuf;

use crate::bridge::networking::{init_net_engine, shutdown_net_engine};
use crate::bridge::storage::{Z_Storage_Flush, Z_Storage_Init};

const NS_OK: i32 = 0;
const NS_ERROR_FAILURE: i32 = -2147467259i32;

/// Resolve the default Zawra profile directory consistently across UIProcess,
/// NetworkProcess, WebProcess, and GPUProcess:
///   1. `ZAWRA_PROFILE_DIR` (if set and non-empty)
///   2. `ZAWRA_PROFILE` (if set and non-empty; legacy/UIProcess alias)
///   3. Platform default (`$HOME/.zawra/profile` on Linux/Unix)
///   4. Temp directory fallback only if `HOME` is unset/empty
fn resolve_default_profile_dir() -> String {
    crate::zrt::resolve_zawra_profile_dir()
        .to_string_lossy()
        .into_owned()
}

/// Discover a valid `WEBKIT_INJECTED_BUNDLE_PATH` directory without mutating the
/// process environment. Safe to call from any thread.
pub fn discover_injected_bundle_dir() -> Option<PathBuf> {
    #[cfg(target_os = "android")]
    {
        let android_bundle_dirs = [
            std::env::var("ZAWRA_NATIVE_LIB_DIR").ok(),
            Some("/data/data/com.zawra.browser/lib".to_string()),
            Some("/data/local/tmp".to_string()),
        ];
        for maybe_dir in &android_bundle_dirs {
            if let Some(dir) = maybe_dir {
                let p = PathBuf::from(dir);
                if p.is_dir() {
                    return Some(p);
                }
            }
        }
        None
    }
    #[cfg(target_os = "macos")]
    {
        let mac_bundle_dirs = [
            std::env::current_exe().ok().and_then(|exe| {
                exe.parent().map(|p| p.join("../Frameworks"))
            }),
            Some(PathBuf::from("/opt/homebrew/lib")),
            Some(PathBuf::from("/usr/local/lib")),
        ];
        for maybe_dir in &mac_bundle_dirs {
            if let Some(dir) = maybe_dir {
                if dir.is_dir() {
                    return Some(dir.clone());
                }
            }
        }
        None
    }
    #[cfg(not(any(target_os = "android", target_os = "macos")))]
    {
        let mut bundle_dirs: Vec<PathBuf> = Vec::new();
        if let Ok(build_dir) = std::env::var("ZAWRA_WEBKIT_BUILD_DIR") {
            if !build_dir.is_empty() {
                bundle_dirs.push(PathBuf::from(build_dir).join("lib"));
            }
        }
        if let Ok(exe) = std::env::current_exe() {
            if let Some(dir) = exe.parent() {
                bundle_dirs.push(dir.join("../lib"));
                bundle_dirs.push(dir.join("lib"));
            }
        }
        bundle_dirs.into_iter().find(|dir| dir.is_dir())
    }
}

/// Initialise both the `z-net` engine and `BrowserDB`.
///
/// `profile_path` – NUL-terminated UTF-8 path to the WPE profile directory (or NULL/empty
/// to resolve via `ZAWRA_PROFILE_DIR` / `ZAWRA_PROFILE` / `$HOME/.zawra/profile`).
/// Returns `NS_OK` (0) on success, `NS_ERROR_FAILURE` on any error.
///
/// # Safety
/// `profile_path` must be null or a valid, NUL-terminated UTF-8 string that remains
/// valid for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Init_Subsystems(profile_path: *const c_char) -> i32 {
    // NOTE: Do NOT call std::env::set_var here. Mutating the environment is UB
    // once other threads are running, and Z_Init_Subsystems may run in already-
    // threaded contexts (auxiliary processes inherit the exported values).
    // Process-wide defaults (WEBKIT_DISABLE_DMABUF_RENDERER,
    // WEBKIT_SKIA_ENABLE_CPU_RENDERING, WEBKIT_INJECTED_BUNDLE_PATH,
    // ZAWRA_PROFILE_DIR, ZAWRA_PROFILE) are exported by the single-threaded
    // early launcher in `src/bin/zawra.rs` before any threads are spawned.
    if std::env::var_os("WEBKIT_INJECTED_BUNDLE_PATH").is_none() {
        eprintln!(
            "[zawra-init] Warning: WEBKIT_INJECTED_BUNDLE_PATH is unset (expected single-threaded launcher to export it)"
        );
    }

    // ── 1. Resolve DB path ──────────────────────────────────────────────────
    let profile_str = if profile_path.is_null() {
        resolve_default_profile_dir()
    } else {
        // SAFETY: Caller guarantees `profile_path` is non-null (checked above),
        // properly aligned, and points to a valid NUL-terminated C string for
        // the duration of this call.
        match unsafe { CStr::from_ptr(profile_path).to_str() } {
            Ok(s) if !s.is_empty() => {
                if let Err(e) = std::fs::create_dir_all(s) {
                    eprintln!(
                        "[zawra-init] Failed to create profile directory '{}': {}",
                        s, e
                    );
                    return NS_ERROR_FAILURE;
                }
                s.to_string()
            }
            Ok(_) => resolve_default_profile_dir(),
            Err(e) => {
                eprintln!("[zawra-init] Invalid UTF-8 sequence in profile_path: {}", e);
                return NS_ERROR_FAILURE;
            }
        }
    };

    // NOTE: ZAWRA_PROFILE_DIR / ZAWRA_PROFILE are owned by the process
    // launchers (UIProcess main in src/bin/zawra.rs and the bundle
    // launcher template in tools/package_release.sh), which export both
    // before spawning auxiliary processes that inherit them. Do not
    // set_var here: mutating the environment is UB once other threads
    // are running, and Z_Init_Subsystems may run in already-threaded
    // contexts (auxiliary processes inherit the exported values).

    let db_path: PathBuf = PathBuf::from(&profile_str).join("zawra_db");
    let db_path_str = match db_path.to_str() {
        Some(s) => s.to_string(),
        None => {
            eprintln!("[zawra-init] Database path is not valid UTF-8: {:?}", db_path);
            return NS_ERROR_FAILURE;
        }
    };

    // ── 2. Init BrowserDB ───────────────────────────────────────────────────
    let db_path_c = match CString::new(db_path_str) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("[zawra-init] Failed to create CString for DB path: {}", e);
            return NS_ERROR_FAILURE;
        }
    };
    // SAFETY: `db_path_c` is a valid NUL-terminated CString that outlives this call.
    let db_ret = unsafe { Z_Storage_Init(db_path_c.as_ptr()) };
    if db_ret != NS_OK {
        // Degrade, don't abort: a second instance on the same profile fails
        // the writer lock (storage.rs leaves GLOBAL_DB unset, writes return
        // NS_ERROR_FAILURE). Networking/graphics must still initialise so
        // the process can browse with storage disabled rather than dying
        // or, worse, falling back to an unlocked concurrent writer.
        eprintln!("[zawra] BrowserDB init failed with code {} — continuing with storage DEACTIVATED in this process (networking unaffected)", db_ret);
    } else {
        eprintln!("[zawra] BrowserDB opened at {:?}", db_path_c);
    }

    // ── 3. Init z-net engine ────────────────────────────────────────────────
    // SAFETY: `init_net_engine` initializes the global networking engine once
    // during subsystem startup (declared `pub unsafe fn` in `networking.rs`,
    // which is outside this track's owned files).
    if !unsafe { init_net_engine() } {
        eprintln!("[zawra] z-net engine init failed");
        return NS_ERROR_FAILURE;
    }
    eprintln!("[zawra] z-net engine initialized (poll thread spawns lazily on connect)");

    // ── 4. Init z-graphics engine ───────────────────────────────────────────
    unsafe extern "C" {
        #[link_name = "ZG_Initialize"]
        fn Z_Graphics_Initialize() -> bool;
    }
    // SAFETY: `ZG_Initialize` takes no pointers and initializes the z-graphics
    // subsystem during startup.
    if !unsafe { Z_Graphics_Initialize() } {
        eprintln!("[zawra] z-graphics engine init failed");
        return NS_ERROR_FAILURE;
    }
    eprintln!("[zawra] z-graphics engine initialised");

    // ── 5. Init Hajr tracing ────────────────────────────────────────────────
    unsafe extern "C" {
        fn hajr_trace_init();
    }
    // SAFETY: `hajr_trace_init` takes no pointers and binds the trace ring if
    // `HAJR_TRACE_FILE` is set in the environment.
    unsafe { hajr_trace_init(); }
    eprintln!("[zawra] hajr trace initialized (if HAJR_TRACE_FILE set)");

    eprintln!("[zawra] Zawra_Init_Subsystems: all subsystems ready");
    NS_OK
}

/// Shut down all Zawra subsystems gracefully.
///
/// Flushes BrowserDB memtable to disk and cleans up subsystem resources.
/// Safe to call even if init was never completed.
#[unsafe(no_mangle)]
pub extern "C" fn Z_Shutdown_Subsystems() {
    eprintln!("[zawra] Shutdown requested — starting graceful subsystem teardown...");

    // 1. Flush BrowserDB memtable to disk
    let flush_ret = Z_Storage_Flush();
    if flush_ret != NS_OK {
        eprintln!("[zawra] Warning: BrowserDB flush returned error code {}", flush_ret);
    } else {
        eprintln!("[zawra] BrowserDB memtable flushed to disk successfully");
    }

    // 2. Clean up networking engine and poll thread
    shutdown_net_engine();
    eprintln!("[zawra] z-net engine poll thread stopped and resources released");

    eprintln!("[zawra] Subsystems shutdown complete");
}

/// C-ABI alias for Z_Shutdown_Subsystems.
#[unsafe(no_mangle)]
pub extern "C" fn Zawra_Shutdown_Subsystems() {
    Z_Shutdown_Subsystems();
}

/// Android-specific entrypoint to initialize Zawra with an explicit data directory and injected bundle directory.
///
/// `data_dir` – directory for database and storage (e.g. `Context.getFilesDir().getAbsolutePath()`).
/// `injected_bundle_dir` – directory where `libWPEInjectedBundle.so` resides (e.g. app native lib dir).
///
/// # Safety
/// Must be called once during process startup before spawning worker threads,
/// and non-null pointers must refer to valid NUL-terminated UTF-8 C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Android_Init(
    data_dir: *const c_char,
    injected_bundle_dir: *const c_char,
) -> i32 {
    if !injected_bundle_dir.is_null() {
        // SAFETY: `injected_bundle_dir` is checked non-null; caller guarantees
        // it points to a valid NUL-terminated C string for the duration of this call.
        if let Ok(bundle_str) = unsafe { CStr::from_ptr(injected_bundle_dir).to_str() } {
            // SAFETY: Caller contract requires invoking `Z_Android_Init` once
            // during single-threaded Android startup before worker threads start.
            unsafe {
                std::env::set_var("WEBKIT_INJECTED_BUNDLE_PATH", bundle_str);
            }
        }
    }
    // SAFETY: Caller guarantees `data_dir` is null or a valid NUL-terminated
    // UTF-8 C string for the duration of this call.
    unsafe { Z_Init_Subsystems(data_dir) }
}

unsafe extern "C" {
    fn __hajr_create_anonymous_ring(size: usize) -> u64;
    fn __hajr_map_anonymous_ring(id: u64) -> *mut std::ffi::c_void;
    fn __hajr_map_anonymous_ring_ex(id: u64, signal_fd: i32) -> *mut std::ffi::c_void;
    fn hajr_ring_get_signal_fd(ring_ptr: *mut std::ffi::c_void) -> i32;
    fn Zawra_Hajr_MemAlloc(size: usize) -> *mut std::ffi::c_void;
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Hajr_MapBootstrapRingWithSignal(
    id: u64,
    signal_fd: i32,
) -> *mut std::ffi::c_void {
    // SAFETY: Caller guarantees `id` refers to a valid Hajr anonymous ring and
    // `signal_fd` is a valid open file descriptor (or -1 to omit signaling).
    unsafe { __hajr_map_anonymous_ring_ex(id, signal_fd) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Hajr_GetRingSignalFD(ring_ptr: *mut std::ffi::c_void) -> i32 {
    if ring_ptr.is_null() {
        return -1;
    }
    // SAFETY: `ring_ptr` is verified non-null; caller guarantees it points to a
    // live ring handle returned by `__hajr_map_anonymous_ring*`.
    unsafe { hajr_ring_get_signal_fd(ring_ptr) }
}

#[repr(C)]
pub struct Zawra_Hajr_RingPair {
    pub ring1_id: u64,
    pub ring2_id: u64,
    pub signal1_fd: i32,
    pub signal2_fd: i32,
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Hajr_CreateRingPair(size: usize) -> Zawra_Hajr_RingPair {
    // SAFETY: `__hajr_create_anonymous_ring` allocates a new anonymous ring of
    // `size` bytes; caller guarantees `size` satisfies Hajr ring constraints.
    let id1 = unsafe { __hajr_create_anonymous_ring(size) };
    // SAFETY: Same precondition as `id1` above.
    let id2 = unsafe { __hajr_create_anonymous_ring(size) };

    // SAFETY: `id1` and `id2` were just returned by `__hajr_create_anonymous_ring`.
    let ring1 = unsafe { __hajr_map_anonymous_ring(id1) };
    // SAFETY: `id2` was just returned by `__hajr_create_anonymous_ring`.
    let ring2 = unsafe { __hajr_map_anonymous_ring(id2) };

    // SAFETY: `Z_Hajr_GetRingSignalFD` checks for null and reads the signal FD
    // from a ring handle just returned by `__hajr_map_anonymous_ring`.
    let fd1 = unsafe { Z_Hajr_GetRingSignalFD(ring1) };
    // SAFETY: Same precondition as `fd1` above.
    let fd2 = unsafe { Z_Hajr_GetRingSignalFD(ring2) };

    Zawra_Hajr_RingPair {
        ring1_id: id1,
        ring2_id: id2,
        signal1_fd: fd1,
        signal2_fd: fd2,
    }
}

/// Redirected Memory Allocation for WTF (WebKit Template Framework).
///
/// Allocates `size` bytes using Hajr's mmap-guarded memory allocator (`Zawra_Hajr_MemAlloc`).
///
/// # Safety
/// This is an unsafe FFI function called by WebKit.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Hajr_MemAlloc(size: usize) -> *mut std::ffi::c_void {
    // SAFETY: Forwards allocation request to Hajr's C-ABI allocator; caller
    // handles null return on OOM.
    unsafe { Zawra_Hajr_MemAlloc(size) }
}

/// Redirected Memory Protection for WTF.
///
/// Sets memory protection on `ptr` for `size` bytes.
///
/// # Safety
/// This is an unsafe FFI function called by WebKit.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Hajr_MemProtect(
    ptr: *mut std::ffi::c_void,
    size: usize,
    read: bool,
    write: bool,
) -> i32 {
    // SAFETY: Caller guarantees `ptr` and `size` describe a valid memory mapping
    // whose protection bits may safely be updated.
    match unsafe { crate::zrt::mem_protect(ptr, size, read, write, false) } {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_Hajr_MemProtect({ptr:p}, {size}, r={read}, w={write}) failed: {e:?}");
            -1
        }
    }
}
