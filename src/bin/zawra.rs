//! Zawra Browser — Main Entry Point

unsafe extern "C" {
    fn Zawra_UI_PrewarmFontconfigCache();
    fn Zawra_UI_Run(argc: std::ffi::c_int, argv: *const *const std::ffi::c_char) -> std::ffi::c_int;
    fn hajr_trace_set_process_kind(kind: u8);
}

fn print_usage() {
    println!("Zawra Browser");
    println!();
    println!("USAGE:");
    println!("    zawra [OPTIONS] [URL]");
    println!();
    println!("OPTIONS:");
    println!("    -h, --help                     Print this help message and exit");
    println!("    --headless                     Run without a Wayland window (WPE headless mode)");
    println!("    --smoke                        Run a 10-frame smoke test and exit");
    println!("    --frames=<N>                   Exit after N frame loop iterations");
    println!("    --width=<W>                    Initial viewport width (default: 1280)");
    println!("    --height=<H>                   Initial viewport height (default: 800)");
    println!("    --import-cookies <brave|firefox>  Import cookies before startup");
}

/// Apply process-wide default environment variables before any threads,
/// WebKit subsystems, or FFI calls are initialized.
///
/// # Safety
/// Must only be called once at the start of `main()` while the process is
/// strictly single-threaded.
/// Probe `/dev/dri` generically for the first available `renderD*` node (vendor-neutral).
#[cfg(target_os = "linux")]
fn discover_drm_render_node() -> Option<std::path::PathBuf> {
    let entries = std::fs::read_dir("/dev/dri").ok()?;
    let mut nodes: Vec<std::path::PathBuf> = entries
        .filter_map(|e| e.ok())
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .map(|n| n.starts_with("renderD"))
                .unwrap_or(false)
        })
        .collect();
    nodes.sort();
    nodes.into_iter().next()
}

unsafe fn init_early_process_env(
    profile: &str,
    import_cookies: Option<&str>,
) -> Option<std::path::PathBuf> {
    use zawra_browser::bridge::{init, launcher};

    // SAFETY: Caller guarantees the process is strictly single-threaded at this point.
    unsafe {
        std::env::set_var("ZAWRA_PROFILE_DIR", profile);
        std::env::set_var("ZAWRA_PROFILE", profile);

        #[cfg(target_os = "linux")]
        {
            // Default WPE WebKit runtime to Skia CPU rendering without EGL/DMA-BUF unless overridden.
            if std::env::var_os("WEBKIT_DISABLE_DMABUF_RENDERER").is_none() {
                std::env::set_var("WEBKIT_DISABLE_DMABUF_RENDERER", "1");
            }
            if std::env::var_os("WEBKIT_SKIA_ENABLE_CPU_RENDERING").is_none() {
                std::env::set_var("WEBKIT_SKIA_ENABLE_CPU_RENDERING", "1");
            }

            // Prevent GStreamer from spawning gst-plugin-scanner (fork/execve blocked by Hajr seccomp).
            if std::env::var_os("GST_REGISTRY_FORK").is_none() {
                std::env::set_var("GST_REGISTRY_FORK", "no");
            }

            // Vendor-neutral DRM render node probe for VA-API / GStreamer hardware decode.
            // Never hardcode LIBVA_DRIVER_NAME or a specific renderD128 path; preserve host LIBVA_* env vars.
            if let Some(render_node) = discover_drm_render_node() {
                if std::env::var_os("ZAWRA_DRM_RENDER_NODE").is_none() {
                    std::env::set_var("ZAWRA_DRM_RENDER_NODE", &render_node);
                }
                if std::env::var_os("GST_VAAPI_ALL_DRIVERS").is_none() {
                    std::env::set_var("GST_VAAPI_ALL_DRIVERS", "1");
                }
                if std::env::var_os("GST_VA_ALL_DRIVERS").is_none() {
                    std::env::set_var("GST_VA_ALL_DRIVERS", "1");
                }
            }

            // Disable GIO proxy resolver probing (NetworkDataTaskZNet handles proxies directly
            // and WPENetworkProcess Landlock intentionally omits /usr/lib, preventing
            // libgiognomeproxy.so / libgiolibproxy.so Permission denied noise).
            if std::env::var_os("GIO_USE_PROXY_RESOLVER").is_none() {
                std::env::set_var("GIO_USE_PROXY_RESOLVER", "dummy");
            }

            // Cap glibc per-thread malloc arenas so 80–260+ threads across
            // WPEWebProcess / WPENetworkProcess don't bloat anonymous PSS.
            if std::env::var_os("MALLOC_ARENA_MAX").is_none() {
                std::env::set_var("MALLOC_ARENA_MAX", "2");
            }
        }
    }

    // Configure WPE paths (WEBKIT_EXEC_PATH, WEBKIT_INJECTED_BUNDLE_PATH, ZAWRA_WPE_LIB_PATH).
    let wpe_lib = launcher::discover_wpe_environment().map(|env| {
        // SAFETY: Caller guarantees the process is strictly single-threaded at this point.
        unsafe {
            for (key, val) in env.env_vars {
                std::env::set_var(key, val);
            }
        }
        env.wpe_lib_path
    });

    // Ensure WEBKIT_INJECTED_BUNDLE_PATH is populated so WPEWebProcess finds libWPEInjectedBundle.so.
    if std::env::var_os("WEBKIT_INJECTED_BUNDLE_PATH").is_none() {
        if let Some(bundle_dir) = init::discover_injected_bundle_dir() {
            // SAFETY: Caller guarantees the process is strictly single-threaded at this point.
            unsafe {
                std::env::set_var("WEBKIT_INJECTED_BUNDLE_PATH", bundle_dir);
            }
        }
    }

    if let Some(src) = import_cookies {
        // SAFETY: Caller guarantees the process is strictly single-threaded at this point.
        unsafe {
            std::env::set_var("ZAWRA_IMPORT_COOKIES", src);
        }
    }

    wpe_lib
}


#[cfg(all(target_os = "linux", target_env = "gnu"))]
mod crash_handler {
    use std::ffi::{c_int, c_void};

    const SIGILL: c_int = 4;
    const SIGABRT: c_int = 6;
    const SIGBUS: c_int = 7;
    const SIGFPE: c_int = 8;
    const SIGSEGV: c_int = 11;
    const STDERR_FD: c_int = 2;
    const SIG_DFL: usize = 0;

    unsafe extern "C" {
        fn signal(sig: c_int, handler: usize) -> usize;
        fn raise(sig: c_int) -> c_int;
        fn write(fd: c_int, buf: *const c_void, count: usize) -> isize;
        fn backtrace(buffer: *mut *mut c_void, size: c_int) -> c_int;
        fn backtrace_symbols_fd(buffer: *const *mut c_void, size: c_int, fd: c_int);
    }

    fn write_stderr(msg: &[u8]) {
        // SAFETY: `msg.as_ptr()` is valid for `msg.len()` bytes and `write(2)` is async-signal-safe.
        let _ = unsafe { write(STDERR_FD, msg.as_ptr().cast::<c_void>(), msg.len()) };
    }

    extern "C" fn handle_fatal_signal(sig: c_int) {
        // Restore default disposition first so re-raising produces the exact exit status / core dump.
        // SAFETY: `signal` with `SIG_DFL` is async-signal-safe and resets the disposition for `sig`.
        unsafe {
            signal(sig, SIG_DFL);
        }

        let label: &[u8] = match sig {
            SIGSEGV => b"\n[ZAWRA-CRASH] Fatal signal: SIGSEGV (11)\n[ZAWRA-CRASH] Backtrace:\n",
            SIGABRT => b"\n[ZAWRA-CRASH] Fatal signal: SIGABRT (6)\n[ZAWRA-CRASH] Backtrace:\n",
            SIGBUS => b"\n[ZAWRA-CRASH] Fatal signal: SIGBUS (7)\n[ZAWRA-CRASH] Backtrace:\n",
            SIGFPE => b"\n[ZAWRA-CRASH] Fatal signal: SIGFPE (8)\n[ZAWRA-CRASH] Backtrace:\n",
            SIGILL => b"\n[ZAWRA-CRASH] Fatal signal: SIGILL (4)\n[ZAWRA-CRASH] Backtrace:\n",
            _ => b"\n[ZAWRA-CRASH] Fatal signal received\n[ZAWRA-CRASH] Backtrace:\n",
        };
        write_stderr(label);

        let mut frames: [*mut c_void; 64] = [std::ptr::null_mut(); 64];
        // SAFETY: `frames` is a valid stack buffer of 64 pointers; `backtrace_symbols_fd` writes
        // directly to `STDERR_FD` without heap allocation.
        unsafe {
            let count = backtrace(frames.as_mut_ptr(), frames.len() as c_int);
            if count > 0 {
                backtrace_symbols_fd(frames.as_ptr(), count, STDERR_FD);
            } else {
                write_stderr(b"[ZAWRA-CRASH] (backtrace returned 0 frames)\n");
            }
        }
        write_stderr(b"[ZAWRA-CRASH] End of backtrace -- re-raising fatal signal.\n");

        // SAFETY: Default handler was restored above; `raise` re-delivers `sig` to terminate cleanly.
        unsafe {
            raise(sig);
        }
    }

    /// Install explicit crash-trace handlers for fatal synchronous signals so native
    /// faults print a stack trace to stderr instead of exiting silently.
    pub fn install() {
        let handler_addr = handle_fatal_signal as *const () as usize;
        for sig in [SIGSEGV, SIGABRT, SIGBUS, SIGFPE, SIGILL] {
            // SAFETY: `handle_fatal_signal` has `extern "C" fn(c_int)` ABI and uses only
            // async-signal-safe primitives.
            unsafe {
                signal(sig, handler_addr);
            }
        }
    }
}

#[cfg(not(all(target_os = "linux", target_env = "gnu")))]
mod crash_handler {
    pub fn install() {}
}

fn main() {
    crash_handler::install();
    let raw_args: Vec<String> = std::env::args().collect();
    let mut filtered_args: Vec<String> = Vec::with_capacity(raw_args.len());
    let mut import_cookies: Option<String> = None;
    if let Some(exe) = raw_args.first() {
        filtered_args.push(exe.clone());
    }

    let mut i = 1;
    let mut seen_double_dash = false;
    let mut seen_positional = false;
    while i < raw_args.len() {
        let arg = &raw_args[i];
        if seen_double_dash {
            filtered_args.push(arg.clone());
            i += 1;
            continue;
        }
        if arg == "--" {
            seen_double_dash = true;
            filtered_args.push(arg.clone());
            i += 1;
            continue;
        }
        if !seen_positional && (arg == "--help" || arg == "-h") {
            print_usage();
            std::process::exit(0);
        }
        if arg == "--import-cookies" {
            match raw_args.get(i + 1) {
                Some(src) if !src.is_empty() => {
                    // Validate now (fail fast) instead of booting the full
                    // browser and only failing inside the UI shell.
                    let normalized = src.trim().to_ascii_lowercase();
                    if normalized != "brave" && normalized != "firefox" {
                        eprintln!("[zawra] Error: unknown --import-cookies source '{src}' (expected brave or firefox)");
                        std::process::exit(1);
                    }
                    import_cookies = Some(src.clone());
                    i += 2;
                    continue;
                }
                _ => {
                    eprintln!("[zawra] Error: --import-cookies requires a browser argument (e.g. brave or firefox)");
                    std::process::exit(1);
                }
            }
        }
        if let Some(src) = arg.strip_prefix("--import-cookies=") {
            if src.is_empty() {
                eprintln!("[zawra] Error: --import-cookies requires a browser argument (e.g. brave or firefox)");
                std::process::exit(1);
            }
            let normalized = src.trim().to_ascii_lowercase();
            if normalized != "brave" && normalized != "firefox" {
                eprintln!("[zawra] Error: unknown --import-cookies source '{src}' (expected brave or firefox)");
                std::process::exit(1);
            }
            import_cookies = Some(src.to_string());
            i += 1;
            continue;
        }
        if !arg.starts_with('-') {
            seen_positional = true;
        }
        filtered_args.push(arg.clone());
        i += 1;
    }

    // SAFETY: Setting the process role tag in hajr tracing before any threads or
    // subsystems are initialized is sound and required by AGENTS.md §10.
    unsafe {
        hajr_trace_set_process_kind(1); // 1 = UIProcess
    }

    use zawra_browser::bridge::launcher;

    eprintln!("╔══════════════════════════════════════╗");
    eprintln!("║       Zawra Browser — Starting       ║");
    eprintln!("╚══════════════════════════════════════╝");

    // Resolve profile directory (honors ZAWRA_PROFILE_DIR / ZAWRA_PROFILE / $HOME,
    // absolutized so UIProcess and auxiliary processes agree on the BrowserDB path).
    // Export all process-wide defaults now while strictly single-threaded, before
    // Zawra_UI_PrewarmFontconfigCache() or bootstrap_zawra() spawn any threads.
    let profile = launcher::resolve_profile_dir().to_string_lossy().into_owned();
    // SAFETY: No threads, WebKit subsystems, or FFI worker pools have been spawned yet.
    let discovered_wpe_lib = unsafe { init_early_process_env(&profile, import_cookies.as_deref()) };

    eprintln!("[zawra] Profile: {}", profile);
    if let Some(wpe_lib) = discovered_wpe_lib {
        eprintln!("[zawra] Discovered WPE library: {}", wpe_lib.display());
    }

    // Pre-warm the WebProcess-private Fontconfig cache while single-threaded
    // (before bootstrap_zawra spawns worker threads, as setenv/unsetenv are not thread-safe).
    // SAFETY: Called on the main thread before bootstrap_zawra spawns worker threads.
    unsafe {
        Zawra_UI_PrewarmFontconfigCache();
    }

    // Bootstrap z-net + BrowserDB
    if !launcher::bootstrap_zawra(&profile) {
        eprintln!("[zawra] FATAL: subsystem bootstrap failed");
        std::process::exit(1);
    }
    eprintln!("[zawra] All subsystems ready ✓");

    // Run the native Vulkan UI Shell on the main thread (Wayland requirement)
    let args: Vec<std::ffi::CString> = filtered_args
        .into_iter()
        .filter_map(|arg| match std::ffi::CString::new(arg) {
            Ok(cs) => Some(cs),
            Err(e) => {
                eprintln!("[zawra] WARNING: dropping CLI arg containing interior NUL: {e}");
                None
            }
        })
        .collect();
    let c_args: Vec<*const std::ffi::c_char> = args.iter().map(|arg| arg.as_ptr()).collect();
    // SAFETY: `c_args` holds valid pointers into `args` (all NUL-terminated CStrings)
    // which remain alive for the entire duration of `Zawra_UI_Run`.
    let exit_code = unsafe { Zawra_UI_Run(c_args.len() as std::ffi::c_int, c_args.as_ptr()) };
    eprintln!("[zawra] UI Shell exited with code {}", exit_code);

    zawra_browser::bridge::init::Z_Shutdown_Subsystems();
    std::process::exit(exit_code);
}
