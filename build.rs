//! Zawra Browser — Build Script
//!
//! Responsibilities:
//!  1. Link `libz_runtime.a` from `dependencies/z-runtime` (building it into
//!     `OUT_DIR` via `zig` if `Z_RUNTIME_LIB_DIR` / `zig-out/lib` is absent).
//!  2. Link `hajr_ffi`, `zawra-ui`, and `z-graphics` libraries when present.
//!  3. Link platform system libraries (`dl`, `user32`, `vulkan`, `wayland-client`, `m`).

use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

fn static_lib_archive_path(dir: &Path, name: &str) -> Option<PathBuf> {
    let unix = dir.join(format!("lib{name}.a"));
    if unix.exists() {
        return Some(unix);
    }
    let win = dir.join(format!("{name}.lib"));
    if win.exists() {
        return Some(win);
    }
    None
}

fn emit_rerun_for_zig_sources(dir: &Path) {
    println!("cargo:rerun-if-changed={}", dir.display());
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let mut paths: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
    paths.sort();
    for path in paths {
        if path.is_dir() {
            emit_rerun_for_zig_sources(&path);
        } else if path.extension().and_then(|e| e.to_str()) == Some("zig") {
            println!("cargo:rerun-if-changed={}", path.display());
        }
    }
}

fn zig_target_triple() -> Option<String> {
    let target = env::var("TARGET").unwrap_or_default();
    let host = env::var("HOST").unwrap_or_default();
    if target.is_empty() || host.is_empty() || target == host {
        return None;
    }

    let arch = env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();
    let os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let env_abi = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();

    let zig_arch = match arch.as_str() {
        "x86_64" => "x86_64",
        "aarch64" => "aarch64",
        "x86" => "x86",
        "arm" => "arm",
        "riscv64" => "riscv64",
        other if !other.is_empty() => other,
        _ => return None,
    };

    let (zig_os, zig_abi) = match os.as_str() {
        "android" => {
            let abi = if zig_arch == "arm" {
                "androideabi"
            } else {
                "android"
            };
            ("linux", abi)
        }
        "linux" => {
            let abi = match env_abi.as_str() {
                "" => "gnu",
                other => other,
            };
            ("linux", abi)
        }
        "macos" => ("macos", ""),
        "ios" => ("ios", ""),
        "windows" => {
            let abi = if env_abi == "msvc" { "msvc" } else { "gnu" };
            ("windows", abi)
        }
        "freebsd" => ("freebsd", ""),
        "openbsd" => ("openbsd", ""),
        "netbsd" => ("netbsd", ""),
        other if !other.is_empty() => (other, env_abi.as_str()),
        _ => return None,
    };

    if zig_abi.is_empty() {
        Some(format!("{zig_arch}-{zig_os}"))
    } else {
        Some(format!("{zig_arch}-{zig_os}-{zig_abi}"))
    }
}

fn ensure_z_runtime(manifest_dir: &Path) -> Option<PathBuf> {
    let zig_target = zig_target_triple();
    let is_cross_compiling = zig_target.is_some();

    if let Ok(custom_dir) = env::var("Z_RUNTIME_LIB_DIR") {
        if !custom_dir.is_empty() {
            let p = PathBuf::from(&custom_dir);
            if let Some(archive) = static_lib_archive_path(&p, "z_runtime") {
                println!("cargo:rerun-if-changed={}", archive.display());
                return Some(p);
            }
            println!(
                "cargo:warning=Z_RUNTIME_LIB_DIR is set to '{}' but does not contain libz_runtime.a or z_runtime.lib; falling back.",
                p.display()
            );
        }
    }

    let zrt_root = manifest_dir.join("dependencies/z-runtime");
    if !is_cross_compiling {
        let prebuilt = zrt_root.join("zig-out/lib");
        if let Some(archive) = static_lib_archive_path(&prebuilt, "z_runtime") {
            println!("cargo:rerun-if-changed={}", archive.display());
            return Some(prebuilt);
        }
    }

    if !zrt_root.join("build.zig").exists() {
        return None;
    }

    let out_dir = PathBuf::from(env::var("OUT_DIR").ok()?);
    let prefix_dir = out_dir.join("z-runtime-out");
    let out_lib = prefix_dir.join("lib");

    let zig_bin = env::var("ZIG").unwrap_or_else(|_| "zig".to_string());
    let opt_level = env::var("OPT_LEVEL").unwrap_or_else(|_| "0".to_string());
    let mut cmd = Command::new(&zig_bin);
    cmd.current_dir(&zrt_root)
        .arg("build")
        .arg("--prefix")
        .arg(&prefix_dir)
        .arg("--cache-dir")
        .arg(out_dir.join("z-runtime-zig-cache"));
    if opt_level != "0" {
        cmd.arg("-Doptimize=ReleaseSafe");
    }
    if let Some(ref target_str) = zig_target {
        cmd.arg(format!("-Dtarget={target_str}"));
    }

    match cmd.status() {
        Ok(status) if status.success() && static_lib_archive_path(&out_lib, "z_runtime").is_some() => {
            Some(out_lib)
        }
        Ok(status) => {
            println!("cargo:warning=Failed to build dependencies/z-runtime (exit: {status})");
            None
        }
        Err(err) => {
            println!("cargo:warning=Could not invoke '{zig_bin}' to build dependencies/z-runtime: {err}");
            None
        }
    }
}

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap_or_else(|_| ".".into()));

    // ── Re-run only when relevant files change ──────────────────────────────
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=dependencies/z-runtime/build.zig");
    let zrt_zon = manifest_dir.join("dependencies/z-runtime/build.zig.zon");
    if zrt_zon.exists() {
        println!("cargo:rerun-if-changed=dependencies/z-runtime/build.zig.zon");
    }
    let zrt_src = manifest_dir.join("dependencies/z-runtime/src");
    if zrt_src.exists() {
        emit_rerun_for_zig_sources(&zrt_src);
    }
    println!("cargo:rerun-if-env-changed=Z_RUNTIME_LIB_DIR");
    println!("cargo:rerun-if-env-changed=ZIG");

    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let is_windows = target_os == "windows";

    // ── Link z-runtime static library ───────────────────────────────────────
    if let Some(zrt_lib_dir) = ensure_z_runtime(&manifest_dir) {
        println!("cargo:rustc-link-search=native={}", zrt_lib_dir.display());
        println!("cargo:rustc-link-lib=static:-bundle=z_runtime");
    } else {
        println!("cargo:warning=libz_runtime.a not found; set Z_RUNTIME_LIB_DIR or install zig.");
    }

    // ── Link hajr sandbox library ────────────────────────────────────────────
    let hajr_lib = manifest_dir.join("dependencies/hajr/zig-out/lib");
    if hajr_lib.exists() {
        println!("cargo:rustc-link-search=native={}", hajr_lib.display());
        println!("cargo:rustc-link-lib=dylib=hajr_ffi");
        if target_os == "linux" {
            println!("cargo:rustc-link-arg=-Wl,-rpath,$ORIGIN/../lib");
            println!("cargo:rustc-link-arg=-Wl,-rpath,{}", hajr_lib.display());
        } else if target_os == "macos" {
            println!("cargo:rustc-link-arg=-Wl,-rpath,@executable_path/../lib");
            println!("cargo:rustc-link-arg=-Wl,-rpath,{}", hajr_lib.display());
        }
    }

    // ── Link z-graphics & UI static libraries ────────────────────────────────
    let zawra_ui_lib = manifest_dir.join("ui/zig-out/lib");
    println!("cargo:rerun-if-changed={}", zawra_ui_lib.join("libzawra-ui.a").display());
    println!("cargo:rerun-if-changed={}", zawra_ui_lib.join("zawra-ui.lib").display());
    if static_lib_archive_path(&zawra_ui_lib, "zawra-ui").is_some() {
        println!("cargo:rustc-link-search=native={}", zawra_ui_lib.display());
        println!("cargo:rustc-link-lib=static=zawra-ui");
    }

    let z_graphics_lib = manifest_dir.join("dependencies/z-graphics/zig-out/lib");
    println!("cargo:rerun-if-changed={}", z_graphics_lib.join("libz-graphics.a").display());
    println!("cargo:rerun-if-changed={}", z_graphics_lib.join("z-graphics.lib").display());
    if static_lib_archive_path(&z_graphics_lib, "z-graphics").is_some() {
        println!("cargo:rustc-link-search=native={}", z_graphics_lib.display());
        println!("cargo:rustc-link-lib=static=z-graphics");
        if target_os == "linux" {
            println!("cargo:rustc-link-lib=dylib=vulkan");
            println!("cargo:rustc-link-lib=dylib=wayland-client");
            println!("cargo:rustc-link-lib=dylib=m");
        }
    }

    // ── Link WPEWebKit-2.0 when available or requested ───────────────────────
    println!("cargo:rerun-if-env-changed=ZAWRA_WEBKIT_LIB_DIR");
    println!("cargo:rerun-if-env-changed=WPE_PATH");
    println!("cargo:rerun-if-env-changed=ZAWRA_LINK_WEBKIT");

    let mut webkit_candidates: Vec<PathBuf> = Vec::new();
    if let Ok(dir) = env::var("ZAWRA_WEBKIT_LIB_DIR") {
        if !dir.is_empty() {
            webkit_candidates.push(PathBuf::from(dir));
        }
    }
    if let Ok(wpe_path) = env::var("WPE_PATH") {
        if !wpe_path.is_empty() {
            let p = PathBuf::from(wpe_path);
            webkit_candidates.push(p.join("lib"));
            webkit_candidates.push(p);
        }
    }
    webkit_candidates.push(manifest_dir.join("webkit/build/lib"));

    let webkit_lib_names: &[&str] = match target_os.as_str() {
        "macos" => &["libWPEWebKit-2.0.dylib"],
        "windows" => &["WPEWebKit-2.0.lib", "WPEWebKit-2.0.dll", "libWPEWebKit-2.0.dll.a"],
        _ => &["libWPEWebKit-2.0.so"],
    };
    let found_webkit_dir = webkit_candidates
        .iter()
        .find(|dir| webkit_lib_names.iter().any(|name| dir.join(name).exists()))
        .cloned();
    let explicit_webkit_dir = env::var("ZAWRA_WEBKIT_LIB_DIR")
        .ok()
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            env::var("WPE_PATH")
                .ok()
                .filter(|s| !s.is_empty())
                .map(|s| {
                    let p = PathBuf::from(s);
                    let lib = p.join("lib");
                    if lib.is_dir() { lib } else { p }
                })
        });
    let force_link_webkit = env::var("ZAWRA_LINK_WEBKIT")
        .ok()
        .is_some_and(|v| !v.is_empty() && v != "0");

    if let Some(ref lib_dir) = found_webkit_dir.clone().or(explicit_webkit_dir) {
        println!("cargo:rustc-link-search=native={}", lib_dir.display());
        if target_os == "linux" || target_os == "macos" {
            println!("cargo:rustc-link-arg=-Wl,-rpath,{}", lib_dir.display());
        }
    }
    if force_link_webkit || found_webkit_dir.is_some() {
        println!("cargo:rustc-link-lib=dylib=WPEWebKit-2.0");
    } else {
        println!(
            "cargo:warning=libWPEWebKit-2.0.so not found; set ZAWRA_WEBKIT_LIB_DIR/WPE_PATH or ZAWRA_LINK_WEBKIT=1 to link WPEWebKit-2.0."
        );
    }

    // ── System libs ──────────────────────────────────────────────────────────
    // dl is required for dlopen() on desktop Linux/glibc, but is part of libc/libSystem on modern Android and macOS, and not used on Windows
    if target_os != "android" && target_os != "macos" && target_os != "windows" {
        println!("cargo:rustc-link-lib=dylib=dl");
    }
    if is_windows {
        println!("cargo:rustc-link-lib=dylib=user32");
    }
}
