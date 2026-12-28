use std::ffi::{c_char, CStr};
use std::sync::Mutex;

use browserdb::HistoryEntry;

use crate::bridge::ffi;

use super::{strip_url_userinfo, GLOBAL_DB, NS_ERROR_FAILURE, NS_ERROR_INVALID_ARG, NS_OK};

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Navigation History
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Increment the visit count for a history entry by `delta`.
///
/// # Safety
/// Caller must ensure hi/lo form a valid URL hash.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_History_Increment(
    url_hash_hi: u64,
    url_hash_lo: u64,
    delta:       i64,
) -> i32 {
    let url_hash = ((url_hash_hi as u128) << 64) | (url_hash_lo as u128);
    match db!().history().increment(url_hash, delta) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

/// Record a navigation history entry.
///
/// # Safety
/// `url` and `title` must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_History_Put(
    url_hash_hi: u64,
    url_hash_lo: u64,
    url:         *const c_char,
    title:       *const c_char,
    timestamp:   u64,
) -> i32 {
    if url.is_null() { return NS_ERROR_INVALID_ARG; }
    let url_hash  = ((url_hash_hi as u128) << 64) | (url_hash_lo as u128);
    // SAFETY: `url` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let raw_url   = unsafe { CStr::from_ptr(url).to_string_lossy() };
    let url_str   = strip_url_userinfo(&raw_url).into_owned();
    let title_str = if title.is_null() { String::new() } else {
        // SAFETY: `title` is non-null and caller guarantees a valid NUL-terminated C string.
        unsafe { CStr::from_ptr(title).to_string_lossy().into_owned() }
    };
    eprintln!("[ZAWRA-RUST] History_Put: {} -> {}", url_str, title_str);
    let entry = HistoryEntry {
        timestamp: timestamp as u128,
        url: url_str,
        url_hash,
        title: title_str,
        visit_count: 1,
    };
    match db!().history().insert(&entry) {
        Ok(_) => NS_OK,
        Err(_) => NS_ERROR_FAILURE,
    }
}

const HISTORY_CHANNEL_CAPACITY: usize = 256;

enum HistoryMsg {
    Record(HistoryEntry),
    Flush(std::sync::mpsc::SyncSender<()>),
}

static HISTORY_TX: Mutex<Option<std::sync::mpsc::SyncSender<HistoryMsg>>> = Mutex::new(None);

fn get_history_tx() -> Option<std::sync::mpsc::SyncSender<HistoryMsg>> {
    let mut guard = match HISTORY_TX.lock() {
        Ok(g) => g,
        Err(poisoned) => {
            eprintln!("[ZAWRA-HISTORY] WARN: HISTORY_TX mutex poisoned; recovering");
            poisoned.into_inner()
        }
    };
    if let Some(tx) = guard.as_ref() {
        return Some(tx.clone());
    }
    let (tx, rx) = std::sync::mpsc::sync_channel::<HistoryMsg>(HISTORY_CHANNEL_CAPACITY);
    match std::thread::Builder::new()
        .name("zawra-history-writer".to_string())
        .spawn(move || {
            while let Ok(msg) = rx.recv() {
                match msg {
                    HistoryMsg::Record(entry) => {
                        if let Some(db) = GLOBAL_DB.get() {
                            match db.history().insert(&entry) {
                                Ok(_) => {
                                    eprintln!(
                                        "[ZAWRA-HISTORY] Recorded visit: {} - {}",
                                        strip_url_userinfo(&entry.url), entry.title
                                    );
                                }
                                Err(e) => {
                                    eprintln!(
                                        "[ZAWRA-HISTORY] Failed to record visit {}: {}",
                                        strip_url_userinfo(&entry.url), e
                                    );
                                }
                            }
                        } else {
                            eprintln!(
                                "[ZAWRA-HISTORY] Global DB not initialized, ignoring visit: {}",
                                strip_url_userinfo(&entry.url)
                            );
                        }
                    }
                    HistoryMsg::Flush(ack) => {
                        let _ = ack.send(());
                    }
                }
            }
        }) {
        Ok(_) => {
            *guard = Some(tx.clone());
            Some(tx)
        }
        Err(e) => {
            eprintln!("[ZAWRA-HISTORY] ERROR: failed to spawn zawra-history-writer thread: {e}");
            None
        }
    }
}

fn flush_history_worker() {
    let tx_opt = match HISTORY_TX.lock() {
        Ok(g) => g.clone(),
        Err(poisoned) => poisoned.into_inner().clone(),
    };
    if let Some(tx) = tx_opt {
        let (ack_tx, ack_rx) = std::sync::mpsc::sync_channel(1);
        if tx.send(HistoryMsg::Flush(ack_tx)).is_ok() {
            let _ = ack_rx.recv();
        }
    }
}

/// Record a navigation history entry directly with URL and title.
///
/// Offloads BrowserDB writes to a bounded background worker thread via `try_send`
/// so the UI thread never blocks during compaction or WAL flushes.
///
/// # Safety
/// `url` and `title` must be valid NUL-terminated strings (or title can be null).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_History_Record(
    url: *const c_char,
    title: *const c_char,
) -> i32 {
    if url.is_null() {
        return NS_OK;
    }
    // SAFETY: `url` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let raw_url = match unsafe { ffi::c_str(url) } {
        Some(s) => s.trim(),
        None => return NS_OK,
    };
    // Never let URL credentials reach BrowserDB (history WAL) or stderr.
    let url_str = strip_url_userinfo(raw_url);
    if url_str.is_empty()
        || url_str.starts_with("zawra://")
        || url_str.starts_with("about:")
    {
        return NS_OK;
    }

    let title_str = if title.is_null() {
        String::new()
    } else {
        // SAFETY: `title` is non-null and caller guarantees a valid NUL-terminated C string.
        unsafe { CStr::from_ptr(title) }.to_string_lossy().trim().to_string()
    };
    let effective_title = if title_str.is_empty() {
        url_str.to_string()
    } else {
        title_str
    };

    let mut hash: u128 = 0x6c62272e07bb014262b821756295c58d;
    for &byte in url_str.as_bytes() {
        hash ^= byte as u128;
        hash = hash.wrapping_mul(0x1000000000000000000013b);
    }

    let timestamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();

    let entry = HistoryEntry {
        timestamp: timestamp as u128,
        url: url_str.to_string(),
        url_hash: hash,
        title: effective_title,
        visit_count: 1,
    };

    let Some(tx) = get_history_tx() else {
        eprintln!(
            "[ZAWRA-HISTORY] ERROR: history writer unavailable, dropping visit: {}",
            strip_url_userinfo(&url_str)
        );
        return NS_ERROR_FAILURE;
    };
    match tx.try_send(HistoryMsg::Record(entry)) {
        Ok(()) => NS_OK,
        Err(std::sync::mpsc::TrySendError::Full(_)) => {
            eprintln!(
                "[ZAWRA-HISTORY] History queue full (cap {}), dropping visit: {}",
                HISTORY_CHANNEL_CAPACITY, url_str
            );
            NS_OK
        }
        Err(std::sync::mpsc::TrySendError::Disconnected(_)) => {
            eprintln!(
                "[ZAWRA-HISTORY] History worker disconnected, dropping visit: {}",
                url_str
            );
            NS_ERROR_FAILURE
        }
    }
}

/// Clear all browsing history in BrowserDB.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_History_Clear() -> i32 {
    flush_history_worker();
    if let Some(db) = GLOBAL_DB.get() {
        if let Err(e) = db.history().delete_since(0) {
            eprintln!("[ZAWRA-HISTORY] ERROR: Zawra_History_Clear delete_since(0) failed: {e}");
            return NS_ERROR_FAILURE;
        }
    }
    NS_OK
}

/// Clear browsing history from the last 1 hour (3600 seconds) in BrowserDB.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_History_Clear_Last_Hour() -> i32 {
    flush_history_worker();
    if let Some(db) = GLOBAL_DB.get() {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        let cutoff = now.saturating_sub(3600) as u128;
        if let Err(e) = db.history().delete_since(cutoff) {
            eprintln!("[ZAWRA-HISTORY] ERROR: Zawra_History_Clear_Last_Hour delete_since({cutoff}) failed: {e}");
            return NS_ERROR_FAILURE;
        }
    }
    NS_OK
}

/// Delete a single URL from BrowserDB browsing history.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_History_Delete_Url(url: *const c_char) -> i32 {
    if url.is_null() {
        return NS_ERROR_INVALID_ARG;
    }
    // SAFETY: `url` is verified non-null and caller guarantees a valid NUL-terminated C string.
    let url_str = unsafe { CStr::from_ptr(url) }.to_string_lossy();
    flush_history_worker();
    if let Some(db) = GLOBAL_DB.get() {
        let deleted = match db.history().delete_url(&url_str) {
            Ok(n) => n,
            Err(e) => {
                eprintln!("[ZAWRA-HISTORY] ERROR: Zawra_History_Delete_Url delete_url failed: {e}");
                return NS_ERROR_FAILURE;
            }
        };
        // 4-byte UTF-8 sequences at byte 253 in Zawra_GetRecentHistoryEntries
        // truncate url_end to 253 bytes, so trigger the fallback at >= 253.
        if deleted == 0 && url_str.len() >= 253 {
            if let Err(e) = db.history().wipe_domain(&url_str) {
                eprintln!("[ZAWRA-HISTORY] ERROR: Zawra_History_Delete_Url wipe_domain failed: {e}");
                return NS_ERROR_FAILURE;
            }
        }
    }
    NS_OK
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ZawraHistoryEntry {
    pub title: [u8; 128],
    pub title_len: u32,
    pub url: [u8; 256],
    pub url_len: u32,
    pub visit_time: u64,
}

const _: () = assert!(std::mem::size_of::<ZawraHistoryEntry>() == 400);

/// Query BrowserDB's history table and return recent visits as a flat C struct array.
///
/// # Safety
/// `entries_out` must point to valid memory for at least `max_count` `ZawraHistoryEntry` items.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Zawra_GetRecentHistoryEntries(
    entries_out: *mut ZawraHistoryEntry,
    max_count: u32,
) -> u32 {
    if entries_out.is_null() || max_count == 0 {
        return 0;
    }

    let entries = if let Some(db) = GLOBAL_DB.get() {
        match db.history().hot_search("", max_count as usize) {
            Ok(e) => e,
            Err(_) => Vec::new(),
        }
    } else {
        Vec::new()
    };

    let count = entries.len().min(max_count as usize);
    for (i, entry) in entries.iter().take(count).enumerate() {
        let mut h_entry = ZawraHistoryEntry {
            title: [0u8; 128],
            title_len: 0,
            url: [0u8; 256],
            url_len: 0,
            visit_time: entry.timestamp as u64,
        };

        // Truncate title safely on UTF-8 char boundary up to 128 bytes
        let title_bytes = entry.title.as_bytes();
        let mut title_end = title_bytes.len().min(128);
        while title_end > 0 && !entry.title.is_char_boundary(title_end) {
            title_end -= 1;
        }
        h_entry.title[..title_end].copy_from_slice(&title_bytes[..title_end]);
        h_entry.title_len = title_end as u32;

        // Truncate url safely on UTF-8 char boundary up to 256 bytes
        let url_bytes = entry.url.as_bytes();
        let mut url_end = url_bytes.len().min(256);
        while url_end > 0 && !entry.url.is_char_boundary(url_end) {
            url_end -= 1;
        }
        h_entry.url[..url_end].copy_from_slice(&url_bytes[..url_end]);
        h_entry.url_len = url_end as u32;

        // SAFETY: `i < count <= max_count` and caller guarantees `entries_out` is
        // valid and writable for `max_count` `ZawraHistoryEntry` elements.
        unsafe {
            *entries_out.add(i) = h_entry;
        }
    }

    count as u32
}


#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::storage::Z_Storage_Init;
    use std::ffi::CString;

    #[test]
    fn test_zawra_history_record_and_query() {
        let temp_dir = std::env::temp_dir().join(format!("zawra_hist_test_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&temp_dir);
        let path_c = CString::new(temp_dir.to_str().unwrap()).unwrap();
        // SAFETY: All pointers passed in this test are valid CStrings or stack arrays.
        unsafe {
            let init_res = Z_Storage_Init(path_c.as_ptr());
            assert_eq!(init_res, NS_OK);

            // Record ignore for internal / empty
            let internal_url = CString::new("zawra://history").unwrap();
            let internal_title = CString::new("History").unwrap();
            assert_eq!(Zawra_History_Record(internal_url.as_ptr(), internal_title.as_ptr()), NS_OK);

            let about_url = CString::new("about:blank").unwrap();
            assert_eq!(Zawra_History_Record(about_url.as_ptr(), std::ptr::null()), NS_OK);

            // Record real visits
            let url1 = CString::new("https://rust-lang.org").unwrap();
            let title1 = CString::new("Rust Programming Language").unwrap();
            assert_eq!(Zawra_History_Record(url1.as_ptr(), title1.as_ptr()), NS_OK);

            let url2 = CString::new("https://ziglang.org").unwrap();
            let title2 = CString::new("Zig Programming Language").unwrap();
            assert_eq!(Zawra_History_Record(url2.as_ptr(), title2.as_ptr()), NS_OK);

            // Wait for background history worker to drain before querying
            flush_history_worker();

            // Query recent history entries
            let mut entries: [ZawraHistoryEntry; 16] = [ZawraHistoryEntry {
                title: [0u8; 128],
                title_len: 0,
                url: [0u8; 256],
                url_len: 0,
                visit_time: 0,
            }; 16];

            let count = Zawra_GetRecentHistoryEntries(entries.as_mut_ptr(), 16);
            assert!(count >= 2);

            // Selective delete of url1 only
            assert_eq!(Zawra_History_Delete_Url(url1.as_ptr()), NS_OK);
            let count_after_sel = Zawra_GetRecentHistoryEntries(entries.as_mut_ptr(), 16);
            assert_eq!(count_after_sel, 1);

            // Clear last 1 hour (removes url2 just inserted)
            assert_eq!(Zawra_History_Clear_Last_Hour(), NS_OK);
            let count_after_1h = Zawra_GetRecentHistoryEntries(entries.as_mut_ptr(), 16);
            assert_eq!(count_after_1h, 0);

            // Re-insert and verify full clear
            assert_eq!(Zawra_History_Record(url1.as_ptr(), title1.as_ptr()), NS_OK);
            flush_history_worker();
            assert_eq!(Zawra_History_Clear(), NS_OK);
            let count_after_clear = Zawra_GetRecentHistoryEntries(entries.as_mut_ptr(), 16);
            assert_eq!(count_after_clear, 0, "Expected 0 history entries after Zawra_History_Clear");
        }
        let _ = std::fs::remove_dir_all(&temp_dir);
    }
}
