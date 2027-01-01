//! Memory-safe Rust Inspector Router for Zawra's `\0`-delimited JSON-RPC pipe.
//!
//! Responsibilities:
//! - Bounds-checked `\0`-delimited frame decoding (`MAX_FRAME_BYTES = 4 MiB`)
//!   with partial chunk buffering, multi-frame extraction, and oversized frame
//!   rejection + drain-to-next-NUL resynchronization.
//! - Browser context registry (`0` = default persistent, `1+` = private).
//! - Target registry mapping `tab_id: u32` <-> `"page-<id>"` and `context_id`.
//! - Routing of `Playwright.*` / `Target.sendMessageToTarget` browser commands
//!   and zero-re-serialization forwarding of direct page-scoped Inspector
//!   JSON-RPC (`Runtime.*`, `DOM.*`, `Network.*`, `Page.*`, `Console.*`).
//! - Outgoing WebKit Inspector event wrapping back to the pipe callback.

use std::collections::HashMap;
use std::ffi::c_void;
use std::slice;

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
    /// Dispatched a shell command to Zig (and replied over the pipe).
    ShellCommand { action: String },
}

/// Memory-safe router bridging Zig pipe I/O and WebKit's single Inspector channel.
pub struct InspectorRouter {
    pub contexts: HashMap<u32, ContextInfo>,
    pub targets: HashMap<u32, TargetInfo>,
    target_id_to_tab: HashMap<String, u32>,
    next_context_id: u32,
    next_tab_id: u32,
    pub next_req_id: i64,
    decoder: FrameDecoder,
    callbacks: ZawraInspectorCallbacks,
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
            decoder: FrameDecoder::new(),
            callbacks,
        }
    }

    /// Registers (or updates) a page target mapping `tab_id` <-> `"page-<id>"`.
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
            self.next_tab_id = tab_id.saturating_add(1);
        }
        self.target_id_to_tab.insert(target_id, tab_id);
        self.targets.insert(tab_id, info.clone());
        Ok(info)
    }

    /// Unregisters a page target by `tab_id`.
    pub fn unregister_target(&mut self, tab_id: u32) -> Option<TargetInfo> {
        let removed = self.targets.remove(&tab_id)?;
        self.target_id_to_tab.remove(&removed.target_id);
        Some(removed)
    }

    /// Allocates a monotonically increasing internal request ID.
    pub fn alloc_req_id(&mut self) -> i64 {
        let id = self.next_req_id;
        self.next_req_id = self.next_req_id.saturating_add(1);
        id
    }

    fn emit_pipe(&self, json_bytes: &[u8]) {
        if let Some(cb) = self.callbacks.on_send_pipe {
            cb(json_bytes.as_ptr(), json_bytes.len(), self.callbacks.user_data);
        }
    }

    fn emit_webkit(&self, tab_id: u32, json_bytes: &[u8]) -> Result<(), crate::ffi_error::FfiErrorTuple> {
        let Some(cb) = self.callbacks.on_send_webkit_inspector else {
            return Err(ffi_err(
                ZawraFfiStatus::NotReady,
                "InspectorRouter::emit_webkit",
                file!(),
                line!(),
                "on_send_webkit_inspector callback is not registered",
            ));
        };
        cb(tab_id, json_bytes.as_ptr(), json_bytes.len(), self.callbacks.user_data);
        Ok(())
    }

    fn emit_shell(&self, cmd_json: &str) {
        if let Some(cb) = self.callbacks.on_shell_command {
            let bytes = cmd_json.as_bytes();
            cb(bytes.as_ptr(), bytes.len(), self.callbacks.user_data);
        }
    }

    fn send_rpc_result(&self, id: Option<&Value>, result: Value) {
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
    /// Direct page-scoped Inspector methods (`Runtime.*`, `DOM.*`, `Network.*`,
    /// `Page.*`, `Console.*`) are forwarded using the original `raw_json`
    /// bytes without re-serialization.
    pub fn route_incoming_json(
        &mut self,
        raw_json: &str,
    ) -> Result<RouterAction, crate::ffi_error::FfiErrorTuple> {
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

        match method {
            "Playwright.enable" => {
                let mut ids: Vec<u32> = self.contexts.keys().copied().collect();
                ids.sort_unstable();
                self.send_rpc_result(
                    req_id,
                    json!({
                        "browserContextIds": ids.iter().map(u32::to_string).collect::<Vec<_>>(),
                        "protocolVersion": ZAWRA_INSPECTOR_ABI_VERSION,
                    }),
                );
                Ok(RouterAction::SendPipe)
            }
            "Playwright.createContext" => {
                let id = self.next_context_id;
                self.next_context_id = self.next_context_id.saturating_add(1);
                let name = params
                    .and_then(|p| p.get("name"))
                    .and_then(Value::as_str)
                    .unwrap_or("private")
                    .to_owned();
                self.contexts.insert(
                    id,
                    ContextInfo {
                        id,
                        persistent: false,
                        name,
                    },
                );
                let cmd = json!({
                    "action": "createContext",
                    "browserContextId": id,
                })
                .to_string();
                self.emit_shell(&cmd);
                self.send_rpc_result(req_id, json!({ "browserContextId": id.to_string() }));
                Ok(RouterAction::ShellCommand {
                    action: "createContext".to_owned(),
                })
            }
            "Playwright.deleteContext" => {
                let raw_ctx = params
                    .and_then(|p| p.get("browserContextId"))
                    .ok_or_else(|| {
                        ffi_err(
                            ZawraFfiStatus::InvalidArg,
                            "InspectorRouter::route_incoming_json",
                            file!(),
                            line!(),
                            "Playwright.deleteContext missing browserContextId",
                        )
                    })?;
                let ctx_id = parse_u32_field(raw_ctx).ok_or_else(|| {
                    ffi_err(
                        ZawraFfiStatus::InvalidArg,
                        "InspectorRouter::route_incoming_json",
                        file!(),
                        line!(),
                        format!("invalid browserContextId: {raw_ctx}"),
                    )
                })?;
                if ctx_id == 0 {
                    return Err(ffi_err(
                        ZawraFfiStatus::InvalidArg,
                        "InspectorRouter::route_incoming_json",
                        file!(),
                        line!(),
                        "cannot delete default persistent context 0",
                    ));
                }
                if self.contexts.remove(&ctx_id).is_none() {
                    return Err(ffi_err(
                        ZawraFfiStatus::UnknownTarget,
                        "InspectorRouter::route_incoming_json",
                        file!(),
                        line!(),
                        format!("unknown browserContextId: {ctx_id}"),
                    ));
                }
                let doomed: Vec<u32> = self
                    .targets
                    .values()
                    .filter(|t| t.context_id == ctx_id)
                    .map(|t| t.tab_id)
                    .collect();
                for tab_id in doomed {
                    self.unregister_target(tab_id);
                }
                let cmd = json!({
                    "action": "deleteContext",
                    "browserContextId": ctx_id,
                })
                .to_string();
                self.emit_shell(&cmd);
                self.send_rpc_result(req_id, json!({}));
                Ok(RouterAction::ShellCommand {
                    action: "deleteContext".to_owned(),
                })
            }
            "Playwright.createPage" => {
                let ctx_id = match params.and_then(|p| p.get("browserContextId")) {
                    Some(v) => parse_u32_field(v).ok_or_else(|| {
                        ffi_err(
                            ZawraFfiStatus::InvalidArg,
                            "InspectorRouter::route_incoming_json",
                            file!(),
                            line!(),
                            format!("invalid browserContextId: {v}"),
                        )
                    })?,
                    None => 0,
                };
                if !self.contexts.contains_key(&ctx_id) {
                    return Err(ffi_err(
                        ZawraFfiStatus::UnknownTarget,
                        "InspectorRouter::route_incoming_json",
                        file!(),
                        line!(),
                        format!("unknown browserContextId: {ctx_id}"),
                    ));
                }
                let tab_id = self.next_tab_id;
                self.next_tab_id = self.next_tab_id.saturating_add(1);
                let url = params
                    .and_then(|p| p.get("url"))
                    .and_then(Value::as_str)
                    .unwrap_or("about:blank");
                let target = self.register_target(tab_id, ctx_id, url)?;
                let cmd = json!({
                    "action": "createPage",
                    "tabId": tab_id,
                    "browserContextId": ctx_id,
                    "targetId": target.target_id,
                    "url": target.url,
                })
                .to_string();
                self.emit_shell(&cmd);
                self.send_rpc_result(
                    req_id,
                    json!({
                        "pageProxyId": tab_id.to_string(),
                        "targetId": target.target_id,
                    }),
                );
                Ok(RouterAction::ShellCommand {
                    action: "createPage".to_owned(),
                })
            }
            "Playwright.close" => {
                let cmd = json!({ "action": "close" }).to_string();
                self.emit_shell(&cmd);
                self.send_rpc_result(req_id, json!({}));
                Ok(RouterAction::ShellCommand {
                    action: "close".to_owned(),
                })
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
                    // Validate inner JSON once, then forward original slice with zero re-serialization.
                    let _: Value = serde_json::from_str(inner_str).map_err(|e| {
                        ffi_err(
                            ZawraFfiStatus::InvalidJson,
                            "InspectorRouter::route_incoming_json",
                            file!(),
                            line!(),
                            format!("Target.sendMessageToTarget inner message is invalid JSON: {e}"),
                        )
                    })?;
                    self.emit_webkit(tab_id, inner_str.as_bytes())?;
                } else {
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
            "method": "Target.receivedMessageFromTarget",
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

fn parse_u32_field(val: &Value) -> Option<u32> {
    if let Some(n) = val.as_u64() {
        u32::try_from(n).ok()
    } else if let Some(s) = val.as_str() {
        s.parse::<u32>().ok()
    } else {
        None
    }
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
        // `zawra_inspector_router_new` and is freed exactly once.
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
        if router.is_null() || data.is_null() {
            return Err(ffi_err(
                ZawraFfiStatus::NullHandle,
                "zawra_inspector_router_webkit_event",
                file!(),
                line!(),
                "router or data pointer is null",
            ));
        }
        // SAFETY: Checked non-null above; caller guarantees `data` is readable
        // for `len` bytes.
        let bytes = unsafe { slice::from_raw_parts(data, len) };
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
        let rc = ffi_guard("test_panicking_fn", || -> Result<(), crate::ffi_error::FfiErrorTuple> {
            panic!("boom inside ffi");
        });
        assert_eq!(rc, ZawraFfiStatus::InternalPanic.as_i32());

        let mut buf = vec![0u8; 256];
        // SAFETY: `buf` has capacity 256 bytes and does not overlap TLS.
        let n = unsafe { zawra_ffi_last_error_copy(buf.as_mut_ptr(), buf.len()) };
        assert_eq!(buf[n], 0);
        let text = std::str::from_utf8(&buf[..n]).unwrap();
        assert!(text.starts_with("[InternalPanic] rust::test_panicking_fn ("), "{text}");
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
        let expected = "[UnknownTarget] rust::route_msg (src/inspector/mod.rs:42): target page-99 missing";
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
    fn malformed_json_rejected_and_recorded() {
        let mut cap = Capture::default();
        let cb = make_callbacks(&mut cap);
        let mut router = InspectorRouter::new(cb);
        let err = router.feed_pipe_bytes(b"{not-json}\0").unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidJson);
    }

    #[test]
    fn target_and_context_routing_and_zero_reserialization() {
        let mut cap = Capture::default();
        let cb = make_callbacks(&mut cap);
        let mut router = InspectorRouter::new(cb);

        // Playwright.enable reports default persistent context 0.
        assert_eq!(
            router
                .route_incoming_json(r#"{"id":1,"method":"Playwright.enable"}"#)
                .unwrap(),
            RouterAction::SendPipe
        );
        assert!(cap.pipe.last().unwrap().contains(r#""browserContextIds":["0"]"#));

        // Create private context 1 and page 1 in it.
        router
            .route_incoming_json(r#"{"id":2,"method":"Playwright.createContext"}"#)
            .unwrap();
        assert!(router.contexts.contains_key(&1));
        assert!(!router.contexts[&1].persistent);

        router
            .route_incoming_json(
                r#"{"id":3,"method":"Playwright.createPage","params":{"browserContextId":"1","url":"https://example.com"}}"#,
            )
            .unwrap();
        assert_eq!(router.targets[&1].target_id, "page-1");

        // Direct page-scoped JSON-RPC is forwarded verbatim (whitespace preserved => zero re-serialization).
        let raw_dom = r#"{ "id" : 4 , "method" : "Runtime.evaluate" , "targetId" : "page-1" , "params" : { "expression" : "1+1" } }"#;
        assert_eq!(
            router.route_incoming_json(raw_dom).unwrap(),
            RouterAction::ForwardWebKit { tab_id: 1 }
        );
        assert_eq!(cap.webkit.last().unwrap().0, 1);
        assert_eq!(cap.webkit.last().unwrap().1, raw_dom);

        // Target.sendMessageToTarget unwraps inner string verbatim.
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

        // Outgoing WebKit event routes back wrapped in Target.receivedMessageFromTarget.
        router
            .on_webkit_inspector_event(1, r#"{"method":"Console.messageAdded","params":{}}"#)
            .unwrap();
        assert!(
            cap.pipe
                .last()
                .unwrap()
                .contains("Target.receivedMessageFromTarget")
        );

        // Deleting default context 0 is rejected.
        let err = router
            .route_incoming_json(
                r#"{"id":7,"method":"Playwright.deleteContext","params":{"browserContextId":"0"}}"#,
            )
            .unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::InvalidArg);

        // Unknown target fails cleanly with UnknownTarget.
        let err = router
            .route_incoming_json(
                r#"{"id":8,"method":"Page.reload","targetId":"page-404"}"#,
            )
            .unwrap_err();
        assert_eq!(err.0, ZawraFfiStatus::UnknownTarget);
    }
}
