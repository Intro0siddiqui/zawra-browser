use std::fs;
use std::path::{Path, PathBuf};
use std::io::copy;
use xz2::read::XzDecoder;
use tar::Archive;

/// Recursively copy only files whose contents differ from the target.
/// This preserves existing .o timestamps for unchanged source files
/// while ensuring freshly extracted tarballs never skip overlay patches.
fn copy_newer(src: &Path, dst: &Path) -> Result<u32, Box<dyn std::error::Error>> {
    let mut copied = 0u32;
    if src.is_dir() {
        fs::create_dir_all(dst)?;
        for entry in fs::read_dir(src)? {
            let entry = entry?;
            let src_child = entry.path();
            let dst_child = dst.join(entry.file_name());
            copied += copy_newer(&src_child, &dst_child)?;
        }
    } else {
        let need_copy = if !dst.exists() {
            true
        } else {
            let src_bytes = fs::read(src)?;
            let dst_bytes = fs::read(dst)?;
            src_bytes != dst_bytes
        };
        if need_copy {
            if let Some(parent) = dst.parent() {
                fs::create_dir_all(parent)?;
            }
            fs::copy(src, dst)?;
            copied += 1;
        }
    }
    Ok(copied)
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let current_dir = std::env::current_dir().unwrap_or_default();
    let project_root = if current_dir.join("patches/webkit").exists() {
        current_dir
    } else {
        PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .and_then(|p| p.parent())
            .ok_or("Could not resolve project root from CARGO_MANIFEST_DIR")?
            .to_path_buf()
    };

    let webkit_version = "2.54.6";
    let url = format!("https://wpewebkit.org/releases/wpewebkit-{}.tar.xz", webkit_version);
    let target_dir    = project_root.join("webkit/source");
    let patch_dir     = project_root.join("patches/webkit");
    let download_path = project_root.join("webkit_source_2.54.6.tar.xz");
    let download_tmp  = project_root.join("webkit_source_2.54.6.tar.xz.tmp");
    let build_dir     = project_root.join("webkit/build");
    let sentinel      = target_dir.join(".zawra_webkit_2.54.6");

    println!("🚀 Starting Zawra Browser Setup...");
    println!("📁 Project root: {}", project_root.display());

    // 2. Download
    if !download_path.exists() {
        println!("📥 Downloading WPE WebKit {}...", webkit_version);
        let mut response = reqwest::blocking::get(url)?.error_for_status()?;
        let mut dest = fs::File::create(&download_tmp)?;
        if let Err(e) = copy(&mut response, &mut dest) {
            drop(dest);
            let _ = fs::remove_file(&download_tmp);
            return Err(e.into());
        }
        drop(dest);
        fs::rename(&download_tmp, &download_path)?;
    } else {
        println!("✅ Tarball already downloaded.");
    }

    // 3. Extract — only if source tree is missing or incomplete
    if sentinel.exists() {
        println!("✅ WebKit source tree already exists (skipping extraction).");
    } else {
        if target_dir.exists() {
            println!("🧹 Cleaning incomplete WebKit directory...");
            fs::remove_dir_all(&target_dir)?;
        }
        if build_dir.exists() {
            eprintln!("⚠️  WARNING: Existing {} directory detected while replacing webkit/source without {} sentinel.", build_dir.display(), sentinel.display());
            eprintln!("⚠️  WARNING: Removing stale build directory would lose cached artifacts; delete {} before running CMake so stale 2.54.4 CMake caches are not reused!", build_dir.display());
        }
        fs::create_dir_all(&target_dir)?;

        println!("📦 Extracting source code (this may take a minute)...");
        let tar_xz = fs::File::open(&download_path)?;
        let tar = XzDecoder::new(tar_xz);
        let mut archive = Archive::new(tar);

        for entry in archive.entries()? {
            let mut entry = entry?;
            let path = entry.path()?.to_path_buf();

            let mut components = path.components();
            components.next(); // skip wpewebkit-2.54.6/
            let stripped_path: PathBuf = components.collect();

            if stripped_path.as_os_str().is_empty() {
                continue;
            }

            let out_path = target_dir.join(&stripped_path);
            if let Some(parent) = out_path.parent() {
                fs::create_dir_all(parent)?;
            }
            entry.unpack(out_path)?;
        }
        fs::write(&sentinel, "2.54.6\n")?;
        println!("✅ Extraction complete.");
    }

    // 4. Apply Patches — only copy files that are newer than their target
    println!("🛠️ Applying Zawra Patches from {} ...", patch_dir.display());
    if patch_dir.exists() {
        let copied = copy_newer(&patch_dir, &target_dir)?;
        if copied > 0 {
            println!("✅ Applied {} updated patch file(s).", copied);
        } else {
            println!("✅ All patches up to date (no files copied).");
        }
    } else {
        return Err(format!("Patch directory not found: {}", patch_dir.display()).into());
    }

    println!("✨ Setup Complete! You can now run CMake.");

    // 5. Post-Setup Tooling: Symlink compile_commands.json if it exists
    let primary_db  = project_root.join("webkit/build/compile_commands.json");
    let fallback_db = project_root.join("webkit/build/WPE/Debug/compile_commands.json");
    let build_db = if primary_db.exists() {
        primary_db
    } else {
        fallback_db
    };
    let root_db = project_root.join("compile_commands.json");
    
    if build_db.exists() {
        println!("🔗 Linking compilation database to root...");
        if root_db.exists() || root_db.is_symlink() {
            let _ = fs::remove_file(&root_db);
        }
        #[cfg(unix)]
        std::os::unix::fs::symlink(&build_db, &root_db)?;
        println!("✅ Linked: compile_commands.json -> {}", build_db.display());
    }

    Ok(())
}
