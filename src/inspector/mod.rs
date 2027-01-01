//! Memory-safe Rust Inspector Router for Zawra's `\0`-delimited JSON-RPC pipe.
//!
//! Responsibilities:
//! - Bounds-checked `\0`-delimited frame decoding (`MAX_FRAME_BYTES = 4 MiB`)
//!   with partial chunk buffering, multi-frame extraction, and oversized frame
//!   rejection + drain-to-next-NUL resynchronization.
//! - Browser context registry (`0` = default persistent `"ctx-0"`, `1+` = created contexts).
//! - Target registry mapping `tab_id: u32` <-> `"page-<id>"` and `context_id`.
//! - Playwright WebKit dialect routing (`Playwright.*`, `Browser.*`, `Target.*`)
//!   via [`playwright`], including `Page.captureScreenshot` interception to
//!   `on_shell_command` for pure-Vulkan `z-graphics` capture.
//! - Zero-re-serialization forwarding of direct page-scoped Inspector JSON-RPC
//!   (`Runtime.*`, `DOM.*`, `Network.*`, `Page.*`, `Console.*`).
//! - Outgoing WebKit Inspector event wrapping back to the pipe callback.

pub mod playwright;

use std::collections::HashMap;
use std::ffi::c_void;
use std::slice;
use std::sync::atomic::{AtomicBool, Ordering};

use serde_json::{Value, json};

use crate::ffi_error::{ZawraFfiStatus, ffi_err, ffi_guard};

/// ABI version shared with `include/zawra_inspector.h`.
pub const ZAWRA_INSPECTOR_ABI_VERSION: u32 = 1;

/// Maximum permitted length (excluding trailing NUL) of a single pipe frame.
pub const MAX_FRAME_BYTES: usize = 4 * 1024 * 1024;

/// Callback type for sending a JSON-RPC message back out over the control pipe.
pub type SendPipeFn = extern "C" fn(ptr: *const u8, len: usize, user_data: *mut c_void);

/// Callback type for forwarding page-scoped Inspector JSON-RPC to WebKit.
pub type SendWebKitInspectorFn =
    extern "C" fn(tab_id: u32, ptr: *const u8, len: usize, user_data: *mut c_void);

/// Callback type for dispatching local shell commands to Zig.
pub type ShellCommandFn = extern "C" fn(cmd_json: *const u8, len: usize, user_data: *mut c_void);

/// C-ABI callback table supplied by Zig when creating an [`InspectorRouter`].
#[repr(C)]
#[derive(Clone, Copy)]
pub struct ZawraInspectorCallbacks {
    pub abi_version: u32,
    pub struct_size: usize,
    pub user_data: *mut c_void,
    pub on_send_pipe: Option<SendPipeFn>,
    pub on_send_webkit_inspector: Option<SendWebKitInspectorFn>,
    pub on_shell_command: Option<ShellCommandFn>,
}

/// Errors produced by [`FrameDecoder`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FrameError {
    /// A single frame exceeded [`MAX_FRAME_BYTES`]; bytes are drained until NUL.
    TooLarge { limit: usize, observed: usize },
}

impl FrameError {
    /// Converts a decoder error into a formatted FFI error tuple.
    #[must_use]
    pub fn into_ffi_error(self) -> crate::ffi_error::FfiErrorTuple {
        match self {
            Self::TooLarge { limit, observed } => ffi_err(
                ZawraFfiStatus::FrameTooLarge,
                "FrameDecoder::push",
                file!(),
                line!(),
                format!("frame exceeded MAX_FRAME_BYTES ({observed} > {limit}); drained to next NUL"),
            ),
        }
    }
}

/// Bounds-checked `\0`-delimited frame decoder.
#[derive(Debug, Default)]
pub struct FrameDecoder {
    buf: Vec<u8>,
    discarding: bool,
    discarded_bytes: usize,
}

impl FrameDecoder {
    /// Creates an empty decoder.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Feeds an arbitrary byte chunk and returns all completed frames or errors.
    ///
    /// * Partial chunks are retained internally until a `\0` terminator arrives.
    /// * Multiple frames within a single chunk are emitted in order.
    /// * If a frame grows beyond [`MAX_FRAME_BYTES`], an error is emitted once
    ///   and remaining bytes are drained until the next `\0` byte.
    pub fn push(&mut self, chunk: &[u8]) -> Vec<Result<Vec<u8>, FrameError>> {
        let mut out = Vec::new();
        let mut cursor = 0;

        while cursor < chunk.len() {
            let remaining = &chunk[cursor..];
            if self.discarding {
                if let Some(nul_pos) = remaining.iter().position(|&b| b == 0) {
                    self.discarding = false;
                    self.discarded_bytes = 0;
                    cursor += nul_pos + 1;
                } else {
                    self.discarded_bytes = self.discarded_bytes.saturating_add(remaining.len());
                    break;
                }
                continue;
            }

            if let Some(nul_pos) = remaining.iter().position(|&b| b == 0) {
                let piece = &remaining[..nul_pos];
                let total = self.buf.len().saturating_add(piece.len());
                if total > MAX_FRAME_BYTES {
                    self.buf.clear();
                    self.discarding = false;
                    self.discarded_bytes = 0;
                    out.push(Err(FrameError::TooLarge {
                        limit: MAX_FRAME_BYTES,
                        observed: total,
                    }));
                } else if total > 0 {
                    self.buf.extend_from_slice(piece);
                    out.push(Ok(std::mem::take(&mut self.buf)));
                }
                cursor += nul_pos + 1;
            } else {
                let total = self.buf.len().saturating_add(remaining.len());
                if total > MAX_FRAME_BYTES {
                    self.buf.clear();
                    self.discarding = true;
                    self.discarded_bytes = total;
                    out.push(Err(FrameError::TooLarge {
                        limit: MAX_FRAME_BYTES,
                        observed: total,
                    }));
                } else {
                    self.buf.extend_from_slice(remaining);
                }
                break;
            }
        }

        out
    }

    /// Returns whether the decoder is currently discarding an oversized frame.
    #[must_use]
    pub const fn is_discarding(&self) -> bool {
        self.discarding
    }

    /// Returns the number of buffered partial-frame bytes.
    #[must_use]
    pub fn buffered_len(&self) -> usize {
        self.buf.len()
    }
}

/// Browser context metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ContextInfo {
    pub id: u32,
    pub persistent: bool,
    pub name: String,
}

/// Registered page target metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TargetInfo {
    pub tab_id: u32,
    pub target_id: String,
    pub context_id: u32,
    pub url: String,
    pub closed: bool,
}

/// High-level action performed while routing an incoming JSON-RPC message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RouterAction {
    /// Sent a JSON-RPC response/event over the control pipe.
    SendPipe,
    /// Forwarded raw JSON-RPC directly to WebKit's Inspector channel.
    ForwardWebKit { tab_id: u32 },
    /// Dispatched a shell command to Zig (and replied over the pipe when applicable).
    ShellCommand { action: String },
}

struct CallbackGuard<'a>(&'a AtomicBool);

impl Drop for CallbackGuard<'_> {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

/// Memory-safe router bridging Zig pipe I/O and WebKit's single Inspector channel.
pub struct InspectorRouter {
    pub contexts: HashMap<u32, ContextInfo>,
    pub targets: HashMap<u32, TargetInfo>,
    target_id_to_tab: HashMap<String, u32>,
    next_context_id: u32,
    next_tab_id: u32,
    pub next_req_id: i64,
    auto_attach: bool,
    decoder: FrameDecoder,
    callbacks: ZawraInspectorCallbacks,
    in_callback: AtomicBool,
}

impl InspectorRouter {
    /// Creates a new router initialized with default persistent context `0`.
    #[must_use]
    pub fn new(callbacks: ZawraInspectorCallbacks) -> Self {
        let mut contexts = HashMap::new();
        contexts.insert(
            0,
            ContextInfo {
                id: 0,
                persistent: true,
                name: "default".to_owned(),
            },
        );
        Self {
            contexts,
            targets: HashMap::new(),
            target_id_to_tab: HashMap::new(),
            next_context_id: 1,
            next_tab_id: 1,
            next_req_id: 1,
            auto_attach: false,
            decoder: FrameDecoder::new(),
            callbacks,
            in_callback: AtomicBool::new(false),
        }
    }

    /// Returns whether `Target.setAutoAttach` is currently enabled.
    #[must_use]
    pub const fn auto_attach(&self) -> bool {
        self.auto_attach
    }

    pub(crate) fn set_auto_attach(&mut self, enable: bool) {
        self.auto_attach = enable;
    }

    pub(crate) fn alloc_context_id(&mut self) -> Result<u32, crate::ffi_error::FfiErrorTuple> {
        let id = self.next_context_id;
        self.next_context_id = id.checked_add(1).ok_or_else(|| {
            ffi_err(
                ZawraFfiStatus::InvalidArg,
                "InspectorRouter::alloc_context_id",
                file!(),
                line!(),
                "browser context ID space exhausted",
            )
        })?;
        Ok(id)
    }

    pub(crate) fn alloc_tab_id(&mut self) -> Result<u32, crate::ffi_error::FfiErrorTuple> {
        let id = self.next_tab_id;
        self.next_tab_id = id.checked_add(1).ok_or_else(|| {
            ffi_err(
                ZawraFfiStatus::InvalidArg,
                "InspectorRouter::alloc_tab_id",
                file!(),
                line!(),
                "tab ID space exhausted",
            )
        })?;
        Ok(id)
    }

    /// Registers (or updates) a page target mapping `tab_id` <-> `"page-<id>"`.
    ///
    /// When `Target.setAutoAttach` is enabled, emits `Target.targetCreated` over the pipe.
    pub fn register_target(
        &mut self,
        tab_id: u32,
        context_id: u32,
        url: impl Into<String>,
    ) -> Result<TargetInfo, crate::ffi_error::FfiErrorTuple> {
        if !self.contexts.contains_key(&context_id) {
            return Err(ffi_err(
                ZawraFfiStatus::InvalidArg,
                "InspectorRouter::register_target",
                file!(),
                line!(),
                format!("unknown browser context id {context_id}"),
            ));
        }

        let target_id = format!("page-{tab_id}");
        let info = TargetInfo {
            tab_id,
            target_id: target_id.clone(),
            context_id,
            url: url.into(),
            closed: false,
        };
        if tab_id >= self.next_tab_id {
            self.next_tab_id = tab_id.checked_add(1).unwrap_or(u32::MAX);
        }
        self.target_id_to_tab.insert(target_id, tab_id);
        self.targets.insert(tab_id, info.clone());
        if self.auto_attach {
            self.emit_target_created(&info);
        }
        Ok(info)
    }

    /// Unregisters a page target by `tab_id`.
    ///
    /// When `Target.setAutoAttach` is enabled, emits `Target.targetDestroyed` over the pipe.
    pub fn unregister_target(&mut self, tab_id: u32) -> Option<TargetInfo> {
        let removed = self.targets.remove(&tab_id)?;
        self.target_id_to_tab.remove(&removed.target_id);
        if self.auto_attach {
            self.emit_target_destroyed(&removed.target_id);
        }
        Some(removed)
    }

    /// Emits a `Target.targetCreated` event over the control pipe.
    pub fn emit_target_created(&self, target: &TargetInfo) {
        let event = playwright::build_target_created_event(target).to_string();
        self.emit_pipe(event.as_bytes());
    }

    /// Emits a `Target.targetDestroyed` event over the control pipe.
    pub fn emit_target_destroyed(&self, target_id: &str) {
        let event = playwright::build_target_destroyed_event(target_id).to_string();
        self.emit_pipe(event.as_bytes());
    }

    /// Emits `Target.targetCreated` for all currently registered non-closed targets.
    pub(crate) fn emit_existing_targets_created(&self) {
        let mut tab_ids: Vec<u32> = self
            .targets
            .values()
            .filter(|t| !t.closed)
            .map(|t| t.tab_id)
            .collect();
        tab_ids.sort_unstable();
        for tab_id in tab_ids {
            if let Some(target) = self.targets.get(&tab_id) {
                self.emit_target_created(target);
            }
        }
    }

    /// Allocates a monotonically increasing internal request ID.
    pub fn alloc_req_id(&mut self) -> i64 {
        let id = self.next_req_id;
        self.next_req_id = self.next_req_id.saturating_add(1);
        id
    }

    pub(crate) fn emit_pipe(&self, json_bytes: &[u8]) {
        if let Some(cb) = self.callbacks.on_send_pipe {
            if self.in_callback.swap(true, Ordering::AcqRel) {
                return;
            }
            let _guard = CallbackGuard(&self.in_callback);
            cb(json_bytes.as_ptr(), json_bytes.len(), self.callbacks.user_data);
        }
    }

    fn emit_webkit(
        &self,
        tab_id: u32,
        json_bytes: &[u8],
    ) -> Result<(), crate::ffi_error::FfiErrorTuple> {
        let Some(cb) = self.callbacks.on_send_webkit_inspector else {
            return Err(ffi_err(
                ZawraFfiStatus::NotReady,
                "InspectorRouter::emit_webkit",
                file!(),
                line!(),
                "on_send_webkit_inspector callback is not registered",
            ));
        };
        if self.in_callback.swap(true, Ordering::AcqRel) {
            return Err(ffi_err(
                ZawraFfiStatus::NotReady,
                "InspectorRouter::emit_webkit",
                file!(),
                line!(),
                "re-entrant C callback invocation rejected",
            ));
        }
        let _guard = CallbackGuard(&self.in_callback);
        cb(tab_id, json_bytes.as_ptr(), json_bytes.len(), self.callbacks.user_data);
        Ok(())
    }

    pub(crate) fn emit_shell(&self, cmd_json: &str) {
        if let Some(cb) = self.callbacks.on_shell_command {
            if self.in_callback.swap(true, Ordering::AcqRel) {
                return;
            }
            let _guard = CallbackGuard(&self.in_callback);
            let bytes = cmd_json.as_bytes();
            cb(bytes.as_ptr(), bytes.len(), self.callbacks.user_data);
        }
    }

    pub(crate) fn send_rpc_result(&self, id: Option<&Value>, result: Value) {
        let payload = if let Some(req_id) = id {
            json!({ "id": req_id, "result": result })
        } else {
            json!({ "result": result })
        };
        self.emit_pipe(payload.to_string().as_bytes());
    }

    fn resolve_tab_id(&self, msg: &Value) -> Result<u32, crate::ffi_error::FfiErrorTuple> {
        if let Some(tab_id) = msg.get("tabId").and_then(Value::as_u64) {
            let id = u32::try_from(tab_id).map_err(|_| {
                ffi_err(
                    ZawraFfiStatus::UnknownTarget,
                    "InspectorRouter::resolve_tab_id",
                    file!(),
                    line!(),
                    format!("tabId out of range: {tab_id}"),
                )
            })?;
            return if self.targets.contains_key(&id) {
                Ok(id)
            } else {
                Err(ffi_err(
                    ZawraFfiStatus::UnknownTarget,
                    "InspectorRouter::resolve_tab_id",
                    file!(),
                    line!(),
                    format!("unknown tabId: {id}"),
                ))
            };
        }

        let target_str = msg
            .get("targetId")
            .or_else(|| msg.get("sessionId"))
            .or_else(|| msg.get("params").and_then(|p| p.get("targetId")))
            .or_else(|| msg.get("params").and_then(|p| p.get("sessionId")))
            .and_then(Value::as_str);

        let Some(target_id) = target_str else {
            return Err(ffi_err(
                ZawraFfiStatus::UnknownTarget,
                "InspectorRouter::resolve_tab_id",
                file!(),
                line!(),
                "missing targetId/sessionId/tabId for page-scoped message",
            ));
        };

        self.target_id_to_tab.get(target_id).copied().ok_or_else(|| {
            ffi_err(
                ZawraFfiStatus::UnknownTarget,
                "InspectorRouter::resolve_tab_id",
                file!(),
                line!(),
                format!("unknown targetId: {target_id}"),
            )
        })
    }

    fn intercept_screenshot(
        &self,
        id: Option<&Value>,
        tab_id: u32,
        params: Option<&Value>,
    ) -> RouterAction {
        let cmd = playwright::build_screenshot_shell_cmd(id, tab_id, params).to_string();
        self.emit_shell(&cmd);
        RouterAction::ShellCommand {
            action: "screenshot".to_owned(),
        }
    }

    /// Feeds raw `\0`-delimited bytes from the Zig control pipe into the router.
    pub fn feed_pipe_bytes(
        &mut self,
        chunk: &[u8],
    ) -> Result<(), crate::ffi_error::FfiErrorTuple> {
        let frames = self.decoder.push(chunk);
        let mut first_err: Option<crate::ffi_error::FfiErrorTuple> = None;

        for frame_result in frames {
            match frame_result {
                Err(frame_err) => {
                    if first_err.is_none() {
                        first_err = Some(frame_err.into_ffi_error());
                    }
                }
                Ok(frame_bytes) => {
                    let raw_json = match std::str::from_utf8(&frame_bytes) {
                        Ok(s) => s,
                        Err(e) => {
                            if first_err.is_none() {
                                first_err = Some(ffi_err(
                                    ZawraFfiStatus::InvalidUtf8,
                                    "InspectorRouter::feed_pipe_bytes",
                                    file!(),
                                    line!(),
                                    format!("frame contains invalid UTF-8: {e}"),
                                ));
                            }
                            continue;
                        }
                    };
                    if let Err(err) = self.route_incoming_json(raw_json)
                        && first_err.is_none()
                    {
                        first_err = Some(err);
                    }
                }
            }
        }

        match first_err {
            Some(err) => Err(err),
            None => Ok(()),
        }
    }

    /// Parses and routes a single JSON-RPC message string.
    ///
    /// * Playwright/Browser/Target dialect commands are handled by [`playwright`].
    /// * `Page.captureScreenshot` (direct or wrapped inside `Target.sendMessageToTarget`)
    ///   is intercepted and emitted to `on_shell_command` for pure-Vulkan `z-graphics` capture.
    /// * Direct page-scoped Inspector methods (`Runtime.*`, `DOM.*`, `Network.*`,
    ///   `Page.*`, `Console.*`) are forwarded using the original `raw_json`
    ///   bytes without re-serialization.
    pub fn route_incoming_json(
        &mut self,
        raw_json: &str,
    ) -> Result<RouterAction, crate::ffi_error::FfiErrorTuple> {
        playwright::check_json_bounds(raw_json)?;

        let msg: Value = serde_json::from_str(raw_json).map_err(|e| {
            ffi_err(
                ZawraFfiStatus::InvalidJson,
                "InspectorRouter::route_incoming_json",
                file!(),
                line!(),
                format!("malformed JSON-RPC payload: {e}"),
            )
        })?;

        if !msg.is_object() {
            return Err(ffi_err(
                ZawraFfiStatus::InvalidJson,
                "InspectorRouter::route_incoming_json",
                file!(),
                line!(),
                "JSON-RPC payload must be a JSON object",
            ));
        }

        let method = msg
            .get("method")
            .and_then(Value::as_str)
            .ok_or_else(|| {
                ffi_err(
                    ZawraFfiStatus::InvalidJson,
                    "InspectorRouter::route_incoming_json",
                    file!(),
                    line!(),
                    "JSON-RPC payload missing string 'method' field",
                )
            })?;
        let req_id = msg.get("id");
        let params = msg.get("params");

        if let Some(action) = playwright::dispatch_dialect_method(self, method, req_id, params)? {
            return Ok(action);
        }

        match method {
            "Page.captureScreenshot" => {
                let tab_id = self.resolve_tab_id(&msg)?;
                Ok(self.intercept_screenshot(req_id, tab_id, params))
            }
            "Target.sendMessageToTarget" => {
                let tab_id = self.resolve_tab_id(&msg)?;
                let inner_msg = params
                    .and_then(|p| p.get("message"))
                    .ok_or_else(|| {
                        ffi_err(
                            ZawraFfiStatus::InvalidJson,
                            "InspectorRouter::route_incoming_json",
                            file!(),
                            line!(),
                            "Target.sendMessageToTarget missing params.message",
                        )
                    })?;

                if let Some(inner_str) = inner_msg.as_str() {
                    playwright::check_json_bounds(inner_str)?;
                    let inner_val: Value = serde_json::from_str(inner_str).map_err(|e| {
                        ffi_err(
                            ZawraFfiStatus::InvalidJson,
                            "InspectorRouter::route_incoming_json",
                            file!(),
                            line!(),
                            format!(
                                "Target.sendMessageToTarget inner message is invalid JSON: {e}"
                            ),
                        )
                    })?;
                    if inner_val.get("method").and_then(Value::as_str)
                        == Some("Page.captureScreenshot")
                    {
                        let action = self.intercept_screenshot(
                            inner_val.get("id").or(req_id),
                            tab_id,
                            inner_val.get("params"),
                        );
                        if inner_val.get("id").is_some() && req_id.is_some() {
                            self.send_rpc_result(req_id, json!({}));
                        }
                        return Ok(action);
                    }
                    // Forward original slice with zero re-serialization.
                    self.emit_webkit(tab_id, inner_str.as_bytes())?;
                } else {
                    if !inner_msg.is_object() {
                        return Err(ffi_err(
                            ZawraFfiStatus::InvalidJson,
                            "InspectorRouter::route_incoming_json",
                            file!(),
                            line!(),
                            "Target.sendMessageToTarget params.message must be a JSON string or object",
                        ));
                    }
                    if inner_msg.get("method").and_then(Value::as_str)
                        == Some("Page.captureScreenshot")
                    {
                        let action = self.intercept_screenshot(
                            inner_msg.get("id").or(req_id),
                            tab_id,
                            inner_msg.get("params"),
                        );
                        if inner_msg.get("id").is_some() && req_id.is_some() {
                            self.send_rpc_result(req_id, json!({}));
                        }
                        return Ok(action);
                    }
                    let serialized = inner_msg.to_string();
                    self.emit_webkit(tab_id, serialized.as_bytes())?;
                }
                Ok(RouterAction::ForwardWebKit { tab_id })
            }
            m if is_page_scoped_method(m) => {
                let tab_id = self.resolve_tab_id(&msg)?;
                // Zero re-serialization: forward the caller's validated JSON bytes verbatim.
                self.emit_webkit(tab_id, raw_json.as_bytes())?;
                Ok(RouterAction::ForwardWebKit { tab_id })
            }
            other => Err(ffi_err(
                ZawraFfiStatus::InvalidArg,
                "InspectorRouter::route_incoming_json",
                file!(),
                line!(),
                format!("unsupported Inspector method: {other}"),
            )),
        }
    }

    /// Routes an outgoing event/response from WebKit's Inspector back to the pipe.
    pub fn on_webkit_inspector_event(
        &mut self,
        tab_id: u32,
        raw_json: &str,
    ) -> Result<(), crate::ffi_error::FfiErrorTuple> {
        playwright::check_json_bounds(raw_json)?;

        let target_id = self
            .targets
            .get(&tab_id)
            .map(|t| t.target_id.clone())
            .ok_or_else(|| {
                ffi_err(
                    ZawraFfiStatus::UnknownTarget,
                    "InspectorRouter::on_webkit_inspector_event",
                    file!(),
                    line!(),
                    format!("unknown tab_id {tab_id} for outgoing WebKit event"),
                )
            })?;

        let _: Value = serde_json::from_str(raw_json).map_err(|e| {
            ffi_err(
                ZawraFfiStatus::InvalidJson,
                "InspectorRouter::on_webkit_inspector_event",
                file!(),
                line!(),
                format!("invalid JSON from WebKit Inspector: {e}"),
            )
        })?;

        let envelope = json!({
            "method": "Target.dispatchMessageFromTarget",
            "params": {
                "targetId": target_id,
                "message": raw_json,
            }
        })
        .to_string();
        self.emit_pipe(envelope.as_bytes());
        Ok(())
    }
}

fn is_page_scoped_method(method: &str) -> bool {
    method.starts_with("Runtime.")
        || method.starts_with("DOM.")
        || method.starts_with("Network.")
        || method.starts_with("Page.")
        || method.starts_with("Console.")
}

// ============================================================================
// C-ABI Exports (all guarded by ffi_guard)
// ============================================================================

/// Creates a heap-allocated [`InspectorRouter`] after verifying ABI compatibility.
///
/// Returns null on error and populates the calling thread's last error slot.
///
/// # Safety
/// `callbacks` must be either null or point to a valid, initialized
/// [`ZawraInspectorCallbacks`] struct.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zawra_inspector_router_new(
    callbacks: *const ZawraInspectorCallbacks,
) -> *mut InspectorRouter {
    let mut out_ptr: *mut InspectorRouter = std::ptr::null_mut();
    let status = ffi_guard(
        "zawra_inspector_router_new",
        std::panic::AssertUnwindSafe(|| {
            if callbacks.is_null() {
                return Err(ffi_err(
                    ZawraFfiStatus::NullHandle,
                    "zawra_inspector_router_new",
                    file!(),
                    line!(),
                    "callbacks pointer is null",
                ));
            }

            // SAFETY: Checked non-null above; caller guarantees `callbacks` points
            // to an initialized `ZawraInspectorCallbacks` instance.
            let cb = unsafe { *callbacks };
            let expected_size = std::mem::size_of::<ZawraInspectorCallbacks>();
            if cb.abi_version != ZAWRA_INSPECTOR_ABI_VERSION || cb.struct_size != expected_size {
                return Err(ffi_err(
                    ZawraFfiStatus::AbiMismatch,
                    "zawra_inspector_router_new",
                    file!(),
                    line!(),
                    format!(
                        "ABI mismatch: expected version={ZAWRA_INSPECTOR_ABI_VERSION} size={expected_size}, got version={} size={}",
                        cb.abi_version, cb.struct_size
                    ),
                ));
            }

            out_ptr = Box::into_raw(Box::new(InspectorRouter::new(cb)));
            Ok(())
        }),
    );

    if status == ZawraFfiStatus::Ok.as_i32() {
        out_ptr
    } else {
        std::ptr::null_mut()
    }
}

/// Frees an [`InspectorRouter`] previously returned by [`zawra_inspector_router_new`].
///
/// Passing a null pointer is a safe no-op.
///
/// # Safety
/// `router` must be null or a unique pointer returned by
/// [`zawra_inspector_router_new`] that has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zawra_inspector_router_free(router: *mut InspectorRouter) {
    if router.is_null() {
        return;
    }
    let _ = ffi_guard("zawra_inspector_router_free", || {
        // SAFETY: Caller guarantees `router` came from `Box::into_raw` in
        // `zawra_inspector_router_new`. Check re-entrancy before freeing.
        let in_cb = unsafe { (*std::ptr::addr_of!((*router).in_callback)).load(Ordering::Acquire) };
        if in_cb {
            return Err(ffi_err(
                ZawraFfiStatus::NotReady,
                "zawra_inspector_router_free",
                file!(),
                line!(),
                "cannot free InspectorRouter from inside a C callback",
            ));
        }
        unsafe {
            drop(Box::from_raw(router));
        }
        Ok(())
    });
}

/// Feeds a chunk of raw `\0`-delimited bytes from the Zig control pipe.
///
/// # Safety
/// `router` must be a valid live router pointer. If `len > 0`, `data` must be
/// valid for reads of `len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zawra_inspector_router_feed_pipe(
    router: *mut InspectorRouter,
    data: *const u8,
    len: usize,
) -> i32 {
    ffi_guard("zawra_inspector_router_feed_pipe", || {
        if router.is_null() {
            return Err(ffi_err(
                ZawraFfiStatus::NullHandle,
                "zawra_inspector_router_feed_pipe",
                file!(),
                line!(),
                "router handle is null",
            ));
        }
        // SAFETY: Checked non-null above; read AtomicBool via raw field pointer before creating `&mut`.
        if unsafe { (*std::ptr::addr_of!((*router).in_callback)).load(Ordering::Acquire) } {
            return Err(ffi_err(
                ZawraFfiStatus::NotReady,
                "zawra_inspector_router_feed_pipe",
                file!(),
                line!(),
                "re-entrant call into InspectorRouter rejected",
            ));
        }
        if len > 0 && data.is_null() {
            return Err(ffi_err(
                ZawraFfiStatus::NullHandle,
                "zawra_inspector_router_feed_pipe",
                file!(),
                line!(),
                "data pointer is null with non-zero len",
            ));
        }
        let bytes = if len == 0 {
            &[]
        } else {
            // SAFETY: Checked non-null for `len > 0`; caller guarantees validity
            // for reads of `len` bytes during this call.
            unsafe { slice::from_raw_parts(data, len) }
        };
        // SAFETY: Checked non-null above; caller guarantees exclusive access.
        let router_ref = unsafe { &mut *router };
        router_ref.feed_pipe_bytes(bytes)
    })
}

/// Delivers an outgoing JSON-RPC event/response from WebKit's Inspector.
///
/// # Safety
/// `router` must be a valid live router pointer. If `len > 0`, `data` must be
/// valid for reads of `len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zawra_inspector_router_webkit_event(
    router: *mut InspectorRouter,
    tab_id: u32,
    data: *const u8,
    len: usize,
) -> i32 {
    ffi_guard("zawra_inspector_router_webkit_event", || {
        if router.is_null() {
            return Err(ffi_err(
                ZawraFfiStatus::NullHandle,
                "zawra_inspector_router_webkit_event",
                file!(),
                line!(),
                "router handle is null",
            ));
        }
        // SAFETY: Checked non-null above; read AtomicBool via raw field pointer before creating `&mut`.
        if unsafe { (*std::ptr::addr_of!((*router).in_callback)).load(Ordering::Acquire) } {
            return Err(ffi_err(
                ZawraFfiStatus::NotReady,
                "zawra_inspector_router_webkit_event",
                file!(),
                line!(),
                "re-entrant call into InspectorRouter rejected",
            ));
        }
        if len > 0 && data.is_null() {
            return Err(ffi_err(
                ZawraFfiStatus::NullHandle,
                "zawra_inspector_router_webkit_event",
                file!(),
                line!(),
                "data pointer is null with non-zero len",
            ));
        }
        let bytes = if len == 0 {
            &[]
        } else {
            // SAFETY: Checked non-null for `len > 0`; caller guarantees `data` is readable
            // for `len` bytes.
            unsafe { slice::from_raw_parts(data, len) }
        };
        let raw_json = std::str::from_utf8(bytes).map_err(|e| {
            ffi_err(
                ZawraFfiStatus::InvalidUtf8,
                "zawra_inspector_router_webkit_event",
                file!(),
                line!(),
                format!("WebKit event contains invalid UTF-8: {e}"),
            )
        })?;
        // SAFETY: Checked non-null above; caller guarantees exclusive access.
        let router_ref = unsafe { &mut *router };
        router_ref.on_webkit_inspector_event(tab_id, raw_json)
    })
}

/// Registers a page target (`tab_id` <-> `"page-<id>"`) in `context_id`.
///
/// # Safety
/// `router` must be a valid live router pointer. If `url_len > 0`, `url_ptr`
/// must be valid for reads of `url_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zawra_inspector_router_register_target(
    router: *mut InspectorRouter,
    tab_id: u32,
    context_id: u32,
    url_ptr: *const u8,
    url_len: usize,
) -> i32 {
    ffi_guard("zawra_inspector_router_register_target", || {
        if router.is_null() {
            return Err(ffi_err(
                ZawraFfiStatus::NullHandle,
                "zawra_inspector_router_register_target",
                file!(),
                line!(),
                "router handle is null",
            ));
        }
        // SAFETY: Checked non-null above; read AtomicBool via raw field pointer before creating `&mut`.
        if unsafe { (*std::ptr::addr_of!((*router).in_callback)).load(Ordering::Acquire) } {
            return Err(ffi_err(
                ZawraFfiStatus::NotReady,
                "zawra_inspector_router_register_target",
                file!(),
                line!(),
                "re-entrant call into InspectorRouter rejected",
            ));
        }
        if url_len > playwright::MAX_STRING_FIELD_BYTES {
            return Err(ffi_err(
                ZawraFfiStatus::InvalidArg,
                "zawra_inspector_router_register_target",
                file!(),
                line!(),
                format!(
                    "url_len exceeded MAX_STRING_FIELD_BYTES ({url_len} > {})",
                    playwright::MAX_STRING_FIELD_BYTES
                ),
            ));
        }
        let url = if url_len == 0 {
            "about:blank"
        } else {
            if url_ptr.is_null() {
                return Err(ffi_err(
                    ZawraFfiStatus::NullHandle,
                    "zawra_inspector_router_register_target",
                    file!(),
                    line!(),
                    "url_ptr is null with non-zero url_len",
                ));
            }
            // SAFETY: Checked non-null above; caller guarantees readability.
            let bytes = unsafe { slice::from_raw_parts(url_ptr, url_len) };
            std::str::from_utf8(bytes).map_err(|e| {
                ffi_err(
                    ZawraFfiStatus::InvalidUtf8,
                    "zawra_inspector_router_register_target",
                    file!(),
                    line!(),
                    format!("target URL contains invalid UTF-8: {e}"),
                )
            })?
        };
        // SAFETY: Checked non-null above; caller guarantees exclusive access.
        let router_ref = unsafe { &mut *router };
        let _ = router_ref.register_target(tab_id, context_id, url)?;
        Ok(())
    })
}

/// Unregisters a page target by `tab_id`.
///
/// # Safety
/// `router` must be a valid live router pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zawra_inspector_router_unregister_target(
    router: *mut InspectorRouter,
    tab_id: u32,
) -> i32 {
    ffi_guard("zawra_inspector_router_unregister_target", || {
        if router.is_null() {
            return Err(ffi_err(
                ZawraFfiStatus::NullHandle,
                "zawra_inspector_router_unregister_target",
                file!(),
                line!(),
                "router handle is null",
            ));
        }
        // SAFETY: Checked non-null above; read AtomicBool via raw field pointer before creating `&mut`.
        if unsafe { (*std::ptr::addr_of!((*router).in_callback)).load(Ordering::Acquire) } {
            return Err(ffi_err(
                ZawraFfiStatus::NotReady,
                "zawra_inspector_router_unregister_target",
                file!(),
                line!(),
                "re-entrant call into InspectorRouter rejected",
            ));
        }
        // SAFETY: Checked non-null above; caller guarantees exclusive access.
        let router_ref = unsafe { &mut *router };
        if router_ref.unregister_target(tab_id).is_none() {
            return Err(ffi_err(
                ZawraFfiStatus::UnknownTarget,
                "zawra_inspector_router_unregister_target",
                file!(),
                line!(),
                format!("unknown tab_id {tab_id}"),
            ));
        }
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ffi_error::{
        clear_last_error, last_error_formatted, zawra_ffi_abi_verify, zawra_ffi_last_error_copy,
    };

    #[derive(Default)]
    struct Capture {
        pipe: Vec<String>,
        webkit: Vec<(u32, String)>,
        shell: Vec<String>,
    }

    extern "C" fn cap_pipe(ptr: *const u8, len: usize, user_data: *mut c_void) {
        // SAFETY: Test passes a valid `&mut Capture` pointer and `ptr..ptr+len` is valid UTF-8.
        let cap = unsafe { &mut *(user_data.cast::<Capture>()) };
        let bytes = unsafe { slice::from_raw_parts(ptr, len) };
        cap.pipe.push(String::from_utf8(bytes.to_vec()).unwrap());
    }

    extern "C" fn cap_webkit(tab_id: u32, ptr: *const u8, len: usize, user_data: *mut c_void) {
        // SAFETY: Test passes a valid `&mut Capture` pointer and `ptr..ptr+len` is valid UTF-8.
        let cap = unsafe { &mut *(user_data.cast::<Capture>()) };
        let bytes = unsafe { slice::from_raw_parts(ptr, len) };
        cap.webkit
            .push((tab_id, String::from_utf8(bytes.to_vec()).unwrap()));
    }

    extern "C" fn cap_shell(ptr: *const u8, len: usize, user_data: *mut c_void) {
        // SAFETY: Test passes a valid `&mut Capture` pointer and `ptr..ptr+len` is valid UTF-8.
        let cap = unsafe { &mut *(user_data.cast::<Capture>()) };
        let bytes = unsafe { slice::from_raw_parts(ptr, len) };
        cap.shell.push(String::from_utf8(bytes.to_vec()).unwrap());
    }

    fn make_callbacks(cap: &mut Capture) -> ZawraInspectorCallbacks {
        ZawraInspectorCallbacks {
            abi_version: ZAWRA_INSPECTOR_ABI_VERSION,
            struct_size: std::mem::size_of::<ZawraInspectorCallbacks>(),
            user_data: (cap as *mut Capture).cast::<c_void>(),
            on_send_pipe: Some(cap_pipe),
            on_send_webkit_inspector: Some(cap_webkit),
            on_shell_command: Some(cap_shell),
        }
    }

    #[cfg(target_pointer_width = "64")]
    #[test]
    fn callbacks_abi_v1_size_is_48() {
        assert_eq!(std::mem::size_of::<ZawraInspectorCallbacks>(), 48);
    }

    #[test]
    fn abi_verify_pass_and_mismatch() {
        let size = std::mem::size_of::<ZawraInspectorCallbacks>();
        assert_eq!(
            zawra_ffi_abi_verify(ZAWRA_INSPECTOR_ABI_VERSION, size),
            ZawraFfiStatus::Ok.as_i32()
        );
        assert!(last_error_formatted().is_empty());

        assert_eq!(
            zawra_ffi_abi_verify(ZAWRA_INSPECTOR_ABI_VERSION + 1, size),
            ZawraFfiStatus::AbiMismatch.as_i32()
        );
        assert!(last_error_formatted().contains("AbiMismatch"));

        assert_eq!(
            zawra_ffi_abi_verify(ZAWRA_INSPECTOR_ABI_VERSION, size + 8),
            ZawraFfiStatus::AbiMismatch.as_i32()
        );
    }

    #[test]
    fn panic_firewall_catches_panic_cleanly() {
        clear_last_error();
        let rc = ffi_guard(
            "test_panicking_fn",
            || -> Result<(), crate::ffi_error::FfiErrorTuple> {
                panic!("boom inside ffi");
            },
        );
        assert_eq!(rc, ZawraFfiStatus::InternalPanic.as_i32());

        let mut buf = vec![0u8; 256];
        // SAFETY: `buf` has capacity 256 bytes and does not overlap TLS.
        let n = unsafe { zawra_ffi_last_error_copy(buf.as_mut_ptr(), buf.len()) };
        assert_eq!(buf[n], 0);
        let text = std::str::from_utf8(&buf[..n]).unwrap();
        assert!(
            text.starts_with("[InternalPanic] rust::test_panicking_fn ("),
            "{text}"
        );
        assert!(text.contains("boom inside ffi"), "{text}");
    }

    #[test]
    fn last_error_detail_formatting_and_truncation() {
        clear_last_error();
        crate::ffi_error::set_last_error(
            ZawraFfiStatus::UnknownTarget,
            "route_msg",
            "src/inspector/mod.rs",
            42,
            "target page-99 missing",
        );
        let expected =
            "[UnknownTarget] rust::route_msg (src/inspector/mod.rs:42): target page-99 missing";
        assert_eq!(last_error_formatted(), expected);

        let mut small = vec![0u8; 16];
        // SAFETY: `small` is 16 writable bytes.
        let n = unsafe { zawra_ffi_last_error_copy(small.as_mut_ptr(), small.len()) };
        assert_eq!(n, 15);
        assert_eq!(small[15], 0);
        assert_eq!(std::str::from_utf8(&small[..n]).unwrap(), "[UnknownTarget]");
    }

    #[test]
    fn frame_decoder_partial_and_multi_frame() {
        let mut dec = FrameDecoder::new();
        assert!(dec.push(b"{\"id\":1").is_empty());
        assert_eq!(dec.buffered_len(), 7);

        let out = dec.push(b"}\0{\"id\":2}\0{\"id\":3}");
        assert_eq!(out.len(), 2);
        assert_eq!(out[0].as_ref().unwrap(), b"{\"id\":1}");
        assert_eq!(out[1].as_ref().unwrap(), b"{\"id\":2}");
        assert_eq!(dec.buffered_len(), 8);

        let tail = dec.push(b"\0");
        assert_eq!(tail.len(), 1);
        assert_eq!(tail[0].as_ref().unwrap(), b"{\"id\":3}");
        assert_eq!(dec.buffered_len(), 0);
    }

    #[test]
    fn frame_decoder_rejects_oversized_and_resyncs() {
        let mut dec = FrameDecoder::new();
        let big = vec![b'a'; MAX_FRAME_BYTES + 10];
        let out = dec.push(&big);
        assert_eq!(out.len(), 1);
        assert!(matches!(out[0], Err(FrameError::TooLarge { .. })));
        assert!(dec.is_discarding());

        // Trailing bytes before NUL are drained, then the next valid frame decodes.
        let resync = dec.push(b"junk\0{\"ok\":true}\0");
        assert!(!dec.is_discarding());
        assert_eq!(resync.len(), 1);
        assert_eq!(resync[0].as_ref().unwrap(), b"{\"ok\":true}");
    }

    #[test]
    fn malformed_and_oversized_inputs_rejected() {
        let mut cap = Capture::default();
        let cb = make_callbacks(&mut cap);
        let mut router = InspectorRouter::new(cb);

        // Malformed JSON via pipe.
        let err = router.feed_pipe_bytes(b"{not-json}\0").unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidJson);

        // Non-object JSON.
        let err = router.route_incoming_json("[1,2,3]").unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidJson);

        // Missing method.
        let err = router.route_incoming_json(r#"{"id":1}"#).unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidJson);

        // Oversized direct JSON-RPC payload.
        let oversized = "x".repeat(MAX_FRAME_BYTES + 1);
        let err = router.route_incoming_json(&oversized).unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::FrameTooLarge);

        // Deeply nested JSON rejected before serde recursion.
        let depth = playwright::MAX_JSON_DEPTH + 4;
        let deep = format!("{}{}", "{".repeat(depth), "}".repeat(depth));
        let err = router.route_incoming_json(&deep).unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidJson);

        // Overlong string parameter rejected.
        let huge_proxy = "http://".to_owned() + &"a".repeat(playwright::MAX_STRING_FIELD_BYTES + 1);
        let req = json!({
            "id": 9,
            "method": "Playwright.createContext",
            "params": { "proxyServer": huge_proxy }
        })
        .to_string();
        let err = router.route_incoming_json(&req).unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidArg);

        // Invalid boolean type in createContext.
        let err = router
            .route_incoming_json(
                r#"{"id":10,"method":"Playwright.createContext","params":{"isIncognito":"yes"}}"#,
            )
            .unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidArg);

        // Invalid UTF-8 in pipe frame.
        let err = router.feed_pipe_bytes(&[0xff, 0xfe, 0x00]).unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidUtf8);

        // Unsupported method.
        let err = router
            .route_incoming_json(r#"{"id":11,"method":"Unknown.doThing"}"#)
            .unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidArg);
    }

    #[test]
    fn playwright_enable_get_info_and_browser_aliases() {
        let mut cap = Capture::default();
        let cb = make_callbacks(&mut cap);
        let mut router = InspectorRouter::new(cb);

        // Playwright.enable returns {}.
        assert_eq!(
            router
                .route_incoming_json(r#"{"id":1,"method":"Playwright.enable"}"#)
                .unwrap(),
            RouterAction::SendPipe
        );
        let enable_resp: Value = serde_json::from_str(cap.pipe.last().unwrap()).unwrap();
        assert_eq!(enable_resp, json!({ "id": 1, "result": {} }));

        // Playwright.getInfo returns engine/version metadata.
        assert_eq!(
            router
                .route_incoming_json(r#"{"id":2,"method":"Playwright.getInfo"}"#)
                .unwrap(),
            RouterAction::SendPipe
        );
        let info_resp: Value = serde_json::from_str(cap.pipe.last().unwrap()).unwrap();
        assert_eq!(info_resp["id"], 2);
        assert_eq!(info_resp["result"]["engine"], "WebKit");
        assert_eq!(info_resp["result"]["product"], playwright::ZAWRA_PRODUCT);
        assert_eq!(
            info_resp["result"]["protocolVersion"],
            playwright::PLAYWRIGHT_PROTOCOL_VERSION
        );
        assert_eq!(info_resp["result"]["abiVersion"], ZAWRA_INSPECTOR_ABI_VERSION);

        // Browser.getVersion alias.
        assert_eq!(
            router
                .route_incoming_json(r#"{"id":3,"method":"Browser.getVersion"}"#)
                .unwrap(),
            RouterAction::SendPipe
        );
        let ver_resp: Value = serde_json::from_str(cap.pipe.last().unwrap()).unwrap();
        assert_eq!(ver_resp["id"], 3);
        assert_eq!(ver_resp["result"]["product"], playwright::ZAWRA_PRODUCT);
        assert_eq!(ver_resp["result"]["jsVersion"], playwright::ZAWRA_JS_VERSION);

        // Playwright.close emits {"cmd":"close_browser"}.
        assert_eq!(
            router
                .route_incoming_json(r#"{"id":4,"method":"Playwright.close"}"#)
                .unwrap(),
            RouterAction::ShellCommand {
                action: "close_browser".to_owned()
            }
        );
        let close_cmd: Value = serde_json::from_str(cap.shell.last().unwrap()).unwrap();
        assert_eq!(close_cmd, json!({ "cmd": "close_browser" }));
        let close_resp: Value = serde_json::from_str(cap.pipe.last().unwrap()).unwrap();
        assert_eq!(close_resp, json!({ "id": 4, "result": {} }));

        // Browser.close alias emits {"cmd":"close_browser"}.
        assert_eq!(
            router
                .route_incoming_json(r#"{"id":5,"method":"Browser.close"}"#)
                .unwrap(),
            RouterAction::ShellCommand {
                action: "close_browser".to_owned()
            }
        );
        let bclose_cmd: Value = serde_json::from_str(cap.shell.last().unwrap()).unwrap();
        assert_eq!(bclose_cmd, json!({ "cmd": "close_browser" }));
        let bclose_resp: Value = serde_json::from_str(cap.pipe.last().unwrap()).unwrap();
        assert_eq!(bclose_resp, json!({ "id": 5, "result": {} }));
    }

    #[test]
    fn context_lifecycle_options_and_teardown() {
        let mut cap = Capture::default();
        let cb = make_callbacks(&mut cap);
        let mut router = InspectorRouter::new(cb);

        // Enable auto-attach first so targetCreated/targetDestroyed fire automatically.
        assert_eq!(
            router
                .route_incoming_json(
                    r#"{"id":1,"method":"Target.setAutoAttach","params":{"autoAttach":true}}"#
                )
                .unwrap(),
            RouterAction::SendPipe
        );
        assert!(router.auto_attach());

        // Create context 1 with proxyServer, acceptDownloads, isIncognito.
        assert_eq!(
            router
                .route_incoming_json(
                    r#"{"id":2,"method":"Playwright.createContext","params":{"proxyServer":"http://127.0.0.1:8080","acceptDownloads":true,"isIncognito":true}}"#
                )
                .unwrap(),
            RouterAction::ShellCommand {
                action: "create_context".to_owned()
            }
        );
        let ctx1_cmd: Value = serde_json::from_str(cap.shell.last().unwrap()).unwrap();
        assert_eq!(ctx1_cmd["cmd"], "create_context");
        assert_eq!(ctx1_cmd["context_id"], 1);
        assert_eq!(ctx1_cmd["browserContextId"], "ctx-1");
        assert_eq!(ctx1_cmd["proxyServer"], "http://127.0.0.1:8080");
        assert_eq!(ctx1_cmd["acceptDownloads"], true);
        assert_eq!(ctx1_cmd["isIncognito"], true);

        let ctx1_resp: Value = serde_json::from_str(cap.pipe.last().unwrap()).unwrap();
        assert_eq!(
            ctx1_resp,
            json!({ "id": 2, "result": { "browserContextId": "ctx-1" } })
        );
        assert!(!router.contexts[&1].persistent);

        // Create context 2 with defaults (isIncognito defaults to true, no proxyServer).
        router
            .route_incoming_json(r#"{"id":3,"method":"Playwright.createContext"}"#)
            .unwrap();
        let ctx2_resp: Value = serde_json::from_str(cap.pipe.last().unwrap()).unwrap();
        assert_eq!(ctx2_resp["result"]["browserContextId"], "ctx-2");

        // Create two pages inside ctx-1 and one inside ctx-2.
        router
            .route_incoming_json(
                r#"{"id":4,"method":"Playwright.createPage","params":{"browserContextId":"ctx-1","url":"https://a.example"}}"#,
            )
            .unwrap();
        router
            .route_incoming_json(
                r#"{"id":5,"method":"Playwright.createPage","params":{"browserContextId":"ctx-1","url":"https://b.example"}}"#,
            )
            .unwrap();
        router
            .route_incoming_json(
                r#"{"id":6,"method":"Playwright.createPage","params":{"browserContextId":"ctx-2","url":"https://c.example"}}"#,
            )
            .unwrap();

        let page1_cmd: Value = serde_json::from_str(&cap.shell[2]).unwrap();
        assert_eq!(page1_cmd["cmd"], "create_page");
        assert_eq!(page1_cmd["browserContextId"], "ctx-1");
        assert_eq!(page1_cmd["targetId"], "page-1");

        // Verify Target.targetCreated was emitted for page-1, page-2, page-3.
        let created_ids: Vec<String> = cap
            .pipe
            .iter()
            .filter_map(|s| serde_json::from_str::<Value>(s).ok())
            .filter(|v| v.get("method").and_then(Value::as_str) == Some("Target.targetCreated"))
            .filter_map(|v| {
                v["params"]["targetInfo"]["targetId"]
                    .as_str()
                    .map(str::to_owned)
            })
            .collect();
        assert_eq!(created_ids, vec!["page-1", "page-2", "page-3"]);

        // Delete ctx-1: removes page-1 and page-2, keeps page-3, emits delete_context + targetDestroyed.
        assert_eq!(
            router
                .route_incoming_json(
                    r#"{"id":7,"method":"Playwright.deleteContext","params":{"browserContextId":"ctx-1"}}"#
                )
                .unwrap(),
            RouterAction::ShellCommand {
                action: "delete_context".to_owned()
            }
        );
        assert!(!router.contexts.contains_key(&1));
        assert!(!router.targets.contains_key(&1));
        assert!(!router.targets.contains_key(&2));
        assert!(router.targets.contains_key(&3));

        let del_cmd: Value = serde_json::from_str(cap.shell.last().unwrap()).unwrap();
        assert_eq!(del_cmd["cmd"], "delete_context");
        assert_eq!(del_cmd["context_id"], 1);
        assert_eq!(del_cmd["browserContextId"], "ctx-1");

        let destroyed_ids: Vec<String> = cap
            .pipe
            .iter()
            .filter_map(|s| serde_json::from_str::<Value>(s).ok())
            .filter(|v| v.get("method").and_then(Value::as_str) == Some("Target.targetDestroyed"))
            .filter_map(|v| v["params"]["targetId"].as_str().map(str::to_owned))
            .collect();
        assert_eq!(destroyed_ids, vec!["page-1", "page-2"]);

        // Deleting default context 0 is rejected (both "ctx-0" and "0").
        for bad in [r#""ctx-0""#, r#""0""#, "0"] {
            let req = format!(
                r#"{{"id":8,"method":"Playwright.deleteContext","params":{{"browserContextId":{bad}}}}}"#
            );
            assert_eq!(
                router.route_incoming_json(&req).unwrap_err().0,
                ZawraFfiStatus::InvalidArg
            );
        }

        // Deleting unknown context returns UnknownTarget.
        assert_eq!(
            router
                .route_incoming_json(
                    r#"{"id":9,"method":"Playwright.deleteContext","params":{"browserContextId":"ctx-99"}}"#
                )
                .unwrap_err()
                .0,
            ZawraFfiStatus::UnknownTarget
        );
    }

    #[test]
    fn set_auto_attach_emits_existing_targets() {
        let mut cap = Capture::default();
        let cb = make_callbacks(&mut cap);
        let mut router = InspectorRouter::new(cb);

        // Register targets while auto_attach is false -> no events emitted.
        router.register_target(10, 0, "https://ten.example").unwrap();
        router.register_target(20, 0, "https://twenty.example").unwrap();
        assert!(cap.pipe.is_empty());

        // Enable auto_attach -> emits Target.targetCreated for both existing targets.
        router
            .route_incoming_json(
                r#"{"id":1,"method":"Target.setAutoAttach","params":{"autoAttach":true}}"#,
            )
            .unwrap();

        let created_ids: Vec<String> = cap
            .pipe
            .iter()
            .filter_map(|s| serde_json::from_str::<Value>(s).ok())
            .filter(|v| v.get("method").and_then(Value::as_str) == Some("Target.targetCreated"))
            .filter_map(|v| {
                v["params"]["targetInfo"]["targetId"]
                    .as_str()
                    .map(str::to_owned)
            })
            .collect();
        assert_eq!(created_ids, vec!["page-10", "page-20"]);
    }

    #[test]
    fn screenshot_interception_direct_and_via_send_message_to_target() {
        let mut cap = Capture::default();
        let cb = make_callbacks(&mut cap);
        let mut router = InspectorRouter::new(cb);
        router.register_target(7, 0, "https://shot.example").unwrap();

        // 1. Direct Page.captureScreenshot.
        let direct = r#"{"id":42,"method":"Page.captureScreenshot","targetId":"page-7","params":{"format":"png","fullPage":true}}"#;
        assert_eq!(
            router.route_incoming_json(direct).unwrap(),
            RouterAction::ShellCommand {
                action: "screenshot".to_owned()
            }
        );
        assert!(cap.webkit.is_empty(), "screenshot must not go to WebKit");
        let cmd1: Value = serde_json::from_str(cap.shell.last().unwrap()).unwrap();
        assert_eq!(cmd1["cmd"], "screenshot");
        assert_eq!(cmd1["id"], 42);
        assert_eq!(cmd1["tab_id"], 7);
        assert_eq!(cmd1["format"], "png");
        assert_eq!(cmd1["fullPage"], true);

        // 2. Wrapped inside Target.sendMessageToTarget (string inner payload).
        let inner_str = r#"{"id":43,"method":"Page.captureScreenshot","params":{"format":"jpeg","quality":80}}"#;
        let wrapped_str = json!({
            "id": 99,
            "method": "Target.sendMessageToTarget",
            "params": {
                "targetId": "page-7",
                "message": inner_str,
            }
        })
        .to_string();
        assert_eq!(
            router.route_incoming_json(&wrapped_str).unwrap(),
            RouterAction::ShellCommand {
                action: "screenshot".to_owned()
            }
        );
        assert!(cap.webkit.is_empty(), "wrapped screenshot must not go to WebKit");
        let cmd2: Value = serde_json::from_str(cap.shell.last().unwrap()).unwrap();
        assert_eq!(cmd2["cmd"], "screenshot");
        assert_eq!(cmd2["id"], 43);
        assert_eq!(cmd2["tab_id"], 7);
        assert_eq!(cmd2["format"], "jpeg");
        assert_eq!(cmd2["quality"], 80);

        // 3. Wrapped inside Target.sendMessageToTarget (object inner payload).
        let wrapped_obj = json!({
            "id": 100,
            "method": "Target.sendMessageToTarget",
            "params": {
                "targetId": "page-7",
                "message": {
                    "id": 44,
                    "method": "Page.captureScreenshot",
                    "params": { "clip": { "x": 0, "y": 0, "width": 100, "height": 50 } }
                }
            }
        })
        .to_string();
        assert_eq!(
            router.route_incoming_json(&wrapped_obj).unwrap(),
            RouterAction::ShellCommand {
                action: "screenshot".to_owned()
            }
        );
        assert!(cap.webkit.is_empty(), "object screenshot must not go to WebKit");
        let cmd3: Value = serde_json::from_str(cap.shell.last().unwrap()).unwrap();
        assert_eq!(cmd3["cmd"], "screenshot");
        assert_eq!(cmd3["id"], 44);
        assert_eq!(cmd3["tab_id"], 7);
        assert_eq!(cmd3["clip"]["width"], 100);
    }

    #[test]
    fn zero_reserialization_and_outgoing_webkit_event() {
        let mut cap = Capture::default();
        let cb = make_callbacks(&mut cap);
        let mut router = InspectorRouter::new(cb);
        router.register_target(1, 0, "https://example.com").unwrap();

        // Direct page-scoped JSON-RPC is forwarded verbatim.
        let raw_dom = r#"{ "id" : 4 , "method" : "Runtime.evaluate" , "targetId" : "page-1" , "params" : { "expression" : "1+1" } }"#;
        assert_eq!(
            router.route_incoming_json(raw_dom).unwrap(),
            RouterAction::ForwardWebKit { tab_id: 1 }
        );
        assert_eq!(cap.webkit.last().unwrap().0, 1);
        assert_eq!(cap.webkit.last().unwrap().1, raw_dom);

        // Target.sendMessageToTarget unwraps non-screenshot inner string verbatim.
        let inner = r#"{ "id" : 5 , "method" : "DOM.getDocument" }"#;
        let wrap = json!({
            "id": 6,
            "method": "Target.sendMessageToTarget",
            "params": {
                "targetId": "page-1",
                "message": inner,
            }
        })
        .to_string();
        assert_eq!(
            router.route_incoming_json(&wrap).unwrap(),
            RouterAction::ForwardWebKit { tab_id: 1 }
        );
        assert_eq!(cap.webkit.last().unwrap().1, inner);

        // Outgoing WebKit event routes back wrapped in Target.dispatchMessageFromTarget.
        router
            .on_webkit_inspector_event(1, r#"{"method":"Console.messageAdded","params":{}}"#)
            .unwrap();
        assert!(
            cap.pipe
                .last()
                .unwrap()
                .contains("Target.dispatchMessageFromTarget")
        );

        // Unknown target fails cleanly with UnknownTarget.
        let err = router
            .route_incoming_json(r#"{"id":8,"method":"Page.reload","targetId":"page-404"}"#)
            .unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::UnknownTarget);
    }

    #[test]
    fn rejects_duplicate_json_object_keys() {
        let mut cap = Capture::default();
        let cb = make_callbacks(&mut cap);
        let mut router = InspectorRouter::new(cb);

        let err = router
            .route_incoming_json(r#"{"id":1,"method":"Playwright.enable","id":2}"#)
            .unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidJson);
        assert!(err.4.contains("duplicate"), "{}", err.4);

        // Escaped duplicate key (\u0069d == id).
        let err = router
            .route_incoming_json(r#"{"id":1,"method":"Playwright.enable","\u0069d":2}"#)
            .unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidJson);
        assert!(err.4.contains("duplicate"), "{}", err.4);

        // Same key name in different nested objects is allowed.
        assert!(
            playwright::check_json_bounds(
                r#"{"id":1,"params":{"id":2,"nested":{"id":3}}}"#
            )
            .is_ok()
        );
    }

    #[test]
    fn screenshot_interception_sends_outer_ack_when_inner_has_id() {
        let mut cap = Capture::default();
        let cb = make_callbacks(&mut cap);
        let mut router = InspectorRouter::new(cb);
        router.register_target(7, 0, "https://shot.example").unwrap();

        // String inner payload with id -> outer ack {"id": 99, "result": {}} emitted on pipe.
        let inner_str = r#"{"id":43,"method":"Page.captureScreenshot","params":{"format":"png"}}"#;
        let wrapped_str = json!({
            "id": 99,
            "method": "Target.sendMessageToTarget",
            "params": {
                "targetId": "page-7",
                "message": inner_str,
            }
        })
        .to_string();
        assert_eq!(
            router.route_incoming_json(&wrapped_str).unwrap(),
            RouterAction::ShellCommand {
                action: "screenshot".to_owned()
            }
        );
        let ack_str: Value = serde_json::from_str(cap.pipe.last().unwrap()).unwrap();
        assert_eq!(ack_str, json!({ "id": 99, "result": {} }));

        // Object inner payload with id -> outer ack {"id": 100, "result": {}} emitted on pipe.
        let wrapped_obj = json!({
            "id": 100,
            "method": "Target.sendMessageToTarget",
            "params": {
                "targetId": "page-7",
                "message": {
                    "id": 44,
                    "method": "Page.captureScreenshot",
                }
            }
        })
        .to_string();
        assert_eq!(
            router.route_incoming_json(&wrapped_obj).unwrap(),
            RouterAction::ShellCommand {
                action: "screenshot".to_owned()
            }
        );
        let ack_obj: Value = serde_json::from_str(cap.pipe.last().unwrap()).unwrap();
        assert_eq!(ack_obj, json!({ "id": 100, "result": {} }));
    }

    #[test]
    fn id_allocators_error_on_u32_max_exhaustion() {
        let mut cap = Capture::default();
        let cb = make_callbacks(&mut cap);
        let mut router = InspectorRouter::new(cb);

        router.next_context_id = u32::MAX;
        let err = router
            .route_incoming_json(r#"{"id":1,"method":"Playwright.createContext"}"#)
            .unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidArg);
        assert!(err.4.contains("exhausted"), "{}", err.4);

        router.next_tab_id = u32::MAX;
        let err = router
            .route_incoming_json(r#"{"id":2,"method":"Playwright.createPage"}"#)
            .unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidArg);
        assert!(err.4.contains("exhausted"), "{}", err.4);
    }

    #[test]
    fn register_target_url_len_and_webkit_event_empty_len_guards() {
        let mut cap = Capture::default();
        let cb = make_callbacks(&mut cap);
        // SAFETY: Test owns router pointer until freed below.
        let router = unsafe { zawra_inspector_router_new(&cb) };
        assert!(!router.is_null());

        let overlong = vec![b'a'; playwright::MAX_STRING_FIELD_BYTES + 1];
        let rc = unsafe {
            zawra_inspector_router_register_target(
                router,
                1,
                0,
                overlong.as_ptr(),
                overlong.len(),
            )
        };
        assert_eq!(rc, ZawraFfiStatus::InvalidArg.as_i32());

        // len == 0 with null data returns InvalidJson (not NullHandle).
        let rc_empty = unsafe { zawra_inspector_router_webkit_event(router, 1, std::ptr::null(), 0) };
        assert_ne!(rc_empty, ZawraFfiStatus::NullHandle.as_i32());

        unsafe { zawra_inspector_router_free(router) };
    }

    struct ReentrantState {
        router: *mut InspectorRouter,
        reentry_rc: i32,
    }

    extern "C" fn reentrant_pipe_cb(_ptr: *const u8, _len: usize, user_data: *mut c_void) {
        // SAFETY: Test passes valid `&mut ReentrantState`.
        let st = unsafe { &mut *(user_data.cast::<ReentrantState>()) };
        let frame = br#"{"id":2,"method":"Playwright.enable"}"#;
        let mut buf = frame.to_vec();
        buf.push(0);
        // SAFETY: Calling C-ABI entrypoint to verify re-entry is rejected with NotReady.
        st.reentry_rc = unsafe { zawra_inspector_router_feed_pipe(st.router, buf.as_ptr(), buf.len()) };
    }

    #[test]
    fn reentrant_c_callback_is_rejected_with_not_ready() {
        let mut st = ReentrantState {
            router: std::ptr::null_mut(),
            reentry_rc: -1,
        };
        let cb = ZawraInspectorCallbacks {
            abi_version: ZAWRA_INSPECTOR_ABI_VERSION,
            struct_size: std::mem::size_of::<ZawraInspectorCallbacks>(),
            user_data: (&mut st as *mut ReentrantState).cast::<c_void>(),
            on_send_pipe: Some(reentrant_pipe_cb),
            on_send_webkit_inspector: None,
            on_shell_command: None,
        };
        // SAFETY: Test owns router pointer until freed below.
        let router = unsafe { zawra_inspector_router_new(&cb) };
        assert!(!router.is_null());
        st.router = router;

        let frame = br#"{"id":1,"method":"Playwright.enable"}"#;
        let mut buf = frame.to_vec();
        buf.push(0);
        let rc = unsafe { zawra_inspector_router_feed_pipe(router, buf.as_ptr(), buf.len()) };
        assert_eq!(rc, ZawraFfiStatus::Ok.as_i32());
        assert_eq!(st.reentry_rc, ZawraFfiStatus::NotReady.as_i32());

        unsafe { zawra_inspector_router_free(router) };
    }
}
