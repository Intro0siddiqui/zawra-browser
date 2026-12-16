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

fn main() {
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

    unsafe {
        hajr_trace_set_process_kind(1); // 1 = UIProcess
    }

    use zawra_browser::wpe_glue::launcher;

    eprintln!("╔══════════════════════════════════════╗");
    eprintln!("║       Zawra Browser — Starting       ║");
    eprintln!("╚══════════════════════════════════════╝");

    // Resolve profile directory (honors ZAWRA_PROFILE_DIR / ZAWRA_PROFILE / $HOME,
    // absolutized so UIProcess and auxiliary processes agree on the BrowserDB path).
    // Export under both names: auxiliary processes may only inherit one of them.
    let profile = launcher::resolve_profile_dir().to_string_lossy().into_owned();
    unsafe {
        std::env::set_var("ZAWRA_PROFILE_DIR", &profile);
        std::env::set_var("ZAWRA_PROFILE", &profile);
    }

    eprintln!("[zawra] Profile: {}", profile);

    // Pre-warm the WebProcess-private Fontconfig cache while single-threaded
    // (before bootstrap_zawra spawns worker threads, as setenv/unsetenv are not thread-safe).
    unsafe {
        Zawra_UI_PrewarmFontconfigCache();
    }

    // Bootstrap z-net + BrowserDB
    if !launcher::bootstrap_zawra(&profile) {
        eprintln!("[zawra] FATAL: subsystem bootstrap failed");
        std::process::exit(1);
    }
    eprintln!("[zawra] All subsystems ready ✓");

    // Configure WPE paths (WEBKIT_EXEC_PATH, WEBKIT_INJECTED_BUNDLE_PATH, ZAWRA_WPE_LIB_PATH)
    // Prevent GStreamer from spawning gst-plugin-scanner (fork/execve blocked by Hajr seccomp).
    if std::env::var_os("GST_REGISTRY_FORK").is_none() {
        unsafe { std::env::set_var("GST_REGISTRY_FORK", "no") };
    }
    if let Some(wpe_lib) = launcher::resolve_wpe_environment() {
        eprintln!("[zawra] Discovered WPE library: {}", wpe_lib.display());
    }

    if let Some(src) = import_cookies {
        unsafe { std::env::set_var("ZAWRA_IMPORT_COOKIES", src) };
    }

    // Run the native Vulkan UI Shell on the main thread (Wayland requirement)
    let args: Vec<std::ffi::CString> = filtered_args
        .into_iter()
        .map(|arg| std::ffi::CString::new(arg).unwrap_or_default())
        .collect();
    let c_args: Vec<*const std::ffi::c_char> = args.iter().map(|arg| arg.as_ptr()).collect();
    let exit_code = unsafe { Zawra_UI_Run(c_args.len() as std::ffi::c_int, c_args.as_ptr()) };
    eprintln!("[zawra] UI Shell exited with code {}", exit_code);

    zawra_browser::wpe_glue::init::Z_Shutdown_Subsystems();
    std::process::exit(exit_code);
}
