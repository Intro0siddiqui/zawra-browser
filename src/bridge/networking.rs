//! Zawra WPE Networking Bypass — Networking Glue
//!
//! This module replaces WPE's built-in networking stack with `z-net`
//! (lean-net) via direct C-ABI entry points backed by `OwnedBodyRing`
//! shared-memory ring buffers.

use std::ffi::{CStr, CString, c_char, c_void};
use std::ptr::null_mut;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicI64, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread;

use lean_net::{
    BodyRingDescriptor, ConnectionHandle, NetEngineHandle, NetError, net_body_ring_register,
    net_body_ring_unregister, net_close, net_conn_bind_body_ring, net_connect, net_engine_create, net_poll, net_write,
};

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Thread-safe wrapper for the raw *mut c_void engine handle
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Newtype wrapper so `*mut c_void` can live in a `static OnceLock`.
///
/// # Safety
/// We guarantee single-writer (via OnceLock) and that the pointer is only
/// dereferenced while the engine is alive.
struct SendSyncEngineHandle(NetEngineHandle);

// SAFETY: We uphold the invariant that the handle is only mutated from the
// dedicated poll thread, and all Rust callers hold a shared reference to the
// OnceLock which prevents concurrent destruction.
unsafe impl Send for SendSyncEngineHandle {}
unsafe impl Sync for SendSyncEngineHandle {}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Global singleton — one NetEngine shared across the whole browser process
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

static GLOBAL_NET_ENGINE: OnceLock<SendSyncEngineHandle> = OnceLock::new();
static NET_ENGINE_STARTED: AtomicBool = AtomicBool::new(false);
static NET_POLL_THREAD_STARTED: AtomicBool = AtomicBool::new(false);
static NET_POLL_STATE: (Mutex<(usize, bool)>, Condvar) = (Mutex::new((0, true)), Condvar::new());
static NET_POLL_THREAD_HANDLE: Mutex<Option<thread::JoinHandle<()>>> = Mutex::new(None);

fn on_net_channel_connected() {
    let (lock, cvar) = &NET_POLL_STATE;
    if let Ok(mut state) = lock.lock() {
        state.0 = state.0.saturating_add(1);
        state.1 = true;
        cvar.notify_one();
    }
    ensure_net_poll_thread();
}

fn on_net_channel_closed() {
    let (lock, cvar) = &NET_POLL_STATE;
    if let Ok(mut state) = lock.lock() {
        state.0 = state.0.saturating_sub(1);
        cvar.notify_one();
    }
}

fn ensure_net_poll_thread() {
    if NET_POLL_THREAD_STARTED.swap(true, Ordering::SeqCst) {
        return;
    }
    {
        let (lock, _) = &NET_POLL_STATE;
        if let Ok(mut state) = lock.lock() {
            state.1 = true;
        }
    }
    // Background thread: poll the engine only while at least one connection is active.
    let spawn_res = thread::Builder::new()
        .name("zawra-net-poll".into())
        .spawn(move || {
            let (lock, cvar) = &NET_POLL_STATE;
            loop {
                let active_conns = {
                    let mut state = match lock.lock() {
                        Ok(g) => g,
                        Err(poisoned) => {
                            eprintln!("[ZAWRA-NET] poll state mutex poisoned; exiting zawra-net-poll");
                            let _ = poisoned.into_inner();
                            break;
                        }
                    };
                    while state.1 && state.0 == 0 {
                        state = match cvar.wait(state) {
                            Ok(g) => g,
                            Err(_) => {
                                eprintln!("[ZAWRA-NET] poll state condvar wait failed; exiting zawra-net-poll");
                                return;
                            }
                        };
                    }
                    if !state.1 {
                        break;
                    }
                    state.0
                };
                if active_conns == 0 {
                    continue;
                }
                if let Some(wrapper) = GLOBAL_NET_ENGINE.get() {
                    let rc = net_poll(wrapper.0, 10);
                    if rc == 0 || rc == -2 {
                        continue;
                    }
                    if rc < 0 {
                        eprintln!("[ZAWRA-NET] fatal net_poll error rc={}; stopping zawra-net-poll loop", rc);
                        if let Ok(mut state) = lock.lock() {
                            state.1 = false;
                            cvar.notify_all();
                        }
                        break;
                    }
                } else {
                    eprintln!("[ZAWRA-NET] global engine unavailable while active_conns={}; exiting poll loop", active_conns);
                    break;
                }
            }
        });
    match spawn_res {
        Ok(handle) => {
            if let Ok(mut lock) = NET_POLL_THREAD_HANDLE.lock() {
                *lock = Some(handle);
            }
        }
        Err(e) => {
            eprintln!("[ZAWRA-NET] failed to spawn zawra-net-poll thread: {}", e);
            NET_POLL_THREAD_STARTED.store(false, Ordering::SeqCst);
        }
    }
}

/// Initialise the global z-net engine.
/// Called once from `Zawra_Init_Subsystems`.
/// The poll thread is spawned lazily when a `ZNetChannel` opens a connection.
///
/// # Safety
/// Must be called before any networking operation.
pub unsafe fn init_net_engine() -> bool {
    if NET_ENGINE_STARTED.load(Ordering::SeqCst) {
        return true;
    }

    let handle = net_engine_create();
    if handle.is_null() {
        return false;
    }

    // Store the handle globally. OnceLock guarantees single-writer.
    let _ = GLOBAL_NET_ENGINE.set(SendSyncEngineHandle(handle));
    NET_ENGINE_STARTED.store(true, Ordering::SeqCst);

    true
}

/// Shut down the global z-net engine and background polling thread.
pub fn shutdown_net_engine() {
    {
        let (lock, cvar) = &NET_POLL_STATE;
        if let Ok(mut state) = lock.lock() {
            state.1 = false;
            cvar.notify_all();
        }
    }
    if let Ok(mut lock) = NET_POLL_THREAD_HANDLE.lock() {
        if let Some(handle) = lock.take() {
            if let Err(e) = handle.join() {
                eprintln!("[ZAWRA-NET] warning: net-poll thread failed to join cleanly: {:?}", e);
            }
        }
    }
    NET_POLL_THREAD_STARTED.store(false, Ordering::SeqCst);
    NET_ENGINE_STARTED.store(false, Ordering::SeqCst);
}

/// Return the global engine handle. Returns null if `init_net_engine` was not called.
/// Does NOT spawn the poll thread (spawned lazily on `ZNetChannel` connect).
pub fn global_engine() -> NetEngineHandle {
    match GLOBAL_NET_ENGINE.get() {
        Some(handle) => handle.0,
        None => std::ptr::null_mut(),
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Body-Ring slab — unique IDs for each in-flight BodyRingDescriptor
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

static NEXT_RING_ID: AtomicU64 = AtomicU64::new(1);

fn alloc_ring_id() -> u64 {
    NEXT_RING_ID.fetch_add(1, Ordering::Relaxed)
}

/// Shared-memory BodyRing + its unique id. Heap-allocated so the pointer
/// is stable across WPE's C++ callback boundaries.
pub struct OwnedBodyRing {
    pub id: u64,
    pub descriptor: Box<BodyRingDescriptor>,
    _backing: Vec<u8>, // owns the underlying buffer
}

impl OwnedBodyRing {
    /// Create a new BodyRing with `capacity` bytes of backing memory and
    /// register it with the global NetEngine.
    pub fn new(capacity: usize) -> Option<Self> {
        let mut backing = vec![0u8; capacity];
        let buf_ptr = backing.as_mut_ptr();

        let descriptor = Box::new(BodyRingDescriptor {
            buffer_ptr: buf_ptr,
            capacity,
            _pad1: [0u8; 64],
            head: AtomicU64::new(0),
            _pad2: [0u8; 64],
            tail: AtomicU64::new(0),
            _pad3: [0u8; 48],
            pause_fd: AtomicI32::new(-1),
            futex_word: AtomicU32::new(0),
            is_closed: AtomicBool::new(false),
        });

        let id = alloc_ring_id();
        let desc_ptr = &*descriptor as *const BodyRingDescriptor as *mut BodyRingDescriptor;

        let engine = global_engine();
        if engine.is_null() {
            return None;
        }
        let ret = net_body_ring_register(engine, id, desc_ptr);
        if ret != 0 {
            return None;
        }

        Some(OwnedBodyRing {
            id,
            descriptor,
            _backing: backing,
        })
    }
}

impl Drop for OwnedBodyRing {
    fn drop(&mut self) {
        let engine = global_engine();
        if !engine.is_null() {
            net_body_ring_unregister(engine, self.id);
        }
        self.descriptor.is_closed.store(true, Ordering::Release);
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// ZNetInputStream — zero-copy read from BodyRing
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Concrete zero-copy input stream backed by an `OwnedBodyRing`.
#[repr(C)]
pub struct ZNetInputStream {
    ring: Arc<Mutex<OwnedBodyRing>>,
}

impl ZNetInputStream {
    fn new(ring: Arc<Mutex<OwnedBodyRing>>) -> *mut Self {
        let boxed = Box::new(ZNetInputStream { ring });
        Box::into_raw(boxed)
    }

    unsafe fn from_ptr<'a>(ptr: *mut c_void) -> &'a Self {
        // SAFETY: Caller guarantees ptr is a valid, aligned non-null pointer to a live ZNetInputStream
        unsafe { &*(ptr as *const ZNetInputStream) }
    }
}

unsafe extern "C" fn stream_read(
    this: *mut c_void,
    buf: *mut c_char,
    count: u32,
    bytes_read: *mut u32,
) -> u32 {
    if buf.is_null() || bytes_read.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG;
    }
    // SAFETY: bytes_read was verified non-null
    unsafe { *bytes_read = 0; }
    // SAFETY: this is a valid ZNetInputStream pointer
    let s = unsafe { ZNetInputStream::from_ptr(this) };
    let ring_guard = match s.ring.lock() {
        Ok(g) => g,
        Err(_) => return ns_result::NS_ERROR_FAILURE,
    };

    let head = ring_guard.descriptor.head.load(Ordering::Acquire);
    let tail = ring_guard.descriptor.tail.load(Ordering::Acquire);
    let available = head.wrapping_sub(tail) as usize;

    if available == 0 {
        return 0; // EOF
    }

    let to_copy = available.min(count as usize);
    let cap = ring_guard.descriptor.capacity;
    if cap == 0 || ring_guard.descriptor.buffer_ptr.is_null() {
        return ns_result::NS_ERROR_FAILURE;
    }
    let tail_idx = (tail % cap as u64) as usize;
    let contiguous = cap - tail_idx;
    let first_chunk = to_copy.min(contiguous);

    // SAFETY: buffer_ptr is allocated with capacity `cap` bytes and buf has space for at least `count` bytes
    unsafe {
        std::ptr::copy_nonoverlapping(
            ring_guard.descriptor.buffer_ptr.add(tail_idx),
            buf as *mut u8,
            first_chunk,
        );
        if first_chunk < to_copy {
            std::ptr::copy_nonoverlapping(
                ring_guard.descriptor.buffer_ptr,
                (buf as *mut u8).add(first_chunk),
                to_copy - first_chunk,
            );
        }
        ring_guard
            .descriptor
            .tail
            .fetch_add(to_copy as u64, Ordering::Release);
        if ring_guard.descriptor.should_resume_reading() {
            ring_guard.descriptor.signal_resume();
        }
        *bytes_read = to_copy as u32;
    }
    0 // NS_OK
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// C-ABI status codes
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

#[allow(non_upper_case_globals)]
pub mod ns_result {
    pub const NS_OK: u32 = 0;
    pub const NS_ERROR_FAILURE: u32 = 0x80004005;
    pub const NS_ERROR_INVALID_ARG: u32 = 0x80070057;
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// HTTP Helpers (Methods, Headers, Body, Content-Type Parsing)
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Parse Content-Type header value and return (mime_type, Option<charset>)
pub fn parse_content_type_header(raw: &str) -> (String, Option<String>) {
    let mut parts = raw.split(';');
    let mime = parts
        .next()
        .map(|m| m.trim().to_string())
        .unwrap_or_else(|| "application/octet-stream".to_string());
    let mut charset = None;
    for part in parts {
        let part = part.trim();
        if let Some((k, v)) = part.split_once('=') {
            if k.trim().eq_ignore_ascii_case("charset") {
                let cs = v.trim().trim_matches('"').trim_matches('\'').trim();
                if !cs.is_empty() {
                    charset = Some(cs.to_string());
                }
            }
        }
    }
    (mime, charset)
}

/// Construct full HTTP/1.1 request head string with dynamic method and serialized headers.
pub fn build_http_request(
    method: &str,
    path: &str,
    host: &str,
    custom_headers: &[(String, String)],
    body_len: Option<usize>,
) -> String {
    let valid_methods = ["GET", "POST", "PUT", "DELETE", "HEAD"];
    let method = if valid_methods.iter().any(|&m| m.eq_ignore_ascii_case(method)) {
        method.to_ascii_uppercase()
    } else {
        "GET".to_string()
    };

    let mut request = format!("{} {} HTTP/1.1\r\n", method, path);

    let mut has_host = false;
    let mut has_conn = false;
    let mut has_user_agent = false;
    let mut has_accept = false;
    let mut has_content_length = false;

    for (k, v) in custom_headers {
        let k_lower = k.to_ascii_lowercase();
        if k_lower == "host" {
            has_host = true;
        } else if k_lower == "connection" {
            has_conn = true;
        } else if k_lower == "user-agent" {
            has_user_agent = true;
        } else if k_lower == "accept" {
            has_accept = true;
        } else if k_lower == "content-length" {
            has_content_length = true;
        }
        request.push_str(&format!("{}: {}\r\n", k, v));
    }

    if !has_host {
        request.push_str(&format!("Host: {}\r\n", host));
    }
    if !has_conn {
        request.push_str("Connection: close\r\n");
    }
    if !has_user_agent {
        // Match the Chrome/134 Linux UA used by PageConfig and NetworkDataTaskZNet.cpp.
        // Using an impossible Safari-on-Linux or custom "Zawra/0.1" UA alongside z-net's
        // BoringSSL TLS stack triggers bot-detection / Google reCAPTCHA loops.
        request.push_str("User-Agent: Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36\r\n");
    }
    if !has_accept {
        request.push_str("Accept: */*\r\n");
    }
    if let Some(len) = body_len {
        if !has_content_length {
            request.push_str(&format!("Content-Length: {}\r\n", len));
        }
    }

    request.push_str("\r\n");
    request
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// ZNetChannel — z-net request channel
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// A network request channel backed by a z-net connection.
#[repr(C)]
pub struct ZNetChannel {
    conn_handle: ConnectionHandle,
    body_ring: Arc<Mutex<OwnedBodyRing>>,
    url: CString,
    host: CString,
    port: u16,
    method: Mutex<String>,
    request_headers: Mutex<Vec<(String, String)>>,
    request_body: Mutex<Option<Vec<u8>>>,
    request_sent: AtomicBool,
    is_pending: AtomicBool,
    status: AtomicI32,
    pub content_len: AtomicI64,
    content_type: Mutex<Vec<Box<CStr>>>,
    content_charset: Mutex<Vec<Box<CStr>>>,
    listener: Mutex<Option<*mut c_void>>,
}

// SAFETY: ZNetChannel is created via Z_Net_CreateChannel and destroyed via
// Z_Net_DestroyChannel. Interior mutability is synchronized via Mutex/atomics.
unsafe impl Send for ZNetChannel {}
unsafe impl Sync for ZNetChannel {}

impl ZNetChannel {
    pub fn new(url: &str, host: &str, port: u16) -> Option<*mut ZNetChannel> {
        // Native Zawra Shield check: Block ads, tracking, and telemetry early
        let shield = crate::shield::ZawraShield::global();
        if let crate::shield::ShieldDecision::Block { .. } =
            shield.check_network_request(url, "", "other")
        {
            eprintln!("[ZAWRA-SHIELD] 🛡️ Blocked: {}", url);
            return None;
        }

        let ring = OwnedBodyRing::new(512 * 1024)?; // 512 KB ring per channel
        let ring = Arc::new(Mutex::new(ring));

        let engine = global_engine();
        if engine.is_null() {
            eprintln!("[ZAWRA-NET] NetChannel::connect failed: global_engine is null (host={}:{})", host, port);
            return None;
        }
        let host_c = match CString::new(host) {
            Ok(c) => c,
            Err(e) => {
                eprintln!("[ZAWRA-NET] NetChannel::connect rejected host with interior NUL: {}", e);
                return None;
            }
        };
        let url_c = match CString::new(url) {
            Ok(c) => c,
            Err(e) => {
                eprintln!("[ZAWRA-NET] NetChannel::connect rejected URL with interior NUL: {}", e);
                return None;
            }
        };
        let conn = net_connect(engine, host_c.as_ptr(), port);
        if conn.is_null() {
            eprintln!("[ZAWRA-NET] net_connect returned null for {}:{}", host, port);
            return None;
        }

        {
            let ring_guard = match ring.lock() {
                Ok(g) => g,
                Err(e) => {
                    eprintln!("[ZAWRA-NET] body ring mutex poisoned during connect ({}:{}): {}", host, port, e);
                    net_close(engine, conn);
                    return None;
                }
            };
            net_conn_bind_body_ring(engine, conn, ring_guard.id);
        }
        on_net_channel_connected();

        let default_content_type = match CString::new("application/octet-stream") {
            Ok(cs) => cs,
            Err(e) => {
                eprintln!("[zawra-net] failed to create default content type CString: {}", e);
                CString::default()
            }
        };
        let default_charset = match CString::new("UTF-8") {
            Ok(cs) => cs,
            Err(e) => {
                eprintln!("[zawra-net] failed to create default charset CString: {}", e);
                CString::default()
            }
        };

        let channel = Box::new(ZNetChannel {
            conn_handle: conn,
            body_ring: ring,
            url: url_c,
            host: host_c,
            port,
            method: Mutex::new("GET".to_string()),
            request_headers: Mutex::new(Vec::new()),
            request_body: Mutex::new(None),
            request_sent: AtomicBool::new(false),
            is_pending: AtomicBool::new(false),
            status: AtomicI32::new(0),
            content_len: AtomicI64::new(-1),
            content_type: Mutex::new(vec![default_content_type.into_boxed_c_str()]),
            content_charset: Mutex::new(vec![default_charset.into_boxed_c_str()]),
            listener: Mutex::new(None),
        });

        Some(Box::into_raw(channel))
    }

    pub unsafe fn from_ptr<'a>(ptr: *mut c_void) -> &'a Self {
        // SAFETY: Caller guarantees ptr is a valid, aligned non-null pointer to a live ZNetChannel
        unsafe { &*(ptr as *const ZNetChannel) }
    }

    pub fn set_method(&self, method: &str) {
        if let Ok(mut m) = self.method.lock() {
            *m = method.to_ascii_uppercase();
        }
    }

    pub fn get_method(&self) -> String {
        self.method
            .lock()
            .map(|m| m.clone())
            .unwrap_or_else(|_| "GET".to_string())
    }

    pub fn add_header(&self, name: &str, value: &str) {
        if let Ok(mut h) = self.request_headers.lock() {
            h.push((name.to_string(), value.to_string()));
        }
    }

    pub fn set_body(&self, body: Option<Vec<u8>>) {
        if let Ok(mut b) = self.request_body.lock() {
            *b = body;
        }
    }

    pub fn set_pending(&self, pending: bool) {
        self.is_pending.store(pending, Ordering::SeqCst);
    }

    pub fn parse_and_apply_content_type(&self, raw: &str) {
        let (mime, charset_opt) = parse_content_type_header(raw);
        if let Ok(c_mime) = CString::new(mime) {
            if let Ok(mut ct) = self.content_type.lock() {
                if ct.last().map(|s| s.as_ref()) != Some(c_mime.as_c_str()) {
                    ct.push(c_mime.into_boxed_c_str());
                }
            }
        }
        if let Some(cs) = charset_opt {
            if let Ok(c_cs) = CString::new(cs) {
                if let Ok(mut cs_guard) = self.content_charset.lock() {
                    if cs_guard.last().map(|s| s.as_ref()) != Some(c_cs.as_c_str()) {
                        cs_guard.push(c_cs.into_boxed_c_str());
                    }
                }
            }
        }
    }

    pub fn try_parse_response_headers_from_ring(&self) {
        if let Ok(ring_guard) = self.body_ring.lock() {
            let head = ring_guard.descriptor.head.load(Ordering::Acquire);
            let tail = ring_guard.descriptor.tail.load(Ordering::Acquire);
            let available = head.wrapping_sub(tail) as usize;
            if available > 0 {
                let cap = ring_guard.descriptor.capacity;
                if cap == 0 || ring_guard.descriptor.buffer_ptr.is_null() {
                    return;
                }
                let tail_idx = (tail % cap as u64) as usize;
                let contiguous = (cap - tail_idx).min(available);
                // SAFETY: buffer_ptr points to `cap` allocated bytes in ring descriptor
                let slice = unsafe {
                    std::slice::from_raw_parts(
                        ring_guard.descriptor.buffer_ptr.add(tail_idx),
                        contiguous,
                    )
                };
                if let Some(header_end) = slice.windows(4).position(|w| w == b"\r\n\r\n") {
                    if let Ok(header_str) = std::str::from_utf8(&slice[..header_end]) {
                        self.parse_and_apply_response_headers(header_str);
                    }
                }
            }
        }
    }

    pub fn parse_and_apply_response_headers(&self, headers_str: &str) {
        for line in headers_str.lines() {
            let line = line.trim();
            if let Some((name, val)) = line.split_once(':') {
                let name = name.trim().to_ascii_lowercase();
                let val = val.trim();
                if name == "content-type" {
                    self.parse_and_apply_content_type(val);
                } else if name == "content-length" {
                    if let Ok(len) = val.parse::<i64>() {
                        self.content_len.store(len, Ordering::SeqCst);
                    }
                }
            }
        }
    }

    fn send_http_request(&self) -> bool {
        if self.request_sent.swap(true, Ordering::SeqCst) {
            return true;
        }
        self.is_pending.store(true, Ordering::SeqCst);

        let url_str = self.url.to_string_lossy();
        let path = url_str
            .as_ref()
            .split_once("://")
            .and_then(|(_, rest)| rest.find('/').map(|i| &rest[i..]))
            .unwrap_or("/");

        let method = self.get_method();
        let host_str = self.host.to_string_lossy();
        let custom_headers = match self.request_headers.lock() {
            Ok(h) => h.clone(),
            Err(e) => {
                eprintln!("[ZAWRA-NET] request_headers mutex poisoned for {}: {}; aborting request", host_str, e);
                self.is_pending.store(false, Ordering::SeqCst);
                return false;
            }
        };
        let body_opt = match self.request_body.lock() {
            Ok(b) => b.clone(),
            Err(e) => {
                eprintln!("[ZAWRA-NET] request_body mutex poisoned for {}: {}; aborting request", host_str, e);
                self.is_pending.store(false, Ordering::SeqCst);
                return false;
            }
        };
        let body_len = body_opt.as_ref().map(|b| b.len());

        let request = build_http_request(&method, path, &host_str, &custom_headers, body_len);

        let engine = global_engine();
        if engine.is_null() || self.conn_handle.is_null() {
            self.is_pending.store(false, Ordering::SeqCst);
            return false;
        }

        let bytes = request.as_bytes();
        let mut written = 0usize;
        let ret = net_write(
            engine,
            self.conn_handle,
            bytes.as_ptr(),
            bytes.len(),
            &mut written,
        );
        if ret != NetError::None as i32 {
            self.is_pending.store(false, Ordering::SeqCst);
            return false;
        }

        // Stream request body chunks if present
        if let Some(ref body) = body_opt {
            let mut offset = 0;
            const CHUNK_SIZE: usize = 16384; // 16KB streaming chunks
            while offset < body.len() {
                let end = (offset + CHUNK_SIZE).min(body.len());
                let chunk = &body[offset..end];
                let mut chunk_written = 0usize;
                let ret = net_write(
                    engine,
                    self.conn_handle,
                    chunk.as_ptr(),
                    chunk.len(),
                    &mut chunk_written,
                );
                if ret != NetError::None as i32 || chunk_written == 0 {
                    self.is_pending.store(false, Ordering::SeqCst);
                    return false;
                }
                offset += chunk_written;
            }
        }

        true
    }
}

// ── ZNetChannel C-ABI helper functions ──────────────────────────────────────

unsafe extern "C" fn chan_release(this: *mut c_void) -> u32 {
    // SAFETY: this is a valid ZNetChannel pointer created by Z_Net_CreateChannel
    let c = unsafe { ZNetChannel::from_ptr(this) };
    c.is_pending.store(false, Ordering::SeqCst);
    let engine = global_engine();
    if !engine.is_null() {
        net_close(engine, c.conn_handle);
        on_net_channel_closed();
    }
    // SAFETY: reclaim ownership of Box
    unsafe {
        let _ = Box::from_raw(this as *mut ZNetChannel);
    }
    0
}

unsafe extern "C" fn chan_is_pending(this: *mut c_void, pending: *mut bool) -> u32 {
    if this.is_null() || pending.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG;
    }
    // SAFETY: this is a valid ZNetChannel pointer
    let c = unsafe { ZNetChannel::from_ptr(this) };
    let val = c.is_pending.load(Ordering::SeqCst);
    // SAFETY: pending pointer is verified non-null
    unsafe {
        *pending = val;
    }
    ns_result::NS_OK
}

unsafe extern "C" fn chan_open(this: *mut c_void, input_stream: *mut *mut c_void) -> u32 {
    if this.is_null() || input_stream.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG;
    }
    // SAFETY: this is a valid ZNetChannel pointer
    let c = unsafe { ZNetChannel::from_ptr(this) };
    if !c.send_http_request() {
        return ns_result::NS_ERROR_FAILURE;
    }
    let stream = ZNetInputStream::new(c.body_ring.clone());
    // SAFETY: input_stream pointer is verified non-null
    unsafe {
        *input_stream = stream as *mut c_void;
    }
    ns_result::NS_OK
}

unsafe extern "C" fn chan_async_open(this: *mut c_void, listener: *mut c_void) -> u32 {
    if this.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG;
    }
    // SAFETY: this is a valid ZNetChannel pointer
    let c = unsafe { ZNetChannel::from_ptr(this) };
    if let Ok(mut guard) = c.listener.lock() {
        *guard = Some(listener);
    }
    if !c.send_http_request() {
        return ns_result::NS_ERROR_FAILURE;
    }
    ns_result::NS_OK
}

unsafe extern "C" fn chan_get_content_type(this: *mut c_void, ct: *mut *const c_char) -> u32 {
    if this.is_null() || ct.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG;
    }
    // SAFETY: this is a valid ZNetChannel pointer
    let c = unsafe { ZNetChannel::from_ptr(this) };
    c.try_parse_response_headers_from_ring();
    if let Ok(guard) = c.content_type.lock() {
        if let Some(last) = guard.last() {
            // SAFETY: ct pointer is verified non-null; `content_type` is append-only
            // and stores heap-allocated `Box<CStr>` values whose addresses remain
            // valid until `ZNetChannel` is dropped.
            unsafe {
                *ct = last.as_ptr();
            }
        }
    }
    ns_result::NS_OK
}

unsafe extern "C" fn chan_get_content_charset(this: *mut c_void, cs: *mut *const c_char) -> u32 {
    if this.is_null() || cs.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG;
    }
    // SAFETY: this is a valid ZNetChannel pointer
    let c = unsafe { ZNetChannel::from_ptr(this) };
    c.try_parse_response_headers_from_ring();
    if let Ok(guard) = c.content_charset.lock() {
        if let Some(last) = guard.last() {
            // SAFETY: cs pointer is verified non-null; `content_charset` is append-only
            // and stores heap-allocated `Box<CStr>` values whose addresses remain
            // valid until `ZNetChannel` is dropped.
            unsafe {
                *cs = last.as_ptr();
            }
        }
    }
    ns_result::NS_OK
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// URL parsing helper
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

fn parse_url(url: &str) -> Option<(String, u16)> {
    let is_https = url.starts_with("https://");
    let default_port: u16 = if is_https { 443 } else { 80 };

    let without_scheme = url
        .strip_prefix("https://")
        .or_else(|| url.strip_prefix("http://"))?;

    let host_part = without_scheme.split('/').next().unwrap_or(without_scheme);
    if let Some(colon_pos) = host_part.rfind(':') {
        let host = &host_part[..colon_pos];
        let port: u16 = host_part[colon_pos + 1..].parse().ok()?;
        Some((host.to_string(), port))
    } else {
        Some((host_part.to_string(), default_port))
    }
}

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// Public C-ABI entry points (called by WPE)
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Create a new ZNetChannel for the given URL.
///
/// # Safety
/// `url` must be a valid NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Net_CreateChannel(url: *const c_char) -> *mut c_void {
    if url.is_null() {
        return null_mut();
    }
    // SAFETY: url pointer is checked non-null
    let url_str = match unsafe { CStr::from_ptr(url).to_str() } {
        Ok(s) => s,
        Err(_) => return null_mut(),
    };
    let (host, port) = match parse_url(url_str) {
        Some(v) => v,
        None => return null_mut(),
    };
    match ZNetChannel::new(url_str, &host, port) {
        Some(ptr) => ptr as *mut c_void,
        None => null_mut(),
    }
}

/// Destroy a channel created by `Z_Net_CreateChannel`.
///
/// # Safety
/// `channel` must have been returned by `Z_Net_CreateChannel`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Net_DestroyChannel(channel: *mut c_void) {
    if channel.is_null() {
        return;
    }
    // SAFETY: channel checked non-null and comes from Z_Net_CreateChannel
    unsafe { chan_release(channel) };
}

/// Synchronously open the channel and return a `ZNetInputStream*`.
///
/// # Safety
/// `channel` must be a valid `ZNetChannel*`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Net_Open(channel: *mut c_void, out_stream: *mut *mut c_void) -> i32 {
    if channel.is_null() || out_stream.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG as i32;
    }
    // SAFETY: pointers checked non-null
    unsafe { chan_open(channel, out_stream) as i32 }
}

/// Asynchronously open the channel; data will arrive via the BodyRing.
///
/// # Safety
/// `channel` must be a valid `ZNetChannel*`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Net_AsyncOpen(channel: *mut c_void, listener: *mut c_void) -> i32 {
    if channel.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG as i32;
    }
    // SAFETY: channel checked non-null
    unsafe { chan_async_open(channel, listener) as i32 }
}

/// Read bytes from a `ZNetInputStream` obtained via `Z_Net_Open`.
///
/// # Safety
/// All pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Net_Read(
    stream: *mut c_void,
    buf: *mut c_char,
    count: u32,
    bytes_read: *mut u32,
) -> i32 {
    if stream.is_null() || buf.is_null() || bytes_read.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG as i32;
    }
    // SAFETY: pointers checked non-null
    unsafe { stream_read(stream, buf, count, bytes_read) as i32 }
}

/// Set the HTTP request method for the channel (e.g. "GET", "POST", "PUT", "DELETE", "HEAD").
///
/// # Safety
/// `channel` must be a valid `ZNetChannel*` and `method` a valid NUL-terminated C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Net_SetRequestMethod(
    channel: *mut c_void,
    method: *const c_char,
) -> i32 {
    if channel.is_null() || method.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG as i32;
    }
    // SAFETY: method checked non-null
    let method_str = match unsafe { CStr::from_ptr(method) }.to_str() {
        Ok(s) => s,
        Err(_) => return ns_result::NS_ERROR_INVALID_ARG as i32,
    };
    // SAFETY: channel checked non-null
    let chan = unsafe { ZNetChannel::from_ptr(channel) };
    chan.set_method(method_str);
    ns_result::NS_OK as i32
}

/// Add an HTTP request header to the channel.
///
/// # Safety
/// `channel` must be a valid `ZNetChannel*`, `name` and `value` valid NUL-terminated C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Net_SetRequestHeader(
    channel: *mut c_void,
    name: *const c_char,
    value: *const c_char,
) -> i32 {
    if channel.is_null() || name.is_null() || value.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG as i32;
    }
    // SAFETY: name checked non-null and caller guarantees a valid NUL-terminated C string
    let name_str = match unsafe { CStr::from_ptr(name) }.to_str() {
        Ok(s) => s,
        Err(_) => return ns_result::NS_ERROR_INVALID_ARG as i32,
    };
    // SAFETY: value checked non-null and caller guarantees a valid NUL-terminated C string
    let value_str = match unsafe { CStr::from_ptr(value) }.to_str() {
        Ok(s) => s,
        Err(_) => return ns_result::NS_ERROR_INVALID_ARG as i32,
    };
    // SAFETY: channel checked non-null
    let chan = unsafe { ZNetChannel::from_ptr(channel) };
    chan.add_header(name_str, value_str);
    ns_result::NS_OK as i32
}

/// Set the HTTP request body payload for streaming.
///
/// # Safety
/// `channel` must be a valid `ZNetChannel*`. If `body` is non-null, it must point to at least `len` valid bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Net_SetRequestBody(
    channel: *mut c_void,
    body: *const u8,
    len: usize,
) -> i32 {
    if channel.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG as i32;
    }
    // SAFETY: channel checked non-null
    let chan = unsafe { ZNetChannel::from_ptr(channel) };
    if body.is_null() || len == 0 {
        chan.set_body(None);
    } else if len > isize::MAX as usize {
        return ns_result::NS_ERROR_INVALID_ARG as i32;
    } else {
        // SAFETY: body checked non-null, len <= isize::MAX, and caller guarantees len valid bytes
        let slice = unsafe { std::slice::from_raw_parts(body, len) };
        chan.set_body(Some(slice.to_vec()));
    }
    ns_result::NS_OK as i32
}

/// Query if the channel has a pending request.
///
/// # Safety
/// `channel` must be a valid `ZNetChannel*` and `pending` non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Net_IsPending(channel: *mut c_void, pending: *mut bool) -> i32 {
    if channel.is_null() || pending.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG as i32;
    }
    // SAFETY: pointers checked non-null
    unsafe { chan_is_pending(channel, pending) as i32 }
}

/// Query the response Content-Type for the channel.
///
/// # Safety
/// `channel` must be a valid `ZNetChannel*` and `out_type` non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Net_GetContentType(
    channel: *mut c_void,
    out_type: *mut *const c_char,
) -> i32 {
    if channel.is_null() || out_type.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG as i32;
    }
    // SAFETY: pointers checked non-null
    unsafe { chan_get_content_type(channel, out_type) as i32 }
}

/// Query the response Content-Charset for the channel.
///
/// # Safety
/// `channel` must be a valid `ZNetChannel*` and `out_charset` non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Net_GetContentCharset(
    channel: *mut c_void,
    out_charset: *mut *const c_char,
) -> i32 {
    if channel.is_null() || out_charset.is_null() {
        return ns_result::NS_ERROR_INVALID_ARG as i32;
    }
    // SAFETY: pointers checked non-null
    unsafe { chan_get_content_charset(channel, out_charset) as i32 }
}
