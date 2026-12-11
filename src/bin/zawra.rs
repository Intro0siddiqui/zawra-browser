//! Zawra Browser — Main Entry Point

unsafe extern "C" {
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
    if std::env::args().skip(1).any(|arg| arg == "--help" || arg == "-h") {
        print_usage();
        std::process::exit(0);
    }

    unsafe {
        hajr_trace_set_process_kind(1); // 1 = UIProcess
    }

    use zawra_browser::wpe_glue::launcher;

    eprintln!("╔══════════════════════════════════════╗");
    eprintln!("║       Zawra Browser — Starting       ║");
    eprintln!("╚══════════════════════════════════════╝");

    // Resolve profile directory
    let profile = std::env::var("ZAWRA_PROFILE").unwrap_or_else(|_| {
        let mut home = dirs::home_dir().unwrap_or_default();
        home.push(".zawra/profile");
        std::fs::create_dir_all(&home).ok();
        home.to_string_lossy().into_owned()
    });

    eprintln!("[zawra] Profile: {}", profile);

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

    // Parse --import-cookies brave|firefox and pass to UI/WPE startup
    let mut raw_args: Vec<String> = std::env::args().collect();
    let mut filtered_args: Vec<String> = Vec::with_capacity(raw_args.len());
    let mut i = 0;
    while i < raw_args.len() {
        if raw_args[i] == "--import-cookies" {
            if let Some(src) = raw_args.get(i + 1) {
                unsafe { std::env::set_var("ZAWRA_IMPORT_COOKIES", src) };
                i += 2;
                continue;
            }
        } else if let Some(src) = raw_args[i].strip_prefix("--import-cookies=") {
            unsafe { std::env::set_var("ZAWRA_IMPORT_COOKIES", src) };
            i += 1;
            continue;
        }
        filtered_args.push(std::mem::take(&mut raw_args[i]));
        i += 1;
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
