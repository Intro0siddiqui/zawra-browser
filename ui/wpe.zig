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
const wayland = @cImport({
    @cInclude("wayland-client.h");
});
const symbols = @import("wpe/symbols.zig");
const portal = @import("wpe/portal.zig");
const url_util = @import("url_util.zig");

// Keep in sync with MAX_URL_LEN in state.zig (shared URL capacity).
const MAX_URL_LEN: usize = 16384;

const WpeSymbols = symbols.WpeSymbols;
pub const GError = symbols.GError;
pub const sanitizeDbusUniqueName = portal.sanitizeDbusUniqueName;
pub const percentDecodeFileUri = portal.percentDecodeFileUri;

fn gMainContextIteration(context: ?*anyopaque, may_block: c_int) c_int {
    if (builtin.is_test) return 0;
    if (syms.g_main_context_iteration) |f| {
        return f(context, may_block);
    }
    return 0;
}

extern "c" fn Zawra_History_Record(url: [*:0]const u8, title: [*:0]const u8) callconv(.c) i32;

const WebKitCookieInserterFn = *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, i64, c_int, c_int) callconv(.c) void;
extern "c" fn Zawra_Register_WebKit_Cookie_Inserter(cb: ?WebKitCookieInserterFn) callconv(.c) void;
extern "c" fn Zawra_Import_Cookies(source: [*:0]const u8) callconv(.c) c_int;

fn mock_Zawra_History_Record(_: [*:0]const u8, _: [*:0]const u8) callconv(.c) i32 {
    return 0;
}

fn mock_Zawra_Register_WebKit_Cookie_Inserter(_: ?WebKitCookieInserterFn) callconv(.c) void {}
fn mock_Zawra_Import_Cookies(_: [*:0]const u8) callconv(.c) c_int {
    return 0;
}

extern "c" fn Zawra_Sieve_GetCosmeticCss(url: [*:0]const u8) callconv(.c) ?[*:0]u8;
extern "c" fn Zawra_Sieve_GetInjectedScript(url: [*:0]const u8) callconv(.c) ?[*:0]u8;
extern "c" fn Zawra_Sieve_FreeString(ptr: ?[*:0]u8) callconv(.c) void;
extern "c" fn Zawra_Sieve_GetBlockedCount() callconv(.c) u64;
extern "c" fn Zawra_Sieve_GetTotalRequests() callconv(.c) u64;
extern "c" fn Zawra_Sieve_IsDomainEnabled(domain: [*:0]const u8) callconv(.c) c_int;
extern "c" fn Zawra_Sieve_SetDomainEnabled(domain: [*:0]const u8, enabled: c_int) callconv(.c) c_int;

pub var mock_sieve_blocked_count: u64 = 0;
pub var mock_sieve_total_requests: u64 = 0;
var mock_sieve_disabled_domain_buf: [256]u8 = [_]u8{0} ** 256;
var mock_sieve_disabled_domain_len: usize = 0;

pub fn resetMockSieveState() void {
    mock_sieve_blocked_count = 0;
    mock_sieve_total_requests = 0;
    mock_sieve_disabled_domain_len = 0;
}

fn mock_Zawra_Sieve_GetCosmeticCss(_: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    return null;
}

fn mock_Zawra_Sieve_GetInjectedScript(_: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    return null;
}

fn mock_Zawra_Sieve_FreeString(_: ?[*:0]u8) callconv(.c) void {}

fn mock_Zawra_Sieve_GetBlockedCount() callconv(.c) u64 {
    return mock_sieve_blocked_count;
}

fn mock_Zawra_Sieve_GetTotalRequests() callconv(.c) u64 {
    return mock_sieve_total_requests;
}

fn mock_Zawra_Sieve_IsDomainEnabled(domain: [*:0]const u8) callconv(.c) c_int {
    const slice = std.mem.span(domain);
    if (slice.len == 0 or mock_sieve_disabled_domain_len == 0) return 1;
    if (std.mem.eql(u8, slice, mock_sieve_disabled_domain_buf[0..mock_sieve_disabled_domain_len])) {
        return 0;
    }
    return 1;
}

fn mock_Zawra_Sieve_SetDomainEnabled(domain: [*:0]const u8, enabled: c_int) callconv(.c) c_int {
    const slice = std.mem.span(domain);
    if (slice.len == 0) return 0;
    if (enabled == 0) {
        const copy_len = @min(slice.len, mock_sieve_disabled_domain_buf.len);
        @memcpy(mock_sieve_disabled_domain_buf[0..copy_len], slice[0..copy_len]);
        mock_sieve_disabled_domain_len = copy_len;
    } else if (std.mem.eql(u8, slice, mock_sieve_disabled_domain_buf[0..mock_sieve_disabled_domain_len])) {
        mock_sieve_disabled_domain_len = 0;
    }
    return 1;
}

const history_record_fn = if (builtin.is_test) mock_Zawra_History_Record else Zawra_History_Record;
const register_cookie_inserter_fn = if (builtin.is_test) mock_Zawra_Register_WebKit_Cookie_Inserter else Zawra_Register_WebKit_Cookie_Inserter;
const import_cookies_fn = if (builtin.is_test) mock_Zawra_Import_Cookies else Zawra_Import_Cookies;
const sieve_get_cosmetic_css_fn = if (builtin.is_test) mock_Zawra_Sieve_GetCosmeticCss else Zawra_Sieve_GetCosmeticCss;
const sieve_get_injected_script_fn = if (builtin.is_test) mock_Zawra_Sieve_GetInjectedScript else Zawra_Sieve_GetInjectedScript;
const sieve_free_string_fn = if (builtin.is_test) mock_Zawra_Sieve_FreeString else Zawra_Sieve_FreeString;
const sieve_get_blocked_count_fn = if (builtin.is_test) mock_Zawra_Sieve_GetBlockedCount else Zawra_Sieve_GetBlockedCount;
const sieve_get_total_requests_fn = if (builtin.is_test) mock_Zawra_Sieve_GetTotalRequests else Zawra_Sieve_GetTotalRequests;
const sieve_is_domain_enabled_fn = if (builtin.is_test) mock_Zawra_Sieve_IsDomainEnabled else Zawra_Sieve_IsDomainEnabled;
const sieve_set_domain_enabled_fn = if (builtin.is_test) mock_Zawra_Sieve_SetDomainEnabled else Zawra_Sieve_SetDomainEnabled;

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
    signal_handler_ids: [10]c_ulong = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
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

var tab_views: [MAX_TAB_VIEWS]TabWebView = [_]TabWebView{.{}} ** MAX_TAB_VIEWS;
var active_tab_id: u32 = 0;
var active_subsurface_allowed: bool = false;

// Shared process-wide Wayland + WPE + WebKit handles
var wl_display_handle: ?*anyopaque = null;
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
var web_process_crashed: bool = false;
var web_process_crash_count: u32 = 0;
var last_web_process_termination_reason: ?c_int = null;
var last_supervisor_signal: ?i32 = null;
var last_supervisor_exit_code: ?i32 = null;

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

pub fn hasWebProcessCrashed() bool {
    return web_process_crashed;
}

pub fn getWebProcessCrashCount() u32 {
    return web_process_crash_count;
}

pub fn getLastWebProcessTerminationReason() ?c_int {
    return last_web_process_termination_reason;
}

pub fn getLastSupervisorSignal() ?i32 {
    return last_supervisor_signal;
}

pub fn getLastSupervisorExitCode() ?i32 {
    return last_supervisor_exit_code;
}

pub fn resetWebProcessCrashState() void {
    web_process_crashed = false;
    web_process_crash_count = 0;
    last_web_process_termination_reason = null;
    last_supervisor_signal = null;
    last_supervisor_exit_code = null;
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

fn appendCrashLog(process_name: []const u8, reason: []const u8) void {
    const alloc = std.heap.c_allocator;
    const base_dir = zrt.dirs.profileDir(alloc, "zawra") catch null;
    defer if (base_dir) |d| alloc.free(d);

    var log_path_buf: [512]u8 = undefined;
    const log_path: []const u8 = if (base_dir) |d| blk: {
        zrt.fs.createDirAll(d) catch {};
        break :blk std.fmt.bufPrint(&log_path_buf, "{s}/crash.log", .{d}) catch return;
    } else formatTmpFallback(&log_path_buf, "zawra-crash.log", "/tmp/zawra-crash.log");

    var line_buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "[CRASH] Process: {s} | Reason: {s}\n", .{
        process_name, reason,
    }) catch return;

    zrt.fs.appendFile(log_path, line) catch {};
}

fn onWebProcessTerminated(
    _: ?*anyopaque,
    reason: c_int,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const tab_id = decodeTabId(user_data);
    // WebKit 2.54 WebKitWebProcessTerminationReason:
    // 0 = WEBKIT_WEB_PROCESS_CRASHED
    // 1 = WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT
    // 2 = WEBKIT_WEB_PROCESS_TERMINATED_BY_API
    if (reason == 2) {
        std.debug.print("[ZAWRA-WPE] Web process terminated for tab {d}: WEBKIT_WEB_PROCESS_TERMINATED_BY_API (2).\n", .{tab_id});
        return;
    }

    web_process_crashed = true;
    web_process_crash_count +|= 1;
    last_web_process_termination_reason = reason;

    const reason_str: []const u8 = switch (reason) {
        0 => "WEBKIT_WEB_PROCESS_CRASHED (Abnormal signal, abort, or GPF)",
        1 => "WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT (OOM)",
        else => "UNKNOWN_TERMINATION_REASON",
    };

    std.debug.print(
        "\n" ++
        "╔═════════════════════════════════════════════════════════════════════╗\n" ++
        "║ [ZAWRA-CRASH] WebKit Child Process Terminated!                      ║\n" ++
        "║   Process : WPEWebProcess (tab_id={d:<32})║\n" ++
        "║   Reason  : {s:<48}║\n" ++
        "║   Code    : {d:<48}║\n" ++
        "║   LogFile : ~/.zawra/crash.log                                      ║\n" ++
        "╚═════════════════════════════════════════════════════════════════════╝\n",
        .{ tab_id, reason_str, reason },
    );

    appendCrashLog("WPEWebProcess", reason_str);
}

const ExitPacket = extern struct {
    pid: u32,
    status: u32,
};

extern "c" fn hajr_get_supervisor_status_fd(process_type: u32) callconv(.c) c_int;

fn mock_hajr_get_supervisor_status_fd(_: u32) callconv(.c) c_int {
    return -1;
}

const getSupervisorStatusFd = if (builtin.is_test) mock_hajr_get_supervisor_status_fd else hajr_get_supervisor_status_fd;

pub fn checkSupervisorStatus() void {
    const fd = getSupervisorStatusFd(0); // 0 = web process
    if (fd < 0) return;

    var packet: ExitPacket = undefined;
    const poll_res = zrt.process.pollReadPipe(@as(i64, fd), std.mem.asBytes(&packet), 0) catch return;
    if (poll_res.state == .ready and poll_res.bytes_read == @sizeOf(ExitPacket)) {
        const exit_st = zrt.types.ExitStatus.decodePosixWaitStatus(@bitCast(packet.status));
        switch (exit_st.kind) {
            .signaled => {
                const sig = exit_st.code;
                web_process_crashed = true;
                web_process_crash_count +|= 1;
                last_supervisor_signal = sig;
                const sig_name: []const u8 = switch (sig) {
                    31 => "SIGSYS (Seccomp policy denial)",
                    11 => "SIGSEGV (Segmentation fault)",
                    6 => "SIGABRT (Abort / Assertion failure)",
                    9 => "SIGKILL (Killed)",
                    else => "SIGNAL",
                };
                std.debug.print(
                    "\n" ++
                    "╔═════════════════════════════════════════════════════════════════════╗\n" ++
                    "║ [HAJR-SUPERVISOR] WebKit Child Process Terminated by Signal!        ║\n" ++
                    "║   Process : WPEWebProcess (PID {d:<39})║\n" ++
                    "║   Signal  : {d:<4} ({s:<42})║\n" ++
                    "║   LogFile : ~/.zawra/crash.log                                      ║\n" ++
                    "╚═════════════════════════════════════════════════════════════════════╝\n",
                    .{ packet.pid, sig, sig_name },
                );
                var reason_buf: [128]u8 = undefined;
                const reason = std.fmt.bufPrint(&reason_buf, "Terminated by signal {d} ({s})", .{ sig, sig_name }) catch "Signal termination";
                appendCrashLog("WPEWebProcess", reason);
            },
            .exited => {
                const code = exit_st.code;
                if (code != 0) {
                    web_process_crashed = true;
                    web_process_crash_count +|= 1;
                    last_supervisor_exit_code = code;
                    std.debug.print("[HAJR-SUPERVISOR] WPEWebProcess exited with error code {d}\n", .{code});
                    var reason_buf: [128]u8 = undefined;
                    const reason = std.fmt.bufPrint(&reason_buf, "Exited with code {d}", .{code}) catch "Non-zero exit";
                    appendCrashLog("WPEWebProcess", reason);
                }
            },
            .unknown => {},
        }
    }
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
const WEBKIT_POLICY_DECISION_TYPE_RESPONSE: c_int = 2;

fn lookupHttpHeader(headers: ?*anyopaque, name: [*:0]const u8) ?[*:0]const u8 {
    const lookup = syms.g_hash_table_lookup orelse return null;
    const value = lookup(headers, @ptrCast(name)) orelse return null;
    return @ptrCast(value);
}

fn onDecidePolicy(
    _: ?*anyopaque,
    decision: ?*anyopaque,
    decision_type: c_int,
    _: ?*anyopaque,
) callconv(.c) c_int {
    const dec = decision orelse return 0;
    if (decision_type != WEBKIT_POLICY_DECISION_TYPE_RESPONSE) return 0;

    // A Content-Disposition: attachment response corresponds to a download.
    // Return FALSE otherwise so WebKit's default handler decides (use,
    // ignore, or download for attachments it detects itself).
    const get_response = syms.webkit_response_policy_decision_get_response orelse return 0;
    const response = get_response(dec) orelse return 0;
    const get_headers = syms.webkit_uri_response_get_http_headers orelse return 0;
    const headers = get_headers(response) orelse return 0;
    const disposition = lookupHttpHeader(headers, "Content-Disposition") orelse
        lookupHttpHeader(headers, "content-disposition") orelse return 0;

    const raw = std.mem.span(disposition);
    const end = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
    const value = std.mem.trim(u8, raw[0..end], " \t");
    if (!std.ascii.eqlIgnoreCase(value, "attachment")) return 0;

    if (syms.webkit_policy_decision_download) |download| {
        download(dec);
        return 1;
    }
    return 0;
}

fn onAuthenticate(
    _: ?*anyopaque,
    request: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) c_int {
    const req = request orelse return 0;
    // The shell has no credential prompt (headless or not). Decline the
    // challenge so the 401/407 response proceeds to the page instead of
    // leaving the network request stalled forever waiting for a decision.
    if (syms.webkit_authentication_request_cancel) |cancel| {
        cancel(req);
        return 1;
    }
    return 0;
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

pub const DownloadCallback = *const fn (event: DownloadEvent) void;
var download_callback: ?DownloadCallback = null;

pub fn setDownloadCallback(cb: ?DownloadCallback) void {
    download_callback = cb;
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

pub fn sanitizeFilename(suggested: []const u8, out_buf: []u8) []const u8 {
    if (out_buf.len == 0) return "";
    // Take only the trailing path component after '/' or '\'
    var base = suggested;
    if (std.mem.lastIndexOfAny(u8, base, "/\\")) |sep_idx| {
        base = base[sep_idx + 1 ..];
    }
    base = std.mem.trim(u8, base, " \t\r\n");

    var out_len: usize = 0;
    var i: usize = 0;
    while (i < base.len and out_len < out_buf.len) {
        if (i + 1 < base.len and base[i] == '.' and base[i + 1] == '.') {
            i += 2;
            continue;
        }
        const ch = base[i];
        i += 1;
        if (ch == '/' or ch == '\\' or ch == 0 or ch < 0x20) continue;
        out_buf[out_len] = ch;
        out_len += 1;
    }

    const cleaned = std.mem.trim(u8, out_buf[0..out_len], " .");
    if (cleaned.len == 0) {
        const fallback = "download";
        const copy_len = @min(fallback.len, out_buf.len);
        @memcpy(out_buf[0..copy_len], fallback[0..copy_len]);
        return out_buf[0..copy_len];
    }
    if (cleaned.ptr != out_buf.ptr) {
        std.mem.copyForwards(u8, out_buf[0..cleaned.len], cleaned);
    }
    return out_buf[0..cleaned.len];
}

fn getDownloadUri(download: ?*anyopaque) []const u8 {
    const dl = download orelse return "";
    const get_req = syms.webkit_download_get_request orelse return "";
    const get_uri = syms.webkit_uri_request_get_uri orelse return "";
    const req = get_req(dl) orelse return "";
    if (get_uri(req)) |u| {
        return std.mem.span(u);
    }
    return "";
}

fn formatDownloadDestination(buf: []u8, dir: []const u8, name: []const u8, attempt: usize) ![:0]u8 {
    if (attempt == 0)
        return std.fmt.bufPrintZ(buf, "{s}/{s}", .{ dir, name });
    // Insert the dedup suffix before the extension: same.txt -> "same (1).txt"
    // (a leading dot is a hidden-file prefix, not an extension).
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
        if (dot > 0 and dot + 1 < name.len)
            return std.fmt.bufPrintZ(buf, "{s}/{s} ({d}){s}", .{ dir, name[0..dot], attempt, name[dot..] });
    }
    return std.fmt.bufPrintZ(buf, "{s}/{s} ({d})", .{ dir, name, attempt });
}

fn onDownloadDecideDestination(
    download: ?*anyopaque,
    suggested_filename: ?[*:0]const u8,
    _: ?*anyopaque,
) callconv(.c) c_int {
    const dl = download orelse return 0;
    const raw_name = if (suggested_filename) |sf| std.mem.span(sf) else "";

    var safe_name_buf: [256]u8 = undefined;
    const safe_name = sanitizeFilename(raw_name, &safe_name_buf);

    const alloc = std.heap.c_allocator;
    const dl_dir = zrt.dirs.downloadsDir(alloc) catch null;
    defer if (dl_dir) |d| alloc.free(d);
    const tmp_dir = if (dl_dir == null) zrt.dirs.tempDir(alloc) catch null else null;
    defer if (tmp_dir) |t| alloc.free(t);
    const downloads_dir = dl_dir orelse tmp_dir orelse "/tmp";
    zrt.fs.createDirAll(downloads_dir) catch {};
    var dir_buf: [512]u8 = undefined;
    const downloads_dir_z = std.fmt.bufPrintZ(&dir_buf, "{s}", .{downloads_dir}) catch return 0;

    var dest_buf: [1024]u8 = undefined;
    var attempt: usize = 0;
    while (attempt < 1000) : (attempt += 1) {
        const dest_z = formatDownloadDestination(&dest_buf, downloads_dir_z, safe_name, attempt) catch return 0;

        // Never clobber an existing file: insert " (1)", " (2)", ... before the extension.
        if (zrt.fs.statPath(dest_z)) |_| {
            continue;
        } else |_| {}

        if (syms.webkit_download_set_destination) |set_dest| {
            set_dest(dl, dest_z.ptr);
        }

        if (download_callback) |cb| {
            const filename = if (std.mem.lastIndexOfScalar(u8, dest_z, '/')) |slash| dest_z[slash + 1 ..] else dest_z;
            cb(DownloadEvent{
                .id = @intFromPtr(dl),
                .kind = .destination_decided,
                .url = getDownloadUri(dl),
                .filename = filename,
                .dest_path = dest_z,
                .received_bytes = if (syms.webkit_download_get_received_data_length) |f| f(dl) else 0,
                .progress = if (syms.webkit_download_get_estimated_progress) |f| f(dl) else 0.0,
            });
        }
        return 1;
    }
    return 0;
}

fn onDownloadReceivedData(
    download: ?*anyopaque,
    _: u64,
    _: ?*anyopaque,
) callconv(.c) void {
    const dl = download orelse return;
    if (download_callback) |cb| {
        cb(DownloadEvent{
            .id = @intFromPtr(dl),
            .kind = .progress,
            .url = getDownloadUri(dl),
            .filename = "",
            .dest_path = "",
            .received_bytes = if (syms.webkit_download_get_received_data_length) |f| f(dl) else 0,
            .progress = if (syms.webkit_download_get_estimated_progress) |f| f(dl) else 0.0,
        });
    }
}

fn onDownloadFinished(
    download: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const dl = download orelse return;
    if (download_callback) |cb| {
        cb(DownloadEvent{
            .id = @intFromPtr(dl),
            .kind = .finished,
            .url = getDownloadUri(dl),
            .filename = "",
            .dest_path = "",
            .received_bytes = if (syms.webkit_download_get_received_data_length) |f| f(dl) else 0,
            .progress = 1.0,
        });
    }
}

fn onDownloadFailed(
    download: ?*anyopaque,
    gerror: ?*const GError,
    _: ?*anyopaque,
) callconv(.c) void {
    const dl = download orelse return;
    const err_msg = if (gerror) |ge| if (ge.message) |m| std.mem.span(m) else "Unknown error" else "Unknown error";
    std.debug.print("[ZAWRA-DOWNLOAD] Download failed: {s}\n", .{err_msg});
    if (download_callback) |cb| {
        cb(DownloadEvent{
            .id = @intFromPtr(dl),
            .kind = .failed,
            .url = getDownloadUri(dl),
            .filename = "",
            .dest_path = "",
            .received_bytes = if (syms.webkit_download_get_received_data_length) |f| f(dl) else 0,
            .progress = if (syms.webkit_download_get_estimated_progress) |f| f(dl) else 0.0,
        });
    }
}

fn onDownloadStarted(
    _: ?*anyopaque,
    download: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const dl = download orelse return;
    if (syms.g_signal_connect_data) |connect_sig| {
        _ = connect_sig(dl, "decide-destination", @ptrCast(&onDownloadDecideDestination), null, null, 0);
        _ = connect_sig(dl, "received-data", @ptrCast(&onDownloadReceivedData), null, null, 0);
        _ = connect_sig(dl, "finished", @ptrCast(&onDownloadFinished), null, null, 0);
        _ = connect_sig(dl, "failed", @ptrCast(&onDownloadFailed), null, null, 0);
    }
    if (download_callback) |cb| {
        cb(DownloadEvent{
            .id = @intFromPtr(dl),
            .kind = .started,
            .url = getDownloadUri(dl),
            .filename = "",
            .dest_path = "",
            .received_bytes = 0,
            .progress = 0.0,
        });
    }
}

pub fn downsampleBgraPremulToRgba32(
    src: []const u8,
    src_w: usize,
    src_h: usize,
    stride: usize,
    out_rgba: *[32 * 32 * 4]u8,
) void {
    if (src_w == 0 or src_h == 0 or stride < src_w * 4) return;
    var dy: usize = 0;
    while (dy < 32) : (dy += 1) {
        const y0 = (dy * src_h) / 32;
        const y1 = @min(src_h, @max(y0 + 1, ((dy + 1) * src_h) / 32));
        var dx: usize = 0;
        while (dx < 32) : (dx += 1) {
            const x0 = (dx * src_w) / 32;
            const x1 = @min(src_w, @max(x0 + 1, ((dx + 1) * src_w) / 32));

            var sum_b: u32 = 0;
            var sum_g: u32 = 0;
            var sum_r: u32 = 0;
            var sum_a: u32 = 0;
            var count: u32 = 0;

            var y = y0;
            while (y < y1) : (y += 1) {
                const row_off = y * stride;
                var x = x0;
                while (x < x1) : (x += 1) {
                    const off = row_off + x * 4;
                    if (off + 3 < src.len) {
                        sum_b += src[off + 0];
                        sum_g += src[off + 1];
                        sum_r += src[off + 2];
                        sum_a += src[off + 3];
                        count += 1;
                    }
                }
            }

            const dst_off = (dy * 32 + dx) * 4;
            if (count == 0) {
                out_rgba[dst_off + 0] = 0;
                out_rgba[dst_off + 1] = 0;
                out_rgba[dst_off + 2] = 0;
                out_rgba[dst_off + 3] = 0;
                continue;
            }

            const a = sum_a / count;
            if (a == 0) {
                out_rgba[dst_off + 0] = 0;
                out_rgba[dst_off + 1] = 0;
                out_rgba[dst_off + 2] = 0;
                out_rgba[dst_off + 3] = 0;
            } else {
                const avg_r = sum_r / count;
                const avg_g = sum_g / count;
                const avg_b = sum_b / count;
                const r = @min(@as(u32, 255), (avg_r * 255 + a / 2) / a);
                const g = @min(@as(u32, 255), (avg_g * 255 + a / 2) / a);
                const b = @min(@as(u32, 255), (avg_b * 255 + a / 2) / a);
                out_rgba[dst_off + 0] = @intCast(r);
                out_rgba[dst_off + 1] = @intCast(g);
                out_rgba[dst_off + 2] = @intCast(b);
                out_rgba[dst_off + 3] = @intCast(@min(@as(u32, 255), a));
            }
        }
    }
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
    if (surface_ptr) |cs| {
        const wl_surf: *wayland.wl_surface = @ptrCast(@alignCast(cs));
        wayland.wl_surface_attach(wl_surf, null, 0, 0);
        wayland.wl_surface_commit(wl_surf);
    }
}

fn applyEmptyInputRegionForSurface(surface_ptr: ?*anyopaque) void {
    if (is_headless_mode) return;
    const comp_ptr = wl_compositor_handle orelse return;
    const cs_ptr = surface_ptr orelse return;
    const wl_comp: *wayland.wl_compositor = @ptrCast(@alignCast(comp_ptr));
    const wl_surf: *wayland.wl_surface = @ptrCast(@alignCast(cs_ptr));
    const empty_region = wayland.wl_compositor_create_region(wl_comp) orelse return;
    wayland.wl_surface_set_input_region(wl_surf, empty_region);
    wayland.wl_surface_commit(wl_surf);
    wayland.wl_region_destroy(empty_region);
}

fn showTabView(tv: *TabWebView) void {
    if (tv.wpe_view) |view| {
        if (syms.wpe_view_set_visible) |f| f(view, 1);
        if (syms.wpe_view_map) |f| f(view);
        if (syms.wpe_view_focus_in) |f| f(view);
    }

    if (!is_headless_mode) {
        if (tv.toplevel) |top| {
            if (syms.wpe_toplevel_wayland_set_subsurface_position) |f| f(top, tv.last_x, tv.last_y);
        }
        if (tv.subsurface) |sub| {
            const wl_sub: *wayland.wl_subsurface = @ptrCast(@alignCast(sub));
            wayland.wl_subsurface_set_desync(wl_sub);
            wayland.wl_subsurface_set_position(wl_sub, tv.last_x, tv.last_y);
            if (parent_surface_handle) |ps| {
                const wl_parent: *wayland.wl_surface = @ptrCast(@alignCast(ps));
                wayland.wl_subsurface_place_above(wl_sub, wl_parent);
            }
        }
        if (parent_surface_handle) |ps| {
            const wl_parent: *wayland.wl_surface = @ptrCast(@alignCast(ps));
            wayland.wl_surface_commit(wl_parent);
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
                if (syms.wpe_toplevel_resize) |resize_top| resize_top(top, nudge_w, final_h);
            }
            if (tv.wpe_view) |view| {
                if (syms.wpe_view_resized) |resized_view| resized_view(view, nudge_w, final_h);
            }
        }
        if (tv.toplevel) |top| {
            if (syms.wpe_toplevel_resize) |resize_top| resize_top(top, final_w, final_h);
        }
        if (tv.wpe_view) |view| {
            if (syms.wpe_view_resized) |resized_view| resized_view(view, final_w, final_h);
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
        if (tv.subsurface) |sub| {
            if (parent_surface_handle) |ps| {
                const wl_sub: *wayland.wl_subsurface = @ptrCast(@alignCast(sub));
                const wl_parent: *wayland.wl_surface = @ptrCast(@alignCast(ps));
                wayland.wl_subsurface_place_below(wl_sub, wl_parent);
                wayland.wl_surface_commit(wl_parent);
            }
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
                    applySieveForUrlOnView(v, std.mem.span(u));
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
                                if (std.mem.startsWith(u8, u_slice, "zawra://") or std.mem.startsWith(u8, u_slice, "about:")) {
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

    var out_rgba: [32 * 32 * 4]u8 = [_]u8{0} ** (32 * 32 * 4);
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
        // Sole-reader contract: once WPEDisplayWayland connects to wl_display, its GLib GSource
        // becomes the sole reader/dispatcher on wl_display; callers must not call ZG_PollEvents.
        if (syms.wpe_display_wayland_set_custom_wl_display) |f| f(wl_display);
        if (syms.wpe_toplevel_wayland_set_parent_surface) |f| f(wl_surface, wl_subcompositor, x, y);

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
    }

    // 5. Initialize shared NetworkSession (favicons + global download-started listener)
    // Use <profile>/{data,cache} so NetworkProcess Landlock allows CacheStorage/HSTS writes.
    var data_path_buf: [600]u8 = undefined;
    var cache_path_buf: [600]u8 = undefined;
    if (syms.webkit_network_session_new) |new_ns| {
        const data_z = formatProfileSubpath(&data_path_buf, "data");
        const cache_z = formatProfileSubpath(&cache_path_buf, "cache");
        if (data_z != null and cache_z != null) {
            makePath(data_z.?);
            makePath(cache_z.?);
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
    register_cookie_inserter_fn(&addCookieToWebKit);
    if (zrt.env.getNonEmpty(std.heap.c_allocator, "ZAWRA_IMPORT_COOKIES") catch null) |src| {
        defer std.heap.c_allocator.free(src);
        // Match the CLI flag's validation (src/bin/zawra.rs): only brave or
        // firefox are valid sources. Anything else is an error here instead
        // of being passed through to the FFI layer and lost.
        const trimmed = std.mem.trim(u8, src, " \t\r\n");
        const valid_source = std.ascii.eqlIgnoreCase(trimmed, "brave") or std.ascii.eqlIgnoreCase(trimmed, "firefox");
        if (!valid_source) {
            std.debug.print("[ZAWRA-WPE] Error: unknown --import-cookies source '{s}' (expected brave or firefox)\n", .{trimmed});
        } else if (trimmed.len >= 256) {
            std.debug.print("[ZAWRA-WPE] Error: --import-cookies source '{s}' too long\n", .{trimmed});
        } else {
            var src_buf: [256:0]u8 = undefined;
            @memcpy(src_buf[0..trimmed.len], trimmed);
            src_buf[trimmed.len] = 0;
            // Negative return codes signal failure; non-negative values are
            // the number of cookies inserted.
            const import_rc = import_cookies_fn(&src_buf);
            if (import_rc < 0) {
                std.debug.print("[ZAWRA-WPE] Cookie import from '{s}' failed (code {d})\n", .{ src, import_rc });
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

fn makePath(path: []const u8) void {
    zrt.fs.createDirAll(path) catch {};
}

fn formatTmpFallback(out_buf: []u8, suffix: []const u8, comptime literal_fallback: []const u8) []const u8 {
    const alloc = std.heap.c_allocator;
    const tmp_owned = zrt.dirs.tempDir(alloc) catch null;
    defer if (tmp_owned) |t| alloc.free(t);
    const tmp_base = std.mem.trimEnd(u8, tmp_owned orelse "/tmp", "/\\");
    return std.fmt.bufPrint(out_buf, "{s}/{s}", .{ tmp_base, suffix }) catch literal_fallback;
}

fn absolutizeProfilePath(out_buf: []u8, p: []const u8) []const u8 {
    if (p.len > 0 and p[0] == '/')
        return std.fmt.bufPrint(out_buf, "{s}", .{p}) catch formatTmpFallback(out_buf, "zawra-profile", "/tmp/zawra-profile");
    const alloc = std.heap.c_allocator;
    if (zrt.dirs.currentDir(alloc) catch null) |cwd| {
        defer alloc.free(cwd);
        return std.fmt.bufPrint(out_buf, "{s}/{s}", .{ cwd, p }) catch formatTmpFallback(out_buf, "zawra-profile", "/tmp/zawra-profile");
    }
    return std.fmt.bufPrint(out_buf, "{s}", .{p}) catch formatTmpFallback(out_buf, "zawra-profile", "/tmp/zawra-profile");
}

fn resolveProfileDir(out_buf: []u8) []const u8 {
    const alloc = std.heap.c_allocator;
    if (zrt.env.getNonEmpty(alloc, "ZAWRA_PROFILE_DIR") catch null) |p| {
        defer alloc.free(p);
        return absolutizeProfilePath(out_buf, p);
    }
    if (zrt.env.getNonEmpty(alloc, "ZAWRA_PROFILE") catch null) |p| {
        defer alloc.free(p);
        return absolutizeProfilePath(out_buf, p);
    }
    if (zrt.env.getNonEmpty(alloc, "HOME") catch null) |h| {
        defer alloc.free(h);
        return std.fmt.bufPrint(out_buf, "{s}/.zawra/profile", .{h}) catch formatTmpFallback(out_buf, "zawra-profile", "/tmp/zawra-profile");
    }
    return formatTmpFallback(out_buf, "zawra-profile", "/tmp/zawra-profile");
}

fn formatProfileSubpath(out_buf: []u8, subpath: []const u8) ?[:0]const u8 {
    var profile_buf: [512]u8 = undefined;
    var profile_dir = resolveProfileDir(&profile_buf);
    while (profile_dir.len > 1 and profile_dir[profile_dir.len - 1] == '/') {
        profile_dir = profile_dir[0 .. profile_dir.len - 1];
    }
    return std.fmt.bufPrintZ(out_buf, "{s}/{s}", .{ profile_dir, subpath }) catch null;
}

fn envValueNonEmpty(name: []const u8) bool {
    const alloc = std.heap.c_allocator;
    const v = (zrt.env.getNonEmpty(alloc, name) catch null) orelse return false;
    alloc.free(v);
    return true;
}

fn formatTmpWebProcessCacheFallback(out_buf: []u8) []const u8 {
    const alloc = std.heap.c_allocator;
    const tmp_owned = zrt.dirs.tempDir(alloc) catch null;
    defer if (tmp_owned) |t| alloc.free(t);
    const tmp_base = std.mem.trimEnd(u8, tmp_owned orelse "/tmp", "/\\");
    var uid_buf: [64]u8 = undefined;
    const uid_tag = zrt.process.uidOrUserTag(&uid_buf);
    return std.fmt.bufPrint(out_buf, "{s}/zawra-profile-{s}/.zawra-webprocess-cache", .{ tmp_base, uid_tag }) catch "/tmp/zawra-profile/.zawra-webprocess-cache";
}

/// Renderer-private cache root for the WebProcess, mirroring hajr's
/// `resolveWebProcessCacheDir` precedence. The profile-based cases go
/// through `resolveProfileDir` (the Rust launcher exports an absolutized
/// `ZAWRA_PROFILE_DIR`/`ZAWRA_PROFILE`, so both sides agree); without a
/// profile env or `$HOME`, fall back to `$XDG_CACHE_HOME/zawra-webprocess`
/// (idempotent if already suffixed), then a UID-scoped /tmp fallback.
fn resolveWebProcessCacheRoot(out_buf: []u8) []const u8 {
    if (envValueNonEmpty("ZAWRA_PROFILE_DIR") or envValueNonEmpty("ZAWRA_PROFILE") or envValueNonEmpty("HOME")) {
        var profile_buf: [std.fs.max_path_bytes]u8 = undefined;
        const profile = resolveProfileDir(&profile_buf);
        const trimmed = std.mem.trimEnd(u8, profile, "/");
        return std.fmt.bufPrint(out_buf, "{s}/.zawra-webprocess-cache", .{trimmed}) catch formatTmpWebProcessCacheFallback(out_buf);
    }
    if (zrt.env.getNonEmpty(std.heap.c_allocator, "XDG_CACHE_HOME") catch null) |xdg| {
        defer std.heap.c_allocator.free(xdg);
        if (xdg.len > 0 and xdg[0] == '/') {
            const trimmed = std.mem.trimEnd(u8, xdg, "/");
            if (std.mem.endsWith(u8, trimmed, "/zawra-webprocess")) {
                return std.fmt.bufPrint(out_buf, "{s}", .{trimmed}) catch formatTmpWebProcessCacheFallback(out_buf);
            }
            return std.fmt.bufPrint(out_buf, "{s}/zawra-webprocess", .{trimmed}) catch formatTmpWebProcessCacheFallback(out_buf);
        }
    }
    return formatTmpWebProcessCacheFallback(out_buf);
}

fn isValidFontconfigCacheFilename(name: []const u8) bool {
    if (std.mem.indexOf(u8, name, ".cache-") == null) return false;
    if (std.mem.endsWith(u8, name, ".NEW") or
        std.mem.endsWith(u8, name, ".LCK") or
        std.mem.endsWith(u8, name, ".TMP") or
        std.mem.endsWith(u8, name, ".tmp") or
        std.mem.indexOf(u8, name, ".tmp.") != null)
    {
        return false;
    }
    return true;
}

fn webProcessFontconfigCacheIsWarm(fontconfig_dir: []const u8) bool {
    const alloc = std.heap.c_allocator;
    const entries = zrt.fs.readDir(alloc, fontconfig_dir) catch return false;
    defer {
        for (entries) |e| alloc.free(e.name);
        alloc.free(entries);
    }
    for (entries) |entry| {
        if (!isValidFontconfigCacheFilename(entry.name)) continue;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ fontconfig_dir, entry.name }) catch continue;
        var file = zrt.fs.openReadNoFollow(path) catch continue;
        defer zrt.fs.close(&file);
        const st = zrt.fs.statFd(file) catch continue;
        if (st.is_regular and st.size > 0) return true;
    }
    return false;
}

/// Copy *.cache-* files from a Fontconfig cachedir into the private dir.
/// Used when FcInit read-hit a populated system cache (/var/cache) and
/// therefore never wrote the private cache — the sealed WebProcess is
/// Landlocked out of /var/cache and would rebuild it cold anyway.
fn copyFontconfigCacheFiles(src_dir: []const u8, dst_dir: []const u8) usize {
    const alloc = std.heap.c_allocator;
    const entries = zrt.fs.readDir(alloc, src_dir) catch return 0;
    defer {
        for (entries) |e| alloc.free(e.name);
        alloc.free(entries);
    }
    var copied: usize = 0;
    for (entries) |entry| {
        if (!isValidFontconfigCacheFilename(entry.name)) continue;
        var src_buf: [std.fs.max_path_bytes]u8 = undefined;
        const src_path = std.fmt.bufPrint(&src_buf, "{s}/{s}", .{ src_dir, entry.name }) catch continue;
        var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dst_path = std.fmt.bufPrint(&dst_buf, "{s}/{s}", .{ dst_dir, entry.name }) catch continue;

        const st = zrt.fs.statPath(src_path) catch continue;
        if (!st.is_regular or st.size == 0) continue;

        zrt.fs.atomicCopyFile(src_path, dst_path) catch continue;
        copied += 1;
    }
    return copied;
}

/// Build the WebProcess-private Fontconfig cache in the UIProcess when it
/// is cold, so the WebProcess (spawned lazily on first load and sealed
/// away from the shared font caches) does not pay the cold Fontconfig
/// build on its main thread during first layout/paint, stalling the
/// rendering updates that deliver rAF/ResizeObserver/IntersectionObserver
/// callbacks. Best-effort: every failure logs one line and startup
/// continues.
pub fn prewarmWebProcessFontconfigCache() void {
    const alloc = std.heap.c_allocator;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = resolveWebProcessCacheRoot(&root_buf);

    var fc_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fc_dir = std.fmt.bufPrint(&fc_dir_buf, "{s}/fontconfig", .{root}) catch {
        std.debug.print("[ZAWRA-SHELL] fontconfig prewarm failed: cache path too long\n", .{});
        return;
    };
    if (webProcessFontconfigCacheIsWarm(fc_dir)) return;

    makePath(root);
    zrt.fs.chmodOwnerOnly(root, true) catch {};

    const prev_xdg = zrt.env.getNonEmpty(alloc, "XDG_CACHE_HOME") catch null;
    defer if (prev_xdg) |p| alloc.free(p);

    const t0_ns = getMonotonicNs();
    var scoped_xdg = zrt.env.ScopedEnv.init(alloc, "XDG_CACHE_HOME", root) catch {
        std.debug.print("[ZAWRA-SHELL] fontconfig prewarm failed: set XDG_CACHE_HOME failed\n", .{});
        return;
    };
    defer scoped_xdg.deinit();

    zrt.font_cache.prewarm();

    const elapsed_ms: i64 = @divTrunc(@max(0, getMonotonicNs() - t0_ns), 1_000_000);
    if (!webProcessFontconfigCacheIsWarm(fc_dir)) {
        // FcInit read-hit a populated system cache and wrote nothing here.
        // Copy an existing system/shared cache into the private dir instead.
        makePath(fc_dir);
        _ = copyFontconfigCacheFiles("/var/cache/fontconfig", fc_dir);
        if (!webProcessFontconfigCacheIsWarm(fc_dir)) {
            if (prev_xdg) |p| {
                var shared_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (std.fmt.bufPrint(&shared_buf, "{s}/fontconfig", .{p})) |shared| {
                    _ = copyFontconfigCacheFiles(shared, fc_dir);
                } else |_| {}
            } else if (zrt.env.getNonEmpty(alloc, "HOME") catch null) |home| {
                defer alloc.free(home);
                var shared_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (std.fmt.bufPrint(&shared_buf, "{s}/.cache/fontconfig", .{home})) |shared| {
                    _ = copyFontconfigCacheFiles(shared, fc_dir);
                } else |_| {}
            }
        }
    }
    if (!webProcessFontconfigCacheIsWarm(fc_dir)) {
        std.debug.print("[ZAWRA-SHELL] fontconfig prewarm failed: cache still cold after FcInit ({s})\n", .{root});
        return;
    }
    std.debug.print("[ZAWRA-SHELL] WebProcess fontconfig cache prewarmed in {d}ms ({s})\n", .{ elapsed_ms, root });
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
                if (formatProfileSubpath(&cookies_buf, "cookies.txt")) |cookies_z| {
                    var profile_buf: [512]u8 = undefined;
                    makePath(resolveProfileDir(&profile_buf));
                    set_storage(cm, cookies_z.ptr, 0);
                }
            }
        }
    }
    if (syms.g_signal_connect_data) |connect_sig| {
        download_started_handler_id = connect_sig(ns, "download-started", @ptrCast(&onDownloadStarted), null, null, 0);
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
            // Expose navigator.storage (estimate/persist) and OPFS
            // (getDirectory): these WebPreferences default to off on
            // non-Cocoa ports. Toggle them per-view at runtime instead of
            // changing the generated defaults.
            if (syms.webkit_settings_get_all_features) |get_all_features| {
                if (syms.webkit_settings_set_feature_enabled) |set_feature| {
                    if (syms.webkit_feature_list_find) |find_feature| {
                        if (get_all_features()) |feature_list| {
                            defer if (syms.webkit_feature_list_unref) |unref_list| unref_list(feature_list);
                            // Feature identifiers drop the trailing "Enabled"
                            // of the preference key (WebKitFeature::toIdentifier).
                            for ([_][*:0]const u8{ "StorageAPI", "StorageAPIEstimate", "FileSystem" }) |identifier| {
                                if (find_feature(feature_list, identifier)) |feature| {
                                    set_feature(settings, feature, 1);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    var sig_ids: [10]c_ulong = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    if (syms.g_signal_connect_data) |connect_sig| {
        const ud: ?*anyopaque = @ptrFromInt(@as(usize, tab_id));
        sig_ids[0] = connect_sig(wv, "web-process-terminated", @ptrCast(&onWebProcessTerminated), ud, null, 0);
        sig_ids[1] = connect_sig(wv, "load-failed", @ptrCast(&onLoadFailed), ud, null, 0);
        sig_ids[2] = connect_sig(wv, "load-changed", @ptrCast(&onLoadChanged), ud, null, 0);
        sig_ids[3] = connect_sig(wv, "notify::uri", @ptrCast(&onNotifyUri), ud, null, 0);
        sig_ids[4] = connect_sig(wv, "notify::title", @ptrCast(&onNotifyTitle), ud, null, 0);
        sig_ids[5] = connect_sig(wv, "notify::page-icons", @ptrCast(&onNotifyPageIcons), ud, null, 0);
        sig_ids[6] = connect_sig(wv, "create", @ptrCast(&onCreateNewView), ud, null, 0);
        sig_ids[7] = connect_sig(wv, "run-file-chooser", @ptrCast(&portal.onRunFileChooser), ud, null, 0);
        sig_ids[8] = connect_sig(wv, "decide-policy", @ptrCast(&onDecidePolicy), ud, null, 0);
        sig_ids[9] = connect_sig(wv, "authenticate", @ptrCast(&onAuthenticate), ud, null, 0);
    }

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
            if (syms.wpe_toplevel_wayland_set_subsurface_position) |f| f(top, vp_x, vp_y);
        }
        if (syms.wpe_toplevel_resize) |f| f(top, @intCast(safe_w), @intCast(safe_h));
    }
    if (is_headless_mode) {
        if (tab_wpe_view) |v| {
            if (syms.wpe_view_resized) |resized_view| resized_view(v, @intCast(safe_w), @intCast(safe_h));
        }
    } else {
        if (tab_subsurface) |sub| {
            const wl_sub: *wayland.wl_subsurface = @ptrCast(@alignCast(sub));
            wayland.wl_subsurface_set_desync(wl_sub);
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
                    if (syms.wpe_toplevel_wayland_set_subsurface_position) |f| f(top, vp_x, vp_y);
                }
                tv.last_x = vp_x;
                tv.last_y = vp_y;
            }
            if (tv.last_w != target_w or tv.last_h != target_h) {
                if (syms.wpe_toplevel_resize) |f| f(top, @intCast(target_w), @intCast(target_h));
                if (is_headless_mode) {
                    if (tv.wpe_view) |v| {
                        if (syms.wpe_view_resized) |resized_view| resized_view(v, @intCast(target_w), @intCast(target_h));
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
                    if (syms.wpe_view_resized) |resized_view| resized_view(v, @intCast(target_w), @intCast(target_h));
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
        portal.bindSymbols(null);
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
    initialized = false;
    is_headless_mode = false;
    console_debug_enabled = false;
    resetWebProcessCrashState();
    portal.bindSymbols(null);
    syms = .{};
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
    checkSupervisorStatus();
}

pub fn pumpEventsSingle() c_int {
    return gMainContextIteration(null, 0);
}

pub fn detachSubsurfaceBuffer() void {
    if (is_headless_mode) return;
    if (findActiveTabView()) |tv| {
        detachSurfaceBuffer(tv.child_surface);
    }
}

const WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES: c_int = 0;
const WEBKIT_USER_CONTENT_INJECT_TOP_FRAME: c_int = 1;
const WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START: c_int = 0;
const WEBKIT_USER_STYLE_LEVEL_USER: c_int = 0;

/// Queries Zawra Sieve for per-page scriptlets (`document_start`, top-frame) and
/// cosmetic element-hiding CSS, replacing any previously registered entries on the
/// active `WebKitUserContentManager`.
pub fn applySieveForUrl(url: []const u8) void {
    const tv = findActiveTabView() orelse return;
    const view = tv.web_view orelse return;
    applySieveForUrlOnView(view, url);
}

fn isEnvVarTruthy(name: []const u8) bool {
    return zrt.env.isTruthy(name);
}

fn applySieveForUrlOnView(view: *anyopaque, url: []const u8) void {
    if (isEnvVarTruthy("ZAWRA_DISABLE_SIEVE")) {
        return;
    }
    if (url.len == 0 or std.mem.startsWith(u8, url, "zawra://") or std.mem.startsWith(u8, url, "about:")) {
        return;
    }
    const get_ucm = syms.webkit_web_view_get_user_content_manager orelse return;
    const ucm = get_ucm(view) orelse return;

    var url_buf: [MAX_URL_LEN + 1 : 0]u8 = undefined;
    if (url.len >= url_buf.len) {
        return;
    }
    @memcpy(url_buf[0..url.len], url);
    url_buf[url.len] = 0;

    if (syms.webkit_user_content_manager_remove_all_scripts) |remove_scripts| {
        remove_scripts(ucm);
    }
    if (syms.webkit_user_content_manager_remove_all_style_sheets) |remove_sheets| {
        remove_sheets(ucm);
    }

    if (sieve_get_injected_script_fn(&url_buf)) |script_ptr| {
        defer sieve_free_string_fn(script_ptr);
        if (syms.webkit_user_script_new) |script_new| {
            if (syms.webkit_user_content_manager_add_script) |add_script| {
                if (script_new(
                    script_ptr,
                    WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                    WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START,
                    null,
                    null,
                )) |user_script| {
                    defer if (syms.webkit_user_script_unref) |unref_script| unref_script(user_script);
                    add_script(ucm, user_script);
                }
            }
        }
    }

    if (sieve_get_cosmetic_css_fn(&url_buf)) |css_ptr| {
        defer sieve_free_string_fn(css_ptr);
        if (syms.webkit_user_style_sheet_new) |sheet_new| {
            if (syms.webkit_user_content_manager_add_style_sheet) |add_sheet| {
                if (sheet_new(
                    css_ptr,
                    WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES,
                    WEBKIT_USER_STYLE_LEVEL_USER,
                    null,
                    null,
                )) |user_sheet| {
                    defer if (syms.webkit_user_style_sheet_unref) |unref_sheet| unref_sheet(user_sheet);
                    add_sheet(ucm, user_sheet);
                }
            }
        }
    }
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
    if (std.mem.startsWith(u8, url, "zawra://") or std.mem.startsWith(u8, url, "about:")) {
        return;
    }
    const tv = ensureActiveTabView() orelse return;
    const view = tv.web_view orelse return;
    const load_fn = syms.webkit_web_view_load_uri orelse return;

    var buf: [MAX_URL_LEN + 1 : 0]u8 = undefined;
    if (url.len >= buf.len) {
        std.debug.print("[ZAWRA-WPE] URL too long ({} bytes)\n", .{url.len});
        return;
    }
    @memcpy(buf[0..url.len], url);
    buf[url.len] = 0;

    // Zero stale-frame flash: if this tab was showing an internal page (detached),
    // keep its wl_surface detached until WebKit emits WEBKIT_LOAD_COMMITTED.
    if (!tv.visible) {
        tv.pending_first_commit = true;
        detachSurfaceBuffer(tv.child_surface);
    }
    tv.has_loaded = true;

    applySieveForUrlOnView(view, url);

    nav_t0_ns = getMonotonicNs();
    nav_started_ms = 0.0;
    nav_committed_ms = 0.0;
    nav_finished_ms = 0.0;
    @memcpy(nav_url_buf[0..url.len], url);
    nav_url_len = url.len;

    var load_url_buf: [MAX_URL_LEN]u8 = undefined;
    std.debug.print("[ZAWRA-WPE] Tab {d} loading URL: {s}\n", .{ tv.tab_id, url_util.stripUrlUserinfo(buf[0..url.len], &load_url_buf) });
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

pub var test_find_search_count: u32 = 0;
pub var test_find_next_count: u32 = 0;
pub var test_find_prev_count: u32 = 0;
pub var test_find_finish_count: u32 = 0;

pub fn findText(query: []const u8) void {
    test_find_search_count += 1;
    const view = activeWebViewPtr() orelse return;
    const get_fc = syms.webkit_web_view_get_find_controller orelse return;
    const fc = get_fc(view) orelse return;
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
    search_fn(fc, &buf, WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE | WEBKIT_FIND_OPTIONS_WRAP_AROUND, 1000);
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

pub fn sieveGetBlockedCount() u64 {
    return sieve_get_blocked_count_fn();
}

pub fn sieveGetTotalRequests() u64 {
    return sieve_get_total_requests_fn();
}

pub fn sieveIsDomainEnabled(domain: []const u8) bool {
    if (domain.len == 0) return true;
    var buf: [256:0]u8 = undefined;
    const copy_len = @min(domain.len, 255);
    @memcpy(buf[0..copy_len], domain[0..copy_len]);
    buf[copy_len] = 0;
    return sieve_is_domain_enabled_fn(&buf) != 0;
}

pub fn sieveSetDomainEnabled(domain: []const u8, enabled: bool) bool {
    if (domain.len == 0) return false;
    var buf: [256:0]u8 = undefined;
    const copy_len = @min(domain.len, 255);
    @memcpy(buf[0..copy_len], domain[0..copy_len]);
    buf[copy_len] = 0;
    return sieve_set_domain_enabled_fn(&buf, if (enabled) 1 else 0) != 0;
}

pub fn resize(width: u32, height: u32) void {
    const safe_w: u32 = if (width > 0) width else 1;
    const safe_h: u32 = if (height > 0) height else 1;
    default_vp_w = safe_w;
    default_vp_h = safe_h;
    const tv = findActiveTabView() orelse return;
    if (tv.toplevel) |top| {
        if (syms.wpe_toplevel_resize) |f| {
            f(top, @intCast(safe_w), @intCast(safe_h));
        }
    }
    if (is_headless_mode) {
        if (tv.wpe_view) |v| {
            if (syms.wpe_view_resized) |resized_view| {
                resized_view(v, @intCast(safe_w), @intCast(safe_h));
            }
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

pub fn evdevToKeysym(key: u32, shift: bool) u32 {
    // 1. Special & Navigation Keys
    switch (key) {
        // Return / Enter
        28 => return 0xff0d, // KEY_ENTER -> XK_Return
        96 => return 0xff8d, // KEY_KPENTER -> XK_KP_Enter
        // Backspace
        14 => return 0xff08, // KEY_BACKSPACE -> XK_BackSpace
        // Tab
        15 => return if (shift) 0xfe20 else 0xff09, // KEY_TAB -> XK_ISO_Left_Tab / XK_Tab
        // Linefeed
        101 => return 0xff0a, // KEY_LINEFEED -> XK_Linefeed
        // Escape
        1 => return 0xff1b, // KEY_ESC -> XK_Escape
        // Space
        57 => return 0x0020, // KEY_SPACE -> XK_space
        // Delete & Insert
        111 => return 0xffff, // KEY_DELETE -> XK_Delete
        110 => return 0xff63, // KEY_INSERT -> XK_Insert
        // Directional arrows
        105 => return 0xff51, // KEY_LEFT -> XK_Left
        103 => return 0xff52, // KEY_UP -> XK_Up
        106 => return 0xff53, // KEY_RIGHT -> XK_Right
        108 => return 0xff54, // KEY_DOWN -> XK_Down
        // Navigation block
        102 => return 0xff50, // KEY_HOME -> XK_Home
        107 => return 0xff57, // KEY_END -> XK_End
        104 => return 0xff55, // KEY_PAGEUP -> XK_Page_Up
        109 => return 0xff56, // KEY_PAGEDOWN -> XK_Page_Down
        // Modifiers
        42 => return 0xffe1, // KEY_LEFTSHIFT -> XK_Shift_L
        54 => return 0xffe2, // KEY_RIGHTSHIFT -> XK_Shift_R
        29 => return 0xffe3, // KEY_LEFTCTRL -> XK_Control_L
        97 => return 0xffe4, // KEY_RIGHTCTRL -> XK_Control_R
        56 => return 0xffe9, // KEY_LEFTALT -> XK_Alt_L
        100 => return 0xffea, // KEY_RIGHTALT -> XK_Alt_R
        125 => return 0xffeb, // KEY_LEFTMETA -> XK_Super_L
        126 => return 0xffec, // KEY_RIGHTMETA -> XK_Super_R
        58 => return 0xffe5, // KEY_CAPSLOCK -> XK_Caps_Lock
        // Keypad numbers & operations
        82 => return 0xffb0, // KEY_KP0 -> XK_KP_0
        79 => return 0xffb1, // KEY_KP1 -> XK_KP_1
        80 => return 0xffb2, // KEY_KP2 -> XK_KP_2
        81 => return 0xffb3, // KEY_KP3 -> XK_KP_3
        75 => return 0xffb4, // KEY_KP4 -> XK_KP_4
        76 => return 0xffb5, // KEY_KP5 -> XK_KP_5
        77 => return 0xffb6, // KEY_KP6 -> XK_KP_6
        71 => return 0xffb7, // KEY_KP7 -> XK_KP_7
        72 => return 0xffb8, // KEY_KP8 -> XK_KP_8
        73 => return 0xffb9, // KEY_KP9 -> XK_KP_9
        83 => return 0xffae, // KEY_KPDOT -> XK_KP_Decimal
        98 => return 0xffaf, // KEY_KPSLASH -> XK_KP_Divide
        55 => return 0xffaa, // KEY_KPASTERISK -> XK_KP_Multiply
        74 => return 0xffad, // KEY_KPMINUS -> XK_KP_Subtract
        78 => return 0xffab, // KEY_KPPLUS -> XK_KP_Add
        117 => return 0xffbd, // KEY_KPEQUAL -> XK_KP_Equal
        // Function keys
        59 => return 0xffbe, // KEY_F1
        60 => return 0xffbf, // KEY_F2
        61 => return 0xffc0, // KEY_F3
        62 => return 0xffc1, // KEY_F4
        63 => return 0xffc2, // KEY_F5
        64 => return 0xffc3, // KEY_F6
        65 => return 0xffc4, // KEY_F7
        66 => return 0xffc5, // KEY_F8
        67 => return 0xffc6, // KEY_F9
        68 => return 0xffc7, // KEY_F10
        87 => return 0xffc8, // KEY_F11
        88 => return 0xffc9, // KEY_F12
        else => {},
    }

    // 2. Letters A-Z / a-z
    const letter: u32 = switch (key) {
        16 => 'q',
        17 => 'w',
        18 => 'e',
        19 => 'r',
        20 => 't',
        21 => 'y',
        22 => 'u',
        23 => 'i',
        24 => 'o',
        25 => 'p',
        30 => 'a',
        31 => 's',
        32 => 'd',
        33 => 'f',
        34 => 'g',
        35 => 'h',
        36 => 'j',
        37 => 'k',
        38 => 'l',
        44 => 'z',
        45 => 'x',
        46 => 'c',
        47 => 'v',
        48 => 'b',
        49 => 'n',
        50 => 'm',
        else => 0,
    };
    if (letter != 0) {
        if (shift) {
            return letter - 32; // 'A'..'Z'
        } else {
            return letter;      // 'a'..'z'
        }
    }

    // 3. Number row (1..0) and punctuation
    if (!shift) {
        switch (key) {
            2 => return '1',
            3 => return '2',
            4 => return '3',
            5 => return '4',
            6 => return '5',
            7 => return '6',
            8 => return '7',
            9 => return '8',
            10 => return '9',
            11 => return '0',
            12 => return '-',
            13 => return '=',
            26 => return '[',
            27 => return ']',
            43 => return '\\',
            39 => return ';',
            40 => return '\'',
            41 => return '`',
            51 => return ',',
            52 => return '.',
            53 => return '/',
            86 => return '<', // KEY_102ND (ISO)
            else => {},
        }
    } else {
        switch (key) {
            2 => return '!',
            3 => return '@',
            4 => return '#',
            5 => return '$',
            6 => return '%',
            7 => return '^',
            8 => return '&',
            9 => return '*',
            10 => return '(',
            11 => return ')',
            12 => return '_',
            13 => return '+',
            26 => return '{',
            27 => return '}',
            43 => return '|',
            39 => return ':',
            40 => return '"',
            41 => return '~',
            51 => return '<',
            52 => return '>',
            53 => return '?',
            86 => return '>', // KEY_102ND (ISO shifted)
            else => {},
        }
    }

    // 4. Fallback: if already an ASCII or keysym value
    if (key >= 32 and key <= 126) {
        return key;
    }
    if (key >= 0xff00) {
        return key;
    }

    return 0;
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
    if (alt) wpe_modifiers |= (1 << 2);   // WPE_MODIFIER_KEYBOARD_ALT

    const hardware_keycode: u32 = key + 8;
    const keysym: u32 = evdevToKeysym(key, shift);

    const ev = key_new(ev_type, view, 2, 0, wpe_modifiers, hardware_keycode, keysym);
    if (ev) |e| {
        event_fn(view, e);
        unref_fn(e);
    }
}

test "evdevToKeysym printable and navigation mapping" {
    // Letters
    try std.testing.expectEqual(@as(u32, 'a'), evdevToKeysym(30, false));
    try std.testing.expectEqual(@as(u32, 'A'), evdevToKeysym(30, true));
    try std.testing.expectEqual(@as(u32, 'z'), evdevToKeysym(44, false));
    try std.testing.expectEqual(@as(u32, 'Z'), evdevToKeysym(44, true));

    // Digits and shifted symbols
    try std.testing.expectEqual(@as(u32, '1'), evdevToKeysym(2, false));
    try std.testing.expectEqual(@as(u32, '!'), evdevToKeysym(2, true));
    try std.testing.expectEqual(@as(u32, '0'), evdevToKeysym(11, false));
    try std.testing.expectEqual(@as(u32, ')'), evdevToKeysym(11, true));

    // Punctuation
    try std.testing.expectEqual(@as(u32, '-'), evdevToKeysym(12, false));
    try std.testing.expectEqual(@as(u32, '_'), evdevToKeysym(12, true));
    try std.testing.expectEqual(@as(u32, '['), evdevToKeysym(26, false));
    try std.testing.expectEqual(@as(u32, '{'), evdevToKeysym(26, true));
    try std.testing.expectEqual(@as(u32, ' '), evdevToKeysym(57, false));

    // Return & Backspace & Tab
    try std.testing.expectEqual(@as(u32, 0xff0d), evdevToKeysym(28, false)); // XK_Return
    try std.testing.expectEqual(@as(u32, 0xff08), evdevToKeysym(14, false)); // XK_BackSpace
    try std.testing.expectEqual(@as(u32, 0xff09), evdevToKeysym(15, false)); // XK_Tab
    try std.testing.expectEqual(@as(u32, 0xfe20), evdevToKeysym(15, true));  // XK_ISO_Left_Tab

    // Navigation
    try std.testing.expectEqual(@as(u32, 0xff51), evdevToKeysym(105, false)); // XK_Left
    try std.testing.expectEqual(@as(u32, 0xff52), evdevToKeysym(103, false)); // XK_Up
    try std.testing.expectEqual(@as(u32, 0xff53), evdevToKeysym(106, false)); // XK_Right
    try std.testing.expectEqual(@as(u32, 0xff54), evdevToKeysym(108, false)); // XK_Down
    try std.testing.expectEqual(@as(u32, 0xff50), evdevToKeysym(102, false)); // XK_Home
    try std.testing.expectEqual(@as(u32, 0xff57), evdevToKeysym(107, false)); // XK_End
    try std.testing.expectEqual(@as(u32, 0xff55), evdevToKeysym(104, false)); // XK_Page_Up
    try std.testing.expectEqual(@as(u32, 0xff56), evdevToKeysym(109, false)); // XK_Page_Down
    try std.testing.expectEqual(@as(u32, 0xffff), evdevToKeysym(111, false)); // XK_Delete
    try std.testing.expectEqual(@as(u32, 0xff63), evdevToKeysym(110, false)); // XK_Insert
    try std.testing.expectEqual(@as(u32, 0xff1b), evdevToKeysym(1, false));   // XK_Escape

    // Keypad
    try std.testing.expectEqual(@as(u32, 0xff8d), evdevToKeysym(96, false)); // XK_KP_Enter
    try std.testing.expectEqual(@as(u32, 0xffb0), evdevToKeysym(82, false)); // XK_KP_0
    try std.testing.expectEqual(@as(u32, 0xffb9), evdevToKeysym(73, false)); // XK_KP_9
    try std.testing.expectEqual(@as(u32, 0xffab), evdevToKeysym(78, false)); // XK_KP_Add

    // Modifiers & Function Keys
    try std.testing.expectEqual(@as(u32, 0xffe1), evdevToKeysym(42, false)); // XK_Shift_L
    try std.testing.expectEqual(@as(u32, 0xffe3), evdevToKeysym(29, false)); // XK_Control_L
    try std.testing.expectEqual(@as(u32, 0xffe9), evdevToKeysym(56, false)); // XK_Alt_L
    try std.testing.expectEqual(@as(u32, 0xffbe), evdevToKeysym(59, false)); // XK_F1
    try std.testing.expectEqual(@as(u32, 0xffc9), evdevToKeysym(88, false)); // XK_F12
}

test "downsampleBgraPremulToRgba32 converts premultiplied BGRA8 to straight RGBA8" {
    var src: [4 * 4 * 4]u8 = undefined;
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        // Premultiplied BGRA for half-transparent red (R=255, G=0, B=0, A=128 -> R_pm=128)
        src[i * 4 + 0] = 0;
        src[i * 4 + 1] = 0;
        src[i * 4 + 2] = 128;
        src[i * 4 + 3] = 128;
    }
    var out: [32 * 32 * 4]u8 = [_]u8{0} ** (32 * 32 * 4);
    downsampleBgraPremulToRgba32(&src, 4, 4, 16, &out);
    try std.testing.expectEqual(@as(u8, 255), out[0]);
    try std.testing.expectEqual(@as(u8, 0), out[1]);
    try std.testing.expectEqual(@as(u8, 0), out[2]);
    try std.testing.expectEqual(@as(u8, 128), out[3]);
}

test "sanitizeFilename strips path separators and traversal" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("report.pdf", sanitizeFilename("../../etc/report.pdf", &buf));
    try std.testing.expectEqualStrings("archive.tar.gz", sanitizeFilename("/tmp/dir/archive.tar.gz", &buf));
    try std.testing.expectEqualStrings("download", sanitizeFilename("../../..", &buf));
    try std.testing.expectEqualStrings("download", sanitizeFilename("", &buf));
}

test "web process termination tracking ignores API termination and records crashes" {
    resetWebProcessCrashState();
    defer resetWebProcessCrashState();

    try std.testing.expect(!hasWebProcessCrashed());
    try std.testing.expectEqual(@as(u32, 0), getWebProcessCrashCount());

    // Reason 2 = WEBKIT_WEB_PROCESS_TERMINATED_BY_API (benign)
    onWebProcessTerminated(null, 2, null);
    try std.testing.expect(!hasWebProcessCrashed());
    try std.testing.expectEqual(@as(u32, 0), getWebProcessCrashCount());
    try std.testing.expectEqual(@as(?c_int, null), getLastWebProcessTerminationReason());

    // Reason 0 = WEBKIT_WEB_PROCESS_CRASHED
    onWebProcessTerminated(null, 0, @ptrFromInt(1));
    try std.testing.expect(hasWebProcessCrashed());
    try std.testing.expectEqual(@as(u32, 1), getWebProcessCrashCount());
    try std.testing.expectEqual(@as(?c_int, 0), getLastWebProcessTerminationReason());

    // Reason 1 = WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT
    onWebProcessTerminated(null, 1, @ptrFromInt(2));
    try std.testing.expect(hasWebProcessCrashed());
    try std.testing.expectEqual(@as(u32, 2), getWebProcessCrashCount());
    try std.testing.expectEqual(@as(?c_int, 1), getLastWebProcessTerminationReason());
}

test {
    _ = @import("wpe/symbols.zig");
    _ = @import("wpe/portal.zig");
}
