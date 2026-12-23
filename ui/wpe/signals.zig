//! Zawra Browser — GLib/WebKit Signal Handlers, Callbacks & Userscript Loader
//!
//! Registers shell-facing callbacks, handles WebKitWebView GLib signals
//! (policy, load lifecycle, hover, context menu, permission, TLS, auth,
//! fullscreen, metadata, favicon, new tab), and loads/injects userscripts.

const std = @import("std");
const builtin = @import("builtin");
const zrt = @import("zrt");
const context = @import("context.zig");
const pdf_scheme = @import("pdf_scheme.zig");
const favicon = @import("favicon.zig");
const sieve_ffi = @import("sieve_ffi.zig");
const permissions = @import("permissions.zig");
const userscripts = @import("userscripts.zig");
const url_util = @import("../url_util.zig");
const session_state = @import("../state/session.zig");

const State = context.State;
const GError = context.GError;
const MAX_URL_LEN = context.MAX_URL_LEN;

// WebKitPolicyDecisionType values (WebKitWebView.h):
// 0 = WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION
// 1 = WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION
// 2 = WEBKIT_POLICY_DECISION_TYPE_RESPONSE
const WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION: c_int = 0;
const WEBKIT_POLICY_DECISION_TYPE_RESPONSE: c_int = 2;

extern "c" fn Zawra_History_Record(url: [*:0]const u8, title: [*:0]const u8) callconv(.c) i32;

fn mock_Zawra_History_Record(_: [*:0]const u8, _: [*:0]const u8) callconv(.c) i32 {
    return 0;
}

const history_record_fn = if (builtin.is_test) mock_Zawra_History_Record else Zawra_History_Record;

var bound_ctx: ?*State = null;

pub fn bindContext(ctx: ?*State) void {
    bound_ctx = ctx;
}

pub const HoverCallback = *const fn (maybe_uri: ?[]const u8) void;
var hover_callback: ?HoverCallback = null;

pub fn setHoverCallback(cb: ?HoverCallback) void {
    hover_callback = cb;
}

pub const ContextMenuCallback = *const fn (
    link_uri: []const u8,
    image_uri: []const u8,
    has_selection: bool,
) void;
var context_menu_callback: ?ContextMenuCallback = null;

pub fn setContextMenuCallback(cb: ?ContextMenuCallback) void {
    context_menu_callback = cb;
}

pub const PermissionCallback = *const fn (
    tab_id: u32,
    kind: permissions.PermissionKind,
    origin: []const u8,
    request_ptr: ?*anyopaque,
) void;
var permission_callback: ?PermissionCallback = null;

pub fn setPermissionCallback(cb: ?PermissionCallback) void {
    permission_callback = cb;
}

pub const AuthPromptCallback = *const fn (
    tab_id: u32,
    host: []const u8,
    realm: []const u8,
    port: u16,
    is_proxy: bool,
    request_ptr: ?*anyopaque,
) void;
var auth_prompt_callback: ?AuthPromptCallback = null;

pub fn setAuthPromptCallback(cb: ?AuthPromptCallback) void {
    auth_prompt_callback = cb;
}

pub const TlsErrorCallback = *const fn (
    tab_id: u32,
    host: []const u8,
    uri: []const u8,
    tls_errors: u32,
    cert_ptr: ?*anyopaque,
) void;
var tls_error_callback: ?TlsErrorCallback = null;

pub fn setTlsErrorCallback(cb: ?TlsErrorCallback) void {
    tls_error_callback = cb;
}

pub const FullscreenCallback = *const fn (entering: bool) void;
var fullscreen_callback: ?FullscreenCallback = null;

pub fn setFullscreenCallback(cb: ?FullscreenCallback) void {
    fullscreen_callback = cb;
}

pub const MetadataCallback = *const fn (tab_id: u32, maybe_uri: ?[]const u8, maybe_title: ?[]const u8) void;
var metadata_callback: ?MetadataCallback = null;

pub fn setMetadataCallback(cb: ?MetadataCallback) void {
    metadata_callback = cb;
}

pub const FaviconCallback = *const fn (tab_id: u32, page_uri: []const u8, rgba_32x32: *const [32 * 32 * 4]u8) void;
var favicon_callback: ?FaviconCallback = null;

pub fn setFaviconCallback(cb: ?FaviconCallback) void {
    favicon_callback = cb;
}

pub const NewTabCallback = *const fn (url: []const u8, is_private: bool) void;
var new_tab_callback: ?NewTabCallback = null;

pub fn setNewTabCallback(cb: ?NewTabCallback) void {
    new_tab_callback = cb;
}

pub fn onLoadFailed(
    _: ?*anyopaque,
    load_event: c_int,
    failing_uri: ?[*:0]const u8,
    gerror: ?*const GError,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    _ = load_event;
    if (bound_ctx) |ctx| {
        const tab_id = ctx.decodeTabId(user_data);
        if (ctx.findTabView(tab_id)) |tv| {
            tv.pending_first_commit = false;
        }
    }
    var uri_buf: [MAX_URL_LEN]u8 = undefined;
    const uri_str = url_util.stripUrlUserinfo(if (failing_uri) |u| std.mem.span(u) else "<unknown-uri>", &uri_buf);
    const err_msg = if (gerror) |ge| if (ge.message) |m| std.mem.span(m) else "No error message" else "No GError info";
    const err_code = if (gerror) |ge| ge.code else 0;

    std.debug.print(
        "\n[ZAWRA-LOAD-FAIL] Failed to load URL: '{s}'\n" ++
            "  Error code: {d}\n" ++
            "  Reason:     {s}\n",
        .{ uri_str, err_code, err_msg },
    );
    return 0; // Return FALSE to allow default handling
}

fn lookupHttpHeader(ctx: *const State, headers: ?*anyopaque, name: [*:0]const u8) ?[*:0]const u8 {
    const lookup = ctx.syms.g_hash_table_lookup orelse return null;
    const value = lookup(headers, @ptrCast(name)) orelse return null;
    return @ptrCast(value);
}

pub fn onInlinePdfReady(tab_id: u32, viewer_url: [:0]const u8) void {
    const ctx = bound_ctx orelse return;
    const tv = ctx.findTabView(tab_id) orelse return;
    const wv = tv.web_view orelse return;
    if (ctx.syms.webkit_web_view_load_uri) |load_fn| {
        load_fn(wv, viewer_url.ptr);
    }
}

pub fn onDecidePolicy(
    view: ?*anyopaque,
    decision: ?*anyopaque,
    decision_type: c_int,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const ctx = bound_ctx orelse return 0;
    const dec = decision orelse return 0;
    if (decision_type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
        const get_nav = ctx.syms.webkit_navigation_policy_decision_get_navigation_action orelse return 0;
        const get_req = ctx.syms.webkit_navigation_action_get_request orelse return 0;
        const get_uri = ctx.syms.webkit_uri_request_get_uri orelse return 0;
        const nav = get_nav(dec) orelse return 0;
        const req = get_req(nav) orelse return 0;
        const uri_c = get_uri(req) orelse return 0;
        const nav_uri = std.mem.span(uri_c);
        if (session_state.isExternalProtocol(nav_uri)) {
            if (!builtin.is_test) {
                _ = session_state.openExternalUri(nav_uri);
            }
            if (ctx.syms.webkit_policy_decision_ignore) |ignore_fn| {
                ignore_fn(dec);
            }
            return 1;
        }
        return 0;
    }
    if (decision_type != WEBKIT_POLICY_DECISION_TYPE_RESPONSE) return 0;

    const get_response = ctx.syms.webkit_response_policy_decision_get_response orelse return 0;
    const response = get_response(dec) orelse return 0;

    // 1. Explicit Content-Disposition: attachment always downloads.
    if (ctx.syms.webkit_uri_response_get_http_headers) |get_headers| {
        if (get_headers(response)) |headers| {
            if (lookupHttpHeader(ctx, headers, "Content-Disposition") orelse lookupHttpHeader(ctx, headers, "content-disposition")) |disposition| {
                const raw = std.mem.span(disposition);
                const end = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
                const value = std.mem.trim(u8, raw[0..end], " \t");
                if (std.ascii.eqlIgnoreCase(value, "attachment")) {
                    if (ctx.syms.webkit_policy_decision_download) |download| {
                        download(dec);
                        return 1;
                    }
                    return 0;
                }
            }
        }
    }

    // 2. Inline PDF responses (including file://*.pdf with null HTTP headers) route to zawra://pdf.
    const mime_slice: []const u8 = if (ctx.syms.webkit_uri_response_get_mime_type) |get_mime| blk: {
        break :blk if (get_mime(response)) |m| std.mem.span(m) else "";
    } else "";
    const uri_slice: []const u8 = if (ctx.syms.webkit_uri_response_get_uri) |get_uri| blk: {
        break :blk if (get_uri(response)) |u| std.mem.span(u) else "";
    } else "";

    if (pdf_scheme.isInlinePdfResponse(mime_slice, uri_slice)) {
        const tab_id = ctx.decodeTabId(user_data);
        if (!std.mem.startsWith(u8, uri_slice, "file://")) {
            if (ctx.syms.webkit_policy_decision_download) |download_fn| {
                if (tab_id != 0 and pdf_scheme.registerPendingRemotePdf(uri_slice, tab_id)) {
                    download_fn(dec);
                    return 1;
                }
            }
        }
        if (ctx.syms.webkit_policy_decision_ignore) |ignore_fn| {
            var viewer_buf: [MAX_URL_LEN + 1:0]u8 = undefined;
            if (pdf_scheme.buildViewerUrl(uri_slice, viewer_buf[0..MAX_URL_LEN])) |viewer_url| {
                viewer_buf[viewer_url.len] = 0;
                ignore_fn(dec);
                if (view) |v| {
                    if (ctx.syms.webkit_web_view_load_uri) |load_fn| {
                        load_fn(v, @ptrCast(&viewer_buf));
                    }
                }
                return 1;
            }
        }
    }

    return 0;
}

pub fn onEnterFullscreen(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    if (fullscreen_callback) |cb| cb(true);
    return 0;
}

pub fn onLeaveFullscreen(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    if (fullscreen_callback) |cb| cb(false);
    return 0;
}

pub fn onMouseTargetChanged(
    _: ?*anyopaque,
    hit_test_result: ?*anyopaque,
    _: c_uint,
    _: ?*anyopaque,
) callconv(.c) void {
    const ctx = bound_ctx orelse return;
    const cb = hover_callback orelse return;
    const htr = hit_test_result orelse {
        cb(null);
        return;
    };
    if (ctx.syms.webkit_hit_test_result_context_is_link) |is_link| {
        if (is_link(htr) != 0) {
            if (ctx.syms.webkit_hit_test_result_get_link_uri) |get_uri| {
                if (get_uri(htr)) |u| {
                    cb(std.mem.span(u));
                    return;
                }
            }
        }
    }
    cb(null);
}

pub fn onContextMenu(
    _: ?*anyopaque,
    _: ?*anyopaque,
    hit_test_result: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) c_int {
    const ctx = bound_ctx orelse return 0;
    const cb = context_menu_callback orelse return 0;
    var link_uri: []const u8 = "";
    var image_uri: []const u8 = "";
    var has_selection = false;
    if (hit_test_result) |htr| {
        if (ctx.syms.webkit_hit_test_result_context_is_link) |is_link| {
            if (is_link(htr) != 0) {
                if (ctx.syms.webkit_hit_test_result_get_link_uri) |get_uri| {
                    if (get_uri(htr)) |u| link_uri = std.mem.span(u);
                }
            }
        }
        if (ctx.syms.webkit_hit_test_result_context_is_image) |is_img| {
            if (is_img(htr) != 0) {
                if (ctx.syms.webkit_hit_test_result_get_image_uri) |get_uri| {
                    if (get_uri(htr)) |u| image_uri = std.mem.span(u);
                }
            }
        }
        if (ctx.syms.webkit_hit_test_result_context_is_selection) |is_sel| {
            has_selection = is_sel(htr) != 0;
        }
    }
    cb(link_uri, image_uri, has_selection);
    return 1;
}

pub fn onPermissionRequest(
    view: ?*anyopaque,
    request: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const ctx = bound_ctx orelse return 0;
    const req = request orelse return 0;
    if (permission_callback) |cb| {
        if (ctx.syms.g_object_ref) |ref_fn| {
            _ = ref_fn(req);
            var origin: []const u8 = "";
            if (view) |v| {
                if (ctx.syms.webkit_web_view_get_uri) |get_uri| {
                    if (get_uri(v)) |u| origin = session_state.extractOrigin(std.mem.span(u));
                }
            }
            var kind: permissions.PermissionKind = .geolocation;
            if (ctx.syms.g_type_name_from_instance) |get_type_name| {
                if (get_type_name(req)) |c_name| {
                    kind = permissions.classifyPermissionTypeName(std.mem.span(c_name));
                }
            }
            cb(ctx.decodeTabId(user_data), kind, origin, req);
            return 1;
        }
    }
    if (ctx.syms.webkit_permission_request_deny) |deny_fn| {
        deny_fn(req);
        return 1;
    }
    return 0;
}

pub fn onLoadFailedWithTlsErrors(
    _: ?*anyopaque,
    failing_uri: ?[*:0]const u8,
    certificate: ?*anyopaque,
    tls_errors: c_uint,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const ctx = bound_ctx orelse return 0;
    const cb = tls_error_callback orelse return 0;
    const uri = if (failing_uri) |u| std.mem.span(u) else "";
    const origin = session_state.extractOrigin(uri);
    const host_port = if (std.mem.indexOf(u8, origin, "://")) |sep| origin[sep + 3 ..] else origin;
    const host = if (std.mem.lastIndexOfScalar(u8, host_port, ':')) |colon| blk: {
        break :blk if (std.mem.indexOfScalar(u8, host_port, ']') == null) host_port[0..colon] else host_port;
    } else host_port;
    var cert_ref: ?*anyopaque = null;
    if (certificate) |cert| {
        if (ctx.syms.g_object_ref) |ref_fn| {
            cert_ref = ref_fn(cert);
        }
    }
    cb(ctx.decodeTabId(user_data), if (host.len > 0) host else session_state.extractOrigin(uri), uri, @intCast(tls_errors), cert_ref);
    return 1;
}

pub fn onAuthenticate(
    _: ?*anyopaque,
    request: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const ctx = bound_ctx orelse return 0;
    const req = request orelse return 0;
    if (!ctx.is_headless_mode) {
        if (auth_prompt_callback) |cb| {
            if (ctx.syms.g_object_ref) |ref_fn| {
                _ = ref_fn(req);
                const host: []const u8 = if (ctx.syms.webkit_authentication_request_get_host) |f|
                    (if (f(req)) |h| std.mem.span(h) else "")
                else
                    "";
                const realm: []const u8 = if (ctx.syms.webkit_authentication_request_get_realm) |f|
                    (if (f(req)) |r| std.mem.span(r) else "")
                else
                    "";
                const port_raw: c_uint = if (ctx.syms.webkit_authentication_request_get_port) |f| f(req) else 0;
                const port: u16 = @intCast(@min(port_raw, std.math.maxInt(u16)));
                const is_proxy = if (ctx.syms.webkit_authentication_request_is_for_proxy) |f| f(req) != 0 else false;
                cb(ctx.decodeTabId(user_data), host, realm, port, is_proxy, req);
                return 1;
            }
        }
    }
    // Decline challenge in headless mode or when no UI auth callback is wired so
    // the 401/407 response proceeds instead of stalling forever.
    if (ctx.syms.webkit_authentication_request_cancel) |cancel| {
        cancel(req);
        return 1;
    }
    return 0;
}

var loaded_userscripts: []userscripts.LoadedScript = &.{};

pub fn getLoadedUserscriptCount() usize {
    return loaded_userscripts.len;
}

pub fn deinitUserscripts() void {
    if (loaded_userscripts.len > 0) {
        userscripts.deinitScripts(std.heap.c_allocator, loaded_userscripts);
        loaded_userscripts = &.{};
    }
}

pub fn loadUserscriptsFromDir(ctx: *State, dir_path: []const u8) usize {
    deinitUserscripts();
    loaded_userscripts = userscripts.loadFromDir(std.heap.c_allocator, dir_path) catch &.{};
    if (loaded_userscripts.len > 0) {
        std.debug.print("[ZAWRA-WPE] Loaded {d} userscript(s)/userstyle(s) from {s}\n", .{ loaded_userscripts.len, dir_path });
        for (&ctx.tab_views) |*tv| {
            if (tv.in_use) {
                if (tv.web_view) |wv| injectUserscriptsIntoView(ctx, wv);
            }
        }
    }
    return loaded_userscripts.len;
}

pub fn loadUserscriptsFromProfile(ctx: *State) usize {
    const alloc = std.heap.c_allocator;
    var path_buf: [512]u8 = undefined;
    if (zrt.env.get(alloc, "ZAWRA_PROFILE_DIR") catch null) |pdir| {
        defer alloc.free(pdir);
        if (pdir.len > 0) {
            const path = std.fmt.bufPrint(&path_buf, "{s}/userscripts", .{pdir}) catch return 0;
            return loadUserscriptsFromDir(ctx, path);
        }
    }
    if (zrt.env.get(alloc, "HOME") catch null) |home| {
        defer alloc.free(home);
        if (home.len > 0) {
            const path = std.fmt.bufPrint(&path_buf, "{s}/.zawra/userscripts", .{home}) catch return 0;
            return loadUserscriptsFromDir(ctx, path);
        }
    }
    return 0;
}

pub fn injectUserscriptsIntoView(ctx: *const State, wv: ?*anyopaque) void {
    if (loaded_userscripts.len == 0) return;
    const view = wv orelse return;
    const get_ucm = ctx.syms.webkit_web_view_get_user_content_manager orelse return;
    const ucm = get_ucm(view) orelse return;

    for (loaded_userscripts) |*script| {
        const src_z = context.dupeZ(std.heap.c_allocator, script.source) catch continue;
        defer std.heap.c_allocator.free(src_z);

        // Build null-terminated allowlist/blocklist C string arrays if patterns exist.
        var allow_ptrs: [userscripts.MAX_MATCH_PATTERNS + 1]?[*:0]const u8 = @splat(null);
        var allow_allocs: [userscripts.MAX_MATCH_PATTERNS]?[:0]u8 = @splat(null);
        defer for (allow_allocs) |maybe_s| if (maybe_s) |s| std.heap.c_allocator.free(s);
        var allow_count: usize = 0;
        for (0..script.meta.match_count) |i| {
            const pat = script.meta.match_patterns[i].slice();
            if (context.dupeZ(std.heap.c_allocator, pat)) |z| {
                allow_allocs[allow_count] = z;
                allow_ptrs[allow_count] = z.ptr;
                allow_count += 1;
            } else |_| {}
        }
        const allow_arg: ?*const ?[*:0]const u8 = if (allow_count > 0) &allow_ptrs[0] else null;

        var block_ptrs: [userscripts.MAX_EXCLUDE_PATTERNS + 1]?[*:0]const u8 = @splat(null);
        var block_allocs: [userscripts.MAX_EXCLUDE_PATTERNS]?[:0]u8 = @splat(null);
        defer for (block_allocs) |maybe_s| if (maybe_s) |s| std.heap.c_allocator.free(s);
        var block_count: usize = 0;
        for (0..script.meta.exclude_count) |i| {
            const pat = script.meta.exclude_patterns[i].slice();
            if (context.dupeZ(std.heap.c_allocator, pat)) |z| {
                block_allocs[block_count] = z;
                block_ptrs[block_count] = z.ptr;
                block_count += 1;
            } else |_| {}
        }
        const block_arg: ?*const ?[*:0]const u8 = if (block_count > 0) &block_ptrs[0] else null;

        // WebKitUserContentInjectedFrames: 0 = ALL_FRAMES, 1 = TOP_FRAME
        const frames: c_int = 1;
        switch (script.kind) {
            .js => {
                // WebKitUserScriptInjectionTime: 0 = START, 1 = END
                const inj_time: c_int = if (script.meta.run_at == .document_start) 0 else 1;
                if (ctx.syms.webkit_user_script_new) |new_fn| {
                    if (new_fn(src_z.ptr, frames, inj_time, allow_arg, block_arg)) |us| {
                        if (ctx.syms.webkit_user_content_manager_add_script) |add_fn| add_fn(ucm, us);
                        if (ctx.syms.webkit_user_script_unref) |unref_fn| unref_fn(us);
                    }
                }
            },
            .css => {
                // WebKitUserStyleLevel: 0 = USER
                if (ctx.syms.webkit_user_style_sheet_new) |new_fn| {
                    if (new_fn(src_z.ptr, frames, 0, allow_arg, block_arg)) |css| {
                        if (ctx.syms.webkit_user_content_manager_add_style_sheet) |add_fn| add_fn(ucm, css);
                        if (ctx.syms.webkit_user_style_sheet_unref) |unref_fn| unref_fn(css);
                    }
                }
            },
        }
    }
}

pub fn onCreateNewView(
    view: ?*anyopaque,
    navigation_action: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) ?*anyopaque {
    _ = view;
    const ctx = bound_ctx orelse return null;
    const nav_action = navigation_action orelse return null;
    const get_req = ctx.syms.webkit_navigation_action_get_request orelse return null;
    const get_uri = ctx.syms.webkit_uri_request_get_uri orelse return null;
    const req = get_req(nav_action) orelse return null;
    const c_uri = get_uri(req) orelse return null;
    const uri = std.mem.span(c_uri);
    if (uri.len == 0) return null;

    const tab_id = ctx.decodeTabId(user_data);
    const is_private = if (ctx.findTabView(tab_id)) |tv| tv.is_private else false;
    if (new_tab_callback) |cb| {
        cb(uri, is_private);
    }
    return null;
}

pub fn syncPageMetadataForTab(ctx: *State, tab_id: u32, view_override: ?*anyopaque) void {
    const view: ?*anyopaque = if (view_override) |v| v else if (ctx.findTabView(tab_id)) |tv| tv.web_view else null;
    if (view) |v| {
        var current_uri: ?[]const u8 = null;
        if (ctx.syms.webkit_web_view_get_uri) |get_uri_fn| {
            if (get_uri_fn(v)) |u| {
                current_uri = std.mem.span(u);
            }
        }
        var current_title: ?[]const u8 = null;
        if (ctx.syms.webkit_web_view_get_title) |get_title_fn| {
            if (get_title_fn(v)) |t| {
                current_title = std.mem.span(t);
            }
        }
        if (metadata_callback) |cb| {
            cb(tab_id, current_uri, current_title);
        }
    }
}

pub fn syncPageMetadata(ctx: *State) void {
    syncPageMetadataForTab(ctx, ctx.active_tab_id, null);
}

/// Strip userinfo from a NUL-terminated URL/title, returning `input` untouched
/// when clean and otherwise a pointer into `out_buf` (fail closed on overflow:
/// returns the empty string rather than the raw credential-bearing input).
fn sanitizedCString(input: [*:0]const u8, out_buf: *[MAX_URL_LEN:0]u8) [*:0]const u8 {
    const s = std.mem.span(input);
    const clean = url_util.stripUrlUserinfo(s, out_buf[0..MAX_URL_LEN]);
    if (clean.ptr == s.ptr and clean.len == s.len)
        return input;
    if (clean.len == 0 and s.len != 0)
        return "";
    out_buf[clean.len] = 0;
    return out_buf[0..clean.len :0].ptr;
}

fn recordHistoryTimed(url: [*:0]const u8, title: [*:0]const u8) void {
    const start_ns = context.getMonotonicNs();
    var url_buf: [MAX_URL_LEN:0]u8 = undefined;
    var title_buf: [MAX_URL_LEN:0]u8 = undefined;
    _ = history_record_fn(sanitizedCString(url, &url_buf), sanitizedCString(title, &title_buf));
    const elapsed_ns = context.getMonotonicNs() - start_ns;
    const elapsed_ms = @as(f64, @floatFromInt(@max(0, elapsed_ns))) / 1_000_000.0;
    std.debug.print("[PERF-FFI] Zawra_History_Record took {d:.3} ms\n", .{elapsed_ms});
}

const RELATED_DOM_DIAG_JS: [*:0]const u8 =
    "(function(){function snap(){var sr=document.querySelector('#secondary-inner #related');var kids=[];if(sr){for(var i=0;i<sr.children.length&&i<6;i++){var c=sr.children[i];var cr=c.getBoundingClientRect();var ccs=getComputedStyle(c);var contents=c.querySelector('#contents,#items');kids.push({tag:c.tagName.toLowerCase(),id:c.id||'',h:Math.round(cr.height),display:ccs.display,hidden:!!c.hidden,htmlLen:c.innerHTML.length,subKids:contents?contents.children.length:-1});}}var r=sr?sr.getBoundingClientRect():null;var flexy=document.querySelector('ytd-watch-flexy');return JSON.stringify({w:window.innerWidth,twoCol:flexy?flexy.hasAttribute('is-two-columns_'):false,srRect:r?{t:Math.round(r.top),l:Math.round(r.left),w:Math.round(r.width),h:Math.round(r.height)}:null,kids:kids});}if(!window.__zawraDiag3s){window.__zawraDiag3s=true;setTimeout(function(){console.log('[ZAWRA-DOM-DIAG-3S] '+snap());},3000);}return snap();})()";

fn onRelatedDomDiagReady(
    source_object: ?*anyopaque,
    result: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const ctx = bound_ctx orelse return;
    const finish_fn = ctx.syms.webkit_web_view_evaluate_javascript_finish orelse return;
    var gerr: ?*GError = null;
    const jsc_val = finish_fn(source_object, result, &gerr) orelse {
        if (gerr) |e| {
            const msg: []const u8 = if (e.message) |m| std.mem.span(m) else "unknown error";
            std.debug.print("[ZAWRA-DOM-DIAG] #related: eval error: {s}\n", .{msg});
            if (ctx.syms.g_error_free) |efree| efree(e);
        } else {
            std.debug.print("[ZAWRA-DOM-DIAG] #related: null result\n", .{});
        }
        return;
    };
    defer if (ctx.syms.g_object_unref) |unref_fn| unref_fn(jsc_val);

    if (gerr) |e| {
        if (ctx.syms.g_error_free) |efree| efree(e);
    }

    const to_str_fn = ctx.syms.jsc_value_to_string orelse return;
    const c_str = to_str_fn(jsc_val) orelse {
        std.debug.print("[ZAWRA-DOM-DIAG] #related: <null string>\n", .{});
        return;
    };
    defer if (ctx.syms.g_free) |free_fn| free_fn(c_str);

    const str_slice = std.mem.span(c_str);
    std.debug.print("[ZAWRA-DOM-DIAG] #related: {s}\n", .{str_slice});
}

pub fn onLoadChanged(
    view_ptr: ?*anyopaque,
    load_event: c_int,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const ctx = bound_ctx orelse return;
    const tab_id = ctx.decodeTabId(user_data);
    const tv = ctx.findTabView(tab_id);
    const view: ?*anyopaque = if (view_ptr) |v| v else if (tv) |t| t.web_view else null;

    const event_name = switch (load_event) {
        0 => "STARTED",
        1 => "REDIRECTED",
        2 => "COMMITTED",
        3 => "FINISHED",
        else => "UNKNOWN",
    };
    std.debug.print("[ZAWRA-LOAD] Tab {d} page load state: {s} ({d})\n", .{ tab_id, event_name, load_event });

    if (load_event == 0 or load_event == 1) {
        if (view) |v| {
            if (ctx.syms.webkit_web_view_get_uri) |get_uri_fn| {
                if (get_uri_fn(v)) |u| {
                    sieve_ffi.applySieveForUrlOnView(&ctx.syms, v, std.mem.span(u));
                }
            }
        }
    }

    if (load_event == 0 or load_event == 2 or load_event == 3) {
        const now_ns = context.getMonotonicNs();
        if (load_event == 0 and ctx.nav_t0_ns == 0) {
            ctx.nav_t0_ns = now_ns;
            ctx.nav_started_ms = 0.0;
            ctx.nav_committed_ms = 0.0;
            ctx.nav_finished_ms = 0.0;
        }
        const elapsed_ms: f64 = if (ctx.nav_t0_ns > 0)
            @as(f64, @floatFromInt(@max(0, now_ns - ctx.nav_t0_ns))) / 1_000_000.0
        else
            0.0;
        switch (load_event) {
            0 => ctx.nav_started_ms = elapsed_ms,
            2 => ctx.nav_committed_ms = elapsed_ms,
            3 => ctx.nav_finished_ms = elapsed_ms,
            else => {},
        }
        var current_url: []const u8 = if (ctx.nav_url_len > 0) ctx.nav_url_buf[0..ctx.nav_url_len] else "<unknown>";
        if (view) |v| {
            if (ctx.syms.webkit_web_view_get_uri) |get_uri_fn| {
                if (get_uri_fn(v)) |u| {
                    const u_slice = std.mem.span(u);
                    if (u_slice.len > 0) {
                        current_url = u_slice;
                    }
                }
            }
        }
        var perf_url_buf: [MAX_URL_LEN]u8 = undefined;
        std.debug.print("[PERF-NAV] {s} | started={d:.1}ms committed={d:.1}ms finished={d:.1}ms\n", .{
            url_util.stripUrlUserinfo(current_url, &perf_url_buf), ctx.nav_started_ms, ctx.nav_committed_ms, ctx.nav_finished_ms,
        });
        if (load_event == 3) {
            ctx.nav_t0_ns = 0;
        }
    }

    // Zero stale-frame flash: reveal subsurface once WebKit commits/finishes the page
    if (load_event == 2 or load_event == 3) {
        if (tv) |t| {
            if (t.pending_first_commit or !t.visible) {
                t.pending_first_commit = false;
                if (tab_id == ctx.active_tab_id and ctx.active_subsurface_allowed) {
                    var is_non_internal = true;
                    if (view) |v| {
                        if (ctx.syms.webkit_web_view_get_uri) |get_uri_fn| {
                            if (get_uri_fn(v)) |u| {
                                const u_slice = std.mem.span(u);
                                if ((std.mem.startsWith(u8, u_slice, "zawra://") and !std.mem.startsWith(u8, u_slice, "zawra://pdf")) or std.mem.startsWith(u8, u_slice, "about:")) {
                                    is_non_internal = false;
                                }
                            }
                        }
                    }
                    if (is_non_internal) {
                        ctx.showTabView(t);
                    }
                }
            }
        }
        syncPageMetadataForTab(ctx, tab_id, view);
    }
    if (tab_id == ctx.active_tab_id and load_event == 3) ctx.active_tab_load_finished = true;
    const is_private_tab = if (tv) |t| t.is_private else false;
    if (load_event == 3 and !is_private_tab) {
        if (view) |v| {
            if (ctx.syms.webkit_web_view_get_uri) |get_uri_fn| {
                if (get_uri_fn(v)) |u| {
                    const u_slice = std.mem.span(u);
                    if (u_slice.len > 0 and !std.mem.startsWith(u8, u_slice, "zawra://") and !std.mem.startsWith(u8, u_slice, "about:")) {
                        var title_ptr: [*:0]const u8 = "";
                        if (ctx.syms.webkit_web_view_get_title) |get_title_fn| {
                            if (get_title_fn(v)) |t| {
                                title_ptr = t;
                            }
                        }
                        recordHistoryTimed(u, title_ptr);
                    }
                }
            }
        }
    }
    if (load_event == 3 and ctx.console_debug_enabled) {
        if (view) |v| {
            var is_youtube = false;
            if (ctx.syms.webkit_web_view_get_uri) |get_uri_fn| {
                if (get_uri_fn(v)) |u| {
                    const u_slice = std.mem.span(u);
                    is_youtube = std.mem.indexOf(u8, u_slice, "youtube.com") != null;
                }
            }
            if (is_youtube) {
                if (ctx.syms.webkit_web_view_evaluate_javascript) |eval_js| {
                    eval_js(v, RELATED_DOM_DIAG_JS, -1, null, null, null, @ptrCast(&onRelatedDomDiagReady), null);
                }
            }
        }
    }
}

pub fn onNotifyUri(
    view_ptr: ?*anyopaque,
    _: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const ctx = bound_ctx orelse return;
    const tab_id = ctx.decodeTabId(user_data);
    syncPageMetadataForTab(ctx, tab_id, view_ptr);
}

pub fn onNotifyPageIcons(
    view_ptr: ?*anyopaque,
    _: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const ctx = bound_ctx orelse return;
    const tab_id = ctx.decodeTabId(user_data);
    const fallback_view = if (ctx.findTabView(tab_id)) |tv| tv.web_view else ctx.global_web_view;
    const view = view_ptr orelse fallback_view orelse return;
    const cb = favicon_callback orelse return;
    const get_icons = ctx.syms.webkit_web_view_get_page_icons orelse return;
    const list_len_fn = ctx.syms.webkit_image_list_get_length orelse return;
    const list_get_fn = ctx.syms.webkit_image_list_get orelse return;
    const list_unref_fn = ctx.syms.webkit_image_list_unref orelse return;
    const img_w_fn = ctx.syms.webkit_image_get_width orelse return;
    const img_h_fn = ctx.syms.webkit_image_get_height orelse return;
    const img_stride_fn = ctx.syms.webkit_image_get_stride orelse return;
    const img_bytes_fn = ctx.syms.webkit_image_as_bytes orelse return;
    const bytes_data_fn = ctx.syms.g_bytes_get_data orelse return;
    const bytes_unref_fn = ctx.syms.g_bytes_unref orelse return;

    var page_uri: []const u8 = "";
    if (ctx.syms.webkit_web_view_get_uri) |get_uri_fn| {
        if (get_uri_fn(view)) |u| {
            page_uri = std.mem.span(u);
        }
    }

    const list = get_icons(view) orelse return;
    defer list_unref_fn(list);

    const count = list_len_fn(list);
    if (count == 0) return;

    var best_img: ?*anyopaque = null;
    var best_score: i64 = std.math.maxInt(i64);
    var idx: c_uint = 0;
    while (idx < count) : (idx += 1) {
        const img = list_get_fn(list, idx) orelse continue;
        const w = img_w_fn(img);
        const h = img_h_fn(img);
        if (w <= 0 or h <= 0) continue;
        const in_range = (w >= 24 and w <= 64 and h >= 24 and h <= 64);
        const dist: i64 = @as(i64, @abs(w - 32)) + @as(i64, @abs(h - 32));
        const score: i64 = if (in_range) dist else (10000 + dist);
        if (score < best_score) {
            best_score = score;
            best_img = img;
        }
    }

    const chosen = best_img orelse return;
    const raw_w = img_w_fn(chosen);
    const raw_h = img_h_fn(chosen);
    const raw_stride = img_stride_fn(chosen);
    if (raw_w <= 0 or raw_h <= 0 or raw_stride <= 0) return;
    const src_w: usize = @intCast(raw_w);
    const src_h: usize = @intCast(raw_h);
    const stride: usize = @intCast(raw_stride);
    if (stride < src_w * 4) return;

    const gbytes = img_bytes_fn(chosen) orelse return;
    defer bytes_unref_fn(gbytes);

    var data_len: usize = 0;
    const raw_ptr = bytes_data_fn(gbytes, &data_len) orelse return;
    if (data_len < stride * src_h) return;

    var out_rgba: [32 * 32 * 4]u8 = @splat(0);
    favicon.downsampleBgraPremulToRgba32(raw_ptr[0..data_len], src_w, src_h, stride, &out_rgba);
    cb(tab_id, page_uri, &out_rgba);
}

pub fn onNotifyTitle(
    view_ptr: ?*anyopaque,
    _: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const ctx = bound_ctx orelse return;
    const tab_id = ctx.decodeTabId(user_data);
    syncPageMetadataForTab(ctx, tab_id, view_ptr);
    const tv = ctx.findTabView(tab_id);
    if (tv) |t| {
        if (t.is_private) return;
    }
    const view: ?*anyopaque = if (view_ptr) |v| v else if (tv) |t| t.web_view else null;
    if (view) |v| {
        if (ctx.syms.webkit_web_view_get_uri) |get_uri_fn| {
            if (get_uri_fn(v)) |u| {
                const u_slice = std.mem.span(u);
                if (u_slice.len > 0 and !std.mem.startsWith(u8, u_slice, "zawra://") and !std.mem.startsWith(u8, u_slice, "about:")) {
                    if (ctx.syms.webkit_web_view_get_title) |get_title_fn| {
                        if (get_title_fn(v)) |t| {
                            recordHistoryTimed(u, t);
                        }
                    }
                }
            }
        }
    }
}
