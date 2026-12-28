//! Zawra Encrypted Credential Vault — BrowserDB (`zawradb::Vault`) ↔ WPE WebKit Glue
//!
//! Replaces `libsecret` / Secret Service in WebKit's `NetworkStorageSessionSoup.cpp`
//! with the pure-Rust encrypted vault provided by `browserdb` (XChaCha20-Poly1305 + Argon2id).
//!
//! ## Profile & Unlock Strategy
//!
//! The vault database lives at `<profile_dir>/vault/`, where `<profile_dir>` is resolved
//! via `crate::zrt::resolve_zawra_profile_dir()` (checking `ZAWRA_PROFILE_DIR`, `ZAWRA_PROFILE`,
//! and `$HOME/.zawra/profile`).
//!
//! On first use, the vault is automatically opened and unlocked:
//! 1. If `ZAWRA_VAULT_PASSPHRASE` is set and non-empty, its UTF-8 bytes are used as the passphrase.
//! 2. Otherwise, a random 32-byte keyfile at `<profile_dir>/vault/.master.key` is loaded
//!    (or created with mode `0o600` on Unix using `ring::rand::SystemRandom` if absent).
//!
//! Callers may also explicitly unlock or switch passphrase via [`Z_Vault_Unlock`].
//!
//! ## C-ABI Surface
//!
//! ```c
//! int32_t Z_Vault_Unlock(const uint8_t *passphrase_ptr, size_t passphrase_len);
//! int32_t Z_Vault_StoreCredential(
//!     const uint8_t *origin_ptr, size_t origin_len,
//!     const uint8_t *user_ptr,   size_t user_len,
//!     const uint8_t *pass_ptr,   size_t pass_len);
//! int32_t Z_Vault_GetCredential(
//!     const uint8_t *origin_ptr, size_t origin_len,
//!     uint8_t **out_user_ptr, size_t *out_user_len,
//!     uint8_t **out_pass_ptr, size_t *out_pass_len);
//! int32_t Z_Vault_DeleteCredential(const uint8_t *origin_ptr, size_t origin_len);
//! void    Z_Vault_FreeBuffer(uint8_t *ptr, size_t len);
//! ```

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::ptr;
use std::slice;
use std::sync::atomic::{compiler_fence, Ordering};
use std::sync::{Mutex, OnceLock};

use browserdb::{Vault, VaultError};
use ring::rand::{SecureRandom, SystemRandom};

use crate::bridge::ffi::c_bytes;

const HTTP_AUTH_NAMESPACE: &str = "http_auth";
const MASTER_KEY_FILENAME: &str = ".master.key";
const MASTER_KEY_LEN: usize = 32;
const PASSPHRASE_ENV_VAR: &str = "ZAWRA_VAULT_PASSPHRASE";

const ERR_INVALID_ARG: i32 = -1;
const ERR_INTERNAL_PANIC: i32 = -10;
const ERR_BAD_ENCODING: i32 = -11;

static GLOBAL_VAULT: OnceLock<Mutex<Option<Vault>>> = OnceLock::new();

fn vault_slot() -> &'static Mutex<Option<Vault>> {
    GLOBAL_VAULT.get_or_init(|| Mutex::new(None))
}

fn vault_dir_path() -> PathBuf {
    crate::zrt::resolve_zawra_profile_dir().join("vault")
}

/// Zeroize a mutable byte slice using volatile writes + a compiler fence
/// so the compiler cannot optimize away the wipe.
fn zeroize_bytes(bytes: &mut [u8]) {
    for b in bytes.iter_mut() {
        // SAFETY: `b` is a live, properly aligned exclusive reference to one `u8`.
        unsafe {
            ptr::write_volatile(b, 0);
        }
    }
    compiler_fence(Ordering::SeqCst);
}

#[cfg(unix)]
fn set_file_mode_0600(path: &Path) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    let perms = fs::Permissions::from_mode(0o600);
    fs::set_permissions(path, perms)
        .map_err(|e| format!("failed to set 0o600 permissions on {:?}: {}", path, e))
}

#[cfg(unix)]
fn set_dir_mode_0700(path: &Path) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    let perms = fs::Permissions::from_mode(0o700);
    fs::set_permissions(path, perms)
        .map_err(|e| format!("failed to set 0o700 permissions on {:?}: {}", path, e))
}

#[cfg(not(unix))]
fn set_file_mode_0600(_path: &Path) -> Result<(), String> {
    Ok(())
}

#[cfg(not(unix))]
fn set_dir_mode_0700(_path: &Path) -> Result<(), String> {
    Ok(())
}

/// Load or create the per-profile 32-byte random keyfile at `<vault_dir>/.master.key`.
fn load_or_create_keyfile(vault_dir: &Path) -> Result<Vec<u8>, String> {
    if !vault_dir.exists() {
        fs::create_dir_all(vault_dir)
            .map_err(|e| format!("create_dir_all {:?}: {}", vault_dir, e))?;
    }
    set_dir_mode_0700(vault_dir)?;

    let key_path = vault_dir.join(MASTER_KEY_FILENAME);
    if key_path.exists() {
        let mut key = fs::read(&key_path)
            .map_err(|e| format!("read keyfile {:?}: {}", key_path, e))?;
        if key.len() != MASTER_KEY_LEN {
            zeroize_bytes(&mut key);
            return Err(format!(
                "corrupted keyfile {:?}: expected {} bytes, got {}",
                key_path,
                MASTER_KEY_LEN,
                key.len()
            ));
        }
        set_file_mode_0600(&key_path).map_err(|e| {
            zeroize_bytes(&mut key);
            format!("set 0600 on keyfile {:?}: {}", key_path, e)
        })?;
        return Ok(key);
    }

    let mut key = vec![0u8; MASTER_KEY_LEN];
    SystemRandom::new()
        .fill(&mut key)
        .map_err(|_| "SystemRandom failed to generate master key".to_string())?;

    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }

    let mut file = opts
        .open(&key_path)
        .map_err(|e| format!("create keyfile {:?}: {}", key_path, e))?;
    if let Err(e) = file.write_all(&key).and_then(|_| file.sync_all()) {
        zeroize_bytes(&mut key);
        return Err(format!("write keyfile {:?}: {}", key_path, e));
    }
    set_file_mode_0600(&key_path).map_err(|e| {
        zeroize_bytes(&mut key);
        format!("set 0600 on keyfile {:?}: {}", key_path, e)
    })?;
    Ok(key)
}

/// Resolve the auto-unlock secret: `ZAWRA_VAULT_PASSPHRASE` if non-empty,
/// otherwise the per-profile random keyfile.
fn resolve_auto_passphrase(vault_dir: &Path) -> Result<Vec<u8>, String> {
    if let Ok(pass) = std::env::var(PASSPHRASE_ENV_VAR)
        && !pass.is_empty()
    {
        return Ok(pass.into_bytes());
    }
    load_or_create_keyfile(vault_dir)
}

/// Execute `f` with the global unlocked `Vault`, opening and auto-unlocking it on first use.
fn with_vault<R>(
    f: impl FnOnce(&Vault) -> Result<R, (i32, String)>,
) -> Result<R, (i32, String)> {
    let mut guard = vault_slot()
        .lock()
        .map_err(|_| (ERR_INTERNAL_PANIC, "vault mutex poisoned".to_string()))?;

    if guard.is_none() {
        let dir = vault_dir_path();
        let vault = Vault::open(&dir)
            .map_err(|e| (e.to_error_code(), format!("Vault::open({:?}): {}", dir, e)))?;
        let mut passphrase = resolve_auto_passphrase(&dir)
            .map_err(|msg| (VaultError::IoError(msg.clone()).to_error_code(), msg))?;
        let unlock_res = vault.unlock(&passphrase);
        zeroize_bytes(&mut passphrase);
        unlock_res.map_err(|e| (e.to_error_code(), format!("Vault::unlock({:?}): {}", dir, e)))?;
        *guard = Some(vault);
    } else if let Some(vault) = guard.as_ref()
        && !vault.is_unlocked()
    {
        let dir = vault_dir_path();
        let mut passphrase = resolve_auto_passphrase(&dir)
            .map_err(|msg| (VaultError::IoError(msg.clone()).to_error_code(), msg))?;
        let unlock_res = vault.unlock(&passphrase);
        zeroize_bytes(&mut passphrase);
        unlock_res.map_err(|e| (e.to_error_code(), format!("Vault::unlock({:?}): {}", dir, e)))?;
    }

    let vault = guard
        .as_ref()
        .ok_or_else(|| (ERR_INTERNAL_PANIC, "vault unexpectedly absent".to_string()))?;
    f(vault)
}

/// Encode `(user, password)` as `[u32_le(user_len)][user][u32_le(pass_len)][pass]`.
fn encode_credential(user: &[u8], pass: &[u8]) -> Result<Vec<u8>, String> {
    let user_len = u32::try_from(user.len())
        .map_err(|_| format!("username too long: {} bytes", user.len()))?;
    let pass_len = u32::try_from(pass.len())
        .map_err(|_| format!("password too long: {} bytes", pass.len()))?;

    let mut out = Vec::with_capacity(4 + user.len() + 4 + pass.len());
    out.extend_from_slice(&user_len.to_le_bytes());
    out.extend_from_slice(user);
    out.extend_from_slice(&pass_len.to_le_bytes());
    out.extend_from_slice(pass);
    Ok(out)
}

/// Decode `[u32_le(user_len)][user][u32_le(pass_len)][pass]` into `(user, pass)`.
fn decode_credential(raw: &[u8]) -> Result<(Vec<u8>, Vec<u8>), String> {
    if raw.len() < 8 {
        return Err(format!("credential payload truncated: {} bytes", raw.len()));
    }
    let user_len = u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]) as usize;
    let user_end = 4usize
        .checked_add(user_len)
        .ok_or_else(|| "username length overflow".to_string())?;
    let pass_len_end = user_end
        .checked_add(4)
        .ok_or_else(|| "password length header overflow".to_string())?;
    if raw.len() < pass_len_end {
        return Err("credential payload truncated in user/pass header".to_string());
    }
    let user = raw[4..user_end].to_vec();
    let pass_len = u32::from_le_bytes([
        raw[user_end],
        raw[user_end + 1],
        raw[user_end + 2],
        raw[user_end + 3],
    ]) as usize;
    let pass_end = pass_len_end
        .checked_add(pass_len)
        .ok_or_else(|| "password length overflow".to_string())?;
    if raw.len() != pass_end {
        return Err(format!(
            "credential payload length mismatch: expected {}, got {}",
            pass_end,
            raw.len()
        ));
    }
    let pass = raw[pass_len_end..pass_end].to_vec();
    Ok((user, pass))
}

fn alloc_c_buffer(mut bytes: Vec<u8>) -> (*mut u8, usize) {
    if bytes.is_empty() {
        return (ptr::null_mut(), 0);
    }
    let len = bytes.len();
    bytes.shrink_to_fit();
    let boxed: Box<[u8]> = bytes.into_boxed_slice();
    let ptr = Box::into_raw(boxed) as *mut u8;
    (ptr, len)
}

fn store_credential_in_vault(
    vault: &Vault,
    origin: &str,
    user: &[u8],
    pass: &[u8],
) -> Result<(), (i32, String)> {
    let mut payload = encode_credential(user, pass).map_err(|msg| (ERR_INVALID_ARG, msg))?;
    let res = vault.set(HTTP_AUTH_NAMESPACE, origin, &payload);
    zeroize_bytes(&mut payload);
    res.map_err(|e| (e.to_error_code(), format!("Vault::set({}): {}", origin, e)))
}

fn get_credential_from_vault(
    vault: &Vault,
    origin: &str,
) -> Result<Option<(Vec<u8>, Vec<u8>)>, (i32, String)> {
    let opt = vault
        .get(HTTP_AUTH_NAMESPACE, origin)
        .map_err(|e| (e.to_error_code(), format!("Vault::get({}): {}", origin, e)))?;
    let Some(secret) = opt else {
        return Ok(None);
    };
    let (user, pass) = decode_credential(&secret).map_err(|msg| (ERR_BAD_ENCODING, msg))?;
    Ok(Some((user, pass)))
}

fn delete_credential_from_vault(vault: &Vault, origin: &str) -> Result<bool, (i32, String)> {
    vault
        .delete(HTTP_AUTH_NAMESPACE, origin)
        .map_err(|e| (e.to_error_code(), format!("Vault::delete({}): {}", origin, e)))
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// C ABI
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Explicitly open and unlock the global credential vault with `passphrase`.
///
/// Returns `0` on success, `< 0` on error.
///
/// # Safety
/// `passphrase_ptr` must be valid for `passphrase_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Vault_Unlock(passphrase_ptr: *const u8, passphrase_len: usize) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if passphrase_ptr.is_null() || passphrase_len == 0 {
            eprintln!("[ZAWRA-VAULT] Z_Vault_Unlock: null or empty passphrase");
            return ERR_INVALID_ARG;
        }
        // SAFETY: `passphrase_ptr` is non-null and caller guarantees `passphrase_len`
        // readable bytes for the duration of this call.
        let Some(passphrase) = (unsafe { c_bytes(passphrase_ptr, passphrase_len) }) else {
            eprintln!("[ZAWRA-VAULT] Z_Vault_Unlock: invalid passphrase length");
            return ERR_INVALID_ARG;
        };

        let mut guard = match vault_slot().lock() {
            Ok(g) => g,
            Err(_) => {
                eprintln!("[ZAWRA-VAULT] Z_Vault_Unlock: mutex poisoned");
                return ERR_INTERNAL_PANIC;
            }
        };

        if guard.is_none() {
            let dir = vault_dir_path();
            match Vault::open(&dir) {
                Ok(v) => *guard = Some(v),
                Err(e) => {
                    eprintln!("[ZAWRA-VAULT] Z_Vault_Unlock: Vault::open({:?}) failed: {}", dir, e);
                    return e.to_error_code();
                }
            }
        }

        let Some(vault) = guard.as_ref() else {
            return ERR_INTERNAL_PANIC;
        };
        match vault.unlock(passphrase) {
            Ok(()) => 0,
            Err(e) => {
                eprintln!("[ZAWRA-VAULT] Z_Vault_Unlock: unlock failed: {}", e);
                e.to_error_code()
            }
        }
    }));

    match result {
        Ok(code) => code,
        Err(_) => {
            eprintln!("[ZAWRA-VAULT] Z_Vault_Unlock: caught panic");
            ERR_INTERNAL_PANIC
        }
    }
}

/// Store (or overwrite) an HTTP authentication credential under namespace `"http_auth"`,
/// keyed by `origin`.
///
/// Serializes `(user, pass)` as `[u32_le(user_len)][user][u32_le(pass_len)][pass]`.
/// Returns `0` on success, `< 0` on error.
///
/// # Safety
/// Pointer/length pairs must be valid for reads for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Vault_StoreCredential(
    origin_ptr: *const u8,
    origin_len: usize,
    user_ptr: *const u8,
    user_len: usize,
    pass_ptr: *const u8,
    pass_len: usize,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if origin_ptr.is_null() || origin_len == 0 || user_ptr.is_null() || pass_ptr.is_null() {
            eprintln!("[ZAWRA-VAULT] Z_Vault_StoreCredential: invalid null/empty argument");
            return ERR_INVALID_ARG;
        }
        // SAFETY: `origin_ptr` is non-null and caller guarantees `origin_len` readable bytes.
        let Some(origin_bytes) = (unsafe { c_bytes(origin_ptr, origin_len) }) else {
            eprintln!("[ZAWRA-VAULT] Z_Vault_StoreCredential: invalid origin length");
            return ERR_INVALID_ARG;
        };
        let origin = match std::str::from_utf8(origin_bytes) {
            Ok(s) => s,
            Err(e) => {
                eprintln!("[ZAWRA-VAULT] Z_Vault_StoreCredential: invalid UTF-8 origin: {}", e);
                return ERR_INVALID_ARG;
            }
        };
        // SAFETY: `user_ptr` is non-null and caller guarantees `user_len` readable bytes.
        let Some(user) = (unsafe { c_bytes(user_ptr, user_len) }) else {
            eprintln!("[ZAWRA-VAULT] Z_Vault_StoreCredential: invalid user length");
            return ERR_INVALID_ARG;
        };
        // SAFETY: `pass_ptr` is non-null and caller guarantees `pass_len` readable bytes.
        let Some(pass) = (unsafe { c_bytes(pass_ptr, pass_len) }) else {
            eprintln!("[ZAWRA-VAULT] Z_Vault_StoreCredential: invalid pass length");
            return ERR_INVALID_ARG;
        };

        match with_vault(|vault| store_credential_in_vault(vault, origin, user, pass)) {
            Ok(()) => 0,
            Err((code, msg)) => {
                eprintln!("[ZAWRA-VAULT] Z_Vault_StoreCredential failed: {}", msg);
                code
            }
        }
    }));

    match result {
        Ok(code) => code,
        Err(_) => {
            eprintln!("[ZAWRA-VAULT] Z_Vault_StoreCredential: caught panic");
            ERR_INTERNAL_PANIC
        }
    }
}

/// Retrieve an HTTP authentication credential for `origin`.
///
/// Returns:
/// - `1` if found (caller owns `*out_user_ptr` and `*out_pass_ptr` and MUST free
///   each non-null buffer with [`Z_Vault_FreeBuffer`]).
/// - `0` if not found (output pointers are set to `NULL`, lengths to `0`).
/// - `< 0` on error.
///
/// # Safety
/// All pointers must be valid and properly aligned for reads/writes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Vault_GetCredential(
    origin_ptr: *const u8,
    origin_len: usize,
    out_user_ptr: *mut *mut u8,
    out_user_len: *mut usize,
    out_pass_ptr: *mut *mut u8,
    out_pass_len: *mut usize,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if out_user_ptr.is_null()
            || out_user_len.is_null()
            || out_pass_ptr.is_null()
            || out_pass_len.is_null()
        {
            eprintln!("[ZAWRA-VAULT] Z_Vault_GetCredential: null output pointer");
            return ERR_INVALID_ARG;
        }
        // SAFETY: All four output pointers were verified non-null above and caller
        // guarantees they are properly aligned and writable.
        unsafe {
            *out_user_ptr = ptr::null_mut();
            *out_user_len = 0;
            *out_pass_ptr = ptr::null_mut();
            *out_pass_len = 0;
        }
        if origin_ptr.is_null() || origin_len == 0 {
            eprintln!("[ZAWRA-VAULT] Z_Vault_GetCredential: null or empty origin");
            return ERR_INVALID_ARG;
        }
        // SAFETY: `origin_ptr` is non-null and caller guarantees `origin_len` readable bytes.
        let Some(origin_bytes) = (unsafe { c_bytes(origin_ptr, origin_len) }) else {
            eprintln!("[ZAWRA-VAULT] Z_Vault_GetCredential: invalid origin length");
            return ERR_INVALID_ARG;
        };
        let origin = match std::str::from_utf8(origin_bytes) {
            Ok(s) => s,
            Err(e) => {
                eprintln!("[ZAWRA-VAULT] Z_Vault_GetCredential: invalid UTF-8 origin: {}", e);
                return ERR_INVALID_ARG;
            }
        };

        match with_vault(|vault| get_credential_from_vault(vault, origin)) {
            Ok(Some((user, pass))) => {
                let (u_ptr, u_len) = alloc_c_buffer(user);
                let (p_ptr, p_len) = alloc_c_buffer(pass);
                // SAFETY: All four output pointers were verified non-null above and
                // caller guarantees they are properly aligned and writable.
                unsafe {
                    *out_user_ptr = u_ptr;
                    *out_user_len = u_len;
                    *out_pass_ptr = p_ptr;
                    *out_pass_len = p_len;
                }
                1
            }
            Ok(None) => 0,
            Err((code, msg)) => {
                eprintln!("[ZAWRA-VAULT] Z_Vault_GetCredential failed: {}", msg);
                code
            }
        }
    }));

    match result {
        Ok(code) => code,
        Err(_) => {
            eprintln!("[ZAWRA-VAULT] Z_Vault_GetCredential: caught panic");
            ERR_INTERNAL_PANIC
        }
    }
}

/// Delete the stored HTTP authentication credential for `origin`.
///
/// Returns `1` if the entry existed and was deleted, `0` if not found, `< 0` on error.
///
/// # Safety
/// `origin_ptr` must be valid for `origin_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Vault_DeleteCredential(origin_ptr: *const u8, origin_len: usize) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if origin_ptr.is_null() || origin_len == 0 {
            eprintln!("[ZAWRA-VAULT] Z_Vault_DeleteCredential: null or empty origin");
            return ERR_INVALID_ARG;
        }
        // SAFETY: `origin_ptr` is non-null and caller guarantees `origin_len` readable bytes.
        let Some(origin_bytes) = (unsafe { c_bytes(origin_ptr, origin_len) }) else {
            eprintln!("[ZAWRA-VAULT] Z_Vault_DeleteCredential: invalid origin length");
            return ERR_INVALID_ARG;
        };
        let origin = match std::str::from_utf8(origin_bytes) {
            Ok(s) => s,
            Err(e) => {
                eprintln!("[ZAWRA-VAULT] Z_Vault_DeleteCredential: invalid UTF-8 origin: {}", e);
                return ERR_INVALID_ARG;
            }
        };

        match with_vault(|vault| delete_credential_from_vault(vault, origin)) {
            Ok(true) => 1,
            Ok(false) => 0,
            Err((code, msg)) => {
                eprintln!("[ZAWRA-VAULT] Z_Vault_DeleteCredential failed: {}", msg);
                code
            }
        }
    }));

    match result {
        Ok(code) => code,
        Err(_) => {
            eprintln!("[ZAWRA-VAULT] Z_Vault_DeleteCredential: caught panic");
            ERR_INTERNAL_PANIC
        }
    }
}

/// Zeroize `len` bytes at `ptr` and free the buffer previously returned by
/// [`Z_Vault_GetCredential`].
///
/// Safe to call with `ptr == NULL` or `len == 0`.
///
/// # Safety
/// Non-null `ptr` must have been allocated by [`Z_Vault_GetCredential`] with the exact
/// same `len`, and must not be freed more than once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Vault_FreeBuffer(ptr: *mut u8, len: usize) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if ptr.is_null() || len == 0 {
            return;
        }
        // SAFETY: Caller guarantees `(ptr, len)` is a live allocation from
        // `alloc_c_buffer` / `Z_Vault_GetCredential` that has not been freed yet.
        let buf = unsafe { slice::from_raw_parts_mut(ptr, len) };
        zeroize_bytes(buf);
        // SAFETY: Reclaims the exact `Box<[u8]>` produced by `alloc_c_buffer` once.
        let _ = unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(ptr, len)) };
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use browserdb::KdfParams;
    use std::sync::atomic::AtomicU64;

    static TEST_COUNTER: AtomicU64 = AtomicU64::new(0);

    fn make_temp_dir(prefix: &str) -> PathBuf {
        let id = TEST_COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "zawra_vault_test_{}_{}_{}",
            prefix,
            std::process::id(),
            id
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp test dir");
        dir
    }

    fn open_test_vault(dir: &Path) -> Vault {
        let kdf = KdfParams {
            m_cost_kib: 1024,
            t_cost: 1,
            p_cost: 1,
        };
        let vault = Vault::open_with_kdf(dir, kdf).expect("open test vault");
        let key = load_or_create_keyfile(dir).expect("load/create keyfile");
        vault.unlock(&key).expect("unlock test vault");
        vault
    }

    #[test]
    fn store_get_overwrite_delete_roundtrip() {
        let dir = make_temp_dir("roundtrip");
        let vault = open_test_vault(&dir);
        let origin = "https://example.com:443|Basic|Private Area";

        // Not found initially.
        assert_eq!(get_credential_from_vault(&vault, origin).unwrap(), None);

        // Store & retrieve.
        store_credential_in_vault(&vault, origin, b"alice", b"s3cr3t!").unwrap();
        let (u, p) = get_credential_from_vault(&vault, origin).unwrap().unwrap();
        assert_eq!(u, b"alice");
        assert_eq!(p, b"s3cr3t!");

        // Overwrite with UTF-8 credentials and empty password.
        store_credential_in_vault(&vault, origin, "alïce".as_bytes(), b"").unwrap();
        let (u2, p2) = get_credential_from_vault(&vault, origin).unwrap().unwrap();
        assert_eq!(u2, "alïce".as_bytes());
        assert_eq!(p2, b"");

        // Delete returns true once, then false.
        assert!(delete_credential_from_vault(&vault, origin).unwrap());
        assert!(!delete_credential_from_vault(&vault, origin).unwrap());
        assert_eq!(get_credential_from_vault(&vault, origin).unwrap(), None);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn not_found_returns_zero() {
        let dir = make_temp_dir("not_found");
        let vault = open_test_vault(&dir);
        assert!(get_credential_from_vault(&vault, "https://missing.example:80|Basic|realm")
            .unwrap()
            .is_none());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn null_pointer_rejection() {
        // SAFETY: All calls either pass null pointers (explicitly rejected before
        // dereferencing) or valid stack/static byte literals with matching lengths.
        unsafe {
            assert_eq!(Z_Vault_Unlock(ptr::null(), 10), ERR_INVALID_ARG);
            assert_eq!(
                Z_Vault_StoreCredential(ptr::null(), 4, b"u".as_ptr(), 1, b"p".as_ptr(), 1),
                ERR_INVALID_ARG
            );
            assert_eq!(
                Z_Vault_StoreCredential(b"o".as_ptr(), 1, ptr::null(), 0, b"p".as_ptr(), 1),
                ERR_INVALID_ARG
            );
            assert_eq!(
                Z_Vault_StoreCredential(b"o".as_ptr(), 1, b"u".as_ptr(), 1, ptr::null(), 0),
                ERR_INVALID_ARG
            );

            let mut u_ptr: *mut u8 = ptr::null_mut();
            let mut u_len: usize = 99;
            let mut p_ptr: *mut u8 = ptr::null_mut();
            let mut p_len: usize = 99;
            assert_eq!(
                Z_Vault_GetCredential(
                    ptr::null(),
                    5,
                    &mut u_ptr,
                    &mut u_len,
                    &mut p_ptr,
                    &mut p_len
                ),
                ERR_INVALID_ARG
            );
            assert_eq!(u_len, 0);
            assert_eq!(p_len, 0);
            assert_eq!(
                Z_Vault_GetCredential(
                    b"https://a".as_ptr(),
                    9,
                    ptr::null_mut(),
                    &mut u_len,
                    &mut p_ptr,
                    &mut p_len
                ),
                ERR_INVALID_ARG
            );

            assert_eq!(Z_Vault_DeleteCredential(ptr::null(), 5), ERR_INVALID_ARG);
            assert_eq!(Z_Vault_DeleteCredential(b"a".as_ptr(), 0), ERR_INVALID_ARG);
        }
    }

    #[test]
    fn zeroizing_free_and_wipe() {
        // Null and zero-length calls must be safe no-ops.
        // SAFETY: Null pointers are explicitly handled as no-ops by `Z_Vault_FreeBuffer`.
        unsafe {
            Z_Vault_FreeBuffer(ptr::null_mut(), 0);
            Z_Vault_FreeBuffer(ptr::null_mut(), 16);
        }

        // Verify zeroize_bytes clears every byte.
        let mut secret = vec![0xAAu8; 64];
        zeroize_bytes(&mut secret);
        assert!(secret.iter().all(|&b| b == 0));

        // Verify round-trip allocation and Z_Vault_FreeBuffer.
        let (ptr, len) = alloc_c_buffer(b"top-secret-password".to_vec());
        assert!(!ptr.is_null());
        assert_eq!(len, 19);
        // SAFETY: `(ptr, len)` was returned by `alloc_c_buffer` and is freed exactly once.
        unsafe {
            Z_Vault_FreeBuffer(ptr, len);
        }
    }

    #[test]
    fn keyfile_created_and_reused() {
        let dir = make_temp_dir("keyfile");
        let k1 = load_or_create_keyfile(&dir).expect("create keyfile");
        let k2 = load_or_create_keyfile(&dir).expect("reload keyfile");
        assert_eq!(k1.len(), MASTER_KEY_LEN);
        assert_eq!(k1, k2);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let meta = fs::metadata(dir.join(MASTER_KEY_FILENAME)).expect("stat keyfile");
            assert_eq!(meta.permissions().mode() & 0o777, 0o600);
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn malformed_encoding_rejected() {
        assert!(decode_credential(&[]).is_err());
        assert!(decode_credential(&[1, 0, 0, 0, b'a']).is_err());
        assert!(decode_credential(&[1, 0, 0, 0, b'a', 5, 0, 0, 0, b'x']).is_err());
    }
}
