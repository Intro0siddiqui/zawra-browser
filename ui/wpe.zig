//! Zawra Browser — Direct WPE WebKit Wayland Subsurface Bridge
//!
//! Owns WPE WebKit lifecycle on Thread 1:
//! - Loads libWPEWebKit-2.0.so via zrt.dynlib.Library
//! - Directly drives the Wayland subsurface lifecycle
//! - Directly forwards mouse, keyboard, resize, and URL load events
//! - Directly pumps GLib event iteration on Thread 1

const std = @import("std");
const builtin = @import("builtin");
const zrt = @import("zrt");
const wayland_bridge = @import("wpe/wayland_bridge.zig");
const symbols = @import("wpe/symbols.zig");
const portal = @import("wpe/portal.zig");
const pdf_scheme = @import("wpe/pdf_scheme.zig");
const keymap = @import("wpe/keymap.zig");
const favicon = @import("wpe/favicon.zig");
const profile_cache = @import("wpe/profile_cache.zig");
const downloads = @import("wpe/downloads.zig");
pub const sieve_ffi = @import("wpe/sieve_ffi.zig");
const crash = @import("wpe/crash.zig");
const url_util = @import("url_util.zig");
const session_state = @import("state/session.zig");
pub const context_menu = @import("wpe/context_menu.zig");
pub const permissions = @import("wpe/permissions.zig");
pub const userscripts = @import("wpe/userscripts.zig");
pub const print_view = @import("wpe/print_view.zig");

// Keep in sync with MAX_URL_LEN in state.zig (shared URL capacity).
const MAX_URL_LEN: usize = 16384;

const WpeSymbols = symbols.WpeSymbols;
pub const GError = symbols.GError;
pub const sanitizeDbusUniqueName = portal.sanitizeDbusUniqueName;
pub const percentDecodeFileUri = portal.percentDecodeFileUri;
pub const evdevToKeysym = keymap.evdevToKeysym;
pub const downsampleBgraPremulToRgba32 = favicon.downsampleBgraPremulToRgba32;
pub const prewarmWebProcessFontconfigCache = profile_cache.prewarmWebProcessFontconfigCache;
pub const DownloadEventKind = downloads.DownloadEventKind;
pub const DownloadEvent = downloads.DownloadEvent;
pub const DownloadCallback = downloads.DownloadCallback;
pub const setDownloadCallback = downloads.setDownloadCallback;
pub const sanitizeFilename = downloads.sanitizeFilename;
pub const cancelDownload = downloads.cancelDownload;
pub const openDownloadFile = downloads.openDownloadFile;
pub const showDownloadInFolder = downloads.showDownloadInFolder;
pub const sieveIsDomainEnabled = sieve_ffi.sieveIsDomainEnabled;
pub const sieveSetDomainEnabled = sieve_ffi.sieveSetDomainEnabled;
pub const hasWebProcessCrashed = crash.hasWebProcessCrashed;
pub const getWebProcessCrashCount = crash.getWebProcessCrashCount;
pub const getLastWebProcessTerminationReason = crash.getLastWebProcessTerminationReason;
pub const getLastSupervisorSignal = crash.getLastSupervisorSignal;
pub const getLastSupervisorExitCode = crash.getLastSupervisorExitCode;
pub const resetWebProcessCrashState = crash.resetWebProcessCrashState;
pub const checkSupervisorStatus = crash.checkSupervisorStatus;

fn gMainContextIteration(context: ?*anyopaque, may_block: c_int) c_int {
    if (builtin.is_test) return 0;
    if (syms.g_main_context_iteration) |f| {
        return f(context, may_block);
    }
    return 0;
}

extern "c" fn Zawra_History_Record(url: [*:0]const u8, title: [*:0]const u8) callconv(.c) i32;

fn mock_Zawra_History_Record(_: [*:0]const u8, _: [*:0]const u8) callconv(.c) i32 {
    return 0;
}

const history_record_fn = if (builtin.is_test) mock_Zawra_History_Record else Zawra_History_Record;

pub const resetMockSieveState = sieve_ffi.resetMockSieveState;

// Intentionally kept loaded for the process lifetime: GLib/GType registers static
// types and class structs that cannot be safely unloaded via dlclose().
var wpe_lib: ?zrt.dynlib.Library = null;
var gobject_lib: ?zrt.dynlib.Library = null;
var glib_lib: ?zrt.dynlib.Library = null;
var gio_lib: ?zrt.dynlib.Library = null;
var syms: WpeSymbols = .{};

// WebKitCacheModel enum (WebKitWebContext.h):
// 0 = WEBKIT_CACHE_MODEL_DOCUMENT_VIEWER
// 1 = WEBKIT_CACHE_MODEL_WEB_BROWSER
// 2 = WEBKIT_CACHE_MODEL_DOCUMENT_BROWSER
const WEBKIT_CACHE_MODEL_DOCUMENT_BROWSER: c_int = 2;

pub const MAX_TAB_VIEWS: usize = 32;

pub const TabWebView = struct {
    in_use: bool = false,
    tab_id: u32 = 0,
    is_private: bool = false,
    web_view: ?*anyopaque = null,
    wpe_view: ?*anyopaque = null,
    toplevel: ?*anyopaque = null,
    child_surface: ?*anyopaque = null,
    subsurface: ?*anyopaque = null,
    signal_handler_ids: [16]c_ulong = @splat(0),
    visible: bool = false,
    pending_first_commit: bool = false,
    has_loaded: bool = false,
    last_w: u32 = 0,
    last_h: u32 = 0,
    last_x: i32 = 0,
    last_y: i32 = 0,
};

// Backwards-compatible pointer to the currently active TabWebView's WebKitWebView.
pub var global_web_view: ?*anyopaque = null;

var tab_views: [MAX_TAB_VIEWS]TabWebView = @splat(.{});
var active_tab_id: u32 = 0;
var active_subsurface_allowed: bool = false;

// Shared process-wide Wayland + WPE + WebKit handles
var wl_display_handle: ?*anyopaque = null;
var wpe_owns_custom_wl_display: bool = false;
var wl_compositor_handle: ?*anyopaque = null;
var wl_subcompositor_handle: ?*anyopaque = null;
var parent_surface_handle: ?*anyopaque = null;
var wpe_display: ?*anyopaque = null;
var web_context: ?*anyopaque = null;
var owns_web_context: bool = false;
var network_session: ?*anyopaque = null;
var owns_network_session: bool = false;
var ephemeral_network_session: ?*anyopaque = null;
var download_started_handler_id: c_ulong = 0;
var default_vp_x: i32 = 260;
var default_vp_y: i32 = 0;
var default_vp_w: u32 = 1020;
var default_vp_h: u32 = 800;
var initialized: bool = false;
var is_headless_mode: bool = false;
var console_debug_enabled: bool = false;

fn findTabView(tab_id: u32) ?*TabWebView {
    if (tab_id == 0) return null;
    for (&tab_views) |*tv| {
        if (tv.in_use and tv.tab_id == tab_id) return tv;
    }
    return null;
}

fn findActiveTabView() ?*TabWebView {
    if (active_tab_id != 0) {
        if (findTabView(active_tab_id)) |tv| return tv;
    }
    return null;
}

fn decodeTabId(user_data: ?*anyopaque) u32 {
    if (user_data) |ptr| {
        const raw = @intFromPtr(ptr);
        if (raw > 0 and raw <= std.math.maxInt(u32)) {
            return @intCast(raw);
        }
    }
    return active_tab_id;
}

pub fn tabHasLoaded(tab_id: u32) bool {
    if (findTabView(tab_id)) |tv| {
        return tv.has_loaded;
    }
    return false;
}

pub fn isInitialized() bool {
    return initialized;
}

pub fn getActiveTabId() u32 {
    return active_tab_id;
}

fn openWpeLibrary() !zrt.dynlib.Library {
    const alloc = std.heap.c_allocator;
    // 1. Check explicit environment override
    if (zrt.env.getNonEmpty(alloc, "ZAWRA_WPE_LIB_PATH") catch null) |env_path| {
        defer alloc.free(env_path);
        if (zrt.dynlib.Library.open(env_path)) |lib| return lib else |_| {}
    }
    if (zrt.env.getNonEmpty(alloc, "WPE_PATH") catch null) |wpe_path| {
        defer alloc.free(wpe_path);
        if (zrt.dynlib.Library.open(wpe_path)) |lib| return lib else |_| {}
    }

    // 2. Standard system library search paths
    const fallbacks = [_][]const u8{
        "libWPEWebKit-2.0.so",
        "libWPEWebKit-2.0.so.1",
        "/usr/lib/libWPEWebKit-2.0.so",
        "/usr/lib64/libWPEWebKit-2.0.so",
        "/usr/lib/x86_64-linux-gnu/libWPEWebKit-2.0.so",
    };

    for (fallbacks) |path| {
        if (zrt.dynlib.Library.open(path)) |lib| {
            return lib;
        } else |_| {}
    }

    return error.WpeLibraryNotFound;
}

fn onLoadFailed(
    _: ?*anyopaque,
    load_event: c_int,
    failing_uri: ?[*:0]const u8,
    gerror: ?*const GError,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    _ = load_event;
    const tab_id = decodeTabId(user_data);
    if (findTabView(tab_id)) |tv| {
        tv.pending_first_commit = false;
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

// WebKitPolicyDecisionType values (WebKitWebView.h):
// 0 = WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION
// 1 = WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION
// 2 = WEBKIT_POLICY_DECISION_TYPE_RESPONSE
const WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION: c_int = 0;
const WEBKIT_POLICY_DECISION_TYPE_RESPONSE: c_int = 2;

fn lookupHttpHeader(headers: ?*anyopaque, name: [*:0]const u8) ?[*:0]const u8 {
    const lookup = syms.g_hash_table_lookup orelse return null;
    const value = lookup(headers, @ptrCast(name)) orelse return null;
    return @ptrCast(value);
}

fn onInlinePdfReady(tab_id: u32, viewer_url: [:0]const u8) void {
    const tv = findTabView(tab_id) orelse return;
    const wv = tv.web_view orelse return;
    if (syms.webkit_web_view_load_uri) |load_fn| {
        load_fn(wv, viewer_url.ptr);
    }
}

fn onDecidePolicy(
    view: ?*anyopaque,
    decision: ?*anyopaque,
    decision_type: c_int,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const dec = decision orelse return 0;
    if (decision_type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
        const get_nav = syms.webkit_navigation_policy_decision_get_navigation_action orelse return 0;
        const get_req = syms.webkit_navigation_action_get_request orelse return 0;
        const get_uri = syms.webkit_uri_request_get_uri orelse return 0;
        const nav = get_nav(dec) orelse return 0;
        const req = get_req(nav) orelse return 0;
        const uri_c = get_uri(req) orelse return 0;
        const nav_uri = std.mem.span(uri_c);
        if (session_state.isExternalProtocol(nav_uri)) {
            if (!builtin.is_test) {
                _ = session_state.openExternalUri(nav_uri);
            }
            if (syms.webkit_policy_decision_ignore) |ignore_fn| {
                ignore_fn(dec);
            }
            return 1;
        }
        return 0;
    }
    if (decision_type != WEBKIT_POLICY_DECISION_TYPE_RESPONSE) return 0;

    const get_response = syms.webkit_response_policy_decision_get_response orelse return 0;
    const response = get_response(dec) orelse return 0;

    // 1. Explicit Content-Disposition: attachment always downloads.
    if (syms.webkit_uri_response_get_http_headers) |get_headers| {
        if (get_headers(response)) |headers| {
            if (lookupHttpHeader(headers, "Content-Disposition") orelse lookupHttpHeader(headers, "content-disposition")) |disposition| {
                const raw = std.mem.span(disposition);
                const end = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
                const value = std.mem.trim(u8, raw[0..end], " \t");
                if (std.ascii.eqlIgnoreCase(value, "attachment")) {
                    if (syms.webkit_policy_decision_download) |download| {
                        download(dec);
                        return 1;
                    }
                    return 0;
                }
            }
        }
    }

    // 2. Inline PDF responses (including file://*.pdf with null HTTP headers) route to zawra://pdf.
    const mime_slice: []const u8 = if (syms.webkit_uri_response_get_mime_type) |get_mime| blk: {
        break :blk if (get_mime(response)) |m| std.mem.span(m) else "";
    } else "";
    const uri_slice: []const u8 = if (syms.webkit_uri_response_get_uri) |get_uri| blk: {
        break :blk if (get_uri(response)) |u| std.mem.span(u) else "";
    } else "";

    if (pdf_scheme.isInlinePdfResponse(mime_slice, uri_slice)) {
        const tab_id = decodeTabId(user_data);
        if (!std.mem.startsWith(u8, uri_slice, "file://")) {
            if (syms.webkit_policy_decision_download) |download_fn| {
                if (tab_id != 0 and pdf_scheme.registerPendingRemotePdf(uri_slice, tab_id)) {
                    download_fn(dec);
                    return 1;
                }
            }
        }
        if (syms.webkit_policy_decision_ignore) |ignore_fn| {
            var viewer_buf: [MAX_URL_LEN + 1:0]u8 = undefined;
            if (pdf_scheme.buildViewerUrl(uri_slice, viewer_buf[0..MAX_URL_LEN])) |viewer_url| {
                viewer_buf[viewer_url.len] = 0;
                ignore_fn(dec);
                if (view) |v| {
                    if (syms.webkit_web_view_load_uri) |load_fn| {
                        load_fn(v, @ptrCast(&viewer_buf));
                    }
                }
                return 1;
            }
        }
    }

    return 0;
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

pub fn resolvePermissionRequest(req: ?*anyopaque, allow: bool) callconv(.c) void {
    const ptr = req orelse return;
    if (allow) {
        if (syms.webkit_permission_request_allow) |f| f(ptr);
    } else {
        if (syms.webkit_permission_request_deny) |f| f(ptr);
    }
}

pub const FullscreenCallback = *const fn (entering: bool) void;
var fullscreen_callback: ?FullscreenCallback = null;

pub fn setFullscreenCallback(cb: ?FullscreenCallback) void {
    fullscreen_callback = cb;
}

fn onEnterFullscreen(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    if (fullscreen_callback) |cb| cb(true);
    return 0;
}

fn onLeaveFullscreen(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    if (fullscreen_callback) |cb| cb(false);
    return 0;
}

pub var test_auth_submit_count: usize = 0;
pub var test_print_count: usize = 0;

pub fn authenticateRequest(req: ?*anyopaque, user: []const u8, pass: []const u8) bool {
    if (builtin.is_test) {
        test_auth_submit_count += 1;
        return user.len > 0 or pass.len > 0;
    }
    const ptr = req orelse return false;
    const cred_new = syms.webkit_credential_new orelse return false;
    const auth_fn = syms.webkit_authentication_request_authenticate orelse return false;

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
    if (syms.webkit_credential_free) |free_fn| free_fn(cred);
    return true;
}

pub fn printActivePage() bool {
    if (builtin.is_test) {
        test_print_count += 1;
        return true;
    }
    const view = global_web_view orelse return false;
    const eval_js = syms.webkit_web_view_evaluate_javascript orelse return false;
    eval_js(view, "window.print();", -1, null, null, null, null, null);
    return true;
}

pub fn cancelAuthRequest(req: ?*anyopaque) callconv(.c) void {
    const ptr = req orelse return;
    if (syms.webkit_authentication_request_cancel) |f| f(ptr);
}

pub fn unrefGObject(ptr: ?*anyopaque) callconv(.c) void {
    const p = ptr orelse return;
    if (syms.g_object_unref) |f| f(p);
}

fn onMouseTargetChanged(
    _: ?*anyopaque,
    hit_test_result: ?*anyopaque,
    _: c_uint,
    _: ?*anyopaque,
) callconv(.c) void {
    const cb = hover_callback orelse return;
    const htr = hit_test_result orelse {
        cb(null);
        return;
    };
    if (syms.webkit_hit_test_result_context_is_link) |is_link| {
        if (is_link(htr) != 0) {
            if (syms.webkit_hit_test_result_get_link_uri) |get_uri| {
                if (get_uri(htr)) |u| {
                    cb(std.mem.span(u));
                    return;
                }
            }
        }
    }
    cb(null);
}

fn onContextMenu(
    _: ?*anyopaque,
    _: ?*anyopaque,
    hit_test_result: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) c_int {
    const cb = context_menu_callback orelse return 0;
    var link_uri: []const u8 = "";
    var image_uri: []const u8 = "";
    var has_selection = false;
    if (hit_test_result) |htr| {
        if (syms.webkit_hit_test_result_context_is_link) |is_link| {
            if (is_link(htr) != 0) {
                if (syms.webkit_hit_test_result_get_link_uri) |get_uri| {
                    if (get_uri(htr)) |u| link_uri = std.mem.span(u);
                }
            }
        }
        if (syms.webkit_hit_test_result_context_is_image) |is_img| {
            if (is_img(htr) != 0) {
                if (syms.webkit_hit_test_result_get_image_uri) |get_uri| {
                    if (get_uri(htr)) |u| image_uri = std.mem.span(u);
                }
            }
        }
        if (syms.webkit_hit_test_result_context_is_selection) |is_sel| {
            has_selection = is_sel(htr) != 0;
        }
    }
    cb(link_uri, image_uri, has_selection);
    return 1;
}

fn onPermissionRequest(
    view: ?*anyopaque,
    request: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const req = request orelse return 0;
    if (permission_callback) |cb| {
        if (syms.g_object_ref) |ref_fn| {
            _ = ref_fn(req);
            var origin: []const u8 = "";
            if (view) |v| {
                if (syms.webkit_web_view_get_uri) |get_uri| {
                    if (get_uri(v)) |u| origin = session_state.extractOrigin(std.mem.span(u));
                }
            }
            var kind: permissions.PermissionKind = .geolocation;
            if (syms.g_type_name_from_instance) |get_type_name| {
                if (get_type_name(req)) |c_name| {
                    kind = permissions.classifyPermissionTypeName(std.mem.span(c_name));
                }
            }
            cb(decodeTabId(user_data), kind, origin, req);
            return 1;
        }
    }
    if (syms.webkit_permission_request_deny) |deny_fn| {
        deny_fn(req);
        return 1;
    }
    return 0;
}

fn onLoadFailedWithTlsErrors(
    _: ?*anyopaque,
    failing_uri: ?[*:0]const u8,
    certificate: ?*anyopaque,
    tls_errors: c_uint,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const cb = tls_error_callback orelse return 0;
    const uri = if (failing_uri) |u| std.mem.span(u) else "";
    const origin = session_state.extractOrigin(uri);
    const host_port = if (std.mem.indexOf(u8, origin, "://")) |sep| origin[sep + 3 ..] else origin;
    const host = if (std.mem.lastIndexOfScalar(u8, host_port, ':')) |colon| blk: {
        break :blk if (std.mem.indexOfScalar(u8, host_port, ']') == null) host_port[0..colon] else host_port;
    } else host_port;
    var cert_ref: ?*anyopaque = null;
    if (certificate) |cert| {
        if (syms.g_object_ref) |ref_fn| {
            cert_ref = ref_fn(cert);
        }
    }
    cb(decodeTabId(user_data), if (host.len > 0) host else session_state.extractOrigin(uri), uri, @intCast(tls_errors), cert_ref);
    return 1;
}

pub var test_tls_allow_count: u32 = 0;
pub var test_mute_toggle_count: u32 = 0;

pub fn allowTlsCertificateForHost(host: []const u8, cert_ptr: ?*anyopaque) bool {
    if (host.len == 0) return false;
    test_tls_allow_count += 1;
    if (builtin.is_test) return true;
    const cert = cert_ptr orelse return false;
    const ns = network_session orelse return false;
    const allow_fn = syms.webkit_network_session_allow_tls_certificate_for_host orelse return false;
    const host_z = dupeZ(std.heap.c_allocator, host) catch return false;
    defer std.heap.c_allocator.free(host_z);
    allow_fn(ns, cert, host_z.ptr);
    return true;
}

pub fn setTabMuted(tab_id: u32, muted: bool) void {
    test_mute_toggle_count += 1;
    const tv = findTabView(tab_id) orelse return;
    const wv = tv.web_view orelse return;
    if (syms.webkit_web_view_set_is_muted) |set_muted| {
        set_muted(wv, if (muted) 1 else 0);
    }
}

fn onAuthenticate(
    _: ?*anyopaque,
    request: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const req = request orelse return 0;
    if (!is_headless_mode) {
        if (auth_prompt_callback) |cb| {
            if (syms.g_object_ref) |ref_fn| {
                _ = ref_fn(req);
                const host: []const u8 = if (syms.webkit_authentication_request_get_host) |f|
                    (if (f(req)) |h| std.mem.span(h) else "")
                else
                    "";
                const realm: []const u8 = if (syms.webkit_authentication_request_get_realm) |f|
                    (if (f(req)) |r| std.mem.span(r) else "")
                else
                    "";
                const port_raw: c_uint = if (syms.webkit_authentication_request_get_port) |f| f(req) else 0;
                const port: u16 = @intCast(@min(port_raw, std.math.maxInt(u16)));
                const is_proxy = if (syms.webkit_authentication_request_is_for_proxy) |f| f(req) != 0 else false;
                cb(decodeTabId(user_data), host, realm, port, is_proxy, req);
                return 1;
            }
        }
    }
    // Decline challenge in headless mode or when no UI auth callback is wired so
    // the 401/407 response proceeds instead of stalling forever.
    if (syms.webkit_authentication_request_cancel) |cancel| {
        cancel(req);
        return 1;
    }
    return 0;
}

var loaded_userscripts: []userscripts.LoadedScript = &.{};

pub fn getLoadedUserscriptCount() usize {
    return loaded_userscripts.len;
}

pub fn loadUserscriptsFromDir(dir_path: []const u8) usize {
    if (loaded_userscripts.len > 0) {
        userscripts.deinitScripts(std.heap.c_allocator, loaded_userscripts);
        loaded_userscripts = &.{};
    }
    loaded_userscripts = userscripts.loadFromDir(std.heap.c_allocator, dir_path) catch &.{};
    if (loaded_userscripts.len > 0) {
        std.debug.print("[ZAWRA-WPE] Loaded {d} userscript(s)/userstyle(s) from {s}\n", .{ loaded_userscripts.len, dir_path });
        for (&tab_views) |*tv| {
            if (tv.in_use) {
                if (tv.web_view) |wv| injectUserscriptsIntoView(wv);
            }
        }
    }
    return loaded_userscripts.len;
}

pub fn loadUserscriptsFromProfile() usize {
    const alloc = std.heap.c_allocator;
    var path_buf: [512]u8 = undefined;
    if (zrt.env.get(alloc, "ZAWRA_PROFILE_DIR") catch null) |pdir| {
        defer alloc.free(pdir);
        if (pdir.len > 0) {
            const path = std.fmt.bufPrint(&path_buf, "{s}/userscripts", .{pdir}) catch return 0;
            return loadUserscriptsFromDir(path);
        }
    }
    if (zrt.env.get(alloc, "HOME") catch null) |home| {
        defer alloc.free(home);
        if (home.len > 0) {
            const path = std.fmt.bufPrint(&path_buf, "{s}/.zawra/userscripts", .{home}) catch return 0;
            return loadUserscriptsFromDir(path);
        }
    }
    return 0;
}

fn dupeZ(allocator: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const buf = try allocator.allocSentinel(u8, s.len, 0);
    if (s.len > 0) @memcpy(buf[0..s.len], s);
    return buf;
}

fn injectUserscriptsIntoView(wv: ?*anyopaque) void {
    if (loaded_userscripts.len == 0) return;
    const view = wv orelse return;
    const get_ucm = syms.webkit_web_view_get_user_content_manager orelse return;
    const ucm = get_ucm(view) orelse return;

    for (loaded_userscripts) |*script| {
        const src_z = dupeZ(std.heap.c_allocator, script.source) catch continue;
        defer std.heap.c_allocator.free(src_z);

        // Build null-terminated allowlist/blocklist C string arrays if patterns exist.
        var allow_ptrs: [userscripts.MAX_MATCH_PATTERNS + 1]?[*:0]const u8 = @splat(null);
        var allow_allocs: [userscripts.MAX_MATCH_PATTERNS]?[:0]u8 = @splat(null);
        defer for (allow_allocs) |maybe_s| if (maybe_s) |s| std.heap.c_allocator.free(s);
        var allow_count: usize = 0;
        for (0..script.meta.match_count) |i| {
            const pat = script.meta.match_patterns[i].slice();
            if (dupeZ(std.heap.c_allocator, pat)) |z| {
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
            if (dupeZ(std.heap.c_allocator, pat)) |z| {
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
                if (syms.webkit_user_script_new) |new_fn| {
                    if (new_fn(src_z.ptr, frames, inj_time, allow_arg, block_arg)) |us| {
                        if (syms.webkit_user_content_manager_add_script) |add_fn| add_fn(ucm, us);
                        if (syms.webkit_user_script_unref) |unref_fn| unref_fn(us);
                    }
                }
            },
            .css => {
                // WebKitUserStyleLevel: 0 = USER
                if (syms.webkit_user_style_sheet_new) |new_fn| {
                    if (new_fn(src_z.ptr, frames, 0, allow_arg, block_arg)) |css| {
                        if (syms.webkit_user_content_manager_add_style_sheet) |add_fn| add_fn(ucm, css);
                        if (syms.webkit_user_style_sheet_unref) |unref_fn| unref_fn(css);
                    }
                }
            },
        }
    }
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

fn onCreateNewView(
    view: ?*anyopaque,
    navigation_action: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) ?*anyopaque {
    _ = view;
    const nav_action = navigation_action orelse return null;
    const get_req = syms.webkit_navigation_action_get_request orelse return null;
    const get_uri = syms.webkit_uri_request_get_uri orelse return null;
    const req = get_req(nav_action) orelse return null;
    const c_uri = get_uri(req) orelse return null;
    const uri = std.mem.span(c_uri);
    if (uri.len == 0) return null;

    const tab_id = decodeTabId(user_data);
    const is_private = if (findTabView(tab_id)) |tv| tv.is_private else false;
    if (new_tab_callback) |cb| {
        cb(uri, is_private);
    }
    return null;
}

fn syncPageMetadataForTab(tab_id: u32, view_override: ?*anyopaque) void {
    const view: ?*anyopaque = if (view_override) |v| v else if (findTabView(tab_id)) |tv| tv.web_view else null;
    if (view) |v| {
        var current_uri: ?[]const u8 = null;
        if (syms.webkit_web_view_get_uri) |get_uri_fn| {
            if (get_uri_fn(v)) |u| {
                current_uri = std.mem.span(u);
            }
        }
        var current_title: ?[]const u8 = null;
        if (syms.webkit_web_view_get_title) |get_title_fn| {
            if (get_title_fn(v)) |t| {
                current_title = std.mem.span(t);
            }
        }
        if (metadata_callback) |cb| {
            cb(tab_id, current_uri, current_title);
        }
    }
}

pub fn syncPageMetadata() void {
    syncPageMetadataForTab(active_tab_id, null);
}

fn getMonotonicNs() i64 {
    return @intCast(zrt.time.monotonicNs());
}

var nav_t0_ns: i64 = 0;
var nav_started_ms: f64 = 0.0;
var nav_committed_ms: f64 = 0.0;
var nav_finished_ms: f64 = 0.0;
var nav_url_buf: [MAX_URL_LEN]u8 = undefined;
var nav_url_len: usize = 0;

/// Strip userinfo from a NUL-terminated URL/title, returning `input` untouched
/// when clean and otherwise a pointer into `buf` (fail closed on overflow:
/// returns the empty string rather than the raw credential-bearing input).
fn sanitizedCString(input: [*:0]const u8, buf: *[MAX_URL_LEN:0]u8) [*:0]const u8 {
    const s = std.mem.span(input);
    const clean = url_util.stripUrlUserinfo(s, buf[0..MAX_URL_LEN]);
    if (clean.ptr == s.ptr and clean.len == s.len)
        return input;
    if (clean.len == 0 and s.len != 0)
        return "";
    buf[clean.len] = 0;
    return buf[0..clean.len :0].ptr;
}

fn recordHistoryTimed(url: [*:0]const u8, title: [*:0]const u8) void {
    const start_ns = getMonotonicNs();
    var url_buf: [MAX_URL_LEN:0]u8 = undefined;
    var title_buf: [MAX_URL_LEN:0]u8 = undefined;
    _ = history_record_fn(sanitizedCString(url, &url_buf), sanitizedCString(title, &title_buf));
    const elapsed_ns = getMonotonicNs() - start_ns;
    const elapsed_ms = @as(f64, @floatFromInt(@max(0, elapsed_ns))) / 1_000_000.0;
    std.debug.print("[PERF-FFI] Zawra_History_Record took {d:.3} ms\n", .{elapsed_ms});
}

fn detachSurfaceBuffer(surface_ptr: ?*anyopaque) void {
    if (is_headless_mode) return;
    if (comptime builtin.os.tag == .linux) {
        wayland_bridge.detachChildSurface(surface_ptr);
    }
}

fn applyEmptyInputRegionForSurface(surface_ptr: ?*anyopaque) void {
    if (is_headless_mode) return;
    if (comptime builtin.os.tag == .linux) {
        wayland_bridge.setChildSurfacePassthroughInput(wl_compositor_handle, surface_ptr);
    }
}

fn showTabView(tv: *TabWebView) void {
    if (tv.wpe_view) |view| {
        if (syms.wpe_view_set_visible) |f| f(view, 1);
        if (syms.wpe_view_map) |f| f(view);
        if (syms.wpe_view_focus_in) |f| f(view);
    }

    if (!is_headless_mode) {
        if (tv.toplevel) |top| {
            if (syms.wpe_toplevel_wayland_set_subsurface_position) |f| {
                f(top, tv.last_x, tv.last_y);
            } else if (!builtin.is_test) {
                std.debug.print("[ZAWRA-WPE] showTabView: missing symbol wpe_toplevel_wayland_set_subsurface_position\n", .{});
            }
        }
        if (comptime builtin.os.tag == .linux) {
            wayland_bridge.showChildSurface(tv.subsurface, parent_surface_handle, tv.last_x, tv.last_y);
        }

        applyEmptyInputRegionForSurface(tv.child_surface);
    }

    // Nudge WPEViewWayland cached dimensions (w - 1 -> w) to force a fresh DMA-BUF commit
    // after unmap + null buffer detach in hideTabView(). In headless mode, apply final size directly.
    const target_w: u32 = if (tv.last_w > 0) tv.last_w else default_vp_w;
    const target_h: u32 = if (tv.last_h > 0) tv.last_h else default_vp_h;
    if (target_w > 0 and target_h > 0) {
        const max_dim: u32 = @intCast(std.math.maxInt(c_int));
        const clamped_w: u32 = @min(target_w, max_dim);
        const clamped_h: u32 = @min(target_h, max_dim);
        const final_w: c_int = @intCast(clamped_w);
        const final_h: c_int = @intCast(clamped_h);
        if (!is_headless_mode) {
            const nudge_w: c_int = if (clamped_w > 1)
                @intCast(clamped_w - 1)
            else
                @intCast(@min(clamped_w + 1, max_dim));
            if (tv.toplevel) |top| {
                if (syms.wpe_toplevel_resize) |resize_top| {
                    resize_top(top, nudge_w, final_h);
                } else if (!builtin.is_test) {
                    std.debug.print("[ZAWRA-WPE] showTabView: missing symbol wpe_toplevel_resize\n", .{});
                }
            }
            if (tv.wpe_view) |view| {
                if (syms.wpe_view_resized) |resized_view| {
                    resized_view(view, nudge_w, final_h);
                } else if (!builtin.is_test) {
                    std.debug.print("[ZAWRA-WPE] showTabView: missing symbol wpe_view_resized\n", .{});
                }
            }
        }
        if (tv.toplevel) |top| {
            if (syms.wpe_toplevel_resize) |resize_top| {
                resize_top(top, final_w, final_h);
            } else if (!builtin.is_test) {
                std.debug.print("[ZAWRA-WPE] showTabView: missing symbol wpe_toplevel_resize\n", .{});
            }
        }
        if (tv.wpe_view) |view| {
            if (syms.wpe_view_resized) |resized_view| {
                resized_view(view, final_w, final_h);
            } else if (!builtin.is_test) {
                std.debug.print("[ZAWRA-WPE] showTabView: missing symbol wpe_view_resized\n", .{});
            }
        }
    }

    tv.visible = true;
}

fn hideTabView(tv: *TabWebView) void {
    if (tv.wpe_view) |view| {
        if (syms.wpe_view_focus_out) |f| f(view);
        // Headless: keep the WPE view visible/mapped. WPEViewHeadless maps
        // itself on toplevel assignment and drives its own frame timer from
        // rendered buffers; unmapping it clears ActivityState::IsVisible,
        // which suspends painting in the WebProcess and stalls the rendering
        // updates that deliver ResizeObserver/IntersectionObserver callbacks.
        // There is no Wayland subsurface to hide headless, so the zawra-level
        // `visible` flag below is the only visibility bookkeeping needed.
        if (!is_headless_mode) {
            if (syms.wpe_view_set_visible) |f| f(view, 0);
        }
    }
    if (!is_headless_mode) {
        if (comptime builtin.os.tag == .linux) {
            wayland_bridge.hideChildSurface(tv.subsurface, parent_surface_handle);
        }
    }
    tv.visible = false;
}

const RELATED_DOM_DIAG_JS: [*:0]const u8 =
    "(function(){function snap(){var sr=document.querySelector('#secondary-inner #related');var kids=[];if(sr){for(var i=0;i<sr.children.length&&i<6;i++){var c=sr.children[i];var cr=c.getBoundingClientRect();var ccs=getComputedStyle(c);var contents=c.querySelector('#contents,#items');kids.push({tag:c.tagName.toLowerCase(),id:c.id||'',h:Math.round(cr.height),display:ccs.display,hidden:!!c.hidden,htmlLen:c.innerHTML.length,subKids:contents?contents.children.length:-1});}}var r=sr?sr.getBoundingClientRect():null;var flexy=document.querySelector('ytd-watch-flexy');return JSON.stringify({w:window.innerWidth,twoCol:flexy?flexy.hasAttribute('is-two-columns_'):false,srRect:r?{t:Math.round(r.top),l:Math.round(r.left),w:Math.round(r.width),h:Math.round(r.height)}:null,kids:kids});}if(!window.__zawraDiag3s){window.__zawraDiag3s=true;setTimeout(function(){console.log('[ZAWRA-DOM-DIAG-3S] '+snap());},3000);}return snap();})()";

fn onRelatedDomDiagReady(
    source_object: ?*anyopaque,
    result: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const finish_fn = syms.webkit_web_view_evaluate_javascript_finish orelse return;
    var gerr: ?*GError = null;
    const jsc_val = finish_fn(source_object, result, &gerr) orelse {
        if (gerr) |e| {
            const msg: []const u8 = if (e.message) |m| std.mem.span(m) else "unknown error";
            std.debug.print("[ZAWRA-DOM-DIAG] #related: eval error: {s}\n", .{msg});
            if (syms.g_error_free) |efree| efree(e);
        } else {
            std.debug.print("[ZAWRA-DOM-DIAG] #related: null result\n", .{});
        }
        return;
    };
    defer if (syms.g_object_unref) |unref_fn| unref_fn(jsc_val);

    if (gerr) |e| {
        if (syms.g_error_free) |efree| efree(e);
    }

    const to_str_fn = syms.jsc_value_to_string orelse return;
    const c_str = to_str_fn(jsc_val) orelse {
        std.debug.print("[ZAWRA-DOM-DIAG] #related: <null string>\n", .{});
        return;
    };
    defer if (syms.g_free) |free_fn| free_fn(c_str);

    const str_slice = std.mem.span(c_str);
    std.debug.print("[ZAWRA-DOM-DIAG] #related: {s}\n", .{str_slice});
}

fn onLoadChanged(
    view_ptr: ?*anyopaque,
    load_event: c_int,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const tab_id = decodeTabId(user_data);
    const tv = findTabView(tab_id);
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
            if (syms.webkit_web_view_get_uri) |get_uri_fn| {
                if (get_uri_fn(v)) |u| {
                    sieve_ffi.applySieveForUrlOnView(&syms, v, std.mem.span(u));
                }
            }
        }
    }

    if (load_event == 0 or load_event == 2 or load_event == 3) {
        const now_ns = getMonotonicNs();
        if (load_event == 0 and nav_t0_ns == 0) {
            nav_t0_ns = now_ns;
            nav_started_ms = 0.0;
            nav_committed_ms = 0.0;
            nav_finished_ms = 0.0;
        }
        const elapsed_ms: f64 = if (nav_t0_ns > 0)
            @as(f64, @floatFromInt(@max(0, now_ns - nav_t0_ns))) / 1_000_000.0
        else
            0.0;
        switch (load_event) {
            0 => nav_started_ms = elapsed_ms,
            2 => nav_committed_ms = elapsed_ms,
            3 => nav_finished_ms = elapsed_ms,
            else => {},
        }
        var current_url: []const u8 = if (nav_url_len > 0) nav_url_buf[0..nav_url_len] else "<unknown>";
        if (view) |v| {
            if (syms.webkit_web_view_get_uri) |get_uri_fn| {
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
            url_util.stripUrlUserinfo(current_url, &perf_url_buf), nav_started_ms, nav_committed_ms, nav_finished_ms,
        });
        if (load_event == 3) {
            nav_t0_ns = 0;
        }
    }

    // Zero stale-frame flash: reveal subsurface once WebKit commits/finishes the page
    if (load_event == 2 or load_event == 3) {
        if (tv) |t| {
            if (t.pending_first_commit or !t.visible) {
                t.pending_first_commit = false;
                if (tab_id == active_tab_id and active_subsurface_allowed) {
                    var is_non_internal = true;
                    if (view) |v| {
                        if (syms.webkit_web_view_get_uri) |get_uri_fn| {
                            if (get_uri_fn(v)) |u| {
                                const u_slice = std.mem.span(u);
                                if ((std.mem.startsWith(u8, u_slice, "zawra://") and !std.mem.startsWith(u8, u_slice, "zawra://pdf")) or std.mem.startsWith(u8, u_slice, "about:")) {
                                    is_non_internal = false;
                                }
                            }
                        }
                    }
                    if (is_non_internal) {
                        showTabView(t);
                    }
                }
            }
        }
        syncPageMetadataForTab(tab_id, view);
    }
    if (tab_id == active_tab_id and load_event == 3) active_tab_load_finished = true;
    const is_private_tab = if (tv) |t| t.is_private else false;
    if (load_event == 3 and !is_private_tab) {
        if (view) |v| {
            if (syms.webkit_web_view_get_uri) |get_uri_fn| {
                if (get_uri_fn(v)) |u| {
                    const u_slice = std.mem.span(u);
                    if (u_slice.len > 0 and !std.mem.startsWith(u8, u_slice, "zawra://") and !std.mem.startsWith(u8, u_slice, "about:")) {
                        var title_ptr: [*:0]const u8 = "";
                        if (syms.webkit_web_view_get_title) |get_title_fn| {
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
    if (load_event == 3 and console_debug_enabled) {
        if (view) |v| {
            var is_youtube = false;
            if (syms.webkit_web_view_get_uri) |get_uri_fn| {
                if (get_uri_fn(v)) |u| {
                    const u_slice = std.mem.span(u);
                    is_youtube = std.mem.indexOf(u8, u_slice, "youtube.com") != null;
                }
            }
            if (is_youtube) {
                if (syms.webkit_web_view_evaluate_javascript) |eval_js| {
                    eval_js(v, RELATED_DOM_DIAG_JS, -1, null, null, null, @ptrCast(&onRelatedDomDiagReady), null);
                }
            }
        }
    }
}

fn onNotifyUri(
    view_ptr: ?*anyopaque,
    _: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const tab_id = decodeTabId(user_data);
    syncPageMetadataForTab(tab_id, view_ptr);
}

fn onNotifyPageIcons(
    view_ptr: ?*anyopaque,
    _: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const tab_id = decodeTabId(user_data);
    const fallback_view = if (findTabView(tab_id)) |tv| tv.web_view else global_web_view;
    const view = view_ptr orelse fallback_view orelse return;
    const cb = favicon_callback orelse return;
    const get_icons = syms.webkit_web_view_get_page_icons orelse return;
    const list_len_fn = syms.webkit_image_list_get_length orelse return;
    const list_get_fn = syms.webkit_image_list_get orelse return;
    const list_unref_fn = syms.webkit_image_list_unref orelse return;
    const img_w_fn = syms.webkit_image_get_width orelse return;
    const img_h_fn = syms.webkit_image_get_height orelse return;
    const img_stride_fn = syms.webkit_image_get_stride orelse return;
    const img_bytes_fn = syms.webkit_image_as_bytes orelse return;
    const bytes_data_fn = syms.g_bytes_get_data orelse return;
    const bytes_unref_fn = syms.g_bytes_unref orelse return;

    var page_uri: []const u8 = "";
    if (syms.webkit_web_view_get_uri) |get_uri_fn| {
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
    downsampleBgraPremulToRgba32(raw_ptr[0..data_len], src_w, src_h, stride, &out_rgba);
    cb(tab_id, page_uri, &out_rgba);
}

fn onNotifyTitle(
    view_ptr: ?*anyopaque,
    _: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const tab_id = decodeTabId(user_data);
    syncPageMetadataForTab(tab_id, view_ptr);
    const tv = findTabView(tab_id);
    if (tv) |t| {
        if (t.is_private) return;
    }
    const view: ?*anyopaque = if (view_ptr) |v| v else if (tv) |t| t.web_view else null;
    if (view) |v| {
        if (syms.webkit_web_view_get_uri) |get_uri_fn| {
            if (get_uri_fn(v)) |u| {
                const u_slice = std.mem.span(u);
                if (u_slice.len > 0 and !std.mem.startsWith(u8, u_slice, "zawra://") and !std.mem.startsWith(u8, u_slice, "about:")) {
                    if (syms.webkit_web_view_get_title) |get_title_fn| {
                        if (get_title_fn(v)) |t| {
                            recordHistoryTimed(u, t);
                        }
                    }
                }
            }
        }
    }
}

pub fn init(
    wl_display: ?*anyopaque,
    wl_surface: ?*anyopaque,
    wl_subcompositor: ?*anyopaque,
    wl_compositor: ?*anyopaque,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
) !void {
    if (initialized) return;

    if (wpe_lib == null) {
        wpe_lib = try openWpeLibrary();
    }
    const lib = &wpe_lib.?;

    if (gobject_lib == null) gobject_lib = symbols.openFirstAvailable(&.{ "libgobject-2.0.so.0", "libgobject-2.0.so" });
    if (glib_lib == null) glib_lib = symbols.openFirstAvailable(&.{ "libglib-2.0.so.0", "libglib-2.0.so" });
    if (gio_lib == null) gio_lib = symbols.openFirstAvailable(&.{ "libgio-2.0.so.0", "libgio-2.0.so" });

    syms = .{};
    symbols.loadSymbols(WpeSymbols, lib, &syms);
    if (gobject_lib) |*gobj| symbols.fillMissingSymbols(WpeSymbols, gobj, &syms);
    if (glib_lib) |*glib| symbols.fillMissingSymbols(WpeSymbols, glib, &syms);
    if (gio_lib) |*gio| symbols.fillMissingSymbols(WpeSymbols, gio, &syms);
    portal.bindSymbols(&syms);
    pdf_scheme.bindSymbols(&syms);
    downloads.bindSymbols(&syms);
    downloads.setInlinePdfReadyCallback(&onInlinePdfReady);
    crash.bindActiveTabId(&active_tab_id);

    errdefer {
        deinit();
    }

    wl_display_handle = wl_display;
    parent_surface_handle = wl_surface;
    wl_subcompositor_handle = wl_subcompositor;
    wl_compositor_handle = wl_compositor;
    default_vp_x = x;
    default_vp_y = y;
    default_vp_w = if (width > 0) @intCast(width) else 1;
    default_vp_h = if (height > 0) @intCast(height) else 1;
    console_debug_enabled = blk: {
        const alloc = std.heap.c_allocator;
        const val = (zrt.env.getNonEmpty(alloc, "ZAWRA_CONSOLE_DEBUG") catch null) orelse break :blk false;
        defer alloc.free(val);
        break :blk !std.mem.eql(u8, val, "0");
    };

    resetWebProcessCrashState();
    is_headless_mode = (wl_display == null);

    if (is_headless_mode) {
        std.debug.print("[ZAWRA-WPE] Initializing WPEPlatform headless display ({}x{})\n", .{ default_vp_w, default_vp_h });
        const display_new_fn = syms.wpe_display_headless_new orelse return error.MissingSymbol;
        const display = display_new_fn() orelse return error.DisplayCreateFailed;
        wpe_display = display;
    } else {
        std.debug.print("[ZAWRA-WPE] Attached Wayland handles: disp={?*anyopaque}, surf={?*anyopaque}, subcomp={?*anyopaque}, comp={?*anyopaque}\n", .{ wl_display, wl_surface, wl_subcompositor, wl_compositor });

        // 1. Configure parent surface for subsurface attachment
        // Sole-reader contract: only skip ZG_PollEvents when WPEDisplayWayland actually
        // accepts our wl_display and attaches its GLib GSource to it.
        if (syms.wpe_display_wayland_set_custom_wl_display) |f| {
            f(wl_display);
            wpe_owns_custom_wl_display = true;
        } else {
            wpe_owns_custom_wl_display = false;
            std.debug.print("[ZAWRA-WPE] WARNING: wpe_display_wayland_set_custom_wl_display missing; z-graphics retains wl_display polling\n", .{});
        }
        if (syms.wpe_toplevel_wayland_set_parent_surface) |f| {
            f(wl_surface, wl_subcompositor, x, y);
        } else {
            std.debug.print("[ZAWRA-WPE] WARNING: wpe_toplevel_wayland_set_parent_surface missing; subsurface parenting unavailable\n", .{});
        }

        // 2. Initialize Wayland WPE display
        const display_new_fn = syms.wpe_display_wayland_new orelse return error.MissingSymbol;
        const display = display_new_fn() orelse return error.DisplayCreateFailed;
        wpe_display = display;
    }

    if (syms.wpe_display_connect) |connect_fn| {
        var err: ?*anyopaque = null;
        if (connect_fn(wpe_display, &err) == 0) {
            std.debug.print("[ZAWRA-WPE] wpe_display_connect failed\n", .{});
            return error.DisplayConnectFailed;
        }
    }

    // Enable prefers-color-scheme: dark for websites via WPEPlatform settings
    setDarkMode(web_dark_mode);

    // 3. WebKit 2.54 Memory Governance — Network Process (must be set before network session spawns)
    if (syms.webkit_network_session_set_memory_pressure_settings) |set_net_mem| {
        if (createMemoryPressureSettings(256, 0.5, 0.75, 1.0, 15.0)) |net_mem| {
            defer if (syms.webkit_memory_pressure_settings_free) |free_fn| free_fn(net_mem);
            set_net_mem(net_mem);
            std.debug.print("[ZAWRA-WPE] Network process memory pressure configured (limit=256MB, poll=15.0s)\n", .{});
        }
    }

    // 4. WebKit 2.54 Memory Governance — Shared WebKitWebContext (Web Processes)
    if (syms.webkit_web_context_get_type) |ctx_type_fn| {
        if (syms.g_object_new) |g_object_new_fn| {
            if (createMemoryPressureSettings(768, 0.5, 0.75, 1.0, 10.0)) |web_mem| {
                defer if (syms.webkit_memory_pressure_settings_free) |free_fn| free_fn(web_mem);
                const ctx_type = ctx_type_fn();
                if (g_object_new_fn(ctx_type, "memory-pressure-settings", web_mem, @as(?*anyopaque, null))) |ctx| {
                    web_context = ctx;
                    owns_web_context = true;
                    std.debug.print("[ZAWRA-WPE] Shared WebKitWebContext created with memory pressure (limit=768MB, poll=10.0s)\n", .{});
                }
            }
        }
    }
    if (web_context == null) {
        if (syms.webkit_web_context_get_default) |get_def_ctx| {
            web_context = get_def_ctx();
            owns_web_context = false;
        }
    }
    if (web_context) |ctx| {
        if (syms.webkit_web_context_set_cache_model) |set_cache| {
            set_cache(ctx, WEBKIT_CACHE_MODEL_DOCUMENT_BROWSER);
            std.debug.print("[ZAWRA-WPE] WebKitWebContext cache model set to DOCUMENT_BROWSER (2)\n", .{});
        }
        pdf_scheme.registerScheme(ctx);
    }

    // 5. Initialize shared NetworkSession (favicons + global download-started listener)
    // Use <profile>/{data,cache} so NetworkProcess Landlock allows CacheStorage/HSTS writes.
    var data_path_buf: [600]u8 = undefined;
    var cache_path_buf: [600]u8 = undefined;
    if (syms.webkit_network_session_new) |new_ns| {
        const data_z = profile_cache.formatProfileSubpath(&data_path_buf, "data");
        const cache_z = profile_cache.formatProfileSubpath(&cache_path_buf, "cache");
        if (data_z != null and cache_z != null) {
            profile_cache.makePath(data_z.?);
            profile_cache.makePath(cache_z.?);
            var sw_path_buf: [600]u8 = undefined;
            if (profile_cache.formatProfileSubpath(&sw_path_buf, "data/serviceworkers")) |sw_z| {
                profile_cache.makePath(sw_z);
            }
            if (new_ns(data_z.?.ptr, cache_z.?.ptr)) |ns| {
                attachNetworkSession(ns, true);
            }
        }
    }
    if (network_session == null) {
        if (syms.webkit_network_session_get_default) |get_def| {
            attachNetworkSession(get_def(), false);
        }
    }

    initialized = true;
    sieve_ffi.register_cookie_inserter_fn(&addCookieToWebKit);
    if (zrt.env.getNonEmpty(std.heap.c_allocator, "ZAWRA_IMPORT_COOKIES") catch null) |src| {
        defer std.heap.c_allocator.free(src);
        // Validate the env var against the same allowlist as the CLI flag
        // (src/bin/zawra.rs: brave or firefox), logging and continuing on
        // invalid env values rather than passing them through to FFI.
        const trimmed = std.mem.trim(u8, src, " \t\r\n");
        const valid_source = std.ascii.eqlIgnoreCase(trimmed, "brave") or std.ascii.eqlIgnoreCase(trimmed, "firefox");
        if (!valid_source) {
            std.debug.print("[ZAWRA-WPE] Error: unknown --import-cookies source '{s}' (expected brave or firefox)\n", .{trimmed});
        } else {
            var src_buf: [16:0]u8 = undefined;
            @memcpy(src_buf[0..trimmed.len], trimmed);
            src_buf[trimmed.len] = 0;
            // Negative return codes signal failure; non-negative values are
            // the number of cookies inserted.
            const import_rc = sieve_ffi.import_cookies_fn(&src_buf);
            if (import_rc < 0) {
                std.debug.print("[ZAWRA-WPE] Cookie import from '{s}' failed (code {d})\n", .{ trimmed, import_rc });
            }
        }
    }
    std.debug.print("[ZAWRA-WPE] Shared WPEPlatform & WebKitWebContext initialized successfully\n", .{});
}

fn createMemoryPressureSettings(
    memory_limit_mb: c_uint,
    conservative: f64,
    strict: f64,
    kill: f64,
    poll_interval_s: f64,
) ?*anyopaque {
    const new_fn = syms.webkit_memory_pressure_settings_new orelse return null;
    const settings = new_fn() orelse return null;
    // WebKit initializes strictThresholdFraction to 0.5 and asserts
    // conservative < strict <= kill; apply higher thresholds before lower ones.
    if (syms.webkit_memory_pressure_settings_set_memory_limit) |f| f(settings, memory_limit_mb);
    if (syms.webkit_memory_pressure_settings_set_kill_threshold) |f| f(settings, kill);
    if (syms.webkit_memory_pressure_settings_set_strict_threshold) |f| f(settings, strict);
    if (syms.webkit_memory_pressure_settings_set_conservative_threshold) |f| f(settings, conservative);
    if (syms.webkit_memory_pressure_settings_set_poll_interval) |f| f(settings, poll_interval_s);
    return settings;
}

fn attachNetworkSession(maybe_session: ?*anyopaque, owned: bool) void {
    if (network_session != null) return;
    const ns = maybe_session orelse return;
    network_session = ns;
    owns_network_session = owned;
    if (syms.webkit_website_data_manager_set_favicons_enabled) |set_fav| {
        if (syms.webkit_network_session_get_website_data_manager) |get_wdm| {
            if (get_wdm(ns)) |wdm| {
                set_fav(wdm, 1);
            }
        }
    }
    if (syms.webkit_network_session_get_cookie_manager) |get_cm| {
        if (syms.webkit_cookie_manager_set_persistent_storage) |set_storage| {
            if (get_cm(ns)) |cm| {
                var cookies_buf: [600]u8 = undefined;
                if (profile_cache.formatProfileSubpath(&cookies_buf, "cookies.txt")) |cookies_z| {
                    var profile_buf: [512]u8 = undefined;
                    profile_cache.makePath(profile_cache.resolveProfileDir(&profile_buf));
                    set_storage(cm, cookies_z.ptr, 0);
                }
            }
        }
    }
    if (syms.g_signal_connect_data) |connect_sig| {
        download_started_handler_id = connect_sig(ns, "download-started", @ptrCast(&downloads.onDownloadStarted), null, null, 0);
    }
}

fn getOrCreateEphemeralSession() ?*anyopaque {
    if (ephemeral_network_session) |ns| return ns;
    const new_ephemeral = syms.webkit_network_session_new_ephemeral orelse return null;
    if (syms.webkit_network_session_set_memory_pressure_settings) |set_net_mem| {
        if (createMemoryPressureSettings(256, 0.5, 0.75, 1.0, 15.0)) |net_mem| {
            defer if (syms.webkit_memory_pressure_settings_free) |free_fn| free_fn(net_mem);
            set_net_mem(net_mem);
        }
    }
    const ns = new_ephemeral() orelse return null;
    if (syms.webkit_website_data_manager_set_favicons_enabled) |set_fav| {
        if (syms.webkit_network_session_get_website_data_manager) |get_wdm| {
            if (get_wdm(ns)) |wdm| {
                set_fav(wdm, 1);
            }
        }
    }
    ephemeral_network_session = ns;
    std.debug.print("[ZAWRA-WPE] Created lazy ephemeral WebKitNetworkSession (256MB memory pressure)\n", .{});
    return ns;
}

pub fn createTabView(tab_id: u32, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) !void {
    return createTabViewEx(tab_id, false, vp_x, vp_y, vp_w, vp_h);
}

pub fn createTabViewEx(tab_id: u32, is_private: bool, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) !void {
    if (!initialized) return error.NotInitialized;
    if (tab_id == 0) return error.InvalidTabId;
    if (findTabView(tab_id) != null) return;

    var slot: ?*TabWebView = null;
    for (&tab_views) |*tv| {
        if (!tv.in_use) {
            slot = tv;
            break;
        }
    }
    const tv = slot orelse return error.TabPoolFull;

    const display = wpe_display orelse return error.NotInitialized;
    const view_type_fn = syms.webkit_web_view_get_type orelse return error.MissingSymbol;
    const g_object_new_fn = syms.g_object_new orelse return error.MissingSymbol;

    if (!is_headless_mode) {
        if (syms.wpe_toplevel_wayland_set_parent_surface) |set_parent| {
            set_parent(parent_surface_handle, wl_subcompositor_handle, vp_x, vp_y);
        }
    }

    const view_type = view_type_fn();
    const target_session: ?*anyopaque = if (is_private) getOrCreateEphemeralSession() else network_session;
    const created_view = if (target_session) |ns| blk: {
        if (web_context) |ctx| {
            break :blk g_object_new_fn(
                view_type,
                "display",
                display,
                @as([*:0]const u8, "web-context"),
                ctx,
                @as([*:0]const u8, "network-session"),
                ns,
                @as(?*anyopaque, null),
            );
        } else {
            break :blk g_object_new_fn(
                view_type,
                "display",
                display,
                @as([*:0]const u8, "network-session"),
                ns,
                @as(?*anyopaque, null),
            );
        }
    } else if (web_context) |ctx|
        g_object_new_fn(view_type, "display", display, @as([*:0]const u8, "web-context"), ctx, @as(?*anyopaque, null))
    else
        g_object_new_fn(view_type, "display", display, @as(?*anyopaque, null));
    const wv = created_view orelse return error.WebViewCreateFailed;

    if (syms.webkit_web_view_get_settings) |get_settings_fn| {
        if (get_settings_fn(wv)) |settings| {
            if (syms.webkit_settings_set_user_agent) |set_ua_fn| {
                set_ua_fn(settings, "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15");
            }
            if (syms.webkit_settings_set_enable_developer_extras) |set_dev_extras_fn| {
                set_dev_extras_fn(settings, 1);
            }
            if (console_debug_enabled) {
                if (syms.webkit_settings_set_enable_write_console_messages_to_stdout) |set_console_fn| {
                    set_console_fn(settings, 1);
                }
            }
            if (syms.webkit_settings_get_all_features) |get_all_features_fn| {
                if (syms.webkit_feature_list_find) |find_feature_fn| {
                    if (syms.webkit_settings_set_feature_enabled) |set_feature_enabled_fn| {
                        if (get_all_features_fn()) |features| {
                            defer if (syms.webkit_feature_list_unref) |unref_fn| unref_fn(features);
                            const runtime_features = [_][*:0]const u8{
                                "StorageAPI",
                                "StorageAPIEstimate",
                                "FileSystem",
                                "FileSystemHandleSerialization",
                                "FileSystemWritableStream",
                                "AccessHandle",
                                "ServiceWorkers",
                            };
                            for (runtime_features) |feature_id| {
                                if (find_feature_fn(features, feature_id)) |feat| {
                                    set_feature_enabled_fn(settings, feat, 1);
                                } else {
                                    std.debug.print("[ZAWRA-WPE] Runtime WebKitFeature not found: {s}\n", .{std.mem.span(feature_id)});
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    var sig_ids: [16]c_ulong = @splat(0);
    if (syms.g_signal_connect_data) |connect_sig| {
        const ud: ?*anyopaque = @ptrFromInt(@as(usize, tab_id));
        sig_ids[0] = connect_sig(wv, "web-process-terminated", @ptrCast(&crash.onWebProcessTerminated), ud, null, 0);
        sig_ids[1] = connect_sig(wv, "load-failed", @ptrCast(&onLoadFailed), ud, null, 0);
        sig_ids[2] = connect_sig(wv, "load-changed", @ptrCast(&onLoadChanged), ud, null, 0);
        sig_ids[3] = connect_sig(wv, "notify::uri", @ptrCast(&onNotifyUri), ud, null, 0);
        sig_ids[4] = connect_sig(wv, "notify::title", @ptrCast(&onNotifyTitle), ud, null, 0);
        sig_ids[5] = connect_sig(wv, "notify::page-icons", @ptrCast(&onNotifyPageIcons), ud, null, 0);
        sig_ids[6] = connect_sig(wv, "create", @ptrCast(&onCreateNewView), ud, null, 0);
        sig_ids[7] = connect_sig(wv, "run-file-chooser", @ptrCast(&portal.onRunFileChooser), ud, null, 0);
        sig_ids[8] = connect_sig(wv, "decide-policy", @ptrCast(&onDecidePolicy), ud, null, 0);
        sig_ids[9] = connect_sig(wv, "authenticate", @ptrCast(&onAuthenticate), ud, null, 0);
        sig_ids[10] = connect_sig(wv, "mouse-target-changed", @ptrCast(&onMouseTargetChanged), ud, null, 0);
        sig_ids[11] = connect_sig(wv, "context-menu", @ptrCast(&onContextMenu), ud, null, 0);
        sig_ids[12] = connect_sig(wv, "permission-request", @ptrCast(&onPermissionRequest), ud, null, 0);
        sig_ids[13] = connect_sig(wv, "load-failed-with-tls-errors", @ptrCast(&onLoadFailedWithTlsErrors), ud, null, 0);
        sig_ids[14] = connect_sig(wv, "enter-fullscreen", @ptrCast(&onEnterFullscreen), ud, null, 0);
        sig_ids[15] = connect_sig(wv, "leave-fullscreen", @ptrCast(&onLeaveFullscreen), ud, null, 0);
    }
    injectUserscriptsIntoView(wv);

    if (!is_private and network_session == null) {
        if (syms.webkit_web_view_get_network_session) |get_ns| {
            attachNetworkSession(get_ns(wv), false);
        }
    }

    var tab_wpe_view: ?*anyopaque = null;
    var tab_toplevel: ?*anyopaque = null;
    var tab_subsurface: ?*anyopaque = null;
    var tab_child_surface: ?*anyopaque = null;

    if (syms.webkit_web_view_get_wpe_view) |f| {
        tab_wpe_view = f(wv);
    }
    if (syms.wpe_view_get_toplevel) |f| {
        if (tab_wpe_view) |v| tab_toplevel = f(v);
    }
    if (!is_headless_mode) {
        if (syms.wpe_toplevel_wayland_get_wl_subsurface) |f| {
            if (tab_toplevel) |top| tab_subsurface = f(top);
        }
        if (syms.wpe_toplevel_wayland_get_wl_surface) |f| {
            if (tab_toplevel) |top| tab_child_surface = f(top);
        }
    }

    const safe_w: u32 = if (vp_w > 0) vp_w else 1;
    const safe_h: u32 = if (vp_h > 0) vp_h else 1;

    if (tab_toplevel) |top| {
        if (!is_headless_mode) {
            if (syms.wpe_toplevel_wayland_set_subsurface_position) |f| {
                f(top, vp_x, vp_y);
            } else if (!builtin.is_test) {
                std.debug.print("[ZAWRA-WPE] createTabWebView: missing symbol wpe_toplevel_wayland_set_subsurface_position\n", .{});
            }
        }
        if (syms.wpe_toplevel_resize) |f| {
            f(top, @intCast(@min(safe_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(safe_h, @as(u32, std.math.maxInt(c_int)))));
        } else if (!builtin.is_test) {
            std.debug.print("[ZAWRA-WPE] createTabWebView: missing symbol wpe_toplevel_resize\n", .{});
        }
    }
    if (is_headless_mode) {
        if (tab_wpe_view) |v| {
            if (syms.wpe_view_resized) |resized_view| {
                resized_view(v, @intCast(@min(safe_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(safe_h, @as(u32, std.math.maxInt(c_int)))));
            } else if (!builtin.is_test) {
                std.debug.print("[ZAWRA-WPE] createTabWebView: missing symbol wpe_view_resized\n", .{});
            }
        }
    } else {
        if (comptime builtin.os.tag == .linux) {
            wayland_bridge.setChildSurfaceDesync(tab_subsurface);
        }
        applyEmptyInputRegionForSurface(tab_child_surface);
    }

    // Keep newly created tab view detached & hidden until explicitly activated.
    // Headless: never hide the WPE view (see hideTabView) — WPEViewHeadless
    // stays mapped from toplevel assignment so the page keeps
    // ActivityState::IsVisible and rendering updates keep flowing.
    if (!is_headless_mode) {
        if (tab_wpe_view) |v| {
            if (syms.wpe_view_set_visible) |f| f(v, 0);
        }
    }
    detachSurfaceBuffer(tab_child_surface);

    tv.* = TabWebView{
        .in_use = true,
        .tab_id = tab_id,
        .is_private = is_private,
        .web_view = wv,
        .wpe_view = tab_wpe_view,
        .toplevel = tab_toplevel,
        .child_surface = tab_child_surface,
        .subsurface = tab_subsurface,
        .signal_handler_ids = sig_ids,
        .visible = false,
        .pending_first_commit = false,
        .has_loaded = false,
        .last_w = safe_w,
        .last_h = safe_h,
        .last_x = vp_x,
        .last_y = vp_y,
    };

    if (active_tab_id == tab_id) {
        global_web_view = wv;
    }

    std.debug.print("[ZAWRA-WPE] Created TabWebView tab_id={d} ({}, {}, {}x{})\n", .{ tab_id, vp_x, vp_y, safe_w, safe_h });
}

fn destroyTabViewSlot(tv: *TabWebView) void {
    if (!tv.in_use) return;
    const closed_id = tv.tab_id;

    // 1. Disconnect all WebKitWebView signals first so no callbacks fire during teardown
    if (syms.g_signal_handler_disconnect) |disconnect_sig| {
        if (tv.web_view) |wv| {
            for (&tv.signal_handler_ids) |*id| {
                if (id.* != 0) {
                    disconnect_sig(wv, id.*);
                    id.* = 0;
                }
            }
        }
    }

    // 2. Unfocus/unmap WPEView only if currently visible (avoid double-unmap), then detach buffer
    if (tv.visible) {
        if (tv.wpe_view) |v| {
            if (syms.wpe_view_focus_out) |f| f(v);
            if (syms.wpe_view_unmap) |f| f(v);
            if (syms.wpe_view_set_visible) |f| f(v, 0);
        }
        tv.visible = false;
    }
    detachSurfaceBuffer(tv.child_surface);

    // 3. Unref WebKitWebView — WPEToplevelWayland owns wl_subsurface and child wl_surface
    // and destroys them in strict LIFO order (wl_subsurface then wl_surface) on dispose.
    if (syms.g_object_unref) |unref_fn| {
        if (tv.web_view) |wv| {
            unref_fn(wv);
        }
    }

    tv.* = .{};
    if (active_tab_id == closed_id) {
        active_tab_id = 0;
        global_web_view = null;
    }
    std.debug.print("[ZAWRA-WPE] Destroyed TabWebView tab_id={d}\n", .{closed_id});
}

pub fn destroyTabView(tab_id: u32) void {
    if (findTabView(tab_id)) |tv| {
        destroyTabViewSlot(tv);
    }
}

pub fn setActiveTab(tab_id: u32, show_subsurface: bool, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) void {
    crash.bindActiveTabId(&active_tab_id);
    if (vp_w > 0 and vp_h > 0) {
        default_vp_x = vp_x;
        default_vp_y = vp_y;
        default_vp_w = vp_w;
        default_vp_h = vp_h;
    }
    active_subsurface_allowed = show_subsurface;

    if (!initialized) {
        active_tab_id = tab_id;
        return;
    }

    for (&tab_views) |*other_tv| {
        if (other_tv.in_use and other_tv.tab_id != tab_id and (other_tv.visible or other_tv.tab_id == active_tab_id)) {
            hideTabView(other_tv);
        }
    }

    active_tab_id = tab_id;
    var maybe_tv = findTabView(tab_id);
    if (maybe_tv == null and tab_id != 0 and show_subsurface) {
        createTabView(tab_id, default_vp_x, default_vp_y, default_vp_w, default_vp_h) catch |err| {
            std.debug.print("[ZAWRA-WPE] Lazy createTabView({d}) failed: {}\n", .{ tab_id, err });
        };
        maybe_tv = findTabView(tab_id);
    }

    if (maybe_tv) |tv| {
        global_web_view = tv.web_view;
        const target_w: u32 = if (vp_w > 0) vp_w else default_vp_w;
        const target_h: u32 = if (vp_h > 0) vp_h else default_vp_h;
        if (tv.toplevel) |top| {
            if (tv.last_x != vp_x or tv.last_y != vp_y) {
                if (!is_headless_mode) {
                    if (syms.wpe_toplevel_wayland_set_subsurface_position) |f| {
                        f(top, vp_x, vp_y);
                    } else if (!builtin.is_test) {
                        std.debug.print("[ZAWRA-WPE] setActiveTab: missing symbol wpe_toplevel_wayland_set_subsurface_position\n", .{});
                    }
                }
                tv.last_x = vp_x;
                tv.last_y = vp_y;
            }
            if (tv.last_w != target_w or tv.last_h != target_h) {
                if (syms.wpe_toplevel_resize) |f| {
                    f(top, @intCast(@min(target_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(target_h, @as(u32, std.math.maxInt(c_int)))));
                } else if (!builtin.is_test) {
                    std.debug.print("[ZAWRA-WPE] setActiveTab: missing symbol wpe_toplevel_resize\n", .{});
                }
                if (is_headless_mode) {
                    if (tv.wpe_view) |v| {
                        if (syms.wpe_view_resized) |resized_view| {
                            resized_view(v, @intCast(@min(target_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(target_h, @as(u32, std.math.maxInt(c_int)))));
                        } else if (!builtin.is_test) {
                            std.debug.print("[ZAWRA-WPE] setActiveTab: missing symbol wpe_view_resized\n", .{});
                        }
                    }
                } else {
                    applyEmptyInputRegionForSurface(tv.child_surface);
                }
                tv.last_w = target_w;
                tv.last_h = target_h;
            }
        } else if (is_headless_mode) {
            tv.last_x = vp_x;
            tv.last_y = vp_y;
            if (tv.last_w != target_w or tv.last_h != target_h) {
                if (tv.wpe_view) |v| {
                    if (syms.wpe_view_resized) |resized_view| {
                        resized_view(v, @intCast(@min(target_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(target_h, @as(u32, std.math.maxInt(c_int)))));
                    } else if (!builtin.is_test) {
                        std.debug.print("[ZAWRA-WPE] setActiveTab: missing symbol wpe_view_resized\n", .{});
                    }
                }
                tv.last_w = target_w;
                tv.last_h = target_h;
            }
        }
        if (show_subsurface and !tv.pending_first_commit) {
            showTabView(tv);
        } else {
            hideTabView(tv);
        }
    } else {
        global_web_view = null;
    }
}

fn addCookieToWebKit(
    name: [*:0]const u8,
    value: [*:0]const u8,
    domain: [*:0]const u8,
    path: [*:0]const u8,
    max_age: i64,
    is_secure: c_int,
    is_http_only: c_int,
) callconv(.c) void {
    const get_cm = syms.webkit_network_session_get_cookie_manager orelse return;
    const add_cookie = syms.webkit_cookie_manager_add_cookie orelse return;
    const cookie_new = syms.webkit_cookie_new orelse return;
    const cookie_free = syms.webkit_cookie_free orelse return;

    const session = network_session orelse blk: {
        const get_session = syms.webkit_network_session_get_default orelse return;
        break :blk get_session() orelse return;
    };
    const manager = get_cm(session) orelse return;
    const cookie = cookie_new(name, value, domain, path, max_age) orelse return;
    if (syms.webkit_cookie_set_secure) |set_sec| set_sec(cookie, is_secure);
    if (syms.webkit_cookie_set_http_only) |set_http| set_http(cookie, is_http_only);
    add_cookie(manager, cookie, null, null, null);
    cookie_free(cookie);
}

pub fn deinit() void {
    if (loaded_userscripts.len > 0) {
        userscripts.deinitScripts(std.heap.c_allocator, loaded_userscripts);
        loaded_userscripts = &.{};
    }
    var has_any_tab = false;
    for (&tab_views) |*tv| {
        if (tv.in_use) {
            has_any_tab = true;
            break;
        }
    }
    if (!initialized and !has_any_tab and wpe_display == null and web_context == null and network_session == null and ephemeral_network_session == null) {
        wl_display_handle = null;
        wl_compositor_handle = null;
        wl_subcompositor_handle = null;
        parent_surface_handle = null;
        owns_web_context = false;
        owns_network_session = false;
        download_started_handler_id = 0;
        is_headless_mode = false;
        console_debug_enabled = false;
        resetWebProcessCrashState();
        crash.bindActiveTabId(null);
        portal.bindSymbols(null);
        downloads.bindSymbols(null);
        syms = .{};
        return;
    }

    // 1. Disconnect global download listener on shared network_session
    if (syms.g_signal_handler_disconnect) |disconnect_sig| {
        if (network_session) |ns| {
            if (download_started_handler_id != 0) {
                disconnect_sig(ns, download_started_handler_id);
                download_started_handler_id = 0;
            }
        }
    }

    // 2. Destroy every remaining TabWebView in reverse order (LIFO) before tearing down shared context/display
    var idx: usize = tab_views.len;
    while (idx > 0) {
        idx -= 1;
        if (tab_views[idx].in_use) {
            destroyTabViewSlot(&tab_views[idx]);
        }
    }

    // 3. Unref shared WebKitNetworkSession/WebKitWebContext (if owned) and WPEDisplayWayland while wl_display is still alive
    if (syms.g_object_unref) |unref_fn| {
        if (ephemeral_network_session) |ens| {
            unref_fn(ens);
        }
        if (owns_network_session) {
            if (network_session) |ns| {
                unref_fn(ns);
            }
        }
        if (owns_web_context) {
            if (web_context) |ctx| {
                unref_fn(ctx);
            }
        }
        if (wpe_display) |disp| {
            unref_fn(disp);
        }
    }

    var i: usize = 0;
    while (i < 16) : (i += 1) {
        if (gMainContextIteration(null, 0) == 0) break;
    }

    global_web_view = null;
    active_tab_id = 0;
    active_subsurface_allowed = false;
    wl_display_handle = null;
    wl_compositor_handle = null;
    wl_subcompositor_handle = null;
    parent_surface_handle = null;
    wpe_display = null;
    web_context = null;
    owns_web_context = false;
    network_session = null;
    owns_network_session = false;
    ephemeral_network_session = null;
    download_started_handler_id = 0;
    wpe_owns_custom_wl_display = false;
    initialized = false;
    is_headless_mode = false;
    console_debug_enabled = false;
    resetWebProcessCrashState();
    crash.bindActiveTabId(null);
    portal.bindSymbols(null);
    downloads.setInlinePdfReadyCallback(null);
    downloads.bindSymbols(null);
    pdf_scheme.deinit();
    pdf_scheme.bindSymbols(null);
    syms = .{};
}

pub fn ownsCustomWaylandDisplay() bool {
    return wpe_owns_custom_wl_display;
}

pub fn pumpEvents() void {
    const start_ns = getMonotonicNs();
    const max_budget_ns: i64 = 5_000_000;
    var budget: usize = 0;
    while (gMainContextIteration(null, 0) != 0) {
        budget += 1;
        if (budget >= 256) break;
        if (getMonotonicNs() - start_ns >= max_budget_ns) break;
    }
    portal.drainCompleted();
    checkSupervisorStatus();
}

pub fn pumpEventsSingle() c_int {
    portal.drainCompleted();
    return gMainContextIteration(null, 0);
}

pub fn detachSubsurfaceBuffer() void {
    if (is_headless_mode) return;
    if (findActiveTabView()) |tv| {
        detachSurfaceBuffer(tv.child_surface);
    }
}

/// Queries Zawra Sieve for per-page scriptlets (`document_start`, top-frame) and
/// cosmetic element-hiding CSS, replacing any previously registered entries on the
/// active `WebKitUserContentManager`.
pub fn applySieveForUrl(url: []const u8) void {
    const tv = findActiveTabView() orelse return;
    const view = tv.web_view orelse return;
    sieve_ffi.applySieveForUrlOnView(&syms, view, url);
}

fn ensureActiveTabView() ?*TabWebView {
    if (!initialized) return null;
    if (findActiveTabView()) |tv| return tv;
    const tid: u32 = if (active_tab_id != 0) active_tab_id else 1;
    active_tab_id = tid;
    createTabView(tid, default_vp_x, default_vp_y, default_vp_w, default_vp_h) catch |err| {
        std.debug.print("[ZAWRA-WPE] Lazy ensureActiveTabView({d}) failed: {}\n", .{ tid, err });
        return null;
    };
    return findTabView(tid);
}

pub fn loadUrl(url: []const u8) void {
    if ((std.mem.startsWith(u8, url, "zawra://") and !std.mem.startsWith(u8, url, "zawra://pdf")) or std.mem.startsWith(u8, url, "about:")) {
        return;
    }
    active_tab_load_finished = false;
    const tv = ensureActiveTabView() orelse return;
    const view = tv.web_view orelse return;
    const load_fn = syms.webkit_web_view_load_uri orelse return;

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
        detachSurfaceBuffer(tv.child_surface);
    }
    tv.has_loaded = true;

    sieve_ffi.applySieveForUrlOnView(&syms, view, effective_url);

    nav_t0_ns = getMonotonicNs();
    nav_started_ms = 0.0;
    nav_committed_ms = 0.0;
    nav_finished_ms = 0.0;
    @memcpy(nav_url_buf[0..effective_url.len], effective_url);
    nav_url_len = effective_url.len;

    var load_url_buf: [MAX_URL_LEN]u8 = undefined;
    std.debug.print("[ZAWRA-WPE] Tab {d} loading URL: {s}\n", .{ tv.tab_id, url_util.stripUrlUserinfo(buf[0..effective_url.len], &load_url_buf) });
    load_fn(view, &buf);
}

pub var test_reload_count: u32 = 0;
pub var test_reload_bypass_count: u32 = 0;
pub var test_back_count: u32 = 0;
pub var test_forward_count: u32 = 0;

fn activeWebViewPtr() ?*anyopaque {
    if (findActiveTabView()) |tv| {
        if (tv.web_view) |wv| return wv;
    }
    return global_web_view;
}

pub fn reload() void {
    test_reload_count += 1;
    const view = activeWebViewPtr() orelse return;
    if (syms.webkit_web_view_reload) |f| {
        std.debug.print("[ZAWRA-WPE] Reloading page\n", .{});
        f(view);
    }
}

pub fn reloadBypassCache() void {
    test_reload_bypass_count += 1;
    const view = activeWebViewPtr() orelse return;
    if (syms.webkit_web_view_reload_bypass_cache) |f| {
        std.debug.print("[ZAWRA-WPE] Reloading page (bypass cache)\n", .{});
        f(view);
    }
}

pub fn goBack() void {
    test_back_count += 1;
    const view = activeWebViewPtr() orelse return;
    if (syms.webkit_web_view_go_back) |f| {
        std.debug.print("[ZAWRA-WPE] Going back\n", .{});
        f(view);
    }
}

pub fn goForward() void {
    test_forward_count += 1;
    const view = activeWebViewPtr() orelse return;
    if (syms.webkit_web_view_go_forward) |f| {
        std.debug.print("[ZAWRA-WPE] Going forward\n", .{});
        f(view);
    }
}

pub fn canGoBack() bool {
    const view = activeWebViewPtr() orelse return false;
    if (syms.webkit_web_view_can_go_back) |f| {
        return f(view) != 0;
    }
    return false;
}

pub fn canGoForward() bool {
    const view = activeWebViewPtr() orelse return false;
    if (syms.webkit_web_view_can_go_forward) |f| {
        return f(view) != 0;
    }
    return false;
}

pub var web_dark_mode: bool = true;
pub var test_dark_mode_calls: u32 = 0;

pub fn setDarkMode(enabled: bool) void {
    web_dark_mode = enabled;
    test_dark_mode_calls += 1;
    const display = wpe_display orelse return;
    const get_wpe_settings = syms.wpe_display_get_settings orelse return;
    const wpe_settings = get_wpe_settings(display) orelse return;
    const set_bool = syms.wpe_settings_set_boolean orelse return;
    var dark_err: ?*anyopaque = null;
    _ = set_bool(wpe_settings, "/wpe-platform/dark-mode", if (enabled) 1 else 0, 1, &dark_err);
}

pub const ZOOM_STEP: f64 = 0.1;
pub const ZOOM_MIN: f64 = 0.5;
pub const ZOOM_MAX: f64 = 3.0;

pub var test_zoom_level: f64 = 1.0;
pub var test_zoom_in_count: u32 = 0;
pub var test_zoom_out_count: u32 = 0;
pub var test_zoom_reset_count: u32 = 0;

pub var test_download_uri_count: u32 = 0;
pub var test_last_download_uri_buf: [1024]u8 = @splat(0);
pub var test_last_download_uri_len: usize = 0;
pub var test_copy_selection_count: u32 = 0;
pub var test_clipboard_copy_count: u32 = 0;
pub var test_last_clipboard_buf: [1024]u8 = @splat(0);
pub var test_last_clipboard_len: usize = 0;
pub var test_inspector_open_count: u32 = 0;

pub fn getTestLastDownloadUri() []const u8 {
    return test_last_download_uri_buf[0..test_last_download_uri_len];
}

pub fn getTestLastClipboard() []const u8 {
    return test_last_clipboard_buf[0..test_last_clipboard_len];
}

fn hasControlBytes(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) return true;
    }
    return false;
}

pub fn downloadUri(uri: []const u8) bool {
    if (uri.len == 0 or hasControlBytes(uri)) return false;
    test_download_uri_count += 1;
    const n = @min(uri.len, test_last_download_uri_buf.len);
    @memcpy(test_last_download_uri_buf[0..n], uri[0..n]);
    test_last_download_uri_len = n;

    const view = activeWebViewPtr() orelse return builtin.is_test;
    const dl_fn = syms.webkit_web_view_download_uri orelse return false;
    const uri_z = dupeZ(std.heap.c_allocator, uri) catch return false;
    defer std.heap.c_allocator.free(uri_z);
    if (dl_fn(view, uri_z.ptr)) |dl| {
        unrefGObject(dl);
        return true;
    }
    return false;
}

pub fn copySelection() void {
    test_copy_selection_count += 1;
    const view = activeWebViewPtr() orelse return;
    if (syms.webkit_web_view_execute_editing_command) |exec_fn| {
        exec_fn(view, "Copy");
    }
}

pub fn copyTextToClipboard(text: []const u8) bool {
    if (text.len == 0) return false;
    test_clipboard_copy_count += 1;
    const n = @min(text.len, test_last_clipboard_buf.len);
    @memcpy(test_last_clipboard_buf[0..n], text[0..n]);
    test_last_clipboard_len = n;

    if (builtin.is_test) return true;

    zrt.clipboard.writeText(text) catch |err| {
        std.debug.print("[ZAWRA-WPE] copyTextToClipboard failed ({d} bytes): {s}\n", .{ text.len, @errorName(err) });
        return false;
    };
    return true;
}

pub fn openInspector() void {
    test_inspector_open_count += 1;
    const view = activeWebViewPtr() orelse return;
    const get_insp = syms.webkit_web_view_get_inspector orelse return;
    const show_insp = syms.webkit_web_inspector_show orelse return;
    if (get_insp(view)) |insp| {
        show_insp(insp);
    }
}

pub fn getZoomLevel() f64 {
    if (activeWebViewPtr()) |view| {
        if (syms.webkit_web_view_get_zoom_level) |get_fn| {
            return get_fn(view);
        }
    }
    return test_zoom_level;
}

pub fn setZoomLevel(level: f64) void {
    const clamped = @max(ZOOM_MIN, @min(ZOOM_MAX, level));
    test_zoom_level = clamped;
    const view = activeWebViewPtr() orelse return;
    if (syms.webkit_web_view_set_zoom_level) |set_fn| {
        set_fn(view, clamped);
    }
}

pub fn zoomIn() void {
    test_zoom_in_count += 1;
    const current = getZoomLevel();
    const next = @round((current + ZOOM_STEP) * 10.0) / 10.0;
    setZoomLevel(next);
}

pub fn zoomOut() void {
    test_zoom_out_count += 1;
    const current = getZoomLevel();
    const next = @round((current - ZOOM_STEP) * 10.0) / 10.0;
    setZoomLevel(next);
}

pub fn zoomReset() void {
    test_zoom_reset_count += 1;
    setZoomLevel(1.0);
}

const WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE: u32 = 1 << 0;
const WEBKIT_FIND_OPTIONS_WRAP_AROUND: u32 = 1 << 4;

pub var active_tab_load_finished: bool = false;
pub var test_find_search_count: u32 = 0;
pub var test_find_next_count: u32 = 0;
pub var test_find_prev_count: u32 = 0;
pub var test_find_finish_count: u32 = 0;
var last_connected_fc: ?*anyopaque = null;

fn onFindFoundText(_: ?*anyopaque, match_count: c_uint, _: ?*anyopaque) callconv(.c) void {
    std.debug.print("[ZAWRA-FIND] found match_count={d}\n", .{match_count});
}

fn onFindFailed(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    std.debug.print("[ZAWRA-FIND] failed\n", .{});
}

fn onFindCounted(_: ?*anyopaque, match_count: c_uint, _: ?*anyopaque) callconv(.c) void {
    std.debug.print("[ZAWRA-FIND] counted match_count={d}\n", .{match_count});
}

fn ensureFindSignals(fc: *anyopaque) void {
    if (last_connected_fc == @as(?*anyopaque, fc)) return;
    const connect_sig = syms.g_signal_connect_data orelse return;
    _ = connect_sig(fc, "found-text", @ptrCast(&onFindFoundText), null, null, 0);
    _ = connect_sig(fc, "failed-to-find-text", @ptrCast(&onFindFailed), null, null, 0);
    _ = connect_sig(fc, "counted-matches", @ptrCast(&onFindCounted), null, null, 0);
    last_connected_fc = fc;
}

pub fn isActiveTabLoaded() bool {
    return active_tab_load_finished;
}

pub fn findText(query: []const u8) void {
    test_find_search_count += 1;
    const view = activeWebViewPtr() orelse return;
    const get_fc = syms.webkit_web_view_get_find_controller orelse return;
    const fc = get_fc(view) orelse return;
    ensureFindSignals(fc);
    if (query.len == 0) {
        if (syms.webkit_find_controller_search_finish) |finish_fn| {
            finish_fn(fc);
        }
        return;
    }
    const search_fn = syms.webkit_find_controller_search orelse return;
    var buf: [129:0]u8 = undefined;
    const copy_len = @min(query.len, 128);
    @memcpy(buf[0..copy_len], query[0..copy_len]);
    buf[copy_len] = 0;
    const flags = WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE | WEBKIT_FIND_OPTIONS_WRAP_AROUND;
    if (syms.webkit_find_controller_count_matches) |count_fn| {
        count_fn(fc, &buf, flags, 1000);
    }
    search_fn(fc, &buf, flags, 1000);
}

pub fn findNext() void {
    test_find_next_count += 1;
    const view = activeWebViewPtr() orelse return;
    const get_fc = syms.webkit_web_view_get_find_controller orelse return;
    const fc = get_fc(view) orelse return;
    if (syms.webkit_find_controller_search_next) |next_fn| {
        next_fn(fc);
    }
}

pub fn findPrev() void {
    test_find_prev_count += 1;
    const view = activeWebViewPtr() orelse return;
    const get_fc = syms.webkit_web_view_get_find_controller orelse return;
    const fc = get_fc(view) orelse return;
    if (syms.webkit_find_controller_search_previous) |prev_fn| {
        prev_fn(fc);
    }
}

pub fn findFinish() void {
    test_find_finish_count += 1;
    const view = activeWebViewPtr() orelse return;
    const get_fc = syms.webkit_web_view_get_find_controller orelse return;
    const fc = get_fc(view) orelse return;
    if (syms.webkit_find_controller_search_finish) |finish_fn| {
        finish_fn(fc);
    }
}

pub const sieveGetBlockedCount = sieve_ffi.sieveGetBlockedCount;
pub const sieveGetTotalRequests = sieve_ffi.sieveGetTotalRequests;

pub fn resize(width: u32, height: u32) void {
    const safe_w: u32 = if (width > 0) width else 1;
    const safe_h: u32 = if (height > 0) height else 1;
    default_vp_w = safe_w;
    default_vp_h = safe_h;
    const tv = findActiveTabView() orelse return;
    if (tv.toplevel) |top| {
        if (syms.wpe_toplevel_resize) |f| {
            f(top, @intCast(@min(safe_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(safe_h, @as(u32, std.math.maxInt(c_int)))));
        } else if (!builtin.is_test) {
            std.debug.print("[ZAWRA-WPE] resize: missing symbol wpe_toplevel_resize\n", .{});
        }
    }
    if (tv.wpe_view) |v| {
        if (syms.wpe_view_resized) |resized_view| {
            resized_view(v, @intCast(@min(safe_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(safe_h, @as(u32, std.math.maxInt(c_int)))));
        } else if (!builtin.is_test) {
            std.debug.print("[ZAWRA-WPE] resize: missing symbol wpe_view_resized\n", .{});
        }
    }
    tv.last_w = safe_w;
    tv.last_h = safe_h;
    applyEmptyInputRegionForSurface(tv.child_surface);
}

pub fn setFocus(focused: bool) void {
    const tv = findActiveTabView() orelse return;
    const view = tv.wpe_view orelse return;
    if (focused) {
        if (syms.wpe_view_focus_in) |f| f(view);
    } else {
        if (syms.wpe_view_focus_out) |f| f(view);
    }
}

pub fn setSubsurfacePosition(x: i32, y: i32) void {
    default_vp_x = x;
    default_vp_y = y;
    const tv = findActiveTabView() orelse return;
    tv.last_x = x;
    tv.last_y = y;
    if (is_headless_mode) return;
    const top = tv.toplevel orelse return;
    if (syms.wpe_toplevel_wayland_set_subsurface_position) |f| {
        f(top, x, y);
    } else if (!builtin.is_test) {
        std.debug.print("[ZAWRA-WPE] setSubsurfacePosition: missing symbol wpe_toplevel_wayland_set_subsurface_position\n", .{});
    }
}

pub fn setSubsurfaceVisible(visible: bool) void {
    active_subsurface_allowed = visible;
    const tv = findActiveTabView() orelse return;
    if (visible) {
        if (tv.pending_first_commit) return;
        showTabView(tv);
    } else {
        tv.pending_first_commit = false;
        hideTabView(tv);
    }
}

pub fn sendPointer(event_type: u32, local_x: f64, local_y: f64, button: u32, state: u32) void {
    const tv = findActiveTabView() orelse return;
    const view = tv.wpe_view orelse return;
    const event_fn = syms.wpe_view_event orelse return;
    const unref_fn = syms.wpe_event_unref orelse return;

    const ev: ?*anyopaque = switch (event_type) {
        0 => if (syms.wpe_event_pointer_move_new) |f|
            f(3, view, 0, 0, 0, local_x, local_y, 0.0, 0.0)
        else
            null,
        1 => if (syms.wpe_event_pointer_button_new) |f|
            f(1, view, 0, 0, 0, if (button == 0) 1 else button, local_x, local_y, 1)
        else
            null,
        2 => if (syms.wpe_event_pointer_button_new) |f|
            f(2, view, 0, 0, 0, if (button == 0) 1 else button, local_x, local_y, 0)
        else
            null,
        3 => if (syms.wpe_event_scroll_new) |f| blk: {
            // `button` carries wl_pointer axis (0 = vertical, 1 = horizontal);
            // `state` carries wl_fixed_t (24.8 signed fixed point). WPE negates Wayland axis deltas.
            const fixed_val: i32 = @bitCast(state);
            const delta: f64 = -@as(f64, @floatFromInt(fixed_val)) / 256.0;
            const delta_x: f64 = if (button == 1) delta else 0.0;
            const delta_y: f64 = if (button == 0) delta else 0.0;
            break :blk f(view, 0, 0, 0, delta_x, delta_y, 1, 0, local_x, local_y);
        } else null,
        else => null,
    };

    if (ev) |e| {
        event_fn(view, e);
        unref_fn(e);
    }
}

pub fn sendScroll(local_x: f64, local_y: f64, delta_x: f64, delta_y: f64, source: u32, time_ms: u32, is_stop: bool) void {
    const tv = findActiveTabView() orelse return;
    const view = tv.wpe_view orelse return;
    const event_fn = syms.wpe_view_event orelse return;
    const unref_fn = syms.wpe_event_unref orelse return;
    const scroll_new_fn = syms.wpe_event_scroll_new orelse return;

    // `precise_deltas = 1` for Wayland wl_fixed_t pixel deltas; `is_stop = 1` triggers
    // WebKit kinetic/momentum coasting when `source == WPE_INPUT_SOURCE_TOUCHPAD` (4).
    const ev = scroll_new_fn(
        view,
        source,
        time_ms,
        0,
        delta_x,
        delta_y,
        1,
        if (is_stop) 1 else 0,
        local_x,
        local_y,
    ) orelse return;
    event_fn(view, ev);
    unref_fn(ev);
}

pub fn sendKey(key: u32, state: u32, modifiers: u32) void {
    sendKeyboard(key, state, modifiers);
}

pub fn sendKeyboard(key: u32, state: u32, modifiers: u32) void {
    const tv = findActiveTabView() orelse return;
    const view = tv.wpe_view orelse return;
    const event_fn = syms.wpe_view_event orelse return;
    const unref_fn = syms.wpe_event_unref orelse return;
    const key_new = syms.wpe_event_keyboard_new orelse return;

    const ev_type: u32 = if (state == 1) 7 else 8;
    const shift = (modifiers & (1 << 0)) != 0;
    const alt = (modifiers & (1 << 1)) != 0;
    const ctrl = (modifiers & (1 << 2)) != 0;

    var wpe_modifiers: u32 = 0;
    if (ctrl) wpe_modifiers |= (1 << 0); // WPE_MODIFIER_KEYBOARD_CONTROL
    if (shift) wpe_modifiers |= (1 << 1); // WPE_MODIFIER_KEYBOARD_SHIFT
    if (alt) wpe_modifiers |= (1 << 2); // WPE_MODIFIER_KEYBOARD_ALT

    const hardware_keycode: u32 = key + 8;
    const keysym: u32 = evdevToKeysym(key, shift);

    const ev = key_new(ev_type, view, 2, 0, wpe_modifiers, hardware_keycode, keysym);
    if (ev) |e| {
        event_fn(view, e);
        unref_fn(e);
    }
}

test {
    _ = @import("wpe/symbols.zig");
    _ = @import("wpe/portal.zig");
    _ = @import("wpe/keymap.zig");
    _ = @import("wpe/favicon.zig");
    _ = @import("wpe/profile_cache.zig");
    _ = @import("wpe/downloads.zig");
    _ = @import("wpe/sieve_ffi.zig");
    _ = @import("wpe/crash.zig");
}

test {
    _ = pdf_scheme;
}
