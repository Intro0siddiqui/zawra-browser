//! Zawra Browser — OS-Agnostic Multi-Tab Engine Session Adapter
//!
//! Manages up to `MAX_TABS` browser tab slots over `ui/engine/page.zig` and
//! `ui/engine/input.zig` with zero Wayland/GLib dependencies.
//!
//! Production callers use `Session.init(config)` (backed by `realPageOps()`),
//! while unit tests inject a deterministic `PageOps` vtable via
//! `Session.initWithOps(config, ops)` so every lifecycle, routing, callback,
//! and error path can be exercised without a live `libWPEWebKit-2.0.so`.

const std = @import("std");
const builtin = @import("builtin");
const page = @import("page.zig");
const portal = @import("portal.zig");

/// Translates UI shell modifier layout (Shift=0, Alt=1, Control=2, Meta=3) to
/// ZawraPageAPI modifier layout (ZAWRA_MOD_SHIFT=0, ZAWRA_MOD_ALT=1,
/// ZAWRA_MOD_CTRL=2, ZAWRA_MOD_META=3).
pub fn translateUiToWpeModifiers(raw: u32) u32 {
    var out_bits: u32 = 0;
    if ((raw & (1 << 0)) != 0) out_bits |= page.ZAWRA_MOD_SHIFT;
    if ((raw & (1 << 1)) != 0) out_bits |= page.ZAWRA_MOD_ALT;
    if ((raw & (1 << 2)) != 0) out_bits |= page.ZAWRA_MOD_CTRL;
    if ((raw & (1 << 3)) != 0) out_bits |= page.ZAWRA_MOD_META;
    return out_bits;
}

fn logErr(comptime fmt: []const u8, args: anytype) void {
    if (!builtin.is_test) {
        std.log.err(fmt, args);
    }
}

/// Maximum concurrent tab slots managed by a session.
/// Maximum number of concurrent tab views managed by the session.
pub const MAX_TABS: usize = 32;

/// Default find-in-page options matching shell expectations.
pub const DEFAULT_FIND_OPTIONS: u32 = page.ZAWRA_FIND_CASE_INSENSITIVE | page.ZAWRA_FIND_WRAP_AROUND;
pub const DEFAULT_FIND_MAX_MATCHES: u32 = 1000;

/// Default Chrome/134 Linux User-Agent sent on new pages.
/// Chosen over Safari-on-Linux or custom "Zawra/0.1" tokens because z-net
/// uses BoringSSL (Chrome-like TLS profile): pairing that TLS stack with an
/// impossible OS/browser UA or missing Sec-CH-UA hints reliably triggers
/// Google /sorry/index reCAPTCHA loops. Keep in sync with NetworkDataTaskZNet.cpp
/// and src/bridge/networking.rs.
pub const DEFAULT_USER_AGENT: [:0]const u8 = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36";

/// Explicit errors returned by `Session` methods (AGENTS.md §14).
pub const SessionError = error{
    NotInitialized,
    InvalidTabId,
    InvalidArgument,
    TabAlreadyExists,
    TabNotFound,
    TabCapacityExceeded,
    NoActiveTab,
    EngineFailure,
    PageFailure,
};

/// Per-tab runtime state tracked by `Session`.
pub const PageSlot = struct {
    in_use: bool = false,
    tab_id: u32 = 0,
    page_handle: ?*page.ZawraPageHandle = null,
    loaded: bool = false,
    crashed: bool = false,
    visible: bool = false,
    zoom: f64 = 1.0,
    width: u32 = 0,
    height: u32 = 0,
    is_private: bool = false,
    session: ?*Session = null,
};

/// High-level OS-agnostic callback table exposed to `ui/shell.zig` and `ui/state/*.zig`.
pub const SessionCallbacks = struct {
    user_data: ?*anyopaque = null,

    on_metadata: ?*const fn (
        tab_id: u32,
        uri: ?[]const u8,
        title: ?[]const u8,
        user_data: ?*anyopaque,
    ) void = null,

    on_favicon: ?*const fn (
        tab_id: u32,
        page_uri: []const u8,
        rgba_pixels: [*]const u8,
        width: u32,
        height: u32,
        user_data: ?*anyopaque,
    ) void = null,

    on_download: ?*const fn (
        tab_id: u32,
        event: *const page.DownloadEvent,
        user_data: ?*anyopaque,
    ) void = null,

    on_new_tab: ?*const fn (
        tab_id: u32,
        uri: []const u8,
        is_private: bool,
        user_data: ?*anyopaque,
    ) void = null,

    on_hover: ?*const fn (
        tab_id: u32,
        uri: ?[]const u8,
        user_data: ?*anyopaque,
    ) void = null,

    on_context_menu: ?*const fn (
        tab_id: u32,
        info: *const page.ContextMenuInfo,
        user_data: ?*anyopaque,
    ) bool = null,

    on_permission: ?*const fn (
        tab_id: u32,
        kind: page.PermissionKind,
        origin: []const u8,
        request_handle: ?*anyopaque,
        user_data: ?*anyopaque,
    ) page.PermissionDecision = null,

    on_auth_prompt: ?*const fn (
        tab_id: u32,
        challenge: *const page.AuthChallenge,
        user_data: ?*anyopaque,
    ) bool = null,

    on_tls_error: ?*const fn (
        tab_id: u32,
        info: *const page.TlsInfo,
        is_error: bool,
        user_data: ?*anyopaque,
    ) bool = null,

    on_fullscreen: ?*const fn (
        tab_id: u32,
        entering: bool,
        user_data: ?*anyopaque,
    ) void = null,

    on_frame_ready: ?*const fn (
        tab_id: u32,
        frame: *const page.FrameReadyInfo,
        user_data: ?*anyopaque,
    ) void = null,

    on_multiplane_frame_ready: ?*const fn (
        tab_id: u32,
        frame: *const page.DmaBufMultiPlaneInfo,
        user_data: ?*anyopaque,
    ) void = null,

    on_console_message: ?*const fn (
        tab_id: u32,
        level: u8,
        source: []const u8,
        line: u32,
        message: []const u8,
        user_data: ?*anyopaque,
    ) void = null,

    on_inspector_message: ?*const fn (
        tab_id: u32,
        json: []const u8,
        user_data: ?*anyopaque,
    ) void = null,

    on_load_changed: ?*const fn (
        tab_id: u32,
        event: page.LoadEvent,
        failing_uri: ?[]const u8,
        error_code: i32,
        error_message: ?[]const u8,
        user_data: ?*anyopaque,
    ) void = null,

    on_process_terminated: ?*const fn (
        tab_id: u32,
        reason: page.ProcessTerminationReason,
        exit_code: i32,
        user_data: ?*anyopaque,
    ) void = null,

    on_find_result: ?*const fn (
        tab_id: u32,
        match_count: u32,
        failed: bool,
        user_data: ?*anyopaque,
    ) void = null,
};

/// Injectable engine/page operations vtable.
/// Production uses `realPageOps()`; tests inject a deterministic mock.
pub const PageOps = struct {
    ctx: ?*anyopaque = null,

    engineCreate: *const fn (ctx: ?*anyopaque, config: *const page.EngineConfig) page.PageError!*page.ZawraEngineContext,
    engineDestroy: *const fn (ctx: ?*anyopaque, engine: *page.ZawraEngineContext) void,
    enginePumpEvents: *const fn (ctx: ?*anyopaque, engine: *page.ZawraEngineContext, may_block: bool) page.PageError!void,
    enginePumpEventsTimeout: *const fn (ctx: ?*anyopaque, engine: *page.ZawraEngineContext, timeout_ms: i32) page.PageError!void,
    engineWatchFd: *const fn (ctx: ?*anyopaque, engine: *page.ZawraEngineContext, fd: i32) page.PageError!void,
    engineUnwatchFd: *const fn (ctx: ?*anyopaque, engine: *page.ZawraEngineContext, fd: i32) page.PageError!void,
    engineWake: *const fn (ctx: ?*anyopaque, engine: *page.ZawraEngineContext) page.PageError!void,
    engineSetDarkMode: *const fn (ctx: ?*anyopaque, engine: *page.ZawraEngineContext, enabled: bool) page.PageError!void,
    engineAllowTlsCert: *const fn (ctx: ?*anyopaque, engine: *page.ZawraEngineContext, host: [:0]const u8, cert_handle: ?*anyopaque) page.PageError!void,

    pageCreate: *const fn (ctx: ?*anyopaque, engine: *page.ZawraEngineContext, config: *const page.PageConfig, callbacks: *const page.PageCallbacks) page.PageError!*page.ZawraPageHandle,
    pageDestroy: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle) void,
    pageResize: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, width: u32, height: u32) page.PageError!void,
    pageSetVisible: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, visible: bool) page.PageError!void,
    pageSetFocus: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, focused: bool) page.PageError!void,
    pageSetZoom: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, level: f64) page.PageError!void,
    pageLoadUri: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, uri: [:0]const u8) page.PageError!void,
    pageReload: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void,
    pageReloadBypassCache: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void,
    pageStop: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void,
    pageGoBack: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void,
    pageGoForward: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void,
    pageCanGoBack: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle) bool,
    pageCanGoForward: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle) bool,
    pageSetMuted: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, muted: bool) page.PageError!void,
    pageExecuteEditingCommand: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, command: [:0]const u8) page.PageError!void,
    pageDownloadUri: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, uri: [:0]const u8) page.PageError!void,
    pageOpenInspector: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void,
    pageInspectorSendMessage: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, json: []const u8) page.PageError!void,
    pagePrintToPdf: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, out_path: [:0]const u8) page.PageError!void,
    pageFindInPage: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, query: [:0]const u8, options: u32, max_match_count: u32) page.PageError!void,
    pageFindNext: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void,
    pageFindPrev: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void,
    pageFindFinish: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void,
    pageSendPointer: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, kind: page.PointerEventKind, x: f64, y: f64, button: u32, modifiers: u32, time_ms: u32) page.PageError!void,
    pageSendScroll: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, x: f64, y: f64, delta_x: f64, delta_y: f64, source: u32, time_ms: u32, is_stop: bool) page.PageError!void,
    pageSendKey: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, keycode: u32, state: page.KeyEventState, modifiers: u32, time_ms: u32) page.PageError!void,
    pageAddUserscript: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle, spec: *const page.UserScriptSpec) page.PageError!void,
    pageClearUserscripts: *const fn (ctx: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void,

    permissionResolve: *const fn (ctx: ?*anyopaque, request_handle: ?*anyopaque, allow: bool) page.PageError!void,
    authAuthenticate: *const fn (ctx: ?*anyopaque, request_handle: ?*anyopaque, username: [:0]const u8, password: [:0]const u8) page.PageError!void,
    authCancel: *const fn (ctx: ?*anyopaque, request_handle: ?*anyopaque) page.PageError!void,
    downloadCancel: *const fn (ctx: ?*anyopaque, download_id: u64) page.PageError!void,
};

const RealOpsImpl = struct {
    fn engineCreate(_: ?*anyopaque, config: *const page.EngineConfig) page.PageError!*page.ZawraEngineContext {
        return (try page.Engine.create(config)).handle;
    }
    fn engineDestroy(_: ?*anyopaque, engine: *page.ZawraEngineContext) void {
        (page.Engine{ .handle = engine }).destroy();
    }
    fn enginePumpEvents(_: ?*anyopaque, engine: *page.ZawraEngineContext, may_block: bool) page.PageError!void {
        return (page.Engine{ .handle = engine }).pumpEvents(may_block);
    }
    fn enginePumpEventsTimeout(_: ?*anyopaque, engine: *page.ZawraEngineContext, timeout_ms: i32) page.PageError!void {
        return (page.Engine{ .handle = engine }).pumpEventsTimeout(timeout_ms);
    }
    fn engineWatchFd(_: ?*anyopaque, engine: *page.ZawraEngineContext, fd: i32) page.PageError!void {
        return (page.Engine{ .handle = engine }).watchFd(fd);
    }
    fn engineUnwatchFd(_: ?*anyopaque, engine: *page.ZawraEngineContext, fd: i32) page.PageError!void {
        return (page.Engine{ .handle = engine }).unwatchFd(fd);
    }
    fn engineWake(_: ?*anyopaque, engine: *page.ZawraEngineContext) page.PageError!void {
        return (page.Engine{ .handle = engine }).wake();
    }
    fn engineSetDarkMode(_: ?*anyopaque, engine: *page.ZawraEngineContext, enabled: bool) page.PageError!void {
        return (page.Engine{ .handle = engine }).setDarkMode(enabled);
    }
    fn engineAllowTlsCert(_: ?*anyopaque, engine: *page.ZawraEngineContext, host: [:0]const u8, cert_handle: ?*anyopaque) page.PageError!void {
        return (page.Engine{ .handle = engine }).allowTlsCertificateForHost(host, cert_handle);
    }
    fn pageCreate(_: ?*anyopaque, engine: *page.ZawraEngineContext, config: *const page.PageConfig, callbacks: *const page.PageCallbacks) page.PageError!*page.ZawraPageHandle {
        return (try (page.Engine{ .handle = engine }).createPage(config, callbacks)).handle;
    }
    fn pageDestroy(_: ?*anyopaque, handle: *page.ZawraPageHandle) void {
        (page.Page{ .handle = handle }).destroy();
    }
    fn pageResize(_: ?*anyopaque, handle: *page.ZawraPageHandle, width: u32, height: u32) page.PageError!void {
        return (page.Page{ .handle = handle }).resize(width, height);
    }
    fn pageSetVisible(_: ?*anyopaque, handle: *page.ZawraPageHandle, visible: bool) page.PageError!void {
        return (page.Page{ .handle = handle }).setVisible(visible);
    }
    fn pageSetFocus(_: ?*anyopaque, handle: *page.ZawraPageHandle, focused: bool) page.PageError!void {
        return (page.Page{ .handle = handle }).setFocus(focused);
    }
    fn pageSetZoom(_: ?*anyopaque, handle: *page.ZawraPageHandle, level: f64) page.PageError!void {
        return (page.Page{ .handle = handle }).setZoom(level);
    }
    fn pageLoadUri(_: ?*anyopaque, handle: *page.ZawraPageHandle, uri: [:0]const u8) page.PageError!void {
        return (page.Page{ .handle = handle }).loadUri(uri);
    }
    fn pageReload(_: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void {
        return (page.Page{ .handle = handle }).reload();
    }
    fn pageReloadBypassCache(_: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void {
        return (page.Page{ .handle = handle }).reloadBypassCache();
    }
    fn pageStop(_: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void {
        return (page.Page{ .handle = handle }).stop();
    }
    fn pageGoBack(_: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void {
        return (page.Page{ .handle = handle }).goBack();
    }
    fn pageGoForward(_: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void {
        return (page.Page{ .handle = handle }).goForward();
    }
    fn pageCanGoBack(_: ?*anyopaque, handle: *page.ZawraPageHandle) bool {
        return (page.Page{ .handle = handle }).canGoBack();
    }
    fn pageCanGoForward(_: ?*anyopaque, handle: *page.ZawraPageHandle) bool {
        return (page.Page{ .handle = handle }).canGoForward();
    }
    fn pageSetMuted(_: ?*anyopaque, handle: *page.ZawraPageHandle, muted: bool) page.PageError!void {
        return (page.Page{ .handle = handle }).setMuted(muted);
    }
    fn pageExecuteEditingCommand(_: ?*anyopaque, handle: *page.ZawraPageHandle, command: [:0]const u8) page.PageError!void {
        return (page.Page{ .handle = handle }).executeEditingCommand(command);
    }
    fn pageDownloadUri(_: ?*anyopaque, handle: *page.ZawraPageHandle, uri: [:0]const u8) page.PageError!void {
        return (page.Page{ .handle = handle }).downloadUri(uri);
    }
    fn pageOpenInspector(_: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void {
        return (page.Page{ .handle = handle }).openInspector();
    }
    fn pageInspectorSendMessage(_: ?*anyopaque, handle: *page.ZawraPageHandle, json: []const u8) page.PageError!void {
        return (page.Page{ .handle = handle }).inspectorSendMessage(json);
    }
    fn noopPrintCb(_: ?*page.ZawraPageHandle, status: i32, _: ?[*:0]const u8, err_msg: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
        if (status != 0) {
            const msg = if (err_msg) |m| std.mem.span(m) else "unknown";
            logErr("[ZAWRA-SESSION] printToPdf failed (status={d}): {s}", .{ status, msg });
        }
    }
    fn pagePrintToPdf(_: ?*anyopaque, handle: *page.ZawraPageHandle, out_path: [:0]const u8) page.PageError!void {
        return (page.Page{ .handle = handle }).printToPdf(out_path, &noopPrintCb, null);
    }
    fn pageFindInPage(_: ?*anyopaque, handle: *page.ZawraPageHandle, query: [:0]const u8, options: u32, max_match_count: u32) page.PageError!void {
        return (page.Page{ .handle = handle }).findInPage(query, options, max_match_count);
    }
    fn pageFindNext(_: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void {
        return (page.Page{ .handle = handle }).findNext();
    }
    fn pageFindPrev(_: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void {
        return (page.Page{ .handle = handle }).findPrev();
    }
    fn pageFindFinish(_: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void {
        return (page.Page{ .handle = handle }).findFinish();
    }
    fn pageSendPointer(_: ?*anyopaque, handle: *page.ZawraPageHandle, kind: page.PointerEventKind, x: f64, y: f64, button: u32, modifiers: u32, time_ms: u32) page.PageError!void {
        return (page.Page{ .handle = handle }).sendPointerEvent(kind, x, y, button, modifiers, time_ms);
    }
    fn pageSendScroll(_: ?*anyopaque, handle: *page.ZawraPageHandle, x: f64, y: f64, delta_x: f64, delta_y: f64, source: u32, time_ms: u32, is_stop: bool) page.PageError!void {
        return (page.Page{ .handle = handle }).sendScrollEvent(x, y, delta_x, delta_y, source, time_ms, is_stop);
    }
    fn pageSendKey(_: ?*anyopaque, handle: *page.ZawraPageHandle, keycode: u32, state: page.KeyEventState, modifiers: u32, time_ms: u32) page.PageError!void {
        return (page.Page{ .handle = handle }).sendKeyEvent(keycode, state, modifiers, time_ms);
    }
    fn pageAddUserscript(_: ?*anyopaque, handle: *page.ZawraPageHandle, spec: *const page.UserScriptSpec) page.PageError!void {
        return (page.Page{ .handle = handle }).addUserscript(spec);
    }
    fn pageClearUserscripts(_: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void {
        return (page.Page{ .handle = handle }).clearUserscripts();
    }
    fn permissionResolve(_: ?*anyopaque, request_handle: ?*anyopaque, allow: bool) page.PageError!void {
        return page.permissionResolve(request_handle, allow);
    }
    fn authAuthenticate(_: ?*anyopaque, request_handle: ?*anyopaque, username: [:0]const u8, password: [:0]const u8) page.PageError!void {
        return page.authAuthenticate(request_handle, username, password);
    }
    fn authCancel(_: ?*anyopaque, request_handle: ?*anyopaque) page.PageError!void {
        return page.authCancel(request_handle);
    }
    fn downloadCancel(_: ?*anyopaque, download_id: u64) page.PageError!void {
        return page.downloadCancel(download_id);
    }
};

/// Returns the production `PageOps` vtable wired to `ui/engine/page.zig`.
pub fn realPageOps() PageOps {
    return .{
        .ctx = null,
        .engineCreate = RealOpsImpl.engineCreate,
        .engineDestroy = RealOpsImpl.engineDestroy,
        .enginePumpEvents = RealOpsImpl.enginePumpEvents,
        .enginePumpEventsTimeout = RealOpsImpl.enginePumpEventsTimeout,
        .engineWatchFd = RealOpsImpl.engineWatchFd,
        .engineUnwatchFd = RealOpsImpl.engineUnwatchFd,
        .engineWake = RealOpsImpl.engineWake,
        .engineSetDarkMode = RealOpsImpl.engineSetDarkMode,
        .engineAllowTlsCert = RealOpsImpl.engineAllowTlsCert,
        .pageCreate = RealOpsImpl.pageCreate,
        .pageDestroy = RealOpsImpl.pageDestroy,
        .pageResize = RealOpsImpl.pageResize,
        .pageSetVisible = RealOpsImpl.pageSetVisible,
        .pageSetFocus = RealOpsImpl.pageSetFocus,
        .pageSetZoom = RealOpsImpl.pageSetZoom,
        .pageLoadUri = RealOpsImpl.pageLoadUri,
        .pageReload = RealOpsImpl.pageReload,
        .pageReloadBypassCache = RealOpsImpl.pageReloadBypassCache,
        .pageStop = RealOpsImpl.pageStop,
        .pageGoBack = RealOpsImpl.pageGoBack,
        .pageGoForward = RealOpsImpl.pageGoForward,
        .pageCanGoBack = RealOpsImpl.pageCanGoBack,
        .pageCanGoForward = RealOpsImpl.pageCanGoForward,
        .pageSetMuted = RealOpsImpl.pageSetMuted,
        .pageExecuteEditingCommand = RealOpsImpl.pageExecuteEditingCommand,
        .pageDownloadUri = RealOpsImpl.pageDownloadUri,
        .pageOpenInspector = RealOpsImpl.pageOpenInspector,
        .pageInspectorSendMessage = RealOpsImpl.pageInspectorSendMessage,
        .pagePrintToPdf = RealOpsImpl.pagePrintToPdf,
        .pageFindInPage = RealOpsImpl.pageFindInPage,
        .pageFindNext = RealOpsImpl.pageFindNext,
        .pageFindPrev = RealOpsImpl.pageFindPrev,
        .pageFindFinish = RealOpsImpl.pageFindFinish,
        .pageSendPointer = RealOpsImpl.pageSendPointer,
        .pageSendScroll = RealOpsImpl.pageSendScroll,
        .pageSendKey = RealOpsImpl.pageSendKey,
        .pageAddUserscript = RealOpsImpl.pageAddUserscript,
        .pageClearUserscripts = RealOpsImpl.pageClearUserscripts,
        .permissionResolve = RealOpsImpl.permissionResolve,
        .authAuthenticate = RealOpsImpl.authAuthenticate,
        .authCancel = RealOpsImpl.authCancel,
        .downloadCancel = RealOpsImpl.downloadCancel,
    };
}

/// OS-agnostic multi-tab engine session over `ui/engine/page.zig` and `ui/engine/input.zig`.
///
/// Lifetime note: keep `Session` at a stable memory address after calling `createTab`,
/// because each `PageSlot` pointer is passed as `user_data` in `page.PageCallbacks`.
pub const Session = struct {
    ops: PageOps,
    engine: ?*page.ZawraEngineContext = null,
    initialized: bool = false,
    dark_mode: bool = false,
    active_tab_id: u32 = 0,
    slots: [MAX_TABS]PageSlot = @splat(.{}),
    callbacks: SessionCallbacks = .{},

    // ------------------------------------------------------------------------
    // Engine Lifecycle
    // ------------------------------------------------------------------------

    pub fn init(config: *const page.EngineConfig) SessionError!Session {
        return initWithOps(config, realPageOps());
    }

    pub fn initWithOps(config: *const page.EngineConfig, ops: PageOps) SessionError!Session {
        const engine = ops.engineCreate(ops.ctx, config) catch |err| {
            logErr("[ZAWRA-SESSION] engineCreate failed: {}", .{err});
            return SessionError.EngineFailure;
        };
        return .{
            .ops = ops,
            .engine = engine,
            .initialized = true,
            .dark_mode = config.dark_mode,
        };
    }

    /// Destroys all live tab pages and the engine context. Safe to call multiple times.
    pub fn deinit(self: *Session) void {
        if (!self.initialized) return;

        for (&self.slots) |*slot| {
            if (slot.in_use) {
                if (slot.page_handle) |handle| {
                    self.ops.pageDestroy(self.ops.ctx, handle);
                }
                slot.* = .{};
            }
        }
        self.active_tab_id = 0;

        if (self.engine) |eng| {
            self.ops.engineDestroy(self.ops.ctx, eng);
            self.engine = null;
        }
        self.initialized = false;
    }

    pub fn isInitialized(self: *const Session) bool {
        return self.initialized and self.engine != null;
    }

    pub fn pumpEvents(self: *Session) SessionError!void {
        const eng = try self.requireEngine();
        self.ops.enginePumpEvents(self.ops.ctx, eng, false) catch |err| {
            logErr("[ZAWRA-SESSION] pumpEvents failed: {}", .{err});
            return SessionError.EngineFailure;
        };
    }

    pub fn pumpEventsSingle(self: *Session) SessionError!void {
        const eng = try self.requireEngine();
        self.ops.enginePumpEvents(self.ops.ctx, eng, false) catch |err| {
            logErr("[ZAWRA-SESSION] pumpEventsSingle failed: {}", .{err});
            return SessionError.EngineFailure;
        };
    }

    pub fn pumpEventsTimeout(self: *Session, timeout_ms: i32) SessionError!void {
        const eng = try self.requireEngine();
        self.ops.enginePumpEventsTimeout(self.ops.ctx, eng, timeout_ms) catch |err| {
            logErr("[ZAWRA-SESSION] pumpEventsTimeout({d}) failed: {}", .{ timeout_ms, err });
            return SessionError.EngineFailure;
        };
    }

    pub fn watchFd(self: *Session, fd: i32) SessionError!void {
        const eng = try self.requireEngine();
        self.ops.engineWatchFd(self.ops.ctx, eng, fd) catch |err| {
            logErr("[ZAWRA-SESSION] watchFd({d}) failed: {}", .{ fd, err });
            return SessionError.EngineFailure;
        };
    }

    pub fn unwatchFd(self: *Session, fd: i32) SessionError!void {
        const eng = try self.requireEngine();
        self.ops.engineUnwatchFd(self.ops.ctx, eng, fd) catch |err| {
            logErr("[ZAWRA-SESSION] unwatchFd({d}) failed: {}", .{ fd, err });
            return SessionError.EngineFailure;
        };
    }

    pub fn wake(self: *Session) SessionError!void {
        const eng = try self.requireEngine();
        self.ops.engineWake(self.ops.ctx, eng) catch |err| {
            logErr("[ZAWRA-SESSION] wake failed: {}", .{err});
            return SessionError.EngineFailure;
        };
    }

    pub fn setDarkMode(self: *Session, enabled: bool) SessionError!void {
        const eng = try self.requireEngine();
        self.ops.engineSetDarkMode(self.ops.ctx, eng, enabled) catch |err| {
            logErr("[ZAWRA-SESSION] setDarkMode({}) failed: {}", .{ enabled, err });
            return SessionError.EngineFailure;
        };
        self.dark_mode = enabled;
    }

    // ------------------------------------------------------------------------
    // Callbacks
    // ------------------------------------------------------------------------

    pub fn setCallbacks(self: *Session, callbacks: SessionCallbacks) void {
        self.callbacks = callbacks;
    }

    pub fn setMetadataCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_metadata)) void {
        self.callbacks.on_metadata = cb;
    }
    pub fn setFaviconCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_favicon)) void {
        self.callbacks.on_favicon = cb;
    }
    pub fn setDownloadCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_download)) void {
        self.callbacks.on_download = cb;
    }
    pub fn setNewTabCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_new_tab)) void {
        self.callbacks.on_new_tab = cb;
    }
    pub fn setHoverCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_hover)) void {
        self.callbacks.on_hover = cb;
    }
    pub fn setContextMenuCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_context_menu)) void {
        self.callbacks.on_context_menu = cb;
    }
    pub fn setPermissionCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_permission)) void {
        self.callbacks.on_permission = cb;
    }
    pub fn setAuthPromptCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_auth_prompt)) void {
        self.callbacks.on_auth_prompt = cb;
    }
    pub fn setTlsErrorCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_tls_error)) void {
        self.callbacks.on_tls_error = cb;
    }
    pub fn setFullscreenCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_fullscreen)) void {
        self.callbacks.on_fullscreen = cb;
    }
    pub fn setFrameReadyCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_frame_ready)) void {
        self.callbacks.on_frame_ready = cb;
    }
    pub fn setMultiPlaneFrameReadyCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_multiplane_frame_ready)) void {
        self.callbacks.on_multiplane_frame_ready = cb;
    }
    pub fn setConsoleMessageCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_console_message)) void {
        self.callbacks.on_console_message = cb;
    }
    pub fn setInspectorMessageCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_inspector_message)) void {
        self.callbacks.on_inspector_message = cb;
    }
    pub fn setLoadChangedCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_load_changed)) void {
        self.callbacks.on_load_changed = cb;
    }
    pub fn setProcessTerminatedCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_process_terminated)) void {
        self.callbacks.on_process_terminated = cb;
    }
    pub fn setFindResultCallback(self: *Session, cb: @TypeOf(SessionCallbacks.on_find_result)) void {
        self.callbacks.on_find_result = cb;
    }

    // ------------------------------------------------------------------------
    // Tab Lifecycle
    // ------------------------------------------------------------------------

    pub fn createTab(self: *Session, tab_id: u32, width: u32, height: u32, is_private: bool) SessionError!void {
        const eng = try self.requireEngine();
        if (tab_id == 0) {
            logErr("[ZAWRA-SESSION] createTab rejected invalid tab_id=0", .{});
            return SessionError.InvalidTabId;
        }
        if (width == 0 or height == 0) {
            logErr("[ZAWRA-SESSION] createTab rejected invalid dimensions {d}x{d} for tab_id={d}", .{ width, height, tab_id });
            return SessionError.InvalidArgument;
        }
        if (self.findSlotMut(tab_id) != null) {
            logErr("[ZAWRA-SESSION] createTab duplicate tab_id={d}", .{tab_id});
            return SessionError.TabAlreadyExists;
        }

        const slot = self.findFreeSlot() orelse {
            logErr("[ZAWRA-SESSION] createTab capacity exceeded (MAX_TABS={d}) for tab_id={d}", .{ MAX_TABS, tab_id });
            return SessionError.TabCapacityExceeded;
        };

        // Pre-bind slot identity so callbacks fired during pageCreate resolve tab_id.
        slot.* = .{
            .in_use = true,
            .tab_id = tab_id,
            .page_handle = null,
            .loaded = false,
            .crashed = false,
            .visible = false,
            .zoom = 1.0,
            .width = width,
            .height = height,
            .is_private = is_private,
            .session = self,
        };

        const cfg = page.PageConfig{
            .width = width,
            .height = height,
            .initial_zoom_level = 1.0,
            .user_agent = DEFAULT_USER_AGENT.ptr,
            .is_private = is_private,
            .enable_favicons = true,
            .dark_mode = self.dark_mode,
        };
        const cbs = makePageCallbacks(slot);
        const handle = self.ops.pageCreate(self.ops.ctx, eng, &cfg, &cbs) catch |err| {
            logErr("[ZAWRA-SESSION] pageCreate failed for tab_id={d}: {}", .{ tab_id, err });
            slot.* = .{};
            return SessionError.PageFailure;
        };
        slot.page_handle = handle;
    }

    pub fn destroyTab(self: *Session, tab_id: u32) SessionError!void {
        _ = try self.requireEngine();
        if (tab_id == 0) {
            logErr("[ZAWRA-SESSION] destroyTab rejected invalid tab_id=0", .{});
            return SessionError.InvalidTabId;
        }
        const slot = self.findSlotMut(tab_id) orelse {
            logErr("[ZAWRA-SESSION] destroyTab unknown tab_id={d}", .{tab_id});
            return SessionError.TabNotFound;
        };
        if (slot.page_handle) |handle| {
            self.ops.pageDestroy(self.ops.ctx, handle);
        }
        slot.* = .{};
        if (self.active_tab_id == tab_id) {
            self.active_tab_id = 0;
        }
    }

    pub fn setActiveTab(self: *Session, tab_id: u32, visible: bool, width: u32, height: u32) SessionError!void {
        _ = try self.requireEngine();
        if (tab_id == 0) {
            logErr("[ZAWRA-SESSION] setActiveTab rejected invalid tab_id=0", .{});
            return SessionError.InvalidTabId;
        }
        if (width == 0 or height == 0) {
            logErr("[ZAWRA-SESSION] setActiveTab rejected invalid dimensions {d}x{d} for tab_id={d}", .{ width, height, tab_id });
            return SessionError.InvalidArgument;
        }
        const target = self.findSlotMut(tab_id) orelse {
            logErr("[ZAWRA-SESSION] setActiveTab unknown tab_id={d}", .{tab_id});
            return SessionError.TabNotFound;
        };

        // Hide previously active tab if switching away.
        if (self.active_tab_id != 0 and self.active_tab_id != tab_id) {
            if (self.findSlotMut(self.active_tab_id)) |prev| {
                if (prev.visible) {
                    if (prev.page_handle) |prev_handle| {
                        self.ops.pageSetVisible(self.ops.ctx, prev_handle, false) catch |err| {
                            logErr("[ZAWRA-SESSION] failed to hide previous tab_id={d}: {}", .{ prev.tab_id, err });
                        };
                    }
                    prev.visible = false;
                }
            }
        }

        const handle = try requireHandle(target);
        self.ops.pageResize(self.ops.ctx, handle, width, height) catch |err| {
            logErr("[ZAWRA-SESSION] setActiveTab resize failed for tab_id={d}: {}", .{ tab_id, err });
            return SessionError.PageFailure;
        };
        target.width = width;
        target.height = height;

        self.ops.pageSetVisible(self.ops.ctx, handle, visible) catch |err| {
            logErr("[ZAWRA-SESSION] setActiveTab setVisible({}) failed for tab_id={d}: {}", .{ visible, tab_id, err });
            return SessionError.PageFailure;
        };
        target.visible = visible;
        self.active_tab_id = tab_id;
    }

    pub fn activeTabId(self: *const Session) u32 {
        return self.active_tab_id;
    }

    pub fn isActiveTabLoaded(self: *const Session) bool {
        if (self.active_tab_id == 0) return false;
        const slot = self.findSlotConst(self.active_tab_id) orelse return false;
        return slot.loaded;
    }

    pub fn hasWebProcessCrashed(self: *const Session) bool {
        for (&self.slots) |*slot| {
            if (slot.in_use and slot.crashed) return true;
        }
        return false;
    }

    pub fn getTabSlot(self: *const Session, tab_id: u32) ?*const PageSlot {
        return self.findSlotConst(tab_id);
    }

    pub fn tabCount(self: *const Session) usize {
        var count: usize = 0;
        for (&self.slots) |*slot| {
            if (slot.in_use) count += 1;
        }
        return count;
    }

    // ------------------------------------------------------------------------
    // Navigation & Page Controls
    // ------------------------------------------------------------------------

    pub fn navigate(self: *Session, tab_id: u32, url: [:0]const u8) SessionError!void {
        const slot = try self.requireTab(tab_id);
        const handle = try requireHandle(slot);
        self.ops.pageLoadUri(self.ops.ctx, handle, url) catch |err| {
            logErr("[ZAWRA-SESSION] navigate failed for tab_id={d} url={s}: {}", .{ tab_id, url, err });
            return SessionError.PageFailure;
        };
        slot.loaded = false;
        slot.crashed = false;
    }

    pub fn addUserscript(self: *Session, tab_id: u32, spec: *const page.UserScriptSpec) SessionError!void {
        const slot = try self.requireTab(tab_id);
        const handle = try requireHandle(slot);
        self.ops.pageAddUserscript(self.ops.ctx, handle, spec) catch |err| {
            logErr("[ZAWRA-SESSION] addUserscript failed for tab_id={d}: {}", .{ tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn clearUserscripts(self: *Session, tab_id: u32) SessionError!void {
        const slot = try self.requireTab(tab_id);
        const handle = try requireHandle(slot);
        self.ops.pageClearUserscripts(self.ops.ctx, handle) catch |err| {
            logErr("[ZAWRA-SESSION] clearUserscripts failed for tab_id={d}: {}", .{ tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn reload(self: *Session, tab_id: u32) SessionError!void {
        const slot = try self.requireTab(tab_id);
        const handle = try requireHandle(slot);
        self.ops.pageReload(self.ops.ctx, handle) catch |err| {
            logErr("[ZAWRA-SESSION] reload failed for tab_id={d}: {}", .{ tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn reloadBypassCache(self: *Session, tab_id: u32) SessionError!void {
        const slot = try self.requireTab(tab_id);
        const handle = try requireHandle(slot);
        self.ops.pageReloadBypassCache(self.ops.ctx, handle) catch |err| {
            logErr("[ZAWRA-SESSION] reloadBypassCache failed for tab_id={d}: {}", .{ tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn stop(self: *Session, tab_id: u32) SessionError!void {
        const slot = try self.requireTab(tab_id);
        const handle = try requireHandle(slot);
        self.ops.pageStop(self.ops.ctx, handle) catch |err| {
            logErr("[ZAWRA-SESSION] stop failed for tab_id={d}: {}", .{ tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn goBack(self: *Session, tab_id: u32) SessionError!void {
        const slot = try self.requireTab(tab_id);
        const handle = try requireHandle(slot);
        self.ops.pageGoBack(self.ops.ctx, handle) catch |err| {
            logErr("[ZAWRA-SESSION] goBack failed for tab_id={d}: {}", .{ tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn goForward(self: *Session, tab_id: u32) SessionError!void {
        const slot = try self.requireTab(tab_id);
        const handle = try requireHandle(slot);
        self.ops.pageGoForward(self.ops.ctx, handle) catch |err| {
            logErr("[ZAWRA-SESSION] goForward failed for tab_id={d}: {}", .{ tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn canGoBack(self: *Session, tab_id: u32) bool {
        const slot = self.requireTab(tab_id) catch |err| {
            logErr("[ZAWRA-SESSION] canGoBack(tab={d}) requireTab failed: {}", .{ tab_id, err });
            return false;
        };
        const handle = requireHandle(slot) catch |err| {
            logErr("[ZAWRA-SESSION] canGoBack(tab={d}) requireHandle failed: {}", .{ tab_id, err });
            return false;
        };
        return self.ops.pageCanGoBack(self.ops.ctx, handle);
    }

    pub fn canGoForward(self: *Session, tab_id: u32) bool {
        const slot = self.requireTab(tab_id) catch |err| {
            logErr("[ZAWRA-SESSION] canGoForward(tab={d}) requireTab failed: {}", .{ tab_id, err });
            return false;
        };
        const handle = requireHandle(slot) catch |err| {
            logErr("[ZAWRA-SESSION] canGoForward(tab={d}) requireHandle failed: {}", .{ tab_id, err });
            return false;
        };
        return self.ops.pageCanGoForward(self.ops.ctx, handle);
    }

    pub fn setMuted(self: *Session, tab_id: u32, muted: bool) SessionError!void {
        const slot = try self.requireTab(tab_id);
        const handle = try requireHandle(slot);
        self.ops.pageSetMuted(self.ops.ctx, handle, muted) catch |err| {
            logErr("[ZAWRA-SESSION] setMuted({}) failed for tab_id={d}: {}", .{ muted, tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn copySelection(self: *Session) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pageExecuteEditingCommand(self.ops.ctx, handle, "Copy") catch |err| {
            logErr("[ZAWRA-SESSION] copySelection failed for tab_id={d}: {}", .{ slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn executeEditingCommand(self: *Session, command: [:0]const u8) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pageExecuteEditingCommand(self.ops.ctx, handle, command) catch |err| {
            logErr("[ZAWRA-SESSION] executeEditingCommand({s}) failed for tab_id={d}: {}", .{ command, slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn downloadUri(self: *Session, uri: [:0]const u8) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pageDownloadUri(self.ops.ctx, handle, uri) catch |err| {
            logErr("[ZAWRA-SESSION] downloadUri failed for tab_id={d}: {}", .{ slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn openInspector(self: *Session) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pageOpenInspector(self.ops.ctx, handle) catch |err| {
            logErr("[ZAWRA-SESSION] openInspector failed for tab_id={d}: {}", .{ slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn inspectorSendMessage(self: *Session, json: []const u8) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pageInspectorSendMessage(self.ops.ctx, handle, json) catch |err| {
            logErr("[ZAWRA-SESSION] inspectorSendMessage failed for tab_id={d}: {}", .{ slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn inspectorSendMessageForTab(self: *Session, tab_id: u32, json: []const u8) SessionError!void {
        const slot = try self.requireTab(tab_id);
        const handle = try requireHandle(slot);
        self.ops.pageInspectorSendMessage(self.ops.ctx, handle, json) catch |err| {
            logErr("[ZAWRA-SESSION] inspectorSendMessageForTab failed for tab_id={d}: {}", .{ slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn printToPdf(self: *Session, out_path: [:0]const u8) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pagePrintToPdf(self.ops.ctx, handle, out_path) catch |err| {
            logErr("[ZAWRA-SESSION] printToPdf failed for tab_id={d}: {}", .{ slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn setZoom(self: *Session, tab_id: u32, level: f64) SessionError!void {
        if (!std.math.isFinite(level) or level <= 0.0) {
            logErr("[ZAWRA-SESSION] setZoom rejected invalid level={d} for tab_id={d}", .{ level, tab_id });
            return SessionError.InvalidArgument;
        }
        const slot = try self.requireTab(tab_id);
        const handle = try requireHandle(slot);
        self.ops.pageSetZoom(self.ops.ctx, handle, level) catch |err| {
            logErr("[ZAWRA-SESSION] setZoom({d}) failed for tab_id={d}: {}", .{ level, tab_id, err });
            return SessionError.PageFailure;
        };
        slot.zoom = level;
    }

    pub fn findText(self: *Session, query: [:0]const u8) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pageFindInPage(self.ops.ctx, handle, query, DEFAULT_FIND_OPTIONS, DEFAULT_FIND_MAX_MATCHES) catch |err| {
            logErr("[ZAWRA-SESSION] findText failed for tab_id={d}: {}", .{ slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn findNext(self: *Session) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pageFindNext(self.ops.ctx, handle) catch |err| {
            logErr("[ZAWRA-SESSION] findNext failed for tab_id={d}: {}", .{ slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn findPrev(self: *Session) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pageFindPrev(self.ops.ctx, handle) catch |err| {
            logErr("[ZAWRA-SESSION] findPrev failed for tab_id={d}: {}", .{ slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn clearFind(self: *Session) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pageFindFinish(self.ops.ctx, handle) catch |err| {
            logErr("[ZAWRA-SESSION] clearFind failed for tab_id={d}: {}", .{ slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn resize(self: *Session, width: u32, height: u32) SessionError!void {
        if (width == 0 or height == 0) {
            logErr("[ZAWRA-SESSION] resize rejected invalid dimensions {d}x{d}", .{ width, height });
            return SessionError.InvalidArgument;
        }
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pageResize(self.ops.ctx, handle, width, height) catch |err| {
            logErr("[ZAWRA-SESSION] resize({d}x{d}) failed for tab_id={d}: {}", .{ width, height, slot.tab_id, err });
            return SessionError.PageFailure;
        };
        slot.width = width;
        slot.height = height;
    }

    pub fn setVisible(self: *Session, visible: bool) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pageSetVisible(self.ops.ctx, handle, visible) catch |err| {
            logErr("[ZAWRA-SESSION] setVisible({}) failed for tab_id={d}: {}", .{ visible, slot.tab_id, err });
            return SessionError.PageFailure;
        };
        slot.visible = visible;
    }

    pub fn setFocus(self: *Session, focused: bool) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pageSetFocus(self.ops.ctx, handle, focused) catch |err| {
            logErr("[ZAWRA-SESSION] setFocus({}) failed for tab_id={d}: {}", .{ focused, slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    // ------------------------------------------------------------------------
    // Input Forwarding (active tab only, translated via ui/engine/input.zig)
    // ------------------------------------------------------------------------

    pub fn sendPointer(
        self: *Session,
        kind: page.PointerEventKind,
        x: f64,
        y: f64,
        button: u32,
        ui_modifiers: u32,
        time_ms: u32,
    ) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        const wpe_mods = translateUiToWpeModifiers(ui_modifiers);
        self.ops.pageSendPointer(self.ops.ctx, handle, kind, x, y, button, wpe_mods, time_ms) catch |err| {
            logErr("[ZAWRA-SESSION] sendPointer failed for tab_id={d}: {}", .{ slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn sendScroll(
        self: *Session,
        x: f64,
        y: f64,
        delta_x: f64,
        delta_y: f64,
        source: u32,
        time_ms: u32,
        is_stop: bool,
    ) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        self.ops.pageSendScroll(self.ops.ctx, handle, x, y, delta_x, delta_y, source, time_ms, is_stop) catch |err| {
            logErr("[ZAWRA-SESSION] sendScroll failed for tab_id={d}: {}", .{ slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    pub fn sendKeyboard(
        self: *Session,
        keycode: u32,
        state: page.KeyEventState,
        ui_modifiers: u32,
        time_ms: u32,
    ) SessionError!void {
        const slot = try self.requireActiveTab();
        const handle = try requireHandle(slot);
        const wpe_mods = translateUiToWpeModifiers(ui_modifiers);
        var resolved_key: u32 = keycode;
        if (!builtin.is_test) {
            const input = @import("input.zig");
            const mod_flags = input.ModifierFlags.fromUiModifiers(ui_modifiers);
            const normalized = input.normalizeEvdevKey(keycode, mod_flags) catch |err| {
                logErr("[ZAWRA-SESSION] normalizeEvdevKey failed for keycode={d}: {}", .{ keycode, err });
                return SessionError.PageFailure;
            };
            if (normalized.keysym != 0) {
                resolved_key = normalized.keysym;
            }
        }
        self.ops.pageSendKey(self.ops.ctx, handle, resolved_key, state, wpe_mods, time_ms) catch |err| {
            logErr("[ZAWRA-SESSION] sendKeyboard failed for tab_id={d}: {}", .{ slot.tab_id, err });
            return SessionError.PageFailure;
        };
    }

    // ------------------------------------------------------------------------
    // Action Responders
    // ------------------------------------------------------------------------

    pub fn resolvePermission(self: *Session, request_handle: ?*anyopaque, allow: bool) SessionError!void {
        _ = try self.requireEngine();
        self.ops.permissionResolve(self.ops.ctx, request_handle, allow) catch |err| {
            logErr("[ZAWRA-SESSION] resolvePermission(allow={}) failed: {}", .{ allow, err });
            return SessionError.EngineFailure;
        };
    }

    pub fn authenticate(
        self: *Session,
        request_handle: ?*anyopaque,
        username: [:0]const u8,
        password: [:0]const u8,
    ) SessionError!void {
        _ = try self.requireEngine();
        self.ops.authAuthenticate(self.ops.ctx, request_handle, username, password) catch |err| {
            logErr("[ZAWRA-SESSION] authenticate failed: {}", .{err});
            return SessionError.EngineFailure;
        };
    }

    pub fn cancelAuth(self: *Session, request_handle: ?*anyopaque) SessionError!void {
        _ = try self.requireEngine();
        self.ops.authCancel(self.ops.ctx, request_handle) catch |err| {
            logErr("[ZAWRA-SESSION] cancelAuth failed: {}", .{err});
            return SessionError.EngineFailure;
        };
    }

    pub fn cancelDownload(self: *Session, download_id: u64) SessionError!void {
        _ = try self.requireEngine();
        self.ops.downloadCancel(self.ops.ctx, download_id) catch |err| {
            logErr("[ZAWRA-SESSION] cancelDownload(id={d}) failed: {}", .{ download_id, err });
            return SessionError.EngineFailure;
        };
    }

    pub fn allowTlsHost(self: *Session, host: [:0]const u8, cert_handle: ?*anyopaque) SessionError!void {
        const eng = try self.requireEngine();
        self.ops.engineAllowTlsCert(self.ops.ctx, eng, host, cert_handle) catch |err| {
            logErr("[ZAWRA-SESSION] allowTlsHost(host={s}) failed: {}", .{ host, err });
            return SessionError.EngineFailure;
        };
    }

    // ------------------------------------------------------------------------
    // Internal Helpers
    // ------------------------------------------------------------------------

    fn requireEngine(self: *const Session) SessionError!*page.ZawraEngineContext {
        if (!self.initialized) {
            logErr("[ZAWRA-SESSION] operation called on uninitialized session", .{});
            return SessionError.NotInitialized;
        }
        return self.engine orelse {
            logErr("[ZAWRA-SESSION] session initialized flag set but engine handle is null", .{});
            return SessionError.NotInitialized;
        };
    }

    fn requireTab(self: *Session, tab_id: u32) SessionError!*PageSlot {
        _ = try self.requireEngine();
        if (tab_id == 0) {
            logErr("[ZAWRA-SESSION] invalid tab_id=0", .{});
            return SessionError.InvalidTabId;
        }
        return self.findSlotMut(tab_id) orelse {
            logErr("[ZAWRA-SESSION] unknown tab_id={d}", .{tab_id});
            return SessionError.TabNotFound;
        };
    }

    fn requireActiveTab(self: *Session) SessionError!*PageSlot {
        _ = try self.requireEngine();
        if (self.active_tab_id == 0) {
            logErr("[ZAWRA-SESSION] operation requires an active tab, but none is selected", .{});
            return SessionError.NoActiveTab;
        }
        return self.findSlotMut(self.active_tab_id) orelse {
            logErr("[ZAWRA-SESSION] active_tab_id={d} missing from slot table", .{self.active_tab_id});
            return SessionError.TabNotFound;
        };
    }

    fn requireHandle(slot: *const PageSlot) SessionError!*page.ZawraPageHandle {
        return slot.page_handle orelse {
            logErr("[ZAWRA-SESSION] tab_id={d} has null page_handle", .{slot.tab_id});
            return SessionError.PageFailure;
        };
    }

    fn findSlotMut(self: *Session, tab_id: u32) ?*PageSlot {
        for (&self.slots) |*slot| {
            if (slot.in_use and slot.tab_id == tab_id) return slot;
        }
        return null;
    }

    fn findSlotConst(self: *const Session, tab_id: u32) ?*const PageSlot {
        for (&self.slots) |*slot| {
            if (slot.in_use and slot.tab_id == tab_id) return slot;
        }
        return null;
    }

    fn findFreeSlot(self: *Session) ?*PageSlot {
        for (&self.slots) |*slot| {
            if (!slot.in_use) return slot;
        }
        return null;
    }
};

// ============================================================================
// C-ABI Callback Trampolines (page.PageCallbacks -> SessionCallbacks)
// ============================================================================

fn slotFromUserData(user_data: ?*anyopaque) ?*PageSlot {
    const ptr = user_data orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn cStrSlice(ptr: ?[*:0]const u8) ?[]const u8 {
    return if (ptr) |p| std.mem.span(p) else null;
}

fn onLoadChangedTrampoline(
    _: ?*page.ZawraPageHandle,
    event: page.LoadEvent,
    failing_uri: ?[*:0]const u8,
    error_code: i32,
    error_message: ?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const slot = slotFromUserData(user_data) orelse return;
    switch (event) {
        .started => slot.loaded = false,
        .finished => slot.loaded = true,
        .failed => slot.loaded = false,
        .redirected, .committed => {},
    }
    const sess = slot.session orelse return;
    if (sess.callbacks.on_load_changed) |cb| {
        cb(slot.tab_id, event, cStrSlice(failing_uri), error_code, cStrSlice(error_message), sess.callbacks.user_data);
    }
}

fn onTitleChangedTrampoline(
    _: ?*page.ZawraPageHandle,
    title: ?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const slot = slotFromUserData(user_data) orelse return;
    const sess = slot.session orelse return;
    if (sess.callbacks.on_metadata) |cb| {
        cb(slot.tab_id, null, cStrSlice(title), sess.callbacks.user_data);
    }
}

fn onUriChangedTrampoline(
    _: ?*page.ZawraPageHandle,
    uri: ?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const slot = slotFromUserData(user_data) orelse return;
    const sess = slot.session orelse return;
    if (sess.callbacks.on_metadata) |cb| {
        cb(slot.tab_id, cStrSlice(uri), null, sess.callbacks.user_data);
    }
}

fn onFaviconChangedTrampoline(
    _: ?*page.ZawraPageHandle,
    page_uri: ?[*:0]const u8,
    rgba_pixels: ?[*]const u8,
    width: u32,
    height: u32,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const slot = slotFromUserData(user_data) orelse return;
    const sess = slot.session orelse return;
    const pixels = rgba_pixels orelse return;
    if (sess.callbacks.on_favicon) |cb| {
        cb(slot.tab_id, cStrSlice(page_uri) orelse "", pixels, width, height, sess.callbacks.user_data);
    }
}

fn onCreateNewPageTrampoline(
    _: ?*page.ZawraPageHandle,
    uri: ?[*:0]const u8,
    is_private: bool,
    user_data: ?*anyopaque,
) callconv(.c) ?*page.ZawraPageHandle {
    const slot = slotFromUserData(user_data) orelse return null;
    const sess = slot.session orelse return null;
    if (sess.callbacks.on_new_tab) |cb| {
        cb(slot.tab_id, cStrSlice(uri) orelse "", is_private, sess.callbacks.user_data);
    }
    return null;
}

fn onDownloadTrampoline(
    _: ?*page.ZawraPageHandle,
    event: ?*const page.DownloadEvent,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const slot = slotFromUserData(user_data) orelse {
        logTrampolineDrop("onDownloadTrampoline", "null user_data/slot");
        return;
    };
    const sess = slot.session orelse {
        logTrampolineDrop("onDownloadTrampoline", "null slot.session");
        return;
    };
    const ev = event orelse {
        logTrampolineDrop("onDownloadTrampoline", "null download event payload");
        return;
    };
    if (sess.callbacks.on_download) |cb| {
        cb(slot.tab_id, ev, sess.callbacks.user_data);
    }
}

fn onPermissionRequestTrampoline(
    _: ?*page.ZawraPageHandle,
    kind: page.PermissionKind,
    origin: ?[*:0]const u8,
    request_handle: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) page.PermissionDecision {
    const slot = slotFromUserData(user_data) orelse {
        logTrampolineDrop("onPermissionRequestTrampoline", "null user_data/slot; denying");
        return .deny;
    };
    const sess = slot.session orelse {
        logTrampolineDrop("onPermissionRequestTrampoline", "null slot.session; denying");
        return .deny;
    };
    if (sess.callbacks.on_permission) |cb| {
        return cb(slot.tab_id, kind, cStrSlice(origin) orelse "", request_handle, sess.callbacks.user_data);
    }
    return .prompt;
}

fn onAuthChallengeTrampoline(
    _: ?*page.ZawraPageHandle,
    challenge: ?*const page.AuthChallenge,
    user_data: ?*anyopaque,
) callconv(.c) bool {
    const slot = slotFromUserData(user_data) orelse {
        logTrampolineDrop("onAuthChallengeTrampoline", "null user_data/slot");
        return false;
    };
    const sess = slot.session orelse {
        logTrampolineDrop("onAuthChallengeTrampoline", "null slot.session");
        return false;
    };
    const ch = challenge orelse {
        logTrampolineDrop("onAuthChallengeTrampoline", "null challenge payload");
        return false;
    };
    if (sess.callbacks.on_auth_prompt) |cb| {
        return cb(slot.tab_id, ch, sess.callbacks.user_data);
    }
    return false;
}

fn onContextMenuTrampoline(
    _: ?*page.ZawraPageHandle,
    info: ?*const page.ContextMenuInfo,
    user_data: ?*anyopaque,
) callconv(.c) bool {
    const slot = slotFromUserData(user_data) orelse return false;
    const sess = slot.session orelse return false;
    const menu = info orelse return false;
    if (sess.callbacks.on_context_menu) |cb| {
        return cb(slot.tab_id, menu, sess.callbacks.user_data);
    }
    return false;
}

fn logTrampolineDrop(comptime name: []const u8, comptime reason: []const u8) void {
    if (!@import("builtin").is_test) {
        std.debug.print("[ZAWRA-SESSION] {s}: dropped callback ({s})\n", .{ name, reason });
    }
}

fn onProcessTerminatedTrampoline(
    _: ?*page.ZawraPageHandle,
    reason: page.ProcessTerminationReason,
    exit_code: i32,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const slot = slotFromUserData(user_data) orelse {
        logTrampolineDrop("onProcessTerminatedTrampoline", "null user_data/slot");
        return;
    };
    slot.crashed = true;
    slot.loaded = false;
    const sess = slot.session orelse {
        logTrampolineDrop("onProcessTerminatedTrampoline", "null slot.session");
        return;
    };
    if (sess.callbacks.on_process_terminated) |cb| {
        cb(slot.tab_id, reason, exit_code, sess.callbacks.user_data);
    }
}

fn onTlsInfoTrampoline(
    _: ?*page.ZawraPageHandle,
    info: ?*const page.TlsInfo,
    is_error: bool,
    user_data: ?*anyopaque,
) callconv(.c) bool {
    const slot = slotFromUserData(user_data) orelse {
        logTrampolineDrop("onTlsInfoTrampoline", "null user_data/slot");
        return false;
    };
    const sess = slot.session orelse {
        logTrampolineDrop("onTlsInfoTrampoline", "null slot.session");
        return false;
    };
    const tls = info orelse {
        logTrampolineDrop("onTlsInfoTrampoline", "null tls payload");
        return false;
    };
    if (sess.callbacks.on_tls_error) |cb| {
        return cb(slot.tab_id, tls, is_error, sess.callbacks.user_data);
    }
    return false;
}

fn onFrameReadyTrampoline(
    _: ?*page.ZawraPageHandle,
    frame: ?*const page.FrameReadyInfo,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const slot = slotFromUserData(user_data) orelse return;
    const sess = slot.session orelse return;
    const f = frame orelse {
        logErr("[ZAWRA-SESSION] onFrameReady received null frame for tab_id={d}", .{slot.tab_id});
        return;
    };
    if (sess.callbacks.on_frame_ready) |cb| {
        cb(slot.tab_id, f, sess.callbacks.user_data);
    }
}

fn onMultiPlaneFrameReadyTrampoline(
    _: ?*page.ZawraPageHandle,
    frame: ?*const page.DmaBufMultiPlaneInfo,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const slot = slotFromUserData(user_data) orelse return;
    const sess = slot.session orelse return;
    const f = frame orelse {
        logErr("[ZAWRA-SESSION] onMultiPlaneFrameReady received null frame for tab_id={d}", .{slot.tab_id});
        return;
    };
    if (sess.callbacks.on_multiplane_frame_ready) |cb| {
        cb(slot.tab_id, f, sess.callbacks.user_data);
    }
}

fn onInspectorMessageTrampoline(
    _: ?*page.ZawraPageHandle,
    json: ?[*]const u8,
    len: usize,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const slot = slotFromUserData(user_data) orelse return;
    const sess = slot.session orelse return;
    const ptr = json orelse return;
    if (len == 0) return;
    if (sess.callbacks.on_inspector_message) |cb| {
        cb(slot.tab_id, ptr[0..len], sess.callbacks.user_data);
    }
}

fn onConsoleMessageTrampoline(
    _: ?*page.ZawraPageHandle,
    level: u8,
    source: ?[*:0]const u8,
    line: u32,
    message: ?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const slot = slotFromUserData(user_data) orelse return;
    const sess = slot.session orelse return;
    if (sess.callbacks.on_console_message) |cb| {
        cb(
            slot.tab_id,
            level,
            cStrSlice(source) orelse "",
            line,
            cStrSlice(message) orelse "",
            sess.callbacks.user_data,
        );
    }
}

fn onFullscreenChangedTrampoline(
    _: ?*page.ZawraPageHandle,
    entering: bool,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const slot = slotFromUserData(user_data) orelse return;
    const sess = slot.session orelse return;
    if (sess.callbacks.on_fullscreen) |cb| {
        cb(slot.tab_id, entering, sess.callbacks.user_data);
    }
}

fn onHoverUriChangedTrampoline(
    _: ?*page.ZawraPageHandle,
    uri_or_null: ?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const slot = slotFromUserData(user_data) orelse return;
    const sess = slot.session orelse return;
    if (sess.callbacks.on_hover) |cb| {
        cb(slot.tab_id, cStrSlice(uri_or_null), sess.callbacks.user_data);
    }
}

fn onFindResultTrampoline(
    _: ?*page.ZawraPageHandle,
    match_count: u32,
    failed: bool,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const slot = slotFromUserData(user_data) orelse return;
    const sess = slot.session orelse return;
    if (sess.callbacks.on_find_result) |cb| {
        cb(slot.tab_id, match_count, failed, sess.callbacks.user_data);
    }
}

fn onRunFileChooserTrampoline(
    handle: ?*page.ZawraPageHandle,
    request: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) bool {
    return portal.onRunFileChooser(@ptrCast(handle), request, user_data) != 0;
}

fn makePageCallbacks(slot: *PageSlot) page.PageCallbacks {
    return .{
        .user_data = slot,
        .on_load_changed = onLoadChangedTrampoline,
        .on_title_changed = onTitleChangedTrampoline,
        .on_uri_changed = onUriChangedTrampoline,
        .on_favicon_changed = onFaviconChangedTrampoline,
        .on_create_new_page = onCreateNewPageTrampoline,
        .on_download = onDownloadTrampoline,
        .on_permission_request = onPermissionRequestTrampoline,
        .on_auth_challenge = onAuthChallengeTrampoline,
        .on_context_menu = onContextMenuTrampoline,
        .on_process_terminated = onProcessTerminatedTrampoline,
        .on_tls_info = onTlsInfoTrampoline,
        .on_frame_ready = onFrameReadyTrampoline,
        .on_fullscreen_changed = onFullscreenChangedTrampoline,
        .on_hover_uri_changed = onHoverUriChangedTrampoline,
        .on_find_result = onFindResultTrampoline,
        .on_run_file_chooser = onRunFileChooserTrampoline,
        .on_multiplane_frame_ready = onMultiPlaneFrameReadyTrampoline,
        .on_console_message = onConsoleMessageTrampoline,
        .on_inspector_message = onInspectorMessageTrampoline,
    };
}

// ============================================================================
// Unit Tests (MockPageOps — zero libWPEWebKit linkage required)
// ============================================================================

const MockPageOps = struct {
    engine_creates: usize = 0,
    engine_destroys: usize = 0,
    pump_calls: usize = 0,
    last_dark_mode: bool = false,
    dark_mode_calls: usize = 0,

    next_handle_id: usize = 1,
    page_creates: usize = 0,
    page_destroys: usize = 0,
    stored_callbacks: [MAX_TABS]?page.PageCallbacks = @splat(null),
    stored_handles: [MAX_TABS]usize = @splat(0),

    last_resize_handle: usize = 0,
    last_resize_w: u32 = 0,
    last_resize_h: u32 = 0,
    last_visible_handle: usize = 0,
    last_visible: bool = false,
    visible_calls: usize = 0,
    last_focus_handle: usize = 0,
    last_focus: bool = false,
    last_zoom_handle: usize = 0,
    last_zoom: f64 = 0.0,

    last_nav_handle: usize = 0,
    last_nav_uri: [128]u8 = @splat(0),
    last_nav_uri_len: usize = 0,
    reload_calls: usize = 0,
    reload_bypass_calls: usize = 0,
    stop_calls: usize = 0,
    back_calls: usize = 0,
    forward_calls: usize = 0,
    find_calls: usize = 0,
    find_next_calls: usize = 0,
    find_prev_calls: usize = 0,
    find_finish_calls: usize = 0,

    pointer_calls: usize = 0,
    last_pointer_handle: usize = 0,
    last_pointer_mods: u32 = 0,
    scroll_calls: usize = 0,
    last_scroll_handle: usize = 0,
    key_calls: usize = 0,
    last_key_handle: usize = 0,
    last_key_mods: u32 = 0,

    permission_calls: usize = 0,
    auth_calls: usize = 0,
    auth_cancel_calls: usize = 0,
    download_cancel_calls: usize = 0,
    tls_allow_calls: usize = 0,
    add_userscript_calls: usize = 0,
    clear_userscript_calls: usize = 0,
    last_userscript_handle: usize = 0,
    last_userscript_kind: page.UserScriptKind = .js,

    fn asSelf(ctx: ?*anyopaque) *MockPageOps {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn ops(self: *MockPageOps) PageOps {
        return .{
            .ctx = self,
            .engineCreate = engineCreate,
            .engineDestroy = engineDestroy,
            .enginePumpEvents = enginePumpEvents,
            .enginePumpEventsTimeout = enginePumpEventsTimeout,
            .engineWatchFd = engineWatchFd,
            .engineUnwatchFd = engineUnwatchFd,
            .engineWake = engineWake,
            .engineSetDarkMode = engineSetDarkMode,
            .engineAllowTlsCert = engineAllowTlsCert,
            .pageCreate = pageCreate,
            .pageDestroy = pageDestroy,
            .pageResize = pageResize,
            .pageSetVisible = pageSetVisible,
            .pageSetFocus = pageSetFocus,
            .pageSetZoom = pageSetZoom,
            .pageLoadUri = pageLoadUri,
            .pageReload = pageReload,
            .pageReloadBypassCache = pageReloadBypassCache,
            .pageStop = pageStop,
            .pageGoBack = pageGoBack,
            .pageGoForward = pageGoForward,
            .pageCanGoBack = pageCanGoBack,
            .pageCanGoForward = pageCanGoForward,
            .pageSetMuted = pageSetMuted,
            .pageExecuteEditingCommand = pageExecuteEditingCommand,
            .pageDownloadUri = pageDownloadUri,
            .pageOpenInspector = pageOpenInspector,
            .pageInspectorSendMessage = pageInspectorSendMessage,
            .pagePrintToPdf = pagePrintToPdf,
            .pageFindInPage = pageFindInPage,
            .pageFindNext = pageFindNext,
            .pageFindPrev = pageFindPrev,
            .pageFindFinish = pageFindFinish,
            .pageSendPointer = pageSendPointer,
            .pageSendScroll = pageSendScroll,
            .pageSendKey = pageSendKey,
            .pageAddUserscript = pageAddUserscript,
            .pageClearUserscripts = pageClearUserscripts,
            .permissionResolve = permissionResolve,
            .authAuthenticate = authAuthenticate,
            .authCancel = authCancel,
            .downloadCancel = downloadCancel,
        };
    }

    fn callbackForHandle(self: *MockPageOps, handle_id: usize) ?page.PageCallbacks {
        for (self.stored_handles, 0..) |hid, i| {
            if (hid == handle_id) return self.stored_callbacks[i];
        }
        return null;
    }

    fn engineCreate(ctx: ?*anyopaque, _: *const page.EngineConfig) page.PageError!*page.ZawraEngineContext {
        const self = asSelf(ctx);
        self.engine_creates += 1;
        return @ptrFromInt(0xE001);
    }
    fn engineDestroy(ctx: ?*anyopaque, _: *page.ZawraEngineContext) void {
        asSelf(ctx).engine_destroys += 1;
    }
    fn enginePumpEvents(ctx: ?*anyopaque, _: *page.ZawraEngineContext, _: bool) page.PageError!void {
        asSelf(ctx).pump_calls += 1;
    }
    fn enginePumpEventsTimeout(ctx: ?*anyopaque, _: *page.ZawraEngineContext, _: i32) page.PageError!void {
        asSelf(ctx).pump_calls += 1;
    }
    fn engineWatchFd(_: ?*anyopaque, _: *page.ZawraEngineContext, _: i32) page.PageError!void {}
    fn engineUnwatchFd(_: ?*anyopaque, _: *page.ZawraEngineContext, _: i32) page.PageError!void {}
    fn engineWake(_: ?*anyopaque, _: *page.ZawraEngineContext) page.PageError!void {}
    fn engineSetDarkMode(ctx: ?*anyopaque, _: *page.ZawraEngineContext, enabled: bool) page.PageError!void {
        const self = asSelf(ctx);
        self.last_dark_mode = enabled;
        self.dark_mode_calls += 1;
    }
    fn engineAllowTlsCert(ctx: ?*anyopaque, _: *page.ZawraEngineContext, _: [:0]const u8, _: ?*anyopaque) page.PageError!void {
        asSelf(ctx).tls_allow_calls += 1;
    }
    fn pageCreate(ctx: ?*anyopaque, _: *page.ZawraEngineContext, _: *const page.PageConfig, cbs: *const page.PageCallbacks) page.PageError!*page.ZawraPageHandle {
        const self = asSelf(ctx);
        const hid = 0x1000 + self.next_handle_id;
        self.next_handle_id += 1;
        self.page_creates += 1;
        for (&self.stored_handles, 0..) |*slot_hid, i| {
            if (slot_hid.* == 0) {
                slot_hid.* = hid;
                self.stored_callbacks[i] = cbs.*;
                break;
            }
        }
        return @ptrFromInt(hid);
    }
    fn pageDestroy(ctx: ?*anyopaque, handle: *page.ZawraPageHandle) void {
        const self = asSelf(ctx);
        self.page_destroys += 1;
        const hid = @intFromPtr(handle);
        for (&self.stored_handles, 0..) |*slot_hid, i| {
            if (slot_hid.* == hid) {
                slot_hid.* = 0;
                self.stored_callbacks[i] = null;
                break;
            }
        }
    }
    fn pageResize(ctx: ?*anyopaque, handle: *page.ZawraPageHandle, width: u32, height: u32) page.PageError!void {
        const self = asSelf(ctx);
        self.last_resize_handle = @intFromPtr(handle);
        self.last_resize_w = width;
        self.last_resize_h = height;
    }
    fn pageSetVisible(ctx: ?*anyopaque, handle: *page.ZawraPageHandle, visible: bool) page.PageError!void {
        const self = asSelf(ctx);
        self.visible_calls += 1;
        self.last_visible_handle = @intFromPtr(handle);
        self.last_visible = visible;
    }
    fn pageSetFocus(ctx: ?*anyopaque, handle: *page.ZawraPageHandle, focused: bool) page.PageError!void {
        const self = asSelf(ctx);
        self.last_focus_handle = @intFromPtr(handle);
        self.last_focus = focused;
    }
    fn pageSetZoom(ctx: ?*anyopaque, handle: *page.ZawraPageHandle, level: f64) page.PageError!void {
        const self = asSelf(ctx);
        self.last_zoom_handle = @intFromPtr(handle);
        self.last_zoom = level;
    }
    fn pageLoadUri(ctx: ?*anyopaque, handle: *page.ZawraPageHandle, uri: [:0]const u8) page.PageError!void {
        const self = asSelf(ctx);
        self.last_nav_handle = @intFromPtr(handle);
        const len = @min(uri.len, self.last_nav_uri.len);
        @memcpy(self.last_nav_uri[0..len], uri[0..len]);
        self.last_nav_uri_len = len;
    }
    fn pageReload(ctx: ?*anyopaque, _: *page.ZawraPageHandle) page.PageError!void {
        asSelf(ctx).reload_calls += 1;
    }
    fn pageReloadBypassCache(ctx: ?*anyopaque, _: *page.ZawraPageHandle) page.PageError!void {
        asSelf(ctx).reload_bypass_calls += 1;
    }
    fn pageStop(ctx: ?*anyopaque, _: *page.ZawraPageHandle) page.PageError!void {
        asSelf(ctx).stop_calls += 1;
    }
    fn pageGoBack(ctx: ?*anyopaque, _: *page.ZawraPageHandle) page.PageError!void {
        asSelf(ctx).back_calls += 1;
    }
    fn pageGoForward(ctx: ?*anyopaque, _: *page.ZawraPageHandle) page.PageError!void {
        asSelf(ctx).forward_calls += 1;
    }
    fn pageCanGoBack(_: ?*anyopaque, _: *page.ZawraPageHandle) bool {
        return false;
    }
    fn pageCanGoForward(_: ?*anyopaque, _: *page.ZawraPageHandle) bool {
        return false;
    }
    fn pageSetMuted(_: ?*anyopaque, _: *page.ZawraPageHandle, _: bool) page.PageError!void {}
    fn pageExecuteEditingCommand(_: ?*anyopaque, _: *page.ZawraPageHandle, _: [:0]const u8) page.PageError!void {}
    fn pageDownloadUri(_: ?*anyopaque, _: *page.ZawraPageHandle, _: [:0]const u8) page.PageError!void {}
    fn pageOpenInspector(_: ?*anyopaque, _: *page.ZawraPageHandle) page.PageError!void {}
    fn pageInspectorSendMessage(_: ?*anyopaque, _: *page.ZawraPageHandle, _: []const u8) page.PageError!void {}
    fn pagePrintToPdf(_: ?*anyopaque, _: *page.ZawraPageHandle, _: [:0]const u8) page.PageError!void {}
    fn pageFindInPage(ctx: ?*anyopaque, _: *page.ZawraPageHandle, _: [:0]const u8, _: u32, _: u32) page.PageError!void {
        asSelf(ctx).find_calls += 1;
    }
    fn pageFindNext(ctx: ?*anyopaque, _: *page.ZawraPageHandle) page.PageError!void {
        asSelf(ctx).find_next_calls += 1;
    }
    fn pageFindPrev(ctx: ?*anyopaque, _: *page.ZawraPageHandle) page.PageError!void {
        asSelf(ctx).find_prev_calls += 1;
    }
    fn pageFindFinish(ctx: ?*anyopaque, _: *page.ZawraPageHandle) page.PageError!void {
        asSelf(ctx).find_finish_calls += 1;
    }
    fn pageSendPointer(ctx: ?*anyopaque, handle: *page.ZawraPageHandle, _: page.PointerEventKind, _: f64, _: f64, _: u32, modifiers: u32, _: u32) page.PageError!void {
        const self = asSelf(ctx);
        self.pointer_calls += 1;
        self.last_pointer_handle = @intFromPtr(handle);
        self.last_pointer_mods = modifiers;
    }
    fn pageSendScroll(ctx: ?*anyopaque, handle: *page.ZawraPageHandle, _: f64, _: f64, _: f64, _: f64, _: u32, _: u32, _: bool) page.PageError!void {
        const self = asSelf(ctx);
        self.scroll_calls += 1;
        self.last_scroll_handle = @intFromPtr(handle);
    }
    fn pageSendKey(ctx: ?*anyopaque, handle: *page.ZawraPageHandle, _: u32, _: page.KeyEventState, modifiers: u32, _: u32) page.PageError!void {
        const self = asSelf(ctx);
        self.key_calls += 1;
        self.last_key_handle = @intFromPtr(handle);
        self.last_key_mods = modifiers;
    }
    fn pageAddUserscript(ctx: ?*anyopaque, handle: *page.ZawraPageHandle, spec: *const page.UserScriptSpec) page.PageError!void {
        const self = asSelf(ctx);
        self.add_userscript_calls += 1;
        self.last_userscript_handle = @intFromPtr(handle);
        self.last_userscript_kind = spec.kind;
    }
    fn pageClearUserscripts(ctx: ?*anyopaque, handle: *page.ZawraPageHandle) page.PageError!void {
        const self = asSelf(ctx);
        self.clear_userscript_calls += 1;
        self.last_userscript_handle = @intFromPtr(handle);
    }
    fn permissionResolve(ctx: ?*anyopaque, _: ?*anyopaque, _: bool) page.PageError!void {
        asSelf(ctx).permission_calls += 1;
    }
    fn authAuthenticate(ctx: ?*anyopaque, _: ?*anyopaque, _: [:0]const u8, _: [:0]const u8) page.PageError!void {
        asSelf(ctx).auth_calls += 1;
    }
    fn authCancel(ctx: ?*anyopaque, _: ?*anyopaque) page.PageError!void {
        asSelf(ctx).auth_cancel_calls += 1;
    }
    fn downloadCancel(ctx: ?*anyopaque, _: u64) page.PageError!void {
        asSelf(ctx).download_cancel_calls += 1;
    }
};

test "engine init, pump, dark mode, deinit, and double-deinit safety" {
    var mock: MockPageOps = .{};
    const cfg: page.EngineConfig = .{ .dark_mode = true };
    var sess = try Session.initWithOps(&cfg, mock.ops());
    try std.testing.expect(sess.isInitialized());
    try std.testing.expectEqual(@as(usize, 1), mock.engine_creates);

    try sess.pumpEvents();
    try sess.pumpEventsSingle();
    try std.testing.expectEqual(@as(usize, 2), mock.pump_calls);

    try sess.setDarkMode(false);
    try std.testing.expectEqual(@as(usize, 1), mock.dark_mode_calls);
    try std.testing.expect(!mock.last_dark_mode);

    sess.deinit();
    try std.testing.expect(!sess.isInitialized());
    try std.testing.expectEqual(@as(usize, 1), mock.engine_destroys);

    // Double-deinit must be a safe no-op
    sess.deinit();
    try std.testing.expectEqual(@as(usize, 1), mock.engine_destroys);
    try std.testing.expectError(SessionError.NotInitialized, sess.pumpEvents());
}

test "multi-tab lifecycle, switching visibility, navigation, zoom, resize, find, and responders" {
    var mock: MockPageOps = .{};
    const cfg: page.EngineConfig = .{};
    var sess = try Session.initWithOps(&cfg, mock.ops());
    defer sess.deinit();

    try sess.createTab(1, 800, 600, false);
    try sess.createTab(2, 1024, 768, true);
    try std.testing.expectEqual(@as(usize, 2), sess.tabCount());
    try std.testing.expect(sess.getTabSlot(2).?.is_private);

    try sess.setActiveTab(1, true, 900, 700);
    try std.testing.expectEqual(@as(u32, 1), sess.activeTabId());
    try std.testing.expect(sess.getTabSlot(1).?.visible);
    try std.testing.expectEqual(@as(u32, 900), mock.last_resize_w);
    try std.testing.expectEqual(@as(u32, 700), mock.last_resize_h);

    // Switching to tab 2 hides tab 1
    try sess.setActiveTab(2, true, 1280, 720);
    try std.testing.expectEqual(@as(u32, 2), sess.activeTabId());
    try std.testing.expect(!sess.getTabSlot(1).?.visible);
    try std.testing.expect(sess.getTabSlot(2).?.visible);

    try sess.navigate(1, "https://example.com");
    try std.testing.expectEqualStrings("https://example.com", mock.last_nav_uri[0..mock.last_nav_uri_len]);
    try sess.reload(1);
    try sess.reloadBypassCache(1);
    try sess.stop(1);
    try sess.goBack(1);
    try sess.goForward(1);
    try std.testing.expectEqual(@as(usize, 1), mock.reload_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.reload_bypass_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.stop_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.back_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.forward_calls);

    try sess.setZoom(2, 1.5);
    try std.testing.expectEqual(@as(f64, 1.5), sess.getTabSlot(2).?.zoom);
    try std.testing.expectError(SessionError.InvalidArgument, sess.setZoom(2, 0.0));

    try sess.resize(1440, 900);
    try std.testing.expectEqual(@as(u32, 1440), sess.getTabSlot(2).?.width);
    try std.testing.expectEqual(@as(u32, 900), sess.getTabSlot(2).?.height);

    try sess.findText("zawra");
    try sess.findNext();
    try sess.findPrev();
    try sess.clearFind();
    try std.testing.expectEqual(@as(usize, 1), mock.find_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.find_next_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.find_prev_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.find_finish_calls);

    try sess.resolvePermission(@ptrFromInt(0xABCD), true);
    try sess.authenticate(@ptrFromInt(0xABCD), "alice", "secret");
    try sess.cancelAuth(@ptrFromInt(0xABCD));
    try sess.cancelDownload(42);
    try sess.allowTlsHost("example.com", @ptrFromInt(0xBEEF));
    try std.testing.expectEqual(@as(usize, 1), mock.permission_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.auth_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.auth_cancel_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.download_cancel_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.tls_allow_calls);

    try sess.destroyTab(2);
    try std.testing.expectEqual(@as(u32, 0), sess.activeTabId());
    try std.testing.expectEqual(@as(usize, 1), sess.tabCount());
}

test "input routing goes only to active tab and rejects when no active tab" {
    var mock: MockPageOps = .{};
    const cfg: page.EngineConfig = .{};
    var sess = try Session.initWithOps(&cfg, mock.ops());
    defer sess.deinit();

    try std.testing.expectError(SessionError.NoActiveTab, sess.sendPointer(.move, 10, 20, 0, 0, 1));
    try std.testing.expectError(SessionError.NoActiveTab, sess.sendScroll(10, 20, 0, 5, 0, 2, false));
    try std.testing.expectError(SessionError.NoActiveTab, sess.sendKeyboard(30, .pressed, 0, 3));

    try sess.createTab(10, 800, 600, false);
    try sess.createTab(20, 800, 600, false);
    try sess.setActiveTab(20, true, 800, 600);
    const tab20_handle = @intFromPtr(sess.getTabSlot(20).?.page_handle.?);

    // UI modifiers: Shift (bit 0) + Control (bit 2) -> ZAWRA_MOD_SHIFT (bit 0) + ZAWRA_MOD_CTRL (bit 2)
    const ui_mods: u32 = (1 << 0) | (1 << 2);
    try sess.sendPointer(.button_down, 15.0, 25.0, 1, ui_mods, 100);
    try sess.sendScroll(15.0, 25.0, 0.0, -12.0, 1, 101, true);
    try sess.sendKeyboard(38, .pressed, ui_mods, 102);

    try std.testing.expectEqual(@as(usize, 1), mock.pointer_calls);
    try std.testing.expectEqual(tab20_handle, mock.last_pointer_handle);
    try std.testing.expectEqual(page.ZAWRA_MOD_SHIFT | page.ZAWRA_MOD_CTRL, mock.last_pointer_mods);
    try std.testing.expectEqual(@as(usize, 1), mock.scroll_calls);
    try std.testing.expectEqual(tab20_handle, mock.last_scroll_handle);
    try std.testing.expectEqual(@as(usize, 1), mock.key_calls);
    try std.testing.expectEqual(tab20_handle, mock.last_key_handle);
    try std.testing.expectEqual(page.ZAWRA_MOD_SHIFT | page.ZAWRA_MOD_CTRL, mock.last_key_mods);
}

test "callback forwarding updates load state, crash state, and forwards frame_ready" {
    const Capture = struct {
        frame_count: usize = 0,
        last_tab_id: u32 = 0,
        last_frame_w: u32 = 0,
        last_title_len: usize = 0,
        crashed_count: usize = 0,

        fn onFrame(tab_id: u32, frame: *const page.FrameReadyInfo, user_data: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(user_data.?));
            self.frame_count += 1;
            self.last_tab_id = tab_id;
            self.last_frame_w = frame.width;
        }
        fn onMeta(tab_id: u32, _: ?[]const u8, title: ?[]const u8, user_data: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(user_data.?));
            self.last_tab_id = tab_id;
            if (title) |t| self.last_title_len = t.len;
        }
        fn onCrash(_: u32, _: page.ProcessTerminationReason, _: i32, user_data: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(user_data.?));
            self.crashed_count += 1;
        }
    };

    var mock: MockPageOps = .{};
    const cfg: page.EngineConfig = .{};
    var sess = try Session.initWithOps(&cfg, mock.ops());
    defer sess.deinit();

    var cap: Capture = .{};
    sess.setCallbacks(.{
        .user_data = &cap,
        .on_frame_ready = Capture.onFrame,
        .on_metadata = Capture.onMeta,
        .on_process_terminated = Capture.onCrash,
    });

    try sess.createTab(7, 640, 480, false);
    try sess.setActiveTab(7, true, 640, 480);
    const hid = @intFromPtr(sess.getTabSlot(7).?.page_handle.?);
    const cbs = mock.callbackForHandle(hid).?;

    try std.testing.expect(!sess.isActiveTabLoaded());
    cbs.on_load_changed.?(null, .finished, null, 0, null, cbs.user_data);
    try std.testing.expect(sess.isActiveTabLoaded());

    cbs.on_title_changed.?(null, "Hello", cbs.user_data);
    try std.testing.expectEqual(@as(usize, 5), cap.last_title_len);

    const frame: page.FrameReadyInfo = .{ .width = 640, .height = 480 };
    cbs.on_frame_ready.?(null, &frame, cbs.user_data);
    try std.testing.expectEqual(@as(usize, 1), cap.frame_count);
    try std.testing.expectEqual(@as(u32, 7), cap.last_tab_id);
    try std.testing.expectEqual(@as(u32, 640), cap.last_frame_w);

    try std.testing.expect(!sess.hasWebProcessCrashed());
    cbs.on_process_terminated.?(null, .crashed, -1, cbs.user_data);
    try std.testing.expect(sess.hasWebProcessCrashed());
    try std.testing.expect(!sess.isActiveTabLoaded());
    try std.testing.expectEqual(@as(usize, 1), cap.crashed_count);
}

test "capacity boundary MAX_TABS and unknown tab error handling" {
    var mock: MockPageOps = .{};
    const cfg: page.EngineConfig = .{};
    var sess = try Session.initWithOps(&cfg, mock.ops());
    defer sess.deinit();

    var i: u32 = 1;
    while (i <= MAX_TABS) : (i += 1) {
        try sess.createTab(i, 400, 300, false);
    }
    try std.testing.expectEqual(MAX_TABS, sess.tabCount());
    try std.testing.expectError(SessionError.TabCapacityExceeded, sess.createTab(999, 400, 300, false));
    try std.testing.expectError(SessionError.TabAlreadyExists, sess.createTab(1, 400, 300, false));
    try std.testing.expectError(SessionError.InvalidTabId, sess.createTab(0, 400, 300, false));
    try std.testing.expectError(SessionError.TabNotFound, sess.navigate(999, "https://example.com"));
    try std.testing.expectError(SessionError.TabNotFound, sess.destroyTab(999));
    try std.testing.expectError(SessionError.TabNotFound, sess.setActiveTab(999, true, 400, 300));
}

test "addUserscript and clearUserscripts dispatch to target tab handle" {
    var mock: MockPageOps = .{};
    const cfg: page.EngineConfig = .{};
    var sess = try Session.initWithOps(&cfg, mock.ops());
    defer sess.deinit();

    try sess.createTab(5, 800, 600, false);
    const hid = @intFromPtr(sess.getTabSlot(5).?.page_handle.?);

    try sess.clearUserscripts(5);
    try std.testing.expectEqual(@as(usize, 1), mock.clear_userscript_calls);
    try std.testing.expectEqual(hid, mock.last_userscript_handle);

    const js = "window.__test = 1;";
    const spec: page.UserScriptSpec = .{
        .kind = .js,
        .injection_time = .document_start,
        .source = js.ptr,
        .source_len = js.len,
        .top_frame_only = false,
    };
    try sess.addUserscript(5, &spec);
    try std.testing.expectEqual(@as(usize, 1), mock.add_userscript_calls);
    try std.testing.expectEqual(hid, mock.last_userscript_handle);
    try std.testing.expectEqual(page.UserScriptKind.js, mock.last_userscript_kind);

    try std.testing.expectError(SessionError.TabNotFound, sess.clearUserscripts(999));
    try std.testing.expectError(SessionError.TabNotFound, sess.addUserscript(999, &spec));
}
