//! Zawra Browser — Subsystem Initialization & Process Launcher
//!
//! Responsibilities:
//!  1. Locate WPE binaries and libraries (`WEBKIT_EXEC_PATH`, `WEBKIT_INJECTED_BUNDLE_PATH`, `ZAWRA_WPE_LIB_PATH`).
//!  2. Call `Zawra_Init_Subsystems(profile_path)` — boots z-net + BrowserDB.
//!  3. Spawn sandboxed child compartments via `hajr`.
//!  4. Perform graceful subsystem shutdown on exit.

use std::ffi::{c_char, c_int, CString};
use std::path::PathBuf;

const NS_OK: i32 = 0;
const NS_ERROR_FAILURE: i32 = 0x8000_4005u32 as i32;

unsafe extern "C" {
    fn Z_Init_Subsystems(profile_path: *const c_char) -> i32;
    fn Z_Shutdown_Subsystems();
    fn hajr_spawn_compartment(
        path: *const c_char,
        argv: *const *const c_char,
        out_socket: *mut c_int,
    ) -> c_int;
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Path Resolution
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

pub fn resolve_profile_dir() -> PathBuf {
    crate::zrt::resolve_zawra_profile_dir()
}

/// Discovered WPE WebKit library path and associated environment variables.
#[derive(Debug, Clone)]
pub struct WpeEnvironment {
    pub wpe_lib_path: PathBuf,
    pub env_vars: Vec<(&'static str, String)>,
}

/// Apply discovered WPE environment variables directly to a child process `Command`
/// without mutating the parent process environment (100% safe Rust).
pub fn apply_wpe_env_to_command(cmd: &mut std::process::Command, env: &WpeEnvironment) {
    for (key, val) in &env.env_vars {
        cmd.env(key, val);
    }
}

/// Search relative to binary and known project locations for WPE libraries and binaries
/// without mutating the process environment. Safe to call from any thread.
pub fn discover_wpe_environment() -> Option<WpeEnvironment> {
    let wpe_lib_name = format!("libWPEWebKit-2.0{}", crate::zrt::dynlib_shared_ext());
    let mut env_vars: Vec<(&'static str, String)> = Vec::new();

    // 1. Check environment overrides first
    if let Ok(env_path) = std::env::var("WPE_PATH") {
        let p = PathBuf::from(&env_path);
        if p.is_file() {
            env_vars.push(("ZAWRA_WPE_LIB_PATH", p.to_string_lossy().into_owned()));
            if std::env::var_os("ZAWRA_WEBKIT_BUILD_DIR").is_none() {
                if let Some(build_dir) = p.parent().and_then(|lib_dir| lib_dir.parent()) {
                    if !build_dir.as_os_str().is_empty() {
                        env_vars.push((
                            "ZAWRA_WEBKIT_BUILD_DIR",
                            build_dir.to_string_lossy().into_owned(),
                        ));
                    }
                }
            }
            return Some(WpeEnvironment {
                wpe_lib_path: p,
                env_vars,
            });
        } else if p.is_dir() {
            let candidate = p.join(&wpe_lib_name);
            if candidate.is_file() {
                env_vars.push((
                    "ZAWRA_WPE_LIB_PATH",
                    candidate.to_string_lossy().into_owned(),
                ));
                if std::env::var_os("ZAWRA_WEBKIT_BUILD_DIR").is_none() {
                    if let Some(build_dir) = p.parent() {
                        if !build_dir.as_os_str().is_empty() {
                            env_vars.push((
                                "ZAWRA_WEBKIT_BUILD_DIR",
                                build_dir.to_string_lossy().into_owned(),
                            ));
                        }
                    }
                }
                return Some(WpeEnvironment {
                    wpe_lib_path: candidate,
                    env_vars,
                });
            }
        }
    }

    let web_process_name = if cfg!(target_os = "windows") { "WPEWebProcess.exe" } else { "WPEWebProcess" };

    // 2. Discover relative to current executable
    if let Ok(exe_path) = std::env::current_exe() {
        let mut curr = exe_path.parent();
        while let Some(dir) = curr {
            let candidate_lib = dir.join("webkit/build/lib").join(&wpe_lib_name);
            if candidate_lib.is_file() {
                let candidate_bin = dir.join("webkit/build/bin");
                if candidate_bin.join(web_process_name).is_file() {
                    env_vars.push((
                        "WEBKIT_EXEC_PATH",
                        candidate_bin.to_string_lossy().into_owned(),
                    ));
                    env_vars.push((
                        "WEBKIT_INJECTED_BUNDLE_PATH",
                        dir.join("webkit/build/lib").to_string_lossy().into_owned(),
                    ));
                    if std::env::var_os("ZAWRA_WEBKIT_BUILD_DIR").is_none() {
                        env_vars.push((
                            "ZAWRA_WEBKIT_BUILD_DIR",
                            dir.join("webkit/build").to_string_lossy().into_owned(),
                        ));
                    }
                    env_vars.push((
                        "ZAWRA_WPE_LIB_PATH",
                        candidate_lib.to_string_lossy().into_owned(),
                    ));
                }
                return Some(WpeEnvironment {
                    wpe_lib_path: candidate_lib,
                    env_vars,
                });
            }

            let candidate_lib2 = dir.join("lib").join(&wpe_lib_name);
            if candidate_lib2.is_file() {
                let candidate_bin2 = dir.join("bin");
                if candidate_bin2.join(web_process_name).is_file() {
                    env_vars.push((
                        "WEBKIT_EXEC_PATH",
                        candidate_bin2.to_string_lossy().into_owned(),
                    ));
                    env_vars.push((
                        "WEBKIT_INJECTED_BUNDLE_PATH",
                        dir.join("lib").to_string_lossy().into_owned(),
                    ));
                    if std::env::var_os("ZAWRA_WEBKIT_BUILD_DIR").is_none() {
                        env_vars.push((
                            "ZAWRA_WEBKIT_BUILD_DIR",
                            dir.to_string_lossy().into_owned(),
                        ));
                    }
                    env_vars.push((
                        "ZAWRA_WPE_LIB_PATH",
                        candidate_lib2.to_string_lossy().into_owned(),
                    ));
                }
                return Some(WpeEnvironment {
                    wpe_lib_path: candidate_lib2,
                    env_vars,
                });
            }

            curr = dir.parent();
        }
    }

    // 3. Fallback standard system locations
    let fallback_dirs = [
        "/usr/lib/x86_64-linux-gnu",
        "/usr/lib64",
        "/usr/lib",
        "/opt/homebrew/lib",
        "/usr/local/lib",
    ];

    for dir in &fallback_dirs {
        let p = PathBuf::from(dir).join(&wpe_lib_name);
        if p.is_file() {
            if let Some(parent) = p.parent() {
                let bin_dir = parent.parent().map(|p| p.join("bin"));
                if let Some(b) = bin_dir {
                    if b.join(web_process_name).is_file() {
                        if std::env::var_os("WEBKIT_EXEC_PATH").is_none() {
                            env_vars.push((
                                "WEBKIT_EXEC_PATH",
                                b.to_string_lossy().into_owned(),
                            ));
                        }
                        if std::env::var_os("WEBKIT_INJECTED_BUNDLE_PATH").is_none() {
                            env_vars.push((
                                "WEBKIT_INJECTED_BUNDLE_PATH",
                                parent.to_string_lossy().into_owned(),
                            ));
                        }
                        if std::env::var_os("ZAWRA_WEBKIT_BUILD_DIR").is_none() {
                            if let Some(build_dir) = parent.parent() {
                                env_vars.push((
                                    "ZAWRA_WEBKIT_BUILD_DIR",
                                    build_dir.to_string_lossy().into_owned(),
                                ));
                            }
                        }
                    }
                }
            }
            env_vars.push(("ZAWRA_WPE_LIB_PATH", p.to_string_lossy().into_owned()));
            return Some(WpeEnvironment {
                wpe_lib_path: p,
                env_vars,
            });
        }
    }

    None
}

/// Search relative to binary and known project locations for the WPE library.
///
/// This function is pure and does not mutate the process environment; callers
/// needing the associated environment variables should use
/// [`discover_wpe_environment`] together with [`apply_wpe_env_to_command`] (for
/// child processes) or single-threaded startup initialization.
pub fn resolve_wpe_environment() -> Option<PathBuf> {
    discover_wpe_environment().map(|env| env.wpe_lib_path)
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Subsystem Lifecycle & Process Compartment Glue
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Initialise Zawra subsystems (z-net + BrowserDB).
pub fn bootstrap_zawra(profile_path: &str) -> bool {
    let profile_c = match CString::new(profile_path) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("[zawra-launcher] Invalid profile path: {}", e);
            return false;
        }
    };

    // SAFETY: `profile_c` is a valid NUL-terminated CString that outlives the call.
    let ret = unsafe { Z_Init_Subsystems(profile_c.as_ptr()) };
    if ret != NS_OK {
        eprintln!("[zawra-launcher] Zawra_Init_Subsystems failed: {:#010x}", ret as u32);
        return false;
    }

    true
}

/// Hajr-powered process launcher.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Hajr_SpawnProcess(
    path: *const c_char,
    argv: *const *const c_char,
    out_socket: *mut c_int,
) -> c_int {
    if path.is_null() || argv.is_null() {
        return -1;
    }
    // SAFETY: `path` and `argv` are verified non-null; the caller guarantees they
    // are valid NUL-terminated C string / argv array pointers and `out_socket` is
    // valid or null as required by `hajr_spawn_compartment`.
    unsafe { hajr_spawn_compartment(path, argv, out_socket) }
}

/// Exported C-ABI bootstrap function.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Bootstrap(profile_path: *const c_char) -> i32 {
    let profile_str = if profile_path.is_null() {
        resolve_profile_dir().to_string_lossy().into_owned()
    } else {
        // SAFETY: `profile_path` is verified non-null; the caller guarantees it
        // points to a valid NUL-terminated C string for the duration of this call.
        match unsafe { std::ffi::CStr::from_ptr(profile_path).to_str() } {
            Ok(s) => s.to_string(),
            Err(_) => resolve_profile_dir().to_string_lossy().into_owned(),
        }
    };

    if bootstrap_zawra(&profile_str) { NS_OK } else { NS_ERROR_FAILURE }
}

/// Perform a graceful shutdown.
#[unsafe(no_mangle)]
pub extern "C" fn Z_ProcessShutdown() {
    // SAFETY: `Z_Shutdown_Subsystems` is safe to invoke during teardown even if
    // subsystem initialization was never completed.
    unsafe { Z_Shutdown_Subsystems() };
    eprintln!("[zawra-launcher] Process shutdown complete");
}
