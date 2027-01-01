//! Zawra Browser — OS-Agnostic Engine Facade
//!
//! Replaces the legacy Linux/Wayland/GLib bridge for all UI shell callers.
//! Wraps a module-level `engine.session.Session` and `engine.frame_sink.FrameSink`
//! with zero Wayland handles, zero dynamic library loading of WebKit, and zero
//! GLib/GObject C calls.

const std = @import("std");
const builtin = @import("builtin");

pub const page = @import("engine/page.zig");
pub const input = @import("engine/input.zig");
pub const controller = @import("engine/controller.zig");
pub const frame_sink = @import("engine/frame_sink.zig");
pub const session = @import("engine/session.zig");
pub const context_menu = @import("engine/context_menu.zig");
pub const permissions = @import("engine/permissions.zig");
pub const print_view = @import("engine/print_view.zig");
pub const userscripts = @import("engine/userscripts.zig");
pub const sieve_ffi = @import("engine/sieve_ffi.zig");
pub const portal = @import("engine/portal.zig");

// ============================================================================
// Re-exported helpers (pure-Zig, OS-agnostic)
// ============================================================================

pub const sieveIsDomainEnabled = sieve_ffi.sieveIsDomainEnabled;
pub const sieveSetDomainEnabled = sieve_ffi.sieveSetDomainEnabled;
pub const sieveGetBlockedCount = sieve_ffi.sieveGetBlockedCount;
pub const sieveGetTotalRequests = sieve_ffi.sieveGetTotalRequests;
pub const resetMockSieveState = sieve_ffi.resetMockSieveState;
pub const sanitizeDbusUniqueName = portal.sanitizeDbusUniqueName;
pub const percentDecodeFileUri = portal.percentDecodeFileUri;
pub const DirtyFlags = frame_sink.DirtyFlags;

// ============================================================================
// Public UI-facing event & callback types
// ============================================================================

pub const DownloadEventKind = enum(u8) {
    started = 0,
    destination_decided = 1,
    progress = 2,
    finished = 3,
    failed = 4,
};

pub const DownloadEvent = struct {
    id: u64,
    kind: DownloadEventKind,
    url: []const u8,
    filename: []const u8,
    dest_path: []const u8,
    received_bytes: u64,
    progress: f64,
};

pub const MetadataCallback = *const fn (tab_id: u32, maybe_uri: ?[]const u8, maybe_title: ?[]const u8) void;
pub const FaviconCallback = *const fn (tab_id: u32, page_uri: []const u8, rgba_32x32: *const [32 * 32 * 4]u8) void;
pub const DownloadCallback = *const fn (ev: DownloadEvent) void;
pub const NewTabCallback = *const fn (url: []const u8, is_private: bool) void;
pub const HoverCallback = *const fn (maybe_uri: ?[]const u8) void;
pub const ConsoleMessageCallback = *const fn (level: u8, source: []const u8, line: u32, message: []const u8) void;
pub const InspectorMessageCallback = *const fn (tab_id: u32, json: []const u8) void;
pub const ContextMenuCallback = *const fn (link_uri: []const u8, image_uri: []const u8, has_selection: bool) void;
pub const PermissionCallback = *const fn (tab_id: u32, kind: permissions.PermissionKind, origin: []const u8, request_ptr: ?*anyopaque) void;
pub const AuthPromptCallback = *const fn (tab_id: u32, host: []const u8, realm: []const u8, port: u16, is_proxy: bool, request_ptr: ?*anyopaque) void;
pub const TlsErrorCallback = *const fn (tab_id: u32, host: []const u8, uri: []const u8, tls_errors: u32, cert_ptr: ?*anyopaque) void;
pub const FullscreenCallback = *const fn (entering: bool) void;

// ============================================================================
// Module-level session, frame sink, and UI state
// ============================================================================

const MAX_URL_LEN: usize = 16384;
const ZOOM_STEP: f64 = 0.1;
const ZOOM_MIN: f64 = 0.5;
const ZOOM_MAX: f64 = 3.0;

var g_session: ?session.Session = null;
var g_frame_sink: ?frame_sink.FrameSink = null;
var g_initialized: bool = false;
var g_headless: bool = true;
var g_viewport_w: u32 = 1280;
var g_viewport_h: u32 = 800;
var g_visible: bool = true;
var g_active_zoom: f64 = 1.0;
var g_active_loading: bool = false;

pub var web_dark_mode: bool = true;

var g_crashed: bool = false;
var g_crash_count: u32 = 0;
var g_last_term_reason: ?i32 = null;
var g_last_sup_signal: ?i32 = null;
var g_last_sup_exit_code: ?i32 = null;

// UI callbacks
var g_metadata_cb: ?MetadataCallback = null;
var g_favicon_cb: ?FaviconCallback = null;
var g_download_cb: ?DownloadCallback = null;
var g_new_tab_cb: ?NewTabCallback = null;
var g_hover_cb: ?HoverCallback = null;
var g_console_message_cb: ?ConsoleMessageCallback = null;
var g_inspector_message_cb: ?InspectorMessageCallback = null;
var g_context_menu_cb: ?ContextMenuCallback = null;
var g_permission_cb: ?PermissionCallback = null;
var g_auth_prompt_cb: ?AuthPromptCallback = null;
var g_tls_error_cb: ?TlsErrorCallback = null;
var g_fullscreen_cb: ?FullscreenCallback = null;

const MAX_TAB_URI_LEN: usize = 2048;

// Per-tab lightweight tracking (zoom, loaded flag, history availability, mute, Sieve URI)
const TabMeta = struct {
    in_use: bool = false,
    tab_id: u32 = 0,
    loaded: bool = false,
    loading: bool = false,
    can_go_back: bool = false,
    can_go_forward: bool = false,
    muted: bool = false,
    zoom: f64 = 1.0,
    current_uri_buf: [MAX_TAB_URI_LEN]u8 = @splat(0),
    current_uri_len: usize = 0,
    last_sieve_uri_buf: [MAX_TAB_URI_LEN]u8 = @splat(0),
    last_sieve_uri_len: usize = 0,

    fn currentUri(self: *const TabMeta) []const u8 {
        return self.current_uri_buf[0..self.current_uri_len];
    }

    fn setCurrentUri(self: *TabMeta, uri: []const u8) void {
        const n = @min(uri.len, MAX_TAB_URI_LEN);
        @memcpy(self.current_uri_buf[0..n], uri[0..n]);
        self.current_uri_len = n;
    }

    fn lastSieveUri(self: *const TabMeta) []const u8 {
        return self.last_sieve_uri_buf[0..self.last_sieve_uri_len];
    }

    fn setLastSieveUri(self: *TabMeta, uri: []const u8) void {
        const n = @min(uri.len, MAX_TAB_URI_LEN);
        @memcpy(self.last_sieve_uri_buf[0..n], uri[0..n]);
        self.last_sieve_uri_len = n;
    }
};

var g_tab_meta: [session.MAX_TABS]TabMeta = @splat(.{});
var g_profile_userscripts: []userscripts.LoadedScript = &.{};

// Test counters & inspection buffers (preserved for state/blackbox tests)
pub var test_auth_submit_count: u32 = 0;
pub var test_back_count: u32 = 0;
pub var test_clipboard_copy_count: u32 = 0;
pub var test_copy_selection_count: u32 = 0;
pub var test_cut_count: u32 = 0;
pub var test_dark_mode_calls: u32 = 0;
pub var test_download_uri_count: u32 = 0;
pub var test_find_finish_count: u32 = 0;
pub var test_find_next_count: u32 = 0;
pub var test_find_prev_count: u32 = 0;
pub var test_find_search_count: u32 = 0;
pub var test_forward_count: u32 = 0;
pub var test_inspector_open_count: u32 = 0;
pub var test_mute_toggle_count: u32 = 0;
pub var test_paste_count: u32 = 0;
pub var test_print_count: u32 = 0;
pub var test_reload_bypass_count: u32 = 0;
pub var test_reload_count: u32 = 0;
pub var test_select_all_count: u32 = 0;
pub var test_tls_allow_count: u32 = 0;
pub var test_zoom_in_count: u32 = 0;
pub var test_zoom_out_count: u32 = 0;
pub var test_zoom_reset_count: u32 = 0;

var g_test_clipboard_buf: [4096]u8 = @splat(0);
var g_test_clipboard_len: usize = 0;
var g_test_download_uri_buf: [4096]u8 = @splat(0);
var g_test_download_uri_len: usize = 0;

pub fn getTestLastClipboard() []const u8 {
    return g_test_clipboard_buf[0..g_test_clipboard_len];
}

pub fn getTestLastDownloadUri() []const u8 {
    return g_test_download_uri_buf[0..g_test_download_uri_len];
}

// ============================================================================
// Internal helpers
// ============================================================================

fn findTabMeta(tab_id: u32) ?*TabMeta {
    for (&g_tab_meta) |*m| {
        if (m.in_use and m.tab_id == tab_id) return m;
    }
    return null;
}

fn ensureTabMeta(tab_id: u32) ?*TabMeta {
    if (findTabMeta(tab_id)) |existing| return existing;
    for (&g_tab_meta) |*m| {
        if (!m.in_use) {
            m.* = .{ .in_use = true, .tab_id = tab_id };
            return m;
        }
    }
    return null;
}

fn removeTabMeta(tab_id: u32) void {
    if (findTabMeta(tab_id)) |m| {
        m.* = .{};
    }
}

fn cStrToSlice(ptr: ?[*:0]const u8) []const u8 {
    if (ptr) |p| return std.mem.span(p);
    return "";
}

fn mapPermissionKind(kind: page.PermissionKind) permissions.PermissionKind {
    return switch (kind) {
        .geolocation => .geolocation,
        .notifications => .notifications,
        .microphone => .microphone,
        .camera => .camera,
        .clipboard => .clipboard,
        .media_key_system => .media_key_system,
        .device_info => .device_info,
    };
}

fn mapDownloadKind(kind: page.DownloadEventKind) DownloadEventKind {
    return switch (kind) {
        .started => .started,
        .destination_decided => .destination_decided,
        .progress => .progress,
        .finished => .finished,
        .failed => .failed,
    };
}

fn logEngineErr(comptime fmt: []const u8, args: anytype) void {
    if (!builtin.is_test) {
        std.debug.print("[ZAWRA-ENGINE] " ++ fmt ++ "\n", args);
    }
}

fn isHttpUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://");
}

/// Clears stale injected scripts/styles on `tab_id` and injects fresh Zawra Sieve
/// scriptlets (`DOCUMENT_START`), Sieve cosmetic CSS, and matching profile userscripts
/// for `url` via `ZawraPageAPI`.
fn applyContentScriptsForTab(tab_id: u32, url: []const u8) void {
    const sess = &(g_session orelse return);
    sess.clearUserscripts(tab_id) catch |err| {
        logEngineErr("clearUserscripts(tab={d}) failed: {}", .{ tab_id, err });
        return;
    };

    if (findTabMeta(tab_id)) |m| {
        m.setLastSieveUri(url);
    }

    if (!isHttpUrl(url)) return;

    if (sieve_ffi.sieveGetInjectedScript(url)) |js_ptr| {
        defer sieve_ffi.sieveFreeString(js_ptr);
        const js_slice = std.mem.span(js_ptr);
        if (js_slice.len > 0) {
            const spec: page.UserScriptSpec = .{
                .kind = .js,
                .injection_time = .document_start,
                .source = js_slice.ptr,
                .source_len = js_slice.len,
                .top_frame_only = false,
            };
            sess.addUserscript(tab_id, &spec) catch |err| {
                logEngineErr("addUserscript(sieve JS, tab={d}) failed: {}", .{ tab_id, err });
            };
        }
    }

    if (sieve_ffi.sieveGetCosmeticCss(url)) |css_ptr| {
        defer sieve_ffi.sieveFreeString(css_ptr);
        const css_slice = std.mem.span(css_ptr);
        if (css_slice.len > 0) {
            const spec: page.UserScriptSpec = .{
                .kind = .css,
                .injection_time = .document_start,
                .source = css_slice.ptr,
                .source_len = css_slice.len,
                .top_frame_only = false,
            };
            sess.addUserscript(tab_id, &spec) catch |err| {
                logEngineErr("addUserscript(sieve CSS, tab={d}) failed: {}", .{ tab_id, err });
            };
        }
    }

    for (g_profile_userscripts) |*script| {
        if (!userscripts.shouldInject(&script.meta, url)) continue;
        const spec: page.UserScriptSpec = .{
            .kind = if (script.kind == .js) .js else .css,
            .injection_time = if (script.meta.run_at == .document_start) .document_start else .document_end,
            .source = script.source.ptr,
            .source_len = script.source.len,
            .top_frame_only = false,
        };
        sess.addUserscript(tab_id, &spec) catch |err| {
            logEngineErr("addUserscript(profile '{s}', tab={d}) failed: {}", .{ script.filename, tab_id, err });
        };
    }
}

var g_nav_debug_cached: i8 = -1;
fn navDebugLogsEnabled() bool {
    if (g_nav_debug_cached >= 0) return g_nav_debug_cached == 1;
    var enabled = false;
    if (std.c.getenv("ZAWRA_DEBUG")) |raw| {
        const val = std.mem.span(raw);
        if (val.len > 0 and !std.mem.eql(u8, val, "0")) enabled = true;
    }
    if (!enabled) {
        if (std.c.getenv("ZAWRA_DEBUG_LOGS")) |raw| {
            const val = std.mem.span(raw);
            var it = std.mem.splitScalar(u8, val, ',');
            while (it.next()) |tok| {
                const t = std.mem.trim(u8, tok, " \t");
                if (std.mem.eql(u8, t, "shell") or std.mem.eql(u8, t, "all") or std.mem.eql(u8, t, "1")) {
                    enabled = true;
                    break;
                }
            }
        }
    }
    g_nav_debug_cached = if (enabled) 1 else 0;
    return enabled;
}

fn onSessionMetadata(tab_id: u32, uri: ?[]const u8, title: ?[]const u8, _: ?*anyopaque) void {
    if (navDebugLogsEnabled()) std.debug.print("[ZAWRA-NAV] onSessionMetadata tab={d} uri='{s}' title='{s}'\n", .{ tab_id, uri orelse "<null>", title orelse "<null>" });
    if (uri) |u| {
        if (u.len > 0) {
            if (findTabMeta(tab_id)) |m| {
                m.setCurrentUri(u);
                if (m.loading and !std.mem.eql(u8, m.lastSieveUri(), u)) {
                    applyContentScriptsForTab(tab_id, u);
                }
            }
        }
    }
    if (g_metadata_cb) |cb| cb(tab_id, uri, title);
}

fn onSessionFavicon(
    tab_id: u32,
    page_uri: []const u8,
    rgba_pixels: [*]const u8,
    width: u32,
    height: u32,
    _: ?*anyopaque,
) void {
    if (width != 32 or height != 32) {
        logEngineErr("ignoring favicon with unexpected dimensions {d}x{d} (expected 32x32)", .{ width, height });
        return;
    }
    if (g_favicon_cb) |cb| {
        const rgba_ptr: *const [32 * 32 * 4]u8 = @ptrCast(rgba_pixels);
        cb(tab_id, page_uri, rgba_ptr);
    }
}

fn onSessionDownload(_: u32, ev: *const page.DownloadEvent, _: ?*anyopaque) void {
    if (g_download_cb) |cb| {
        cb(.{
            .id = ev.id,
            .kind = mapDownloadKind(ev.kind),
            .url = cStrToSlice(ev.url),
            .filename = cStrToSlice(ev.filename),
            .dest_path = cStrToSlice(ev.dest_path),
            .received_bytes = ev.received_bytes,
            .progress = ev.progress,
        });
    }
}

fn onSessionNewTab(_: u32, uri: []const u8, is_private: bool, _: ?*anyopaque) void {
    if (g_new_tab_cb) |cb| cb(uri, is_private);
}

fn onSessionHover(_: u32, uri: ?[]const u8, _: ?*anyopaque) void {
    if (g_hover_cb) |cb| cb(uri);
}

fn onSessionConsoleMessage(_: u32, level: u8, source: []const u8, line: u32, message: []const u8, _: ?*anyopaque) void {
    if (g_console_message_cb) |cb| cb(level, source, line, message);
}

fn onSessionInspectorMessage(tab_id: u32, json: []const u8, _: ?*anyopaque) void {
    if (g_inspector_message_cb) |cb| cb(tab_id, json);
}

fn onSessionContextMenu(_: u32, info: *const page.ContextMenuInfo, _: ?*anyopaque) bool {
    if (g_context_menu_cb) |cb| {
        cb(
            cStrToSlice(info.link_uri),
            cStrToSlice(info.image_uri),
            info.has_selection,
        );
        return true;
    }
    return false;
}

fn onSessionPermission(
    tab_id: u32,
    kind: page.PermissionKind,
    origin: []const u8,
    request_handle: ?*anyopaque,
    _: ?*anyopaque,
) page.PermissionDecision {
    if (g_permission_cb) |cb| {
        cb(tab_id, mapPermissionKind(kind), origin, request_handle);
        return .prompt;
    }
    return .deny;
}

fn onSessionAuthPrompt(tab_id: u32, challenge: *const page.AuthChallenge, _: ?*anyopaque) bool {
    if (g_auth_prompt_cb) |cb| {
        cb(
            tab_id,
            cStrToSlice(challenge.host),
            cStrToSlice(challenge.realm),
            challenge.port,
            challenge.is_proxy,
            null,
        );
        return true;
    }
    return false;
}

fn onSessionTlsError(tab_id: u32, info: *const page.TlsInfo, _: bool, _: ?*anyopaque) bool {
    if (g_tls_error_cb) |cb| {
        cb(
            tab_id,
            cStrToSlice(info.host),
            cStrToSlice(info.uri),
            info.tls_errors,
            null,
        );
        return true;
    }
    return false;
}

fn onSessionFullscreen(_: u32, entering: bool, _: ?*anyopaque) void {
    if (g_fullscreen_cb) |cb| cb(entering);
}

fn closeDroppedSinglePlaneFd(frame: *const page.FrameReadyInfo) void {
    if (@import("builtin").os.tag != .linux) return;
    if (frame.dmabuf_fd >= 0) _ = std.c.close(frame.dmabuf_fd);
}

fn onSessionFrameReady(tab_id: u32, frame: *const page.FrameReadyInfo, _: ?*anyopaque) void {
    if (g_session) |*sess| {
        const active_id = sess.activeTabId();
        if (active_id != 0 and tab_id != active_id) {
            closeDroppedSinglePlaneFd(frame);
            return;
        }
    }
    if (g_frame_sink) |*sink| {
        sink.ingestFrame(frame) catch |err| {
            // importTextureDMABuf already closes dmabuf_fd on ImportFailed;
            // pre-import validation errors return before backend handoff.
            if (err != error.ImportFailed) {
                closeDroppedSinglePlaneFd(frame);
            }
            logEngineErr("FrameSink ingest failed: {}", .{err});
        };
    } else {
        closeDroppedSinglePlaneFd(frame);
    }
}

fn closeDroppedMultiPlaneFds(frame: *const page.DmaBufMultiPlaneInfo) void {
    if (@import("builtin").os.tag != .linux) return;
    const count: usize = @min(@as(usize, frame.plane_count), 4);
    for (frame.planes[0..count], 0..) |pl, i| {
        if (pl.fd < 0) continue;
        var seen = false;
        for (frame.planes[0..i]) |prev| {
            if (prev.fd == pl.fd) {
                seen = true;
                break;
            }
        }
        if (!seen) _ = std.c.close(pl.fd);
    }
}

fn onSessionMultiPlaneFrameReady(tab_id: u32, frame: *const page.DmaBufMultiPlaneInfo, _: ?*anyopaque) void {
    if (g_session) |*sess| {
        const active_id = sess.activeTabId();
        if (active_id != 0 and tab_id != active_id) {
            closeDroppedMultiPlaneFds(frame);
            return;
        }
    }
    if (g_frame_sink) |*sink| {
        const mp = frame_sink.DmaBufMultiPlaneInfo{
            .width = frame.width,
            .height = frame.height,
            .drm_format = frame.drm_format,
            .plane_count = frame.plane_count,
            .drm_modifier = frame.drm_modifier,
            .color_model = frame.color_model,
            .color_range = frame.color_range,
            .planes = .{
                .{ .fd = frame.planes[0].fd, .offset = frame.planes[0].offset, .stride = frame.planes[0].stride, ._pad = frame.planes[0]._pad },
                .{ .fd = frame.planes[1].fd, .offset = frame.planes[1].offset, .stride = frame.planes[1].stride, ._pad = frame.planes[1]._pad },
                .{ .fd = frame.planes[2].fd, .offset = frame.planes[2].offset, .stride = frame.planes[2].stride, ._pad = frame.planes[2]._pad },
                .{ .fd = frame.planes[3].fd, .offset = frame.planes[3].offset, .stride = frame.planes[3].stride, ._pad = frame.planes[3]._pad },
            },
        };
        const dest_rect = frame_sink.VideoDestRect{
            .x = frame.dest_x,
            .y = frame.dest_y,
            .w = frame.dest_w,
            .h = frame.dest_h,
        };
        sink.ingestDmaBufMultiPlaneWithRect(&mp, dest_rect) catch |err| {
            // importTextureDMABufMultiPlane already closes plane FDs on ImportFailed;
            // pre-import validation errors return before backend handoff.
            if (err != error.ImportFailed) {
                closeDroppedMultiPlaneFds(frame);
            }
            logEngineErr("FrameSink multi-plane ingest failed: {}", .{err});
        };
    } else {
        closeDroppedMultiPlaneFds(frame);
    }
}

fn onSessionLoadChanged(
    tab_id: u32,
    event: page.LoadEvent,
    _: ?[]const u8,
    _: i32,
    _: ?[]const u8,
    _: ?*anyopaque,
) void {
    const loading = switch (event) {
        .started, .redirected, .committed => true,
        .finished, .failed => false,
    };
    if (findTabMeta(tab_id)) |m| {
        m.loading = loading;
        if (event == .finished) m.loaded = true;
        if (event == .started or event == .redirected or event == .committed) {
            const cur = m.currentUri();
            if (navDebugLogsEnabled()) std.debug.print("[ZAWRA-NAV] onSessionLoadChanged tab={d} event={s} cur='{s}'\n", .{ tab_id, @tagName(event), cur });
            if (cur.len > 0) {
                if ((event == .started or event == .redirected) and !std.mem.eql(u8, m.lastSieveUri(), cur)) {
                    applyContentScriptsForTab(tab_id, cur);
                }
                if (event == .committed) {
                    if (g_metadata_cb) |cb| cb(tab_id, cur, null);
                }
            }
        }
    }
    if (g_session) |*sess| {
        if (tab_id == sess.activeTabId()) {
            g_active_loading = loading;
            if (event == .started) {
                clearVideoOverlay();
            }
        }
    }
}

pub fn isLoading() bool {
    return g_active_loading;
}

fn onSessionProcessTerminated(
    tab_id: u32,
    reason: page.ProcessTerminationReason,
    exit_code: i32,
    _: ?*anyopaque,
) void {
    g_crashed = true;
    g_crash_count +%= 1;
    clearVideoOverlay();
    g_last_term_reason = @backingInt(reason);
    g_last_sup_exit_code = exit_code;
    logEngineErr(
        "WPEWebProcess terminated: tab={d} reason={s}({d}) exit_code={d} crash_count={d}",
        .{ tab_id, @tagName(reason), @backingInt(reason), exit_code, g_crash_count },
    );
}

fn onSessionFindResult(_: u32, match_count: u32, failed: bool, _: ?*anyopaque) void {
    if (!failed and match_count > 0) {
        std.debug.print("[ZAWRA-FIND] found (count={d})\n", .{match_count});
    } else {
        std.debug.print("[ZAWRA-FIND] failed\n", .{});
    }
}

fn buildSessionCallbacks() session.SessionCallbacks {
    return .{
        .on_metadata = &onSessionMetadata,
        .on_favicon = &onSessionFavicon,
        .on_download = &onSessionDownload,
        .on_new_tab = &onSessionNewTab,
        .on_hover = &onSessionHover,
        .on_console_message = &onSessionConsoleMessage,
        // Requires matching `on_inspector_message` field in ui/engine/session.zig (see integration notes).
        .on_inspector_message = &onSessionInspectorMessage,
        .on_context_menu = &onSessionContextMenu,
        .on_permission = &onSessionPermission,
        .on_auth_prompt = &onSessionAuthPrompt,
        .on_tls_error = &onSessionTlsError,
        .on_fullscreen = &onSessionFullscreen,
        .on_frame_ready = &onSessionFrameReady,
        .on_multiplane_frame_ready = &onSessionMultiPlaneFrameReady,
        .on_load_changed = &onSessionLoadChanged,
        .on_process_terminated = &onSessionProcessTerminated,
        .on_find_result = &onSessionFindResult,
    };
}

// ============================================================================
// Lifecycle & Event Pumping
// ============================================================================

/// Initializes the OS-agnostic engine facade.
/// When `surface` is non-null, a `FrameSink` backed by `z-graphics` is created
/// to receive DMA-BUF/pixel frames for compositing.
pub fn init(surface: ?*anyopaque, width: u32, height: u32, headless: bool) !void {
    if (g_initialized) return;

    g_headless = headless;
    g_viewport_w = if (width > 0) width else 1;
    g_viewport_h = if (height > 0) height else 1;
    g_visible = true;
    g_crashed = false;
    g_crash_count = 0;
    g_last_term_reason = null;
    g_last_sup_signal = null;
    g_last_sup_exit_code = null;
    g_tab_meta = @splat(.{});

    if (surface) |surf| {
        g_frame_sink = frame_sink.FrameSink.init(frame_sink.zGraphicsBackend(surf));
    } else {
        g_frame_sink = null;
    }

    var cache_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var profile_dir_z: ?[*:0]const u8 = null;
    var cache_dir_z: ?[*:0]const u8 = null;
    if (std.c.getenv("ZAWRA_PROFILE_DIR")) |prof_ptr| {
        const prof = std.mem.span(prof_ptr);
        if (prof.len > 0) {
            profile_dir_z = prof.ptr;
            if (std.fmt.bufPrintSentinel(&cache_dir_buf, "{s}/cache", .{prof}, 0)) |cdir| {
                cache_dir_z = cdir.ptr;
            } else |err| {
                logEngineErr("failed to build cache_dir from ZAWRA_PROFILE_DIR: {}", .{err});
            }
        }
    } else if (!builtin.is_test) {
        logEngineErr("ZAWRA_PROFILE_DIR is unset; WebsiteDataStore will fall back to default XDG directories", .{});
    }

    const cfg = page.EngineConfig{
        .profile_dir = profile_dir_z,
        .cache_dir = cache_dir_z,
        .dark_mode = web_dark_mode,
        .ephemeral = false,
        .enable_developer_extras = false,
    };

    var sess = session.Session.init(&cfg) catch |err| {
        if (g_frame_sink) |*sink| {
            sink.deinit();
            g_frame_sink = null;
        }
        return err;
    };
    sess.setCallbacks(buildSessionCallbacks());
    g_session = sess;
    g_initialized = true;
    portal.bindSymbols(&zawra_portal_syms);
    portal.setWakeCallback(&wake);
}

const zawra_portal_syms: portal.PortalSymbols = .{
    .webkit_file_chooser_request_select_files = page.zawra_file_chooser_select_files,
    .webkit_file_chooser_request_cancel = page.zawra_file_chooser_cancel,
    .webkit_file_chooser_request_get_select_multiple = page.zawra_file_chooser_get_multiple,
    .g_object_ref = page.zawra_file_chooser_ref,
    .g_object_unref = page.zawra_file_chooser_unref,
};

/// Tears down the engine session and active frame sink cleanly.
pub fn deinit() void {
    if (g_profile_userscripts.len > 0) {
        userscripts.deinitScripts(std.heap.page_allocator, g_profile_userscripts);
        g_profile_userscripts = &.{};
    }
    portal.setWakeCallback(null);
    portal.bindSymbols(null);
    if (g_session) |*sess| {
        sess.deinit();
        g_session = null;
    }
    if (g_frame_sink) |*sink| {
        sink.deinit();
        g_frame_sink = null;
    }
    g_initialized = false;
    g_tab_meta = @splat(.{});
}

pub fn isInitialized() bool {
    return g_initialized;
}

pub fn getFrameSink() ?*frame_sink.FrameSink {
    if (g_frame_sink) |*sink| return sink;
    return null;
}

pub fn getFrameTexture() ?*anyopaque {
    if (g_frame_sink) |*sink| return sink.texture;
    return null;
}

pub fn getVideoTexture() ?*anyopaque {
    if (g_frame_sink) |*sink| return sink.video_texture;
    return null;
}

pub const VideoDimensions = struct {
    width: u32 = 0,
    height: u32 = 0,
    dest_x: f32 = 0,
    dest_y: f32 = 0,
    dest_w: f32 = 0,
    dest_h: f32 = 0,
};

pub fn getVideoDimensions() VideoDimensions {
    if (g_frame_sink) |*sink| {
        return .{
            .width = sink.video_width,
            .height = sink.video_height,
            .dest_x = sink.video_dest_rect.x,
            .dest_y = sink.video_dest_rect.y,
            .dest_w = sink.video_dest_rect.w,
            .dest_h = sink.video_dest_rect.h,
        };
    }
    return .{};
}

pub fn clearVideoOverlay() void {
    if (g_frame_sink) |*sink| {
        sink.clearVideoOverlay();
    }
}

pub fn consumeDirtyFlags() DirtyFlags {
    if (g_frame_sink) |*sink| return sink.consumeDirtyFlags();
    return .{};
}

pub fn consumeFrameDirty() bool {
    return consumeDirtyFlags().any();
}

pub fn pumpEvents() void {
    portal.drainCompleted();
    if (g_session) |*sess| {
        sess.pumpEvents() catch |err| {
            logEngineErr("pumpEvents failed: {}", .{err});
        };
    }
}

pub fn pumpEventsSingle() c_int {
    portal.drainCompleted();
    if (g_session) |*sess| {
        sess.pumpEventsSingle() catch |err| {
            logEngineErr("pumpEventsSingle failed: {}", .{err});
            return 0;
        };
        return 1;
    }
    return 0;
}

pub fn pumpEventsTimeout(timeout_ms: i32) void {
    portal.drainCompleted();
    if (g_session) |*sess| {
        sess.pumpEventsTimeout(timeout_ms) catch |err| {
            logEngineErr("pumpEventsTimeout({d}) failed: {}", .{ timeout_ms, err });
        };
    }
}

pub fn watchFd(fd: i32) void {
    if (fd < 0) return;
    if (g_session) |*sess| {
        sess.watchFd(fd) catch |err| {
            logEngineErr("watchFd({d}) failed: {}", .{ fd, err });
        };
    }
}

pub fn unwatchFd(fd: i32) void {
    if (fd < 0) return;
    if (g_session) |*sess| {
        sess.unwatchFd(fd) catch |err| {
            logEngineErr("unwatchFd({d}) failed: {}", .{ fd, err });
        };
    }
}

pub fn wake() void {
    if (g_session) |*sess| {
        sess.wake() catch |err| {
            logEngineErr("wake failed: {}", .{err});
        };
    }
}

pub fn setDarkMode(enabled: bool) void {
    web_dark_mode = enabled;
    test_dark_mode_calls +%= 1;
    if (g_session) |*sess| {
        sess.setDarkMode(enabled) catch |err| {
            logEngineErr("setDarkMode({}) failed: {}", .{ enabled, err });
        };
    }
}

// ============================================================================
// Callback Setters
// ============================================================================

pub fn setMetadataCallback(cb: ?MetadataCallback) void {
    g_metadata_cb = cb;
}

pub fn setFaviconCallback(cb: ?FaviconCallback) void {
    g_favicon_cb = cb;
}

pub fn setDownloadCallback(cb: ?DownloadCallback) void {
    g_download_cb = cb;
}

pub fn setNewTabCallback(cb: ?NewTabCallback) void {
    g_new_tab_cb = cb;
}

pub fn setHoverCallback(cb: ?HoverCallback) void {
    g_hover_cb = cb;
}

pub fn setConsoleMessageCallback(cb: ?ConsoleMessageCallback) void {
    g_console_message_cb = cb;
}

pub fn setInspectorMessageCallback(cb: ?InspectorMessageCallback) void {
    g_inspector_message_cb = cb;
}

pub fn inspectorSendMessage(json: []const u8) void {
    if (!builtin.is_test) {
        if (g_session) |*sess| {
            sess.inspectorSendMessage(json) catch |err| {
                logEngineErr("inspectorSendMessage failed: {}", .{err});
            };
        }
    }
}

pub fn inspectorSendMessageForTab(tab_id: u32, json: []const u8) void {
    if (!builtin.is_test) {
        if (g_session) |*sess| {
            sess.inspectorSendMessageForTab(tab_id, json) catch |err| {
                logEngineErr("inspectorSendMessageForTab({d}) failed: {}", .{ tab_id, err });
            };
        }
    }
}

pub fn setContextMenuCallback(cb: ?ContextMenuCallback) void {
    g_context_menu_cb = cb;
}

pub fn setPermissionCallback(cb: ?PermissionCallback) void {
    g_permission_cb = cb;
}

pub fn setAuthPromptCallback(cb: ?AuthPromptCallback) void {
    g_auth_prompt_cb = cb;
}

pub fn setTlsErrorCallback(cb: ?TlsErrorCallback) void {
    g_tls_error_cb = cb;
}

pub fn setFullscreenCallback(cb: ?FullscreenCallback) void {
    g_fullscreen_cb = cb;
}

// ============================================================================
// Tab Lifecycle
// ============================================================================

pub fn createTabView(tab_id: u32, width: u32, height: u32) !void {
    return createTabViewEx(tab_id, false, 0, 0, width, height);
}

pub fn createTabViewEx(tab_id: u32, is_private: bool, _: i32, _: i32, width: u32, height: u32) !void {
    const safe_w: u32 = if (width > 0) width else g_viewport_w;
    const safe_h: u32 = if (height > 0) height else g_viewport_h;
    if (g_session) |*sess| {
        try sess.createTab(tab_id, safe_w, safe_h, is_private);
    }
    if (ensureTabMeta(tab_id)) |m| {
        m.loaded = false;
        m.zoom = 1.0;
    }
}

pub fn destroyTabView(tab_id: u32) void {
    if (g_session) |*sess| {
        sess.destroyTab(tab_id) catch |err| {
            logEngineErr("destroyTab({d}) failed: {}", .{ tab_id, err });
        };
    }
    removeTabMeta(tab_id);
}

pub fn setActiveTab(tab_id: u32, visible: bool, _: i32, _: i32, width: u32, height: u32) void {
    const safe_w: u32 = if (width > 0) width else g_viewport_w;
    const safe_h: u32 = if (height > 0) height else g_viewport_h;
    g_visible = visible;
    g_viewport_w = safe_w;
    g_viewport_h = safe_h;
    if (g_session) |*sess| {
        const prev_active = sess.activeTabId();
        sess.setActiveTab(tab_id, visible, safe_w, safe_h) catch |err| {
            logEngineErr("setActiveTab({d}) failed: {}", .{ tab_id, err });
        };
        if (prev_active != tab_id) {
            if (g_frame_sink) |*sink| {
                sink.clear();
            }
        }
    }
    if (findTabMeta(tab_id)) |m| {
        g_active_zoom = m.zoom;
        g_active_loading = m.loading;
    } else {
        g_active_loading = false;
    }
}

pub fn getActiveTabId() u32 {
    if (g_session) |*sess| return sess.activeTabId();
    return 0;
}

pub fn isActiveTabLoaded() bool {
    if (g_session) |*sess| return sess.isActiveTabLoaded();
    return false;
}

pub fn tabHasLoaded(tab_id: u32) bool {
    if (findTabMeta(tab_id)) |m| return m.loaded;
    return false;
}

// ============================================================================
// Crash & Process Status
// ============================================================================

pub fn hasWebProcessCrashed() bool {
    if (g_crashed) return true;
    if (g_session) |*sess| return sess.hasWebProcessCrashed();
    return false;
}

pub fn getWebProcessCrashCount() u32 {
    return g_crash_count;
}

pub fn getLastWebProcessTerminationReason() ?i32 {
    return g_last_term_reason;
}

pub fn getLastSupervisorSignal() ?i32 {
    return g_last_sup_signal;
}

pub fn getLastSupervisorExitCode() ?i32 {
    return g_last_sup_exit_code;
}

// ============================================================================
// Navigation, Zoom & Find
// ============================================================================

fn copyToSentinelBuf(buf: []u8, src: []const u8) ?[:0]const u8 {
    if (src.len >= buf.len) return null;
    @memcpy(buf[0..src.len], src);
    buf[src.len] = 0;
    return buf[0..src.len :0];
}

pub fn loadUrl(url: []const u8) void {
    var buf: [MAX_URL_LEN + 1]u8 = undefined;
    const url_z = copyToSentinelBuf(&buf, url) orelse {
        logEngineErr("loadUrl rejected oversized URL ({d} bytes > max {d})", .{ url.len, MAX_URL_LEN });
        return;
    };
    if (g_session) |*sess| {
        const tab_id = sess.activeTabId();
        if (navDebugLogsEnabled()) std.debug.print("[ZAWRA-NAV] loadUrl tab={d} url='{s}'\n", .{ tab_id, url });
        if (findTabMeta(tab_id)) |m| {
            m.setCurrentUri(url);
        }
        applyContentScriptsForTab(tab_id, url);
        sess.navigate(tab_id, url_z) catch |err| {
            logEngineErr("navigate(tab={d}) failed: {}", .{ tab_id, err });
            return;
        };
        if (g_metadata_cb) |cb| cb(tab_id, url, null);
    }
}

pub fn reload() void {
    test_reload_count +%= 1;
    if (g_session) |*sess| {
        const tab_id = sess.activeTabId();
        if (findTabMeta(tab_id)) |m| {
            const cur = m.currentUri();
            if (cur.len > 0) applyContentScriptsForTab(tab_id, cur);
        }
        sess.reload(tab_id) catch |err| {
            logEngineErr("reload(tab={d}) failed: {}", .{ tab_id, err });
        };
    } else {
        logEngineErr("reload() called with null session", .{});
    }
}

pub fn reloadBypassCache() void {
    test_reload_bypass_count +%= 1;
    if (g_session) |*sess| {
        const tab_id = sess.activeTabId();
        if (findTabMeta(tab_id)) |m| {
            const cur = m.currentUri();
            if (cur.len > 0) applyContentScriptsForTab(tab_id, cur);
        }
        sess.reloadBypassCache(tab_id) catch |err| {
            logEngineErr("reloadBypassCache(tab={d}) failed: {}", .{ tab_id, err });
        };
    }
}

pub fn stopLoading() void {
    g_active_loading = false;
    if (g_session) |*sess| {
        const tab_id = sess.activeTabId();
        if (findTabMeta(tab_id)) |m| m.loading = false;
        sess.stop(tab_id) catch |err| {
            logEngineErr("stop(tab={d}) failed: {}", .{ tab_id, err });
        };
    }
}

pub fn goBack() void {
    test_back_count +%= 1;
    if (g_session) |*sess| {
        const tab_id = sess.activeTabId();
        sess.goBack(tab_id) catch |err| {
            logEngineErr("goBack(tab={d}) failed: {}", .{ tab_id, err });
        };
    }
}

pub fn goForward() void {
    test_forward_count +%= 1;
    if (g_session) |*sess| {
        const tab_id = sess.activeTabId();
        sess.goForward(tab_id) catch |err| {
            logEngineErr("goForward(tab={d}) failed: {}", .{ tab_id, err });
        };
    }
}

pub fn canGoBack() bool {
    if (g_session) |*sess| {
        const tab_id = sess.activeTabId();
        if (!builtin.is_test) {
            return sess.canGoBack(tab_id);
        }
        if (findTabMeta(tab_id)) |m| return m.can_go_back;
    }
    return false;
}

pub fn canGoForward() bool {
    if (g_session) |*sess| {
        const tab_id = sess.activeTabId();
        if (!builtin.is_test) {
            return sess.canGoForward(tab_id);
        }
        if (findTabMeta(tab_id)) |m| return m.can_go_forward;
    }
    return false;
}

pub fn setZoomLevel(level: f64) void {
    const clamped = @max(ZOOM_MIN, @min(ZOOM_MAX, level));
    g_active_zoom = clamped;
    if (g_session) |*sess| {
        const tab_id = sess.activeTabId();
        if (findTabMeta(tab_id)) |m| m.zoom = clamped;
        sess.setZoom(tab_id, clamped) catch |err| {
            logEngineErr("setZoom(tab={d}, level={d}) failed: {}", .{ tab_id, clamped, err });
        };
    }
}

pub fn getZoomLevel() f64 {
    return g_active_zoom;
}

pub fn zoomIn() void {
    test_zoom_in_count +%= 1;
    setZoomLevel(g_active_zoom + ZOOM_STEP);
}

pub fn zoomOut() void {
    test_zoom_out_count +%= 1;
    setZoomLevel(g_active_zoom - ZOOM_STEP);
}

pub fn zoomReset() void {
    test_zoom_reset_count +%= 1;
    setZoomLevel(1.0);
}

pub fn findText(query: []const u8) void {
    test_find_search_count +%= 1;
    var buf: [512]u8 = undefined;
    const q_z = copyToSentinelBuf(&buf, query) orelse {
        logEngineErr("findText rejected oversized query ({d} bytes >= 512)", .{query.len});
        return;
    };
    if (g_session) |*sess| {
        sess.findText(q_z) catch |err| {
            logEngineErr("findText failed: {}", .{err});
        };
    }
}

pub fn findNext() void {
    test_find_next_count +%= 1;
    if (g_session) |*sess| {
        sess.findNext() catch |err| {
            logEngineErr("findNext failed: {}", .{err});
        };
    }
}

pub fn findPrev() void {
    test_find_prev_count +%= 1;
    if (g_session) |*sess| {
        sess.findPrev() catch |err| {
            logEngineErr("findPrev failed: {}", .{err});
        };
    }
}

pub fn findFinish() void {
    test_find_finish_count +%= 1;
    if (g_session) |*sess| {
        sess.clearFind() catch |err| {
            logEngineErr("clearFind failed: {}", .{err});
        };
    }
}

// ============================================================================
// Geometry, Visibility & Input
// ============================================================================

pub fn resize(width: u32, height: u32) void {
    g_viewport_w = if (width > 0) width else 1;
    g_viewport_h = if (height > 0) height else 1;
    if (g_session) |*sess| {
        sess.resize(g_viewport_w, g_viewport_h) catch |err| {
            logEngineErr("resize({d}x{d}) failed: {}", .{ g_viewport_w, g_viewport_h, err });
        };
    }
}

pub fn setVisible(visible: bool) void {
    g_visible = visible;
    if (g_session) |*sess| {
        sess.setVisible(visible) catch |err| {
            logEngineErr("setVisible({}) failed: {}", .{ visible, err });
        };
    }
}

pub fn setFocus(focused: bool) void {
    if (g_session) |*sess| {
        sess.setFocus(focused) catch |err| {
            logEngineErr("setFocus({}) failed: {}", .{ focused, err });
        };
    }
}

pub fn sendPointer(event_type: u32, x: f64, y: f64, button: u32, state: u32) void {
    const kind: page.PointerEventKind = switch (event_type) {
        0 => .move,
        1 => .button_down,
        2 => .button_up,
        3 => .scroll,
        else => {
            logEngineErr("sendPointer received invalid event_type={d}", .{event_type});
            return;
        },
    };
    if (g_session) |*sess| {
        sess.sendPointer(kind, x, y, button, state, 0) catch |err| {
            logEngineErr("sendPointer failed: {}", .{err});
        };
    }
}

pub fn sendScroll(x: f64, y: f64, dx: f64, dy: f64, source: u32, time_ms: u32, is_stop: bool) void {
    if (g_session) |*sess| {
        sess.sendScroll(x, y, dx, dy, source, time_ms, is_stop) catch |err| {
            logEngineErr("sendScroll failed: {}", .{err});
        };
    }
}

pub fn sendKeyboard(key: u32, state: u32, modifiers: u32) void {
    const key_state: page.KeyEventState = switch (state) {
        0 => .released,
        1 => .pressed,
        else => {
            logEngineErr("sendKeyboard received invalid state={d}", .{state});
            return;
        },
    };
    if (g_session) |*sess| {
        sess.sendKeyboard(key, key_state, modifiers, 0) catch |err| {
            logEngineErr("sendKeyboard failed: {}", .{err});
        };
    }
}

// ============================================================================
// Actions, Downloads, Prompts & Utilities
// ============================================================================

pub fn setTabMuted(tab_id: u32, muted: bool) void {
    test_mute_toggle_count +%= 1;
    if (findTabMeta(tab_id)) |m| m.muted = muted;
    if (!builtin.is_test) {
        if (g_session) |*sess| {
            sess.setMuted(tab_id, muted) catch |err| {
                logEngineErr("setMuted(tab={d}, muted={}) failed: {}", .{ tab_id, muted, err });
            };
        }
    }
}

pub fn copyTextToClipboard(text: []const u8) void {
    test_clipboard_copy_count +%= 1;
    const n = @min(text.len, g_test_clipboard_buf.len);
    @memcpy(g_test_clipboard_buf[0..n], text[0..n]);
    g_test_clipboard_len = n;
}

pub fn copySelection() void {
    test_copy_selection_count +%= 1;
    if (!builtin.is_test) {
        if (g_session) |*sess| {
            sess.copySelection() catch |err| {
                logEngineErr("copySelection failed: {}", .{err});
            };
        }
    }
}

pub fn cutSelection() void {
    test_cut_count +%= 1;
    if (!builtin.is_test) {
        if (g_session) |*sess| {
            sess.executeEditingCommand("Cut") catch |err| {
                logEngineErr("cutSelection failed: {}", .{err});
            };
        }
    }
}

pub fn pasteClipboard() void {
    test_paste_count +%= 1;
    if (!builtin.is_test) {
        if (g_session) |*sess| {
            sess.executeEditingCommand("Paste") catch |err| {
                logEngineErr("pasteClipboard failed: {}", .{err});
            };
        }
    }
}

pub fn selectAll() void {
    test_select_all_count +%= 1;
    if (!builtin.is_test) {
        if (g_session) |*sess| {
            sess.executeEditingCommand("SelectAll") catch |err| {
                logEngineErr("selectAll failed: {}", .{err});
            };
        }
    }
}

pub fn downloadUri(uri: []const u8) void {
    test_download_uri_count +%= 1;
    const n = @min(uri.len, g_test_download_uri_buf.len);
    @memcpy(g_test_download_uri_buf[0..n], uri[0..n]);
    g_test_download_uri_len = n;
    if (!builtin.is_test) {
        var buf: [MAX_URL_LEN + 1]u8 = undefined;
        const uri_z = copyToSentinelBuf(&buf, uri) orelse {
            logEngineErr("downloadUri rejected URI exceeding max length ({d})", .{uri.len});
            return;
        };
        if (g_session) |*sess| {
            sess.downloadUri(uri_z) catch |err| {
                logEngineErr("downloadUri failed: {}", .{err});
            };
        }
    }
}

pub fn openInspector() void {
    test_inspector_open_count +%= 1;
    if (!builtin.is_test) {
        if (g_session) |*sess| {
            sess.openInspector() catch |err| {
                logEngineErr("openInspector failed: {}", .{err});
            };
        }
    }
}

pub fn printActivePage() void {
    test_print_count +%= 1;
    if (!builtin.is_test) {
        if (g_session) |*sess| {
            sess.printToPdf("/tmp/zawra-print.pdf") catch |err| {
                logEngineErr("printActivePage failed: {}", .{err});
            };
        }
    }
}

pub fn cancelDownload(download_id: u64) void {
    if (g_session) |*sess| {
        sess.cancelDownload(download_id) catch |err| {
            logEngineErr("cancelDownload(id={d}) failed: {}", .{ download_id, err });
        };
    }
}

pub fn openDownloadFile(_: []const u8) void {}

pub fn showDownloadInFolder(_: []const u8) void {}

pub fn resolvePermissionRequest(request_ptr: ?*anyopaque, allow: bool) callconv(.c) void {
    if (g_session) |*sess| {
        sess.resolvePermission(request_ptr, allow) catch |err| {
            logEngineErr("resolvePermission(allow={}) failed: {}", .{ allow, err });
        };
    }
}

pub fn authenticateRequest(request_ptr: ?*anyopaque, user: []const u8, pass: []const u8) bool {
    test_auth_submit_count +%= 1;
    var user_buf: [256]u8 = undefined;
    var pass_buf: [256]u8 = undefined;
    const user_z = copyToSentinelBuf(&user_buf, user) orelse {
        logEngineErr("authenticateRequest rejected username exceeding max length", .{});
        return false;
    };
    const pass_z = copyToSentinelBuf(&pass_buf, pass) orelse {
        logEngineErr("authenticateRequest rejected password exceeding max length", .{});
        return false;
    };
    if (g_session) |*sess| {
        sess.authenticate(request_ptr, user_z, pass_z) catch |err| {
            logEngineErr("authenticateRequest failed: {}", .{err});
            return false;
        };
    }
    return true;
}

pub fn cancelAuthRequest(request_ptr: ?*anyopaque) callconv(.c) void {
    if (g_session) |*sess| {
        sess.cancelAuth(request_ptr) catch |err| {
            logEngineErr("cancelAuthRequest failed: {}", .{err});
        };
    }
}

pub fn allowTlsCertificateForHost(host: []const u8, cert_ptr: ?*anyopaque) bool {
    test_tls_allow_count +%= 1;
    var host_buf: [256]u8 = undefined;
    const host_z = copyToSentinelBuf(&host_buf, host) orelse {
        logEngineErr("allowTlsCertificateForHost rejected host exceeding max length", .{});
        return false;
    };
    if (g_session) |*sess| {
        sess.allowTlsHost(host_z, cert_ptr) catch |err| {
            logEngineErr("allowTlsCertificateForHost failed: {}", .{err});
            return false;
        };
    }
    return true;
}

/// Safe cleanup hook for pending opaque request handles (no GLib/GObject calls).
pub fn unrefGObject(_: ?*anyopaque) callconv(.c) void {}

pub fn loadUserscriptsFromProfile() usize {
    if (g_profile_userscripts.len > 0) {
        userscripts.deinitScripts(std.heap.page_allocator, g_profile_userscripts);
        g_profile_userscripts = &.{};
    }

    const prof_ptr = std.c.getenv("ZAWRA_PROFILE_DIR") orelse {
        logEngineErr("loadUserscriptsFromProfile skipped: ZAWRA_PROFILE_DIR is unset", .{});
        return 0;
    };
    const prof = std.mem.span(prof_ptr);
    if (prof.len == 0) {
        logEngineErr("loadUserscriptsFromProfile skipped: ZAWRA_PROFILE_DIR is empty", .{});
        return 0;
    }

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&dir_buf, "{s}/userscripts", .{prof}) catch |err| {
        logEngineErr("loadUserscriptsFromProfile path overflow: {}", .{err});
        return 0;
    };

    const loaded = userscripts.loadFromDir(std.heap.page_allocator, dir_path) catch |err| {
        logEngineErr("loadUserscriptsFromProfile failed to read '{s}': {}", .{ dir_path, err });
        return 0;
    };
    g_profile_userscripts = loaded;
    if (loaded.len > 0 and !builtin.is_test) {
        std.debug.print("[ZAWRA-ENGINE] loaded {d} profile userscript(s) from {s}\n", .{ loaded.len, dir_path });
    }
    return loaded.len;
}

pub fn prewarmWebProcessFontconfigCache() void {}

/// Extracts the original source PDF URL from a `zawra://pdf?...` viewer URL.
pub fn resolvePdfSourceUrl(viewer_url: []const u8, out_buf: []u8) ?[]const u8 {
    const prefix = "zawra://pdf?src=";
    if (!std.mem.startsWith(u8, viewer_url, prefix)) return null;
    const encoded = viewer_url[prefix.len..];
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < encoded.len and out_len < out_buf.len) : (i += 1) {
        if (encoded[i] == '&') break;
        if (encoded[i] == '%' and i + 2 < encoded.len) {
            const hi = std.fmt.charToDigit(encoded[i + 1], 16) catch {
                out_buf[out_len] = encoded[i];
                out_len += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(encoded[i + 2], 16) catch {
                out_buf[out_len] = encoded[i];
                out_len += 1;
                continue;
            };
            out_buf[out_len] = (hi << 4) | lo;
            out_len += 1;
            i += 2;
        } else {
            out_buf[out_len] = encoded[i];
            out_len += 1;
        }
    }
    if (out_len == 0) return null;
    return out_buf[0..out_len];
}

// ============================================================================
// Unit tests
// ============================================================================

test "engine facade: re-exports and pure helpers work standalone" {
    try std.testing.expect(!isInitialized());
    try std.testing.expect(getFrameSink() == null);
    try std.testing.expect(getFrameTexture() == null);

    var buf: [256]u8 = undefined;
    const pdf = resolvePdfSourceUrl("zawra://pdf?src=https%3A%2F%2Fexample.com%2Fa.pdf", &buf);
    try std.testing.expect(pdf != null);
    try std.testing.expectEqualStrings("https://example.com/a.pdf", pdf.?);
    try std.testing.expect(resolvePdfSourceUrl("https://example.com/a.pdf", &buf) == null);

    const prev_dark = test_dark_mode_calls;
    setDarkMode(false);
    try std.testing.expect(!web_dark_mode);
    try std.testing.expectEqual(prev_dark + 1, test_dark_mode_calls);

    setDarkMode(true);
    try std.testing.expect(web_dark_mode);

    unrefGObject(null);
}

test "engine facade: zoom clamping and test counters" {
    zoomReset();
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), getZoomLevel(), 0.0001);

    setZoomLevel(99.0);
    try std.testing.expectApproxEqAbs(ZOOM_MAX, getZoomLevel(), 0.0001);

    setZoomLevel(0.01);
    try std.testing.expectApproxEqAbs(ZOOM_MIN, getZoomLevel(), 0.0001);

    zoomReset();
    copyTextToClipboard("hello zawra");
    try std.testing.expectEqualStrings("hello zawra", getTestLastClipboard());

    downloadUri("https://example.com/file.bin");
    try std.testing.expectEqualStrings("https://example.com/file.bin", getTestLastDownloadUri());
}

test "engine facade: portal helpers stay wired" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1_42", sanitizeDbusUniqueName(":1.42", &buf));
    const decoded = try percentDecodeFileUri(std.testing.allocator, "file:///tmp/a%20b.txt");
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("/tmp/a b.txt", decoded);
}

test {
    _ = context_menu;
    _ = permissions;
    _ = print_view;
    _ = userscripts;
    _ = sieve_ffi;
    _ = portal;
}
