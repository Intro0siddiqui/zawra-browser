use std::ffi::{c_char, CStr};
use std::path::Path;

use browserdb::{BrowserDB, CookieEntry};

use crate::bridge::ffi;

use super::{GLOBAL_DB, NS_ERROR_FAILURE, NS_ERROR_INVALID_ARG, NS_ERROR_NOT_FOUND, NS_OK};

fn fnv1a_128(bytes: &[u8]) -> u128 {
    let mut hash: u128 = 0x6c62272e07bb014262b821756295c58d;
    for &b in bytes {
        hash ^= b as u128;
        hash = hash.wrapping_mul(0x1000000000000000000013b);
    }
    hash
}

/// One-time migration of legacy Mozilla/Netscape `cookies.txt` into BrowserDB.
/// Called only by the exclusive writer process (`NetworkProcess`, kind 3) right
/// after `BrowserDB::open` succeeds. Renames `cookies.txt` -> `cookies.txt.migrated`
/// once processed so subsequent startups skip it.
pub(crate) fn migrate_cookies_txt_if_present(db: &BrowserDB, db_path: &str) {
    let Some(profile_dir) = Path::new(db_path).parent() else {
        return;
    };
    let cookies_path = profile_dir.join("cookies.txt");
    if !cookies_path.exists() {
        return;
    }

    let content = match std::fs::read_to_string(&cookies_path) {
        Ok(c) => c,
        Err(e) => {
            eprintln!(
                "[ZAWRA-RUST] Failed to read legacy cookie file '{}': {}",
                cookies_path.display(),
                e
            );
            return;
        }
    };

    let mut imported: usize = 0;
    let mut failed: usize = 0;
    for (idx, raw_line) in content.lines().enumerate() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let cols: Vec<&str> = line.split('\t').collect();
        if cols.len() < 7 {
            eprintln!(
                "[ZAWRA-RUST] cookies.txt:{}: expected >=7 tab-separated columns, got {}",
                idx + 1,
                cols.len()
            );
            failed += 1;
            continue;
        }
        let domain = cols[0].trim();
        let path = cols[2].trim();
        let secure = cols[3].trim();
        let expiry: u64 = cols[4].trim().parse().unwrap_or(0);
        let name = cols[5];
        let value = cols[6];

        // Match ZawraStorageBridge.cpp: hash url.host() (no leading dot),
        // flags bit 0x01 = Secure.
        let host = domain.trim_start_matches('.');
        let domain_hash = fnv1a_128(host.as_bytes());
        let flags: u8 = if secure.eq_ignore_ascii_case("TRUE") { 0x01 } else { 0 };

        let entry = CookieEntry {
            domain_hash,
            name: name.to_string(),
            value: value.to_string(),
            path: path.to_string(),
            domain: domain.to_string(),
            expiry,
            flags,
        };
        match db.cookies().insert(&entry) {
            Ok(_) => imported += 1,
            Err(e) => {
                eprintln!(
                    "[ZAWRA-RUST] cookies.txt:{}: insert failed (domain='{}', name='{}'): {}",
                    idx + 1,
                    domain,
                    name,
                    e
                );
                failed += 1;
            }
        }
    }

    if let Err(e) = db.flush() {
        eprintln!("[ZAWRA-RUST] cookies.txt migration flush failed: {}", e);
    }

    let migrated_path = profile_dir.join("cookies.txt.migrated");
    match std::fs::rename(&cookies_path, &migrated_path) {
        Ok(_) => eprintln!(
            "[ZAWRA-RUST] Migrated {} cookies ({} failed) from '{}' -> '{}' (renamed to '{}')",
            imported,
            failed,
            cookies_path.display(),
            db_path,
            migrated_path.display()
        ),
        Err(e) => eprintln!(
            "[ZAWRA-RUST] Migrated {} cookies ({} failed), but failed to rename '{}' -> '{}': {}",
            imported,
            failed,
            cookies_path.display(),
            migrated_path.display(),
            e
        ),
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Cookie Store
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Store a single cookie.
///
/// # Safety
/// `name`, `value`, `path`, and `domain` must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_Put(
    domain_hash_hi: u64,
    domain_hash_lo: u64,
    name:           *const c_char,
    value:          *const c_char,
    path:           *const c_char,
    domain:         *const c_char,
    expiry:         u64,
    flags:          u8,
) -> i32 {
    if name.is_null() || value.is_null() { return NS_ERROR_INVALID_ARG; }
    let domain_hash = ((domain_hash_hi as u128) << 64) | (domain_hash_lo as u128);
    // SAFETY: `name` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let name_str  = unsafe { CStr::from_ptr(name).to_string_lossy().into_owned() };
    // SAFETY: `value` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let value_str = unsafe { CStr::from_ptr(value).to_string_lossy().into_owned() };
    let path_str = if path.is_null() { String::new() } else {
        // SAFETY: `path` is non-null and caller guarantees a valid NUL-terminated C string.
        unsafe { CStr::from_ptr(path).to_string_lossy().into_owned() }
    };
    let domain_str = if domain.is_null() { String::new() } else {
        // SAFETY: `domain` is non-null and caller guarantees a valid NUL-terminated C string.
        unsafe { CStr::from_ptr(domain).to_string_lossy().into_owned() }
    };
    let entry = CookieEntry {
        domain_hash,
        name: name_str,
        value: value_str,
        path: path_str,
        domain: domain_str,
        expiry,
        flags,
    };
    match db!().cookies().insert(&entry) {
        Ok(_) => NS_OK,
        Err(e) => {
            eprintln!(
                "[ZAWRA-RUST] Z_Cookie_Put failed (domain='{}', name='{}'): {}",
                entry.domain, entry.name, e
            );
            NS_ERROR_FAILURE
        }
    }
}

/// Retrieve a cookie by domain hash and name.
///
/// On success copies the NUL-terminated value into `out_buf`.
///
/// # Safety
/// `name`, `out_buf` must be valid; `out_buf_len` must be its allocated capacity.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_Get(
    domain_hash_hi: u64,
    domain_hash_lo: u64,
    name:           *const c_char,
    out_buf:        *mut c_char,
    out_buf_len:    usize,
) -> i32 {
    if name.is_null() || out_buf.is_null() || out_buf_len == 0 {
        return NS_ERROR_INVALID_ARG;
    }
    let domain_hash = ((domain_hash_hi as u128) << 64) | (domain_hash_lo as u128);
    // SAFETY: `name` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let name_str = match unsafe { ffi::c_str(name) } {
        Some(s) => s,
        None => return NS_ERROR_INVALID_ARG,
    };

    match db!().cookies().get(domain_hash, &name_str) {
        Err(e) => {
            eprintln!(
                "[ZAWRA-RUST] Z_Cookie_Get failed (domain_hash={:#x}, name='{}'): {}",
                domain_hash, name_str, e
            );
            NS_ERROR_FAILURE
        }
        Ok(None) => NS_ERROR_NOT_FOUND,
        Ok(Some(entry)) => {
            let bytes = entry.value.as_bytes();
            let copy_len = bytes.len().min(out_buf_len - 1);
            // SAFETY: `out_buf` is non-null, `copy_len < out_buf_len`, and caller
            // guarantees `out_buf_len` writable bytes non-overlapping with `entry.value`.
            if unsafe {
                ffi::write_out_bytes(
                    &bytes[..copy_len],
                    out_buf as *mut u8,
                    out_buf_len,
                    std::ptr::null_mut(),
                )
            }
            .is_err()
            {
                return NS_ERROR_INVALID_ARG;
            }
            // SAFETY: `copy_len < out_buf_len` so `out_buf.add(copy_len)` is in bounds.
            unsafe {
                *out_buf.add(copy_len) = 0;
            }
            NS_OK
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_GetForDomain(
    domain_hash_hi: u64,
    domain_hash_lo: u64,
    path:           *const c_char,
    out_buf:        *mut c_char,
    out_buf_len:    usize,
) -> i32 {
    if out_buf.is_null() || out_buf_len == 0 { return NS_ERROR_INVALID_ARG; }
    let domain_hash = ((domain_hash_hi as u128) << 64) | (domain_hash_lo as u128);
    let path_str = if path.is_null() { String::new() } else {
        // SAFETY: `path` is non-null and caller guarantees a valid NUL-terminated C string.
        unsafe { CStr::from_ptr(path).to_string_lossy().into_owned() }
    };
    match db!().cookies().get_by_domain(domain_hash) {
        Err(e) => {
            eprintln!(
                "[ZAWRA-RUST] Z_Cookie_GetForDomain failed (domain_hash={:#x}, path='{}'): {}",
                domain_hash, path_str, e
            );
            NS_ERROR_FAILURE
        }
        Ok(entries) => {
            let filtered: Vec<&CookieEntry> = if path_str.is_empty() {
                entries.iter().collect()
            } else {
                entries.iter().filter(|e| {
                    e.path.is_empty() || e.path == "/" || path_str.starts_with(&e.path)
                }).collect()
            };
            if filtered.is_empty() { return NS_ERROR_NOT_FOUND; }
            let combined: String = filtered.iter()
                .map(|e| format!("{}={}", e.name, e.value))
                .collect::<Vec<_>>()
                .join("; ");
            let bytes = combined.as_bytes();
            let copy_len = bytes.len().min(out_buf_len - 1);
            // SAFETY: `out_buf` is non-null, `copy_len < out_buf_len`, and caller
            // guarantees `out_buf_len` writable bytes non-overlapping with `combined`.
            if unsafe {
                ffi::write_out_bytes(
                    &bytes[..copy_len],
                    out_buf as *mut u8,
                    out_buf_len,
                    std::ptr::null_mut(),
                )
            }
            .is_err()
            {
                return NS_ERROR_INVALID_ARG;
            }
            // SAFETY: `copy_len < out_buf_len` so `out_buf.add(copy_len)` is in bounds.
            unsafe {
                *out_buf.add(copy_len) = 0;
            }
            NS_OK
        }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
/// Delete all cookies for a domain.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_DeleteForDomain(
    domain_hash_hi: u64,
    domain_hash_lo: u64,
) -> i32 {
    let domain_hash = ((domain_hash_hi as u128) << 64) | (domain_hash_lo as u128);
    match db!().cookies().get_by_domain(domain_hash) {
        Err(e) => {
            eprintln!(
                "[ZAWRA-RUST] Z_Cookie_DeleteForDomain failed during lookup (domain_hash={:#x}): {}",
                domain_hash, e
            );
            NS_ERROR_FAILURE
        }
        Ok(entries) => {
            let mut rc = NS_OK;
            for entry in entries {
                if let Err(e) = db!().cookies().delete(domain_hash, &entry.name) {
                    eprintln!(
                        "[ZAWRA-RUST] Z_Cookie_DeleteForDomain failed deleting cookie (domain_hash={:#x}, name='{}'): {}",
                        domain_hash, entry.name, e
                    );
                    rc = NS_ERROR_FAILURE;
                }
            }
            rc
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_Delete(
    domain_hash_hi: u64,
    domain_hash_lo: u64,
    name: *const c_char,
) -> i32 {
    if name.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    let domain_hash = ((domain_hash_hi as u128) << 64) | (domain_hash_lo as u128);
    // SAFETY: `name` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let name_str = match unsafe { ffi::c_str(name) } {
        Some(s) => s,
        None => return NS_ERROR_INVALID_ARG,
    };
    match db!().cookies().delete(domain_hash, name_str) {
        Ok(_) => NS_OK,
        Err(e) => {
            eprintln!(
                "[ZAWRA-RUST] Z_Cookie_Delete failed (domain_hash={:#x}, name='{}'): {}",
                domain_hash, name_str, e
            );
            NS_ERROR_FAILURE
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Cookie_DeleteAll() -> i32 {
    match db!().cookies().get_all() {
        Err(e) => {
            eprintln!("[ZAWRA-RUST] Z_Cookie_DeleteAll failed during lookup: {}", e);
            NS_ERROR_FAILURE
        }
        Ok(entries) => {
            let mut rc = NS_OK;
            for entry in &entries {
                if let Err(e) = db!().cookies().delete(entry.domain_hash, &entry.name) {
                    eprintln!(
                        "[ZAWRA-RUST] Z_Cookie_DeleteAll failed deleting cookie (domain_hash={:#x}, name='{}'): {}",
                        entry.domain_hash, entry.name, e
                    );
                    rc = NS_ERROR_FAILURE;
                }
            }
            rc
        }
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
