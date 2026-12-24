//! Zawra Browser — IndexedDB Binary/Key/Wire Codec Helpers
//!
//! Pure safe-Rust (`std`-only, zero external crates) replacements for the
//! binary/key/wire serialization, decoding, hashing, and scan-frame parsing
//! helpers previously embedded in `Z_IDBStore.cpp`:
//! - djb2 database identifier hashing (`clientOrigin|topOrigin|dbName`)
//! - Registry key construction (`zawra_idb_registry:topOrigin|clientOrigin|dbName`)
//! - Little-endian integer packing/unpacking (`u32`, `u64`)
//! - Storage key prefix and full record/index key builders (`0x01`–`0x07`)
//! - Database metadata (`0x01`), object-store metadata (`0x02`), and index
//!   metadata (`0x04`) wire codecs
//! - Length-prefixed value frame codec (`[len u32le][payload]`)
//! - Scan-prefix KV buffer iterator (`[klen u32le][key][vlen u32le][val]`)
//! - `0x05` secondary index record key suffix parser
//! - Key generator `2^53` progression and update rules
//!
//! All business logic is 100% safe Rust. `unsafe` is strictly confined to
//! thin C-ABI entry points (`Z_IDBCodec_*`) with explicit `// SAFETY:` proofs.

use std::ptr;
use std::slice;

/// Maximum IndexedDB key generator value (`2^53`), matching `Z_IDBStore.cpp`.
pub const MAX_GENERATOR_VALUE: u64 = 0x0020_0000_0000_0000;

/// Storage key tag for database metadata.
pub const KEY_TYPE_DB_META: u8 = 0x01;
/// Storage key tag for object store metadata.
pub const KEY_TYPE_OBJECT_STORE_META: u8 = 0x02;
/// Storage key tag for object store records.
pub const KEY_TYPE_RECORD: u8 = 0x03;
/// Storage key tag for index metadata.
pub const KEY_TYPE_INDEX_META: u8 = 0x04;
/// Storage key tag for secondary index records.
pub const KEY_TYPE_INDEX_RECORD: u8 = 0x05;
/// Storage key tag for object store key generator state.
pub const KEY_TYPE_KEY_GENERATOR: u8 = 0x07;

const REGISTRY_PREFIX: &[u8] = b"zawra_idb_registry:";

/// Zero-copy view of a decoded object store metadata record (`0x02`).
#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct Z_IDBObjectStoreMeta {
    pub os_id: u64,
    pub name_ptr: *const u8,
    pub name_len: usize,
    pub key_path_ptr: *const u8,
    pub key_path_len: usize,
    pub auto_increment: u8,
}

/// Zero-copy view of a decoded index metadata record (`0x04`).
#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct Z_IDBIndexMeta {
    pub index_id: u64,
    pub os_id: u64,
    pub name_ptr: *const u8,
    pub name_len: usize,
    pub key_path_ptr: *const u8,
    pub key_path_len: usize,
    pub unique: u8,
    pub multi_entry: u8,
}

/// Zero-copy view of a single KV entry from a `Z_IDBStore_ScanPrefix_Dynamic` buffer.
#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct Z_IDBScanEntry {
    pub key_ptr: *const u8,
    pub key_len: usize,
    pub val_ptr: *const u8,
    pub val_len: usize,
}

/// Zero-copy view of the suffix of a `0x05` secondary index record key.
#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct Z_IDBIndexKeyParts {
    pub index_id: u64,
    pub index_key_ptr: *const u8,
    pub index_key_len: usize,
    pub primary_key_ptr: *const u8,
    pub primary_key_len: usize,
}

// ---------------------------------------------------------------------------
// Buffer ownership helpers
// ---------------------------------------------------------------------------

fn write_owned_buffer(bytes: Vec<u8>, out_ptr: *mut *mut u8, out_len: *mut usize) -> i32 {
    if out_ptr.is_null() || !out_ptr.is_aligned() || out_len.is_null() || !out_len.is_aligned() {
        return -1;
    }
    let len = bytes.len();
    let ptr = if len == 0 {
        ptr::null_mut()
    } else {
        let boxed: Box<[u8]> = bytes.into_boxed_slice();
        let raw: *mut [u8] = Box::into_raw(boxed);
        raw as *mut u8
    };
    // SAFETY: Caller passed non-null, properly aligned out_ptr and out_len pointers.
    unsafe {
        *out_ptr = ptr;
        *out_len = len;
    }
    0
}

/// Convert a raw FFI byte pointer + length into a borrowed slice, returning `&[]` on null/empty/overflow.
///
/// # Safety
/// If `ptr` is non-null and `0 < len <= isize::MAX`, the caller must guarantee `ptr` is valid
/// for reads of `len` bytes for the entire lifetime `'a`.
#[inline]
unsafe fn input_slice<'a>(ptr: *const u8, len: usize) -> &'a [u8] {
    if ptr.is_null() || len == 0 || len > isize::MAX as usize {
        return &[];
    }
    // SAFETY: Caller guarantees `ptr` is valid for reads of `len` bytes for lifetime `'a`,
    // and we verified `ptr` is non-null and `0 < len <= isize::MAX`.
    unsafe { slice::from_raw_parts(ptr, len) }
}

// ---------------------------------------------------------------------------
// Safe-Rust core primitives
// ---------------------------------------------------------------------------

#[inline]
fn read_u64_le(bytes: &[u8], cursor: &mut usize) -> u64 {
    let Some(end) = cursor.checked_add(8) else {
        return 0;
    };
    if end > bytes.len() {
        return 0;
    }
    let mut arr = [0u8; 8];
    arr.copy_from_slice(&bytes[*cursor..end]);
    *cursor = end;
    u64::from_le_bytes(arr)
}

#[inline]
fn read_u32_le(bytes: &[u8], cursor: &mut usize) -> u32 {
    let Some(end) = cursor.checked_add(4) else {
        return 0;
    };
    if end > bytes.len() {
        return 0;
    }
    let mut arr = [0u8; 4];
    arr.copy_from_slice(&bytes[*cursor..end]);
    *cursor = end;
    u32::from_le_bytes(arr)
}

/// Computes the djb2 hash over `clientOrigin|topOrigin|databaseName`.
/// Exact byte-for-byte match with `Z_IDBStore.cpp::hashIdentifier`.
pub fn hash_identifier(client_origin: &[u8], top_origin: &[u8], db_name: &[u8]) -> u64 {
    let mut hash: u64 = 5381;
    let mut feed = |slice: &[u8]| {
        for &b in slice {
            hash = ((hash << 5).wrapping_add(hash)).wrapping_add(u64::from(b));
        }
    };
    feed(client_origin);
    feed(b"|");
    feed(top_origin);
    feed(b"|");
    feed(db_name);
    hash
}

/// Builds the registry key:
/// `"zawra_idb_registry:" + topOrigin + "|" + clientOrigin + "|" + databaseName`.
/// Exact byte-for-byte match with `Z_IDBStore.cpp::idbRegistryKey`.
pub fn build_registry_key(top_origin: &[u8], client_origin: &[u8], db_name: &[u8]) -> Vec<u8> {
    let mut key = Vec::with_capacity(
        REGISTRY_PREFIX.len() + top_origin.len() + client_origin.len() + db_name.len() + 2,
    );
    key.extend_from_slice(REGISTRY_PREFIX);
    key.extend_from_slice(top_origin);
    key.push(b'|');
    key.extend_from_slice(client_origin);
    key.push(b'|');
    key.extend_from_slice(db_name);
    key
}

/// Builds a 9-byte prefix key `[db_id u64le][key_type u8]`.
pub fn build_prefix_key(db_id: u64, key_type: u8) -> [u8; 9] {
    let mut out = [0u8; 9];
    out[..8].copy_from_slice(&db_id.to_le_bytes());
    out[8] = key_type;
    out
}

/// Builds a 17-byte prefix key `[db_id u64le][key_type u8][os_id u64le]`.
pub fn build_os_prefix_key(db_id: u64, key_type: u8, os_id: u64) -> [u8; 17] {
    let mut out = [0u8; 17];
    out[..8].copy_from_slice(&db_id.to_le_bytes());
    out[8] = key_type;
    out[9..17].copy_from_slice(&os_id.to_le_bytes());
    out
}

/// Builds a 25-byte prefix key `[db_id u64le][key_type u8][os_id u64le][index_id u64le]`.
pub fn build_index_prefix_key(db_id: u64, key_type: u8, os_id: u64, index_id: u64) -> [u8; 25] {
    let mut out = [0u8; 25];
    out[..8].copy_from_slice(&db_id.to_le_bytes());
    out[8] = key_type;
    out[9..17].copy_from_slice(&os_id.to_le_bytes());
    out[17..25].copy_from_slice(&index_id.to_le_bytes());
    out
}

/// Builds a full `0x03` object store record key: `[db_id u64le][0x03][os_id u64le][key_bytes]`.
pub fn build_record_key(db_id: u64, os_id: u64, key_bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(17 + key_bytes.len());
    out.extend_from_slice(&build_os_prefix_key(db_id, KEY_TYPE_RECORD, os_id));
    out.extend_from_slice(key_bytes);
    out
}

/// Builds a full `0x05` secondary index record key:
/// `[db_id u64le][0x05][os_id u64le][index_id u64le][index_key_len u32le][index_key_bytes][primary_key_bytes]`.
pub fn build_index_record_key(
    db_id: u64,
    os_id: u64,
    index_id: u64,
    index_key: &[u8],
    primary_key: &[u8],
) -> Option<Vec<u8>> {
    let ik_len = u32::try_from(index_key.len()).ok()?;
    let mut out = Vec::with_capacity(25 + 4 + index_key.len() + primary_key.len());
    out.extend_from_slice(&build_index_prefix_key(
        db_id,
        KEY_TYPE_INDEX_RECORD,
        os_id,
        index_id,
    ));
    out.extend_from_slice(&ik_len.to_le_bytes());
    out.extend_from_slice(index_key);
    out.extend_from_slice(primary_key);
    Some(out)
}

/// Encodes `0x01` database metadata: `[version u64le][max_index_id u64le][max_os_id u64le]`.
pub fn encode_db_meta(version: u64, max_index_id: u64, max_os_id: u64) -> [u8; 24] {
    let mut out = [0u8; 24];
    out[0..8].copy_from_slice(&version.to_le_bytes());
    out[8..16].copy_from_slice(&max_index_id.to_le_bytes());
    out[16..24].copy_from_slice(&max_os_id.to_le_bytes());
    out
}

/// Decodes `0x01` database metadata. Trailing missing fields default to `0`,
/// matching sequential `readU64` calls in `Z_IDBStore.cpp`.
pub fn decode_db_meta(buf: &[u8]) -> (u64, u64, u64) {
    let mut cur = 0usize;
    let version = read_u64_le(buf, &mut cur);
    let max_index_id = read_u64_le(buf, &mut cur);
    let max_os_id = read_u64_le(buf, &mut cur);
    (version, max_index_id, max_os_id)
}

/// Encodes `0x02` object store metadata:
/// `[os_id u64le][name_len u32le][name][kp_len u32le][key_path][auto_inc u8]`.
pub fn encode_object_store_meta(
    os_id: u64,
    name: &[u8],
    key_path: &[u8],
    auto_increment: bool,
) -> Option<Vec<u8>> {
    let name_len = u32::try_from(name.len()).ok()?;
    let kp_len = u32::try_from(key_path.len()).ok()?;
    let mut out = Vec::with_capacity(8 + 4 + name.len() + 4 + key_path.len() + 1);
    out.extend_from_slice(&os_id.to_le_bytes());
    out.extend_from_slice(&name_len.to_le_bytes());
    out.extend_from_slice(name);
    out.extend_from_slice(&kp_len.to_le_bytes());
    out.extend_from_slice(key_path);
    out.push(u8::from(auto_increment));
    Some(out)
}

/// Decodes `0x02` object store metadata as zero-copy slices into `buf`.
/// Returns `None` if `buf` is truncated or any declared length exceeds `buf.len()`.
pub fn decode_object_store_meta(buf: &[u8]) -> Option<(u64, &[u8], &[u8], bool)> {
    let mut cur = 0usize;
    let os_id_end = cur.checked_add(8)?;
    if os_id_end > buf.len() {
        return None;
    }
    let os_id = read_u64_le(buf, &mut cur);
    let name_len_end = cur.checked_add(4)?;
    if name_len_end > buf.len() {
        return None;
    }
    let name_len = read_u32_le(buf, &mut cur) as usize;
    let name_end = cur.checked_add(name_len)?;
    if name_end > buf.len() {
        return None;
    }
    let name = &buf[cur..name_end];
    cur = name_end;
    let kp_len_end = cur.checked_add(4)?;
    if kp_len_end > buf.len() {
        return None;
    }
    let kp_len = read_u32_le(buf, &mut cur) as usize;
    let kp_end = cur.checked_add(kp_len)?;
    if kp_end > buf.len() {
        return None;
    }
    let key_path = &buf[cur..kp_end];
    cur = kp_end;
    if cur >= buf.len() {
        return None;
    }
    let auto_inc = buf[cur] != 0;
    Some((os_id, name, key_path, auto_inc))
}

/// Encodes `0x04` index metadata:
/// `[index_id u64le][os_id u64le][name_len u32le][name][kp_len u32le][key_path][unique u8][multi_entry u8]`.
pub fn encode_index_meta(
    index_id: u64,
    os_id: u64,
    name: &[u8],
    key_path: &[u8],
    unique: bool,
    multi_entry: bool,
) -> Option<Vec<u8>> {
    let name_len = u32::try_from(name.len()).ok()?;
    let kp_len = u32::try_from(key_path.len()).ok()?;
    let mut out = Vec::with_capacity(8 + 8 + 4 + name.len() + 4 + key_path.len() + 2);
    out.extend_from_slice(&index_id.to_le_bytes());
    out.extend_from_slice(&os_id.to_le_bytes());
    out.extend_from_slice(&name_len.to_le_bytes());
    out.extend_from_slice(name);
    out.extend_from_slice(&kp_len.to_le_bytes());
    out.extend_from_slice(key_path);
    out.push(u8::from(unique));
    out.push(u8::from(multi_entry));
    Some(out)
}

/// Decodes `0x04` index metadata as zero-copy slices into `buf`.
/// Returns `None` if `buf` is truncated or any declared length exceeds `buf.len()`.
pub fn decode_index_meta(buf: &[u8]) -> Option<(u64, u64, &[u8], &[u8], bool, bool)> {
    let mut cur = 0usize;
    let index_id_end = cur.checked_add(8)?;
    if index_id_end > buf.len() {
        return None;
    }
    let index_id = read_u64_le(buf, &mut cur);
    let os_id_end = cur.checked_add(8)?;
    if os_id_end > buf.len() {
        return None;
    }
    let os_id = read_u64_le(buf, &mut cur);
    let name_len_end = cur.checked_add(4)?;
    if name_len_end > buf.len() {
        return None;
    }
    let name_len = read_u32_le(buf, &mut cur) as usize;
    let name_end = cur.checked_add(name_len)?;
    if name_end > buf.len() {
        return None;
    }
    let name = &buf[cur..name_end];
    cur = name_end;
    let kp_len_end = cur.checked_add(4)?;
    if kp_len_end > buf.len() {
        return None;
    }
    let kp_len = read_u32_le(buf, &mut cur) as usize;
    let kp_end = cur.checked_add(kp_len)?;
    if kp_end > buf.len() {
        return None;
    }
    let key_path = &buf[cur..kp_end];
    cur = kp_end;
    if cur.checked_add(2)? > buf.len() {
        return None;
    }
    let unique = buf[cur] != 0;
    let multi_entry = buf[cur + 1] != 0;
    Some((index_id, os_id, name, key_path, unique, multi_entry))
}

/// Encodes a length-prefixed payload frame `[len u32le][payload]`.
pub fn encode_len_prefixed(payload: &[u8]) -> Option<Vec<u8>> {
    let len = u32::try_from(payload.len()).ok()?;
    let mut out = Vec::with_capacity(4 + payload.len());
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(payload);
    Some(out)
}

/// Decodes a length-prefixed payload frame `[len u32le][payload]`.
/// Returns `Some(payload_slice)` if `len > 0` and fully within `buf`, else `None`.
pub fn decode_len_prefixed(buf: &[u8]) -> Option<&[u8]> {
    let mut cur = 0usize;
    let len = read_u32_le(buf, &mut cur) as usize;
    if len == 0 {
        return None;
    }
    let end = cur.checked_add(len)?;
    if end > buf.len() {
        return None;
    }
    Some(&buf[cur..end])
}

/// Reads the next `[klen u32le][key][vlen u32le][val]` entry from a scan buffer.
pub fn next_scan_entry<'a>(
    buf: &'a [u8],
    cursor: &mut usize,
    require_nonzero_val: bool,
) -> Option<(&'a [u8], &'a [u8])> {
    let mut cur = *cursor;
    if cur.checked_add(4)? > buf.len() {
        return None;
    }
    let klen = read_u32_le(buf, &mut cur) as usize;
    if klen == 0 || klen > buf.len().saturating_sub(cur) {
        return None;
    }
    let key = &buf[cur..cur + klen];
    cur += klen;

    if cur.checked_add(4)? > buf.len() {
        return None;
    }
    let vlen = read_u32_le(buf, &mut cur) as usize;
    if (require_nonzero_val && vlen == 0) || vlen > buf.len().saturating_sub(cur) {
        return None;
    }
    let val = &buf[cur..cur + vlen];
    cur += vlen;

    *cursor = cur;
    Some((key, val))
}

/// Parses the suffix of a `0x05` secondary index record key after `prefix_len`.
/// When `has_index_id` is true, expects `[index_id u64le][index_key_len u32le][index_key][primary_key]`.
/// When false, expects `[index_key_len u32le][index_key][primary_key]`.
pub fn parse_index_key_suffix<'a>(
    key: &'a [u8],
    prefix_len: usize,
    has_index_id: bool,
) -> Option<(u64, &'a [u8], &'a [u8])> {
    let header_len = if has_index_id { 12usize } else { 4usize };
    let min_len = prefix_len.checked_add(header_len)?;
    if key.len() <= min_len {
        return None;
    }
    let mut cur = prefix_len;
    let index_id = if has_index_id {
        read_u64_le(key, &mut cur)
    } else {
        0
    };
    let index_key_len = read_u32_le(key, &mut cur) as usize;
    if index_key_len == 0 || index_key_len > key.len().saturating_sub(cur) {
        return None;
    }
    let index_key = &key[cur..cur + index_key_len];
    cur += index_key_len;
    if cur >= key.len() {
        return None;
    }
    let primary_key = &key[cur..];
    Some((index_id, index_key, primary_key))
}

/// Computes the next auto-increment key generator number, enforcing the `2^53` cap.
pub fn next_generator_value(current: u64) -> Option<u64> {
    let next = current.checked_add(1)?;
    if next > MAX_GENERATOR_VALUE {
        return None;
    }
    Some(next)
}

/// Determines whether a candidate key number should advance the key generator.
/// Matches `Z_IDBStore::maybeUpdateKeyGeneratorNumber`.
pub fn maybe_update_generator_value(current: u64, candidate: f64) -> Option<u64> {
    if candidate.is_nan() || candidate <= current as f64 {
        return None;
    }
    let clamped = if candidate >= MAX_GENERATOR_VALUE as f64 {
        MAX_GENERATOR_VALUE
    } else {
        candidate as u64
    };
    Some(clamped.min(MAX_GENERATOR_VALUE))
}

// ---------------------------------------------------------------------------
// C-ABI entrypoints (`Z_IDBCodec_*`)
// ---------------------------------------------------------------------------

/// Frees a buffer previously allocated by a `Z_IDBCodec_*` function.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_FreeBuffer(ptr: *mut u8, len: usize) {
    if ptr.is_null() || len == 0 {
        return;
    }
    // SAFETY: `ptr` and `len` must come from `write_owned_buffer` (a boxed slice of exact length `len`).
    unsafe {
        let slice_ptr = ptr::slice_from_raw_parts_mut(ptr, len);
        let _ = Box::from_raw(slice_ptr);
    }
}

/// Computes the djb2 hash for `(clientOrigin, topOrigin, databaseName)`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_HashIdentifier(
    client_origin: *const u8,
    client_len: usize,
    top_origin: *const u8,
    top_len: usize,
    db_name: *const u8,
    db_len: usize,
) -> u64 {
    // SAFETY: Caller provides valid buffers for reads for the respective lengths (or null with len 0).
    let client = unsafe { input_slice(client_origin, client_len) };
    // SAFETY: Caller provides valid buffer for reads for top_len bytes (or null with len 0).
    let top = unsafe { input_slice(top_origin, top_len) };
    // SAFETY: Caller provides valid buffer for reads for db_len bytes (or null with len 0).
    let name = unsafe { input_slice(db_name, db_len) };
    hash_identifier(client, top, name)
}

/// Builds the `"zawra_idb_registry:<top>|<client>|<db>"` key into an owned buffer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_BuildRegistryKey(
    top_origin: *const u8,
    top_len: usize,
    client_origin: *const u8,
    client_len: usize,
    db_name: *const u8,
    db_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: Caller provides valid buffer for top_origin/top_len (or null with len 0).
    let top = unsafe { input_slice(top_origin, top_len) };
    // SAFETY: Caller provides valid buffer for client_origin/client_len (or null with len 0).
    let client = unsafe { input_slice(client_origin, client_len) };
    // SAFETY: Caller provides valid buffer for db_name/db_len (or null with len 0).
    let name = unsafe { input_slice(db_name, db_len) };
    write_owned_buffer(build_registry_key(top, client, name), out_ptr, out_len)
}

/// Writes a 9-byte prefix key `[db_id u64le][key_type u8]` into `out_buf` (`out_cap >= 9`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_BuildPrefixKey(
    db_id: u64,
    key_type: u8,
    out_buf: *mut u8,
    out_cap: usize,
) -> usize {
    if out_buf.is_null() || out_cap < 9 {
        return 0;
    }
    let key = build_prefix_key(db_id, key_type);
    // SAFETY: Caller guarantees `out_buf` is writable for at least `out_cap >= 9` bytes.
    unsafe {
        ptr::copy_nonoverlapping(key.as_ptr(), out_buf, key.len());
    }
    key.len()
}

/// Writes a 17-byte prefix key `[db_id u64le][key_type u8][os_id u64le]` into `out_buf` (`out_cap >= 17`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_BuildOSPrefixKey(
    db_id: u64,
    key_type: u8,
    os_id: u64,
    out_buf: *mut u8,
    out_cap: usize,
) -> usize {
    if out_buf.is_null() || out_cap < 17 {
        return 0;
    }
    let key = build_os_prefix_key(db_id, key_type, os_id);
    // SAFETY: Caller guarantees `out_buf` is writable for at least `out_cap >= 17` bytes.
    unsafe {
        ptr::copy_nonoverlapping(key.as_ptr(), out_buf, key.len());
    }
    key.len()
}

/// Writes a 25-byte prefix key `[db_id u64le][key_type u8][os_id u64le][index_id u64le]` into `out_buf` (`out_cap >= 25`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_BuildIndexPrefixKey(
    db_id: u64,
    key_type: u8,
    os_id: u64,
    index_id: u64,
    out_buf: *mut u8,
    out_cap: usize,
) -> usize {
    if out_buf.is_null() || out_cap < 25 {
        return 0;
    }
    let key = build_index_prefix_key(db_id, key_type, os_id, index_id);
    // SAFETY: Caller guarantees `out_buf` is writable for at least `out_cap >= 25` bytes.
    unsafe {
        ptr::copy_nonoverlapping(key.as_ptr(), out_buf, key.len());
    }
    key.len()
}

/// Builds a full `0x03` object store record key into an owned buffer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_BuildRecordKey(
    db_id: u64,
    os_id: u64,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: Caller provides valid buffer for key_ptr/key_len (or null with len 0).
    let key_bytes = unsafe { input_slice(key_ptr, key_len) };
    write_owned_buffer(build_record_key(db_id, os_id, key_bytes), out_ptr, out_len)
}

/// Builds a full `0x05` secondary index record key into an owned buffer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_BuildIndexRecordKey(
    db_id: u64,
    os_id: u64,
    index_id: u64,
    index_key_ptr: *const u8,
    index_key_len: usize,
    primary_key_ptr: *const u8,
    primary_key_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: Caller provides valid buffer for index_key_ptr/index_key_len.
    let ik = unsafe { input_slice(index_key_ptr, index_key_len) };
    // SAFETY: Caller provides valid buffer for primary_key_ptr/primary_key_len.
    let pk = unsafe { input_slice(primary_key_ptr, primary_key_len) };
    match build_index_record_key(db_id, os_id, index_id, ik, pk) {
        Some(buf) => write_owned_buffer(buf, out_ptr, out_len),
        None => -1,
    }
}

/// Encodes `u64` as 8 little-endian bytes into `out_buf` (`out_cap >= 8`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_WriteU64LE(val: u64, out_buf: *mut u8, out_cap: usize) -> usize {
    if out_buf.is_null() || out_cap < 8 {
        return 0;
    }
    let bytes = val.to_le_bytes();
    // SAFETY: Caller guarantees `out_buf` is writable for at least `out_cap >= 8` bytes.
    unsafe {
        ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf, 8);
    }
    8
}

/// Encodes `u32` as 4 little-endian bytes into `out_buf` (`out_cap >= 4`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_WriteU32LE(val: u32, out_buf: *mut u8, out_cap: usize) -> usize {
    if out_buf.is_null() || out_cap < 4 {
        return 0;
    }
    let bytes = val.to_le_bytes();
    // SAFETY: Caller guarantees `out_buf` is writable for at least `out_cap >= 4` bytes.
    unsafe {
        ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf, 4);
    }
    4
}

/// Decodes a little-endian `u64` from `buf` at `*cursor`, advancing `*cursor` by 8 on success.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_ReadU64LE(
    buf: *const u8,
    buf_len: usize,
    cursor: *mut usize,
) -> u64 {
    if cursor.is_null() || !cursor.is_aligned() {
        return 0;
    }
    // SAFETY: Caller provides valid buffer for buf/buf_len.
    let bytes = unsafe { input_slice(buf, buf_len) };
    // SAFETY: Caller provides non-null aligned writable cursor pointer.
    unsafe { read_u64_le(bytes, &mut *cursor) }
}

/// Decodes a little-endian `u32` from `buf` at `*cursor`, advancing `*cursor` by 4 on success.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_ReadU32LE(
    buf: *const u8,
    buf_len: usize,
    cursor: *mut usize,
) -> u32 {
    if cursor.is_null() || !cursor.is_aligned() {
        return 0;
    }
    // SAFETY: Caller provides valid buffer for buf/buf_len.
    let bytes = unsafe { input_slice(buf, buf_len) };
    // SAFETY: Caller provides non-null aligned writable cursor pointer.
    unsafe { read_u32_le(bytes, &mut *cursor) }
}

/// Encodes `0x01` database metadata into `out_buf` (`out_cap >= 24`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_EncodeDatabaseMeta(
    version: u64,
    max_index_id: u64,
    max_os_id: u64,
    out_buf: *mut u8,
    out_cap: usize,
) -> usize {
    if out_buf.is_null() || out_cap < 24 {
        return 0;
    }
    let meta = encode_db_meta(version, max_index_id, max_os_id);
    // SAFETY: Caller guarantees `out_buf` is writable for at least `out_cap >= 24` bytes.
    unsafe {
        ptr::copy_nonoverlapping(meta.as_ptr(), out_buf, meta.len());
    }
    meta.len()
}

/// Decodes `0x01` database metadata into output pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_DecodeDatabaseMeta(
    buf: *const u8,
    buf_len: usize,
    out_version: *mut u64,
    out_max_index_id: *mut u64,
    out_max_os_id: *mut u64,
) -> i32 {
    if out_version.is_null()
        || !out_version.is_aligned()
        || out_max_index_id.is_null()
        || !out_max_index_id.is_aligned()
        || out_max_os_id.is_null()
        || !out_max_os_id.is_aligned()
    {
        return -1;
    }
    // SAFETY: Caller provides valid buffer for buf/buf_len.
    let bytes = unsafe { input_slice(buf, buf_len) };
    let (version, max_index_id, max_os_id) = decode_db_meta(bytes);
    // SAFETY: All three output pointers were verified non-null and aligned above.
    unsafe {
        *out_version = version;
        *out_max_index_id = max_index_id;
        *out_max_os_id = max_os_id;
    }
    0
}

/// Encodes `0x02` object store metadata into an owned buffer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_EncodeObjectStoreMeta(
    os_id: u64,
    name_ptr: *const u8,
    name_len: usize,
    key_path_ptr: *const u8,
    key_path_len: usize,
    auto_increment: u8,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: Caller provides valid buffer for name_ptr/name_len.
    let name = unsafe { input_slice(name_ptr, name_len) };
    // SAFETY: Caller provides valid buffer for key_path_ptr/key_path_len.
    let kp = unsafe { input_slice(key_path_ptr, key_path_len) };
    match encode_object_store_meta(os_id, name, kp, auto_increment != 0) {
        Some(buf) => write_owned_buffer(buf, out_ptr, out_len),
        None => -1,
    }
}

/// Decodes `0x02` object store metadata as zero-copy slices into `buf`.
/// Returns `0` on success, `-1` on invalid arguments or truncated input.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_DecodeObjectStoreMeta(
    buf: *const u8,
    buf_len: usize,
    out_meta: *mut Z_IDBObjectStoreMeta,
) -> i32 {
    if out_meta.is_null() || !out_meta.is_aligned() {
        return -1;
    }
    // SAFETY: Caller provides valid buffer for buf/buf_len.
    let bytes = unsafe { input_slice(buf, buf_len) };
    let Some((os_id, name, kp, auto_inc)) = decode_object_store_meta(bytes) else {
        return -1;
    };
    // SAFETY: `out_meta` was verified non-null and aligned above.
    unsafe {
        *out_meta = Z_IDBObjectStoreMeta {
            os_id,
            name_ptr: if name.is_empty() { ptr::null() } else { name.as_ptr() },
            name_len: name.len(),
            key_path_ptr: if kp.is_empty() { ptr::null() } else { kp.as_ptr() },
            key_path_len: kp.len(),
            auto_increment: u8::from(auto_inc),
        };
    }
    0
}

/// Encodes `0x04` index metadata into an owned buffer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_EncodeIndexMeta(
    index_id: u64,
    os_id: u64,
    name_ptr: *const u8,
    name_len: usize,
    key_path_ptr: *const u8,
    key_path_len: usize,
    unique: u8,
    multi_entry: u8,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: Caller provides valid buffer for name_ptr/name_len.
    let name = unsafe { input_slice(name_ptr, name_len) };
    // SAFETY: Caller provides valid buffer for key_path_ptr/key_path_len.
    let kp = unsafe { input_slice(key_path_ptr, key_path_len) };
    match encode_index_meta(index_id, os_id, name, kp, unique != 0, multi_entry != 0) {
        Some(buf) => write_owned_buffer(buf, out_ptr, out_len),
        None => -1,
    }
}

/// Decodes `0x04` index metadata as zero-copy slices into `buf`.
/// Returns `0` on success, `-1` on invalid arguments or truncated input.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_DecodeIndexMeta(
    buf: *const u8,
    buf_len: usize,
    out_meta: *mut Z_IDBIndexMeta,
) -> i32 {
    if out_meta.is_null() || !out_meta.is_aligned() {
        return -1;
    }
    // SAFETY: Caller provides valid buffer for buf/buf_len.
    let bytes = unsafe { input_slice(buf, buf_len) };
    let Some((index_id, os_id, name, kp, unique, multi_entry)) = decode_index_meta(bytes) else {
        return -1;
    };
    // SAFETY: `out_meta` was verified non-null and aligned above.
    unsafe {
        *out_meta = Z_IDBIndexMeta {
            index_id,
            os_id,
            name_ptr: if name.is_empty() { ptr::null() } else { name.as_ptr() },
            name_len: name.len(),
            key_path_ptr: if kp.is_empty() { ptr::null() } else { kp.as_ptr() },
            key_path_len: kp.len(),
            unique: u8::from(unique),
            multi_entry: u8::from(multi_entry),
        };
    }
    0
}

/// Encodes `[len u32le][payload]` into an owned buffer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_EncodeLenPrefixed(
    data_ptr: *const u8,
    data_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: Caller provides valid buffer for data_ptr/data_len (or null with len 0).
    let payload = unsafe { input_slice(data_ptr, data_len) };
    match encode_len_prefixed(payload) {
        Some(buf) => write_owned_buffer(buf, out_ptr, out_len),
        None => -1,
    }
}

/// Decodes `[len u32le][payload]` as a zero-copy slice into `buf`.
/// Returns `1` if a non-empty payload was decoded, `0` otherwise.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_DecodeLenPrefixed(
    buf: *const u8,
    buf_len: usize,
    out_data_ptr: *mut *const u8,
    out_data_len: *mut usize,
) -> i32 {
    if out_data_ptr.is_null()
        || !out_data_ptr.is_aligned()
        || out_data_len.is_null()
        || !out_data_len.is_aligned()
    {
        return 0;
    }
    // SAFETY: Caller provides valid buffer for buf/buf_len.
    let bytes = unsafe { input_slice(buf, buf_len) };
    match decode_len_prefixed(bytes) {
        Some(payload) => {
            // SAFETY: Output pointers were verified non-null and aligned above.
            unsafe {
                *out_data_ptr = payload.as_ptr();
                *out_data_len = payload.len();
            }
            1
        }
        None => {
            // SAFETY: Output pointers were verified non-null and aligned above.
            unsafe {
                *out_data_ptr = ptr::null();
                *out_data_len = 0;
            }
            0
        }
    }
}

/// Advances `*cursor` over the next `[klen u32le][key][vlen u32le][val]` entry in a scan buffer.
/// Returns `1` if an entry was decoded, `0` on end-of-buffer or truncation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_NextScanEntry(
    buf: *const u8,
    buf_len: usize,
    cursor: *mut usize,
    require_nonzero_val: u8,
    out_entry: *mut Z_IDBScanEntry,
) -> i32 {
    if cursor.is_null() || !cursor.is_aligned() || out_entry.is_null() || !out_entry.is_aligned() {
        return 0;
    }
    // SAFETY: Caller provides valid buffer for buf/buf_len.
    let bytes = unsafe { input_slice(buf, buf_len) };
    // SAFETY: `cursor` and `out_entry` were verified non-null and aligned above.
    let result = unsafe { next_scan_entry(bytes, &mut *cursor, require_nonzero_val != 0) };
    match result {
        Some((k, v)) => {
            // SAFETY: `out_entry` was verified non-null and aligned above.
            unsafe {
                *out_entry = Z_IDBScanEntry {
                    key_ptr: k.as_ptr(),
                    key_len: k.len(),
                    val_ptr: if v.is_empty() { ptr::null() } else { v.as_ptr() },
                    val_len: v.len(),
                };
            }
            1
        }
        None => 0,
    }
}

/// Parses a `0x05` secondary index record key suffix as zero-copy slices into `key`.
/// Returns `1` if valid, `0` otherwise.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_ParseIndexKeySuffix(
    key: *const u8,
    key_len: usize,
    prefix_len: usize,
    has_index_id: u8,
    out_parts: *mut Z_IDBIndexKeyParts,
) -> i32 {
    if out_parts.is_null() || !out_parts.is_aligned() {
        return 0;
    }
    // SAFETY: Caller provides valid buffer for key/key_len.
    let bytes = unsafe { input_slice(key, key_len) };
    match parse_index_key_suffix(bytes, prefix_len, has_index_id != 0) {
        Some((index_id, ik, pk)) => {
            // SAFETY: `out_parts` was verified non-null and aligned above.
            unsafe {
                *out_parts = Z_IDBIndexKeyParts {
                    index_id,
                    index_key_ptr: ik.as_ptr(),
                    index_key_len: ik.len(),
                    primary_key_ptr: pk.as_ptr(),
                    primary_key_len: pk.len(),
                };
            }
            1
        }
        None => 0,
    }
}

/// Computes the next auto-increment generator value. Returns `0` on success, `-1` on `> 2^53`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_NextGeneratorValue(current: u64, out_next: *mut u64) -> i32 {
    if out_next.is_null() || !out_next.is_aligned() {
        return -1;
    }
    match next_generator_value(current) {
        Some(next) => {
            // SAFETY: `out_next` was verified non-null and aligned above.
            unsafe {
                *out_next = next;
            }
            0
        }
        None => -1,
    }
}

/// Evaluates `maybeUpdateKeyGeneratorNumber`. Returns `1` if generator should update, `0` otherwise.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_IDBCodec_MaybeUpdateGeneratorValue(
    current: u64,
    candidate: f64,
    out_new: *mut u64,
) -> i32 {
    if out_new.is_null() || !out_new.is_aligned() {
        return 0;
    }
    match maybe_update_generator_value(current, candidate) {
        Some(new_val) => {
            // SAFETY: `out_new` was verified non-null and aligned above.
            unsafe {
                *out_new = new_val;
            }
            1
        }
        None => 0,
    }
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn reference_djb2(s: &[u8]) -> u64 {
        let mut hash: u64 = 5381;
        for &b in s {
            hash = ((hash << 5).wrapping_add(hash)).wrapping_add(u64::from(b));
        }
        hash
    }

    #[test]
    fn test_hash_identifier_matches_cpp_djb2() {
        let client = b"https_example.com_0";
        let top = b"https_top.com_0";
        let db = b"mydb";
        let mut combined = Vec::new();
        combined.extend_from_slice(client);
        combined.push(b'|');
        combined.extend_from_slice(top);
        combined.push(b'|');
        combined.extend_from_slice(db);
        assert_eq!(hash_identifier(client, top, db), reference_djb2(&combined));
        // Order matters: swapping client and top changes the hash.
        assert_ne!(hash_identifier(client, top, db), hash_identifier(top, client, db));
    }

    #[test]
    fn test_registry_key_order_top_before_client() {
        let key = build_registry_key(b"top_origin", b"client_origin", b"test_db");
        assert_eq!(key, b"zawra_idb_registry:top_origin|client_origin|test_db");
    }

    #[test]
    fn test_prefix_key_layouts() {
        let db_id: u64 = 0x0102_0304_0506_0708;
        let os_id: u64 = 0x1112_1314_1516_1718;
        let idx_id: u64 = 0x2122_2324_2526_2728;

        let p = build_prefix_key(db_id, 0x01);
        assert_eq!(&p[0..8], &db_id.to_le_bytes());
        assert_eq!(p[8], 0x01);

        let pos = build_os_prefix_key(db_id, 0x03, os_id);
        assert_eq!(&pos[0..8], &db_id.to_le_bytes());
        assert_eq!(pos[8], 0x03);
        assert_eq!(&pos[9..17], &os_id.to_le_bytes());

        let pidx = build_index_prefix_key(db_id, 0x05, os_id, idx_id);
        assert_eq!(&pidx[0..8], &db_id.to_le_bytes());
        assert_eq!(pidx[8], 0x05);
        assert_eq!(&pidx[9..17], &os_id.to_le_bytes());
        assert_eq!(&pidx[17..25], &idx_id.to_le_bytes());
    }

    #[test]
    fn test_record_and_index_record_key_builders() {
        let db_id = 42u64;
        let os_id = 7u64;
        let idx_id = 3u64;
        let rk = build_record_key(db_id, os_id, b"pk123");
        assert_eq!(rk.len(), 17 + 5);
        assert_eq!(rk[8], KEY_TYPE_RECORD);
        assert_eq!(&rk[17..], b"pk123");

        let irk = build_index_record_key(db_id, os_id, idx_id, b"ik", b"pk123").unwrap();
        assert_eq!(irk.len(), 25 + 4 + 2 + 5);
        assert_eq!(irk[8], KEY_TYPE_INDEX_RECORD);
        assert_eq!(&irk[25..29], &2u32.to_le_bytes());
        assert_eq!(&irk[29..31], b"ik");
        assert_eq!(&irk[31..], b"pk123");

        let (parsed_idx, parsed_ik, parsed_pk) =
            parse_index_key_suffix(&irk, 17, true).unwrap();
        assert_eq!(parsed_idx, idx_id);
        assert_eq!(parsed_ik, b"ik");
        assert_eq!(parsed_pk, b"pk123");

        let (parsed_idx2, parsed_ik2, parsed_pk2) =
            parse_index_key_suffix(&irk, 25, false).unwrap();
        assert_eq!(parsed_idx2, 0);
        assert_eq!(parsed_ik2, b"ik");
        assert_eq!(parsed_pk2, b"pk123");
    }

    #[test]
    fn test_db_meta_roundtrip_and_truncated() {
        let enc = encode_db_meta(5, 11, 23);
        assert_eq!(decode_db_meta(&enc), (5, 11, 23));
        // Truncated buffer defaults missing trailing fields to 0.
        assert_eq!(decode_db_meta(&enc[..16]), (5, 11, 0));
        assert_eq!(decode_db_meta(&enc[..8]), (5, 0, 0));
        assert_eq!(decode_db_meta(&[]), (0, 0, 0));
    }

    #[test]
    fn test_object_store_meta_roundtrip_and_empty_keypath() {
        let enc = encode_object_store_meta(9, b"users", b"kp_bytes", true).unwrap();
        assert_eq!(
            decode_object_store_meta(&enc),
            Some((9, b"users".as_slice(), b"kp_bytes".as_slice(), true))
        );

        let enc_no_kp = encode_object_store_meta(10, b"logs", b"", false).unwrap();
        assert_eq!(
            decode_object_store_meta(&enc_no_kp),
            Some((10, b"logs".as_slice(), b"".as_slice(), false))
        );
    }

    #[test]
    fn test_index_meta_roundtrip() {
        let enc = encode_index_meta(4, 2, b"by_email", b"kp_email", true, false).unwrap();
        assert_eq!(
            decode_index_meta(&enc),
            Some((4, 2, b"by_email".as_slice(), b"kp_email".as_slice(), true, false))
        );

        let enc2 = encode_index_meta(5, 2, b"tags", b"", false, true).unwrap();
        assert_eq!(
            decode_index_meta(&enc2),
            Some((5, 2, b"tags".as_slice(), b"".as_slice(), false, true))
        );
    }

    #[test]
    fn test_truncated_metadata_and_empty_buffer_free() {
        let os_enc = encode_object_store_meta(9, b"users", b"kp_bytes", true).unwrap();
        for len in 0..os_enc.len() {
            assert_eq!(decode_object_store_meta(&os_enc[..len]), None);
        }
        let mut os_meta = Z_IDBObjectStoreMeta {
            os_id: 0,
            name_ptr: ptr::null(),
            name_len: 0,
            key_path_ptr: ptr::null(),
            key_path_len: 0,
            auto_increment: 0,
        };
        // SAFETY: Valid stack buffers and output struct pointer.
        assert_eq!(unsafe { Z_IDBCodec_DecodeObjectStoreMeta(os_enc.as_ptr(), 4, &mut os_meta) }, -1);

        let idx_enc = encode_index_meta(4, 2, b"by_email", b"kp_email", true, false).unwrap();
        for len in 0..idx_enc.len() {
            assert_eq!(decode_index_meta(&idx_enc[..len]), None);
        }
        let mut idx_meta = Z_IDBIndexMeta {
            index_id: 0,
            os_id: 0,
            name_ptr: ptr::null(),
            name_len: 0,
            key_path_ptr: ptr::null(),
            key_path_len: 0,
            unique: 0,
            multi_entry: 0,
        };
        // SAFETY: Valid stack buffers and output struct pointer.
        assert_eq!(unsafe { Z_IDBCodec_DecodeIndexMeta(idx_enc.as_ptr(), 12, &mut idx_meta) }, -1);

        // Empty Vec produces (null, 0) and FreeBuffer(null, 0) / FreeBuffer(non_null, 0) are safe no-ops.
        let mut out_ptr: *mut u8 = std::ptr::dangling_mut::<u8>();
        let mut out_len: usize = 99;
        assert_eq!(write_owned_buffer(Vec::new(), &mut out_ptr, &mut out_len), 0);
        assert!(out_ptr.is_null());
        assert_eq!(out_len, 0);
        // SAFETY: Explicitly guarded no-ops.
        unsafe {
            Z_IDBCodec_FreeBuffer(ptr::null_mut(), 0);
            Z_IDBCodec_FreeBuffer(std::ptr::dangling_mut::<u8>(), 0);
        }
    }

    #[test]
    fn test_len_prefixed_codec() {
        let enc = encode_len_prefixed(b"hello").unwrap();
        assert_eq!(enc.len(), 9);
        assert_eq!(decode_len_prefixed(&enc), Some(b"hello".as_slice()));

        let empty = encode_len_prefixed(b"").unwrap();
        assert_eq!(empty, 0u32.to_le_bytes());
        assert_eq!(decode_len_prefixed(&empty), None);

        // Truncated payload returns None.
        let mut trunc = encode_len_prefixed(b"abcdef").unwrap();
        trunc.pop();
        assert_eq!(decode_len_prefixed(&trunc), None);
    }

    #[test]
    fn test_next_scan_entry_nonzero_and_empty_val() {
        let mut buf = Vec::new();
        buf.extend_from_slice(&2u32.to_le_bytes());
        buf.extend_from_slice(b"k1");
        buf.extend_from_slice(&3u32.to_le_bytes());
        buf.extend_from_slice(b"v11");
        buf.extend_from_slice(&2u32.to_le_bytes());
        buf.extend_from_slice(b"k2");
        buf.extend_from_slice(&0u32.to_le_bytes());

        let mut cur = 0usize;
        assert_eq!(
            next_scan_entry(&buf, &mut cur, false),
            Some((b"k1".as_slice(), b"v11".as_slice()))
        );
        assert_eq!(
            next_scan_entry(&buf, &mut cur, false),
            Some((b"k2".as_slice(), b"".as_slice()))
        );
        assert_eq!(next_scan_entry(&buf, &mut cur, false), None);

        // With require_nonzero_val = true, k2 is rejected.
        let mut cur2 = 0usize;
        assert!(next_scan_entry(&buf, &mut cur2, true).is_some());
        assert!(next_scan_entry(&buf, &mut cur2, true).is_none());
    }

    #[test]
    fn test_next_scan_entry_rejects_truncation_and_zero_key() {
        let mut zero_key = Vec::new();
        zero_key.extend_from_slice(&0u32.to_le_bytes());
        zero_key.extend_from_slice(&0u32.to_le_bytes());
        let mut cur = 0usize;
        assert_eq!(next_scan_entry(&zero_key, &mut cur, false), None);

        let trunc = [5u8, 0, 0, 0, b'a', b'b'];
        let mut cur2 = 0usize;
        assert_eq!(next_scan_entry(&trunc, &mut cur2, false), None);
    }

    #[test]
    fn test_generator_helpers() {
        assert_eq!(next_generator_value(0), Some(1));
        assert_eq!(next_generator_value(MAX_GENERATOR_VALUE - 1), Some(MAX_GENERATOR_VALUE));
        assert_eq!(next_generator_value(MAX_GENERATOR_VALUE), None);

        assert_eq!(maybe_update_generator_value(5, 5.0), None);
        assert_eq!(maybe_update_generator_value(5, 4.9), None);
        assert_eq!(maybe_update_generator_value(5, f64::NAN), None);
        assert_eq!(maybe_update_generator_value(5, 10.7), Some(10));
        assert_eq!(
            maybe_update_generator_value(5, (MAX_GENERATOR_VALUE as f64) * 2.0),
            Some(MAX_GENERATOR_VALUE)
        );
    }

    #[test]
    fn test_c_abi_roundtrip_and_free() {
        let mut out_ptr: *mut u8 = ptr::null_mut();
        let mut out_len: usize = 0;

        // SAFETY: Passing valid stack slices and non-null output pointers.
        let rc = unsafe {
            Z_IDBCodec_BuildRegistryKey(
                b"top".as_ptr(),
                3,
                b"cli".as_ptr(),
                3,
                b"db".as_ptr(),
                2,
                &mut out_ptr,
                &mut out_len,
            )
        };
        assert_eq!(rc, 0);
        // SAFETY: Returned buffer is valid for `out_len` bytes until freed.
        let slice = unsafe { slice::from_raw_parts(out_ptr, out_len) };
        assert_eq!(slice, b"zawra_idb_registry:top|cli|db");
        // SAFETY: Buffer came from `Z_IDBCodec_BuildRegistryKey`.
        unsafe {
            Z_IDBCodec_FreeBuffer(out_ptr, out_len);
        }

        // Object store metadata round-trip through C ABI.
        let mut os_ptr: *mut u8 = ptr::null_mut();
        let mut os_len: usize = 0;
        // SAFETY: Valid input buffers and output pointers.
        let rc_os = unsafe {
            Z_IDBCodec_EncodeObjectStoreMeta(
                77,
                b"items".as_ptr(),
                5,
                b"kp".as_ptr(),
                2,
                1,
                &mut os_ptr,
                &mut os_len,
            )
        };
        assert_eq!(rc_os, 0);
        let mut decoded = Z_IDBObjectStoreMeta {
            os_id: 0,
            name_ptr: ptr::null(),
            name_len: 0,
            key_path_ptr: ptr::null(),
            key_path_len: 0,
            auto_increment: 0,
        };
        // SAFETY: `os_ptr`/`os_len` are valid and `decoded` is non-null.
        let rc_dec = unsafe { Z_IDBCodec_DecodeObjectStoreMeta(os_ptr, os_len, &mut decoded) };
        assert_eq!(rc_dec, 0);
        assert_eq!(decoded.os_id, 77);
        assert_eq!(decoded.auto_increment, 1);
        // SAFETY: Slices point into `os_ptr` which is still live.
        unsafe {
            assert_eq!(slice::from_raw_parts(decoded.name_ptr, decoded.name_len), b"items");
            assert_eq!(slice::from_raw_parts(decoded.key_path_ptr, decoded.key_path_len), b"kp");
            Z_IDBCodec_FreeBuffer(os_ptr, os_len);
        }
    }

    #[test]
    fn test_c_abi_index_meta_and_u64_u32_helpers() {
        let mut buf = [0u8; 24];
        // SAFETY: buf is writable for 24 bytes.
        unsafe {
            assert_eq!(Z_IDBCodec_WriteU64LE(0x1234_5678_9abc_def0, buf.as_mut_ptr(), 8), 8);
            assert_eq!(Z_IDBCodec_WriteU32LE(0xdead_beef, buf.as_mut_ptr().add(8), 4), 4);
            let mut cur = 0usize;
            assert_eq!(Z_IDBCodec_ReadU64LE(buf.as_ptr(), 12, &mut cur), 0x1234_5678_9abc_def0);
            assert_eq!(Z_IDBCodec_ReadU32LE(buf.as_ptr(), 12, &mut cur), 0xdead_beef);
            assert_eq!(cur, 12);

            let mut out_ptr: *mut u8 = ptr::null_mut();
            let mut out_len: usize = 0;
            assert_eq!(
                Z_IDBCodec_EncodeIndexMeta(
                    3,
                    9,
                    b"idx".as_ptr(),
                    3,
                    ptr::null(),
                    0,
                    1,
                    1,
                    &mut out_ptr,
                    &mut out_len,
                ),
                0
            );
            let mut imeta = Z_IDBIndexMeta {
                index_id: 0,
                os_id: 0,
                name_ptr: ptr::null(),
                name_len: 0,
                key_path_ptr: ptr::null(),
                key_path_len: 0,
                unique: 0,
                multi_entry: 0,
            };
            assert_eq!(Z_IDBCodec_DecodeIndexMeta(out_ptr, out_len, &mut imeta), 0);
            assert_eq!(imeta.index_id, 3);
            assert_eq!(imeta.os_id, 9);
            assert_eq!(imeta.unique, 1);
            assert_eq!(imeta.multi_entry, 1);
            assert_eq!(imeta.key_path_len, 0);
            assert!(imeta.key_path_ptr.is_null());
            Z_IDBCodec_FreeBuffer(out_ptr, out_len);
        }
    }
}
