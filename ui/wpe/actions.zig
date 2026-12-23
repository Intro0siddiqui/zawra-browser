//! Zawra Browser — WebKit Page & Tab Actions
//!
//! Handles URL loading, navigation (reload/back/forward), zoom, find-in-page,
//! dark mode, clipboard, inspector, print, downloads, auth, TLS exceptions,
//! permission decisions, and per-tab muting.

const std = @import("std");
const builtin = @import("builtin");
const zrt = @import("zrt");
const context = @import("context.zig");
const pdf_scheme = @import("pdf_scheme.zig");
const sieve_ffi = @import("sieve_ffi.zig");
const url_util = @import("../url_util.zig");

const State = context.State;
const TabWebView = context.TabWebView;
const MAX_URL_LEN = context.MAX_URL_LEN;

pub const ZOOM_STEP: f64 = 0.1;
pub const ZOOM_MIN: f64 = 0.5;
pub const ZOOM_MAX: f64 = 3.0;

const WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE: u32 = 1 << 0;
const WEBKIT_FIND_OPTIONS_WRAP_AROUND: u32 = 1 << 4;

var last_connected_fc: ?*anyopaque = null;

pub fn resetFindState() void {
    last_connected_fc = null;
}

pub fn applySieveForUrl(ctx: *State, url: []const u8) void {
    const tv = ctx.findActiveTabView() orelse return;
    const view = tv.web_view orelse return;
    sieve_ffi.applySieveForUrlOnView(&ctx.syms, view, url);
}

pub fn loadUrl(ctx: *State, tv: *TabWebView, url: []const u8) void {
    const view = tv.web_view orelse return;
    const load_fn = ctx.syms.webkit_web_view_load_uri orelse return;

    var buf: [MAX_URL_LEN + 1:0]u8 = undefined;
    var effective_url: []const u8 = url;
    if (std.mem.startsWith(u8, url, "file://") and pdf_scheme.isInlinePdfResponse("", url)) {
        if (pdf_scheme.buildViewerUrl(url, buf[0..MAX_URL_LEN])) |viewer_url| {
            buf[viewer_url.len] = 0;
            effective_url = buf[0..viewer_url.len];
            std.debug.print("[ZAWRA-PDF] Pre-routed local PDF '{s}' -> '{s}'\n", .{ url, effective_url });
        } else {
            std.debug.print("[ZAWRA-PDF] ERROR: buildViewerUrl failed for local PDF '{s}'\n", .{url});
        }
    }
    if (effective_url.ptr != buf[0..].ptr) {
        if (url.len >= buf.len) {
            std.debug.print("[ZAWRA-WPE] URL too long ({} bytes)\n", .{url.len});
            return;
        }
        @memcpy(buf[0..url.len], url);
        buf[url.len] = 0;
    }

    // Zero stale-frame flash: if this tab was showing an internal page (detached),
    // keep its wl_surface detached until WebKit emits WEBKIT_LOAD_COMMITTED.
    if (!tv.visible) {
        tv.pending_first_commit = true;
        ctx.detachSurfaceBuffer(tv.child_surface);
    }
    tv.has_loaded = true;

    sieve_ffi.applySieveForUrlOnView(&ctx.syms, view, effective_url);

    ctx.nav_t0_ns = context.getMonotonicNs();
    ctx.nav_started_ms = 0.0;
    ctx.nav_committed_ms = 0.0;
    ctx.nav_finished_ms = 0.0;
    @memcpy(ctx.nav_url_buf[0..effective_url.len], effective_url);
    ctx.nav_url_len = effective_url.len;

    var load_url_buf: [MAX_URL_LEN]u8 = undefined;
    std.debug.print("[ZAWRA-WPE] Tab {d} loading URL: {s}\n", .{ tv.tab_id, url_util.stripUrlUserinfo(buf[0..effective_url.len], &load_url_buf) });
    load_fn(view, &buf);
}

pub fn reload(ctx: *State) void {
    const view = ctx.activeWebViewPtr() orelse return;
    if (ctx.syms.webkit_web_view_reload) |f| {
        std.debug.print("[ZAWRA-WPE] Reloading page\n", .{});
        f(view);
    }
}

pub fn reloadBypassCache(ctx: *State) void {
    const view = ctx.activeWebViewPtr() orelse return;
    if (ctx.syms.webkit_web_view_reload_bypass_cache) |f| {
        std.debug.print("[ZAWRA-WPE] Reloading page (bypass cache)\n", .{});
        f(view);
    }
}

pub fn goBack(ctx: *State) void {
    const view = ctx.activeWebViewPtr() orelse return;
    if (ctx.syms.webkit_web_view_go_back) |f| {
        std.debug.print("[ZAWRA-WPE] Going back\n", .{});
        f(view);
    }
}

pub fn goForward(ctx: *State) void {
    const view = ctx.activeWebViewPtr() orelse return;
    if (ctx.syms.webkit_web_view_go_forward) |f| {
        std.debug.print("[ZAWRA-WPE] Going forward\n", .{});
        f(view);
    }
}

pub fn canGoBack(ctx: *State) bool {
    const view = ctx.activeWebViewPtr() orelse return false;
    if (ctx.syms.webkit_web_view_can_go_back) |f| {
        return f(view) != 0;
    }
    return false;
}

pub fn canGoForward(ctx: *State) bool {
    const view = ctx.activeWebViewPtr() orelse return false;
    if (ctx.syms.webkit_web_view_can_go_forward) |f| {
        return f(view) != 0;
    }
    return false;
}

pub fn setDarkMode(ctx: *State, enabled: bool) void {
    const display = ctx.wpe_display orelse return;
    const get_wpe_settings = ctx.syms.wpe_display_get_settings orelse return;
    const wpe_settings = get_wpe_settings(display) orelse return;
    const set_bool = ctx.syms.wpe_settings_set_boolean orelse return;
    var dark_err: ?*anyopaque = null;
    _ = set_bool(wpe_settings, "/wpe-platform/dark-mode", if (enabled) 1 else 0, 1, &dark_err);
}

pub fn resolvePermissionRequest(ctx: *const State, req: ?*anyopaque, allow: bool) void {
    const ptr = req orelse return;
    if (allow) {
        if (ctx.syms.webkit_permission_request_allow) |f| f(ptr);
    } else {
        if (ctx.syms.webkit_permission_request_deny) |f| f(ptr);
    }
}

pub fn authenticateRequest(ctx: *const State, req: ?*anyopaque, user: []const u8, pass: []const u8) bool {
    if (builtin.is_test) {
        return user.len > 0 or pass.len > 0;
    }
    const ptr = req orelse return false;
    const cred_new = ctx.syms.webkit_credential_new orelse return false;
    const auth_fn = ctx.syms.webkit_authentication_request_authenticate orelse return false;

    var user_z: [129]u8 = @splat(0);
    var pass_z: [129]u8 = @splat(0);
    defer @memset(&pass_z, 0);

    const ulen = @min(user.len, 128);
    const plen = @min(pass.len, 128);
    if (ulen > 0) @memcpy(user_z[0..ulen], user[0..ulen]);
    if (plen > 0) @memcpy(pass_z[0..plen], pass[0..plen]);
    user_z[ulen] = 0;
    pass_z[plen] = 0;

    // WEBKIT_CREDENTIAL_PERSISTENCE_FOR_SESSION = 1
    const cred = cred_new(@ptrCast(&user_z), @ptrCast(&pass_z), 1) orelse return false;
    auth_fn(ptr, cred);
    if (ctx.syms.webkit_credential_free) |free_fn| free_fn(cred);
    return true;
}

pub fn printActivePage(ctx: *const State) bool {
    if (builtin.is_test) return true;
    const view = ctx.global_web_view orelse return false;
    const eval_js = ctx.syms.webkit_web_view_evaluate_javascript orelse return false;
    eval_js(view, "window.print();", -1, null, null, null, null, null);
    return true;
}

pub fn cancelAuthRequest(ctx: *const State, req: ?*anyopaque) void {
    const ptr = req orelse return;
    if (ctx.syms.webkit_authentication_request_cancel) |f| f(ptr);
}

pub fn allowTlsCertificateForHost(ctx: *const State, host: []const u8, cert_ptr: ?*anyopaque) bool {
    if (builtin.is_test) return true;
    const cert = cert_ptr orelse return false;
    const ns = ctx.network_session orelse return false;
    const allow_fn = ctx.syms.webkit_network_session_allow_tls_certificate_for_host orelse return false;
    const host_z = context.dupeZ(std.heap.c_allocator, host) catch return false;
    defer std.heap.c_allocator.free(host_z);
    allow_fn(ns, cert, host_z.ptr);
    return true;
}

pub fn setTabMuted(ctx: *State, tab_id: u32, muted: bool) void {
    const tv = ctx.findTabView(tab_id) orelse return;
    const wv = tv.web_view orelse return;
    if (ctx.syms.webkit_web_view_set_is_muted) |set_muted| {
        set_muted(wv, if (muted) 1 else 0);
    }
}

pub fn hasControlBytes(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) return true;
    }
    return false;
}

pub fn downloadUri(ctx: *State, uri: []const u8) bool {
    const view = ctx.activeWebViewPtr() orelse return builtin.is_test;
    const dl_fn = ctx.syms.webkit_web_view_download_uri orelse return false;
    const uri_z = context.dupeZ(std.heap.c_allocator, uri) catch return false;
    defer std.heap.c_allocator.free(uri_z);
    if (dl_fn(view, uri_z.ptr)) |dl| {
        ctx.unrefGObject(dl);
        return true;
    }
    return false;
}

pub fn copySelection(ctx: *State) void {
    const view = ctx.activeWebViewPtr() orelse return;
    if (ctx.syms.webkit_web_view_execute_editing_command) |exec_fn| {
        exec_fn(view, "Copy");
    }
}

pub fn copyTextToClipboard(text: []const u8) bool {
    if (builtin.is_test) return true;
    zrt.clipboard.writeText(text) catch |err| {
        std.debug.print("[ZAWRA-WPE] copyTextToClipboard failed ({d} bytes): {s}\n", .{ text.len, @errorName(err) });
        return false;
    };
    return true;
}

pub fn openInspector(ctx: *State) void {
    const view = ctx.activeWebViewPtr() orelse return;
    const get_insp = ctx.syms.webkit_web_view_get_inspector orelse return;
    const show_insp = ctx.syms.webkit_web_inspector_show orelse return;
    if (get_insp(view)) |insp| {
        show_insp(insp);
    }
}

pub fn getZoomLevel(ctx: *State, fallback: f64) f64 {
    if (ctx.activeWebViewPtr()) |view| {
        if (ctx.syms.webkit_web_view_get_zoom_level) |get_fn| {
            return get_fn(view);
        }
    }
    return fallback;
}

pub fn setZoomLevel(ctx: *State, clamped: f64) void {
    const view = ctx.activeWebViewPtr() orelse return;
    if (ctx.syms.webkit_web_view_set_zoom_level) |set_fn| {
        set_fn(view, clamped);
    }
}

fn onFindFoundText(_: ?*anyopaque, match_count: c_uint, _: ?*anyopaque) callconv(.c) void {
    std.debug.print("[ZAWRA-FIND] found match_count={d}\n", .{match_count});
}

fn onFindFailed(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    std.debug.print("[ZAWRA-FIND] failed\n", .{});
}

fn onFindCounted(_: ?*anyopaque, match_count: c_uint, _: ?*anyopaque) callconv(.c) void {
    std.debug.print("[ZAWRA-FIND] counted match_count={d}\n", .{match_count});
}

fn ensureFindSignals(ctx: *const State, fc: *anyopaque) void {
    if (last_connected_fc == @as(?*anyopaque, fc)) return;
    const connect_sig = ctx.syms.g_signal_connect_data orelse return;
    _ = connect_sig(fc, "found-text", @ptrCast(&onFindFoundText), null, null, 0);
    _ = connect_sig(fc, "failed-to-find-text", @ptrCast(&onFindFailed), null, null, 0);
    _ = connect_sig(fc, "counted-matches", @ptrCast(&onFindCounted), null, null, 0);
    last_connected_fc = fc;
}

pub fn findText(ctx: *State, query: []const u8) void {
    const view = ctx.activeWebViewPtr() orelse return;
    const get_fc = ctx.syms.webkit_web_view_get_find_controller orelse return;
    const fc = get_fc(view) orelse return;
    ensureFindSignals(ctx, fc);
    if (query.len == 0) {
        if (ctx.syms.webkit_find_controller_search_finish) |finish_fn| {
            finish_fn(fc);
        }
        return;
    }
    const search_fn = ctx.syms.webkit_find_controller_search orelse return;
    var buf: [129:0]u8 = undefined;
    const copy_len = @min(query.len, 128);
    @memcpy(buf[0..copy_len], query[0..copy_len]);
    buf[copy_len] = 0;
    const flags = WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE | WEBKIT_FIND_OPTIONS_WRAP_AROUND;
    if (ctx.syms.webkit_find_controller_count_matches) |count_fn| {
        count_fn(fc, &buf, flags, 1000);
    }
    search_fn(fc, &buf, flags, 1000);
}

pub fn findNext(ctx: *State) void {
    const view = ctx.activeWebViewPtr() orelse return;
    const get_fc = ctx.syms.webkit_web_view_get_find_controller orelse return;
    const fc = get_fc(view) orelse return;
    if (ctx.syms.webkit_find_controller_search_next) |next_fn| {
        next_fn(fc);
    }
}

pub fn findPrev(ctx: *State) void {
    const view = ctx.activeWebViewPtr() orelse return;
    const get_fc = ctx.syms.webkit_web_view_get_find_controller orelse return;
    const fc = get_fc(view) orelse return;
    if (ctx.syms.webkit_find_controller_search_previous) |prev_fn| {
        prev_fn(fc);
    }
}

pub fn findFinish(ctx: *State) void {
    const view = ctx.activeWebViewPtr() orelse return;
    const get_fc = ctx.syms.webkit_web_view_get_find_controller orelse return;
    const fc = get_fc(view) orelse return;
    if (ctx.syms.webkit_find_controller_search_finish) |finish_fn| {
        finish_fn(fc);
    }
}
