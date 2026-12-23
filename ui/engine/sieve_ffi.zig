//! Zawra Browser — Sieve Content Blocker & Cookie Import FFI Bridge
//!
//! Declares C-ABI externs (with headless test mocks) for Zawra Sieve and cookie
//! import, injects per-page scriptlets and cosmetic CSS into WebKitUserContentManager,
//! and exposes sieve statistics and per-domain toggle wrappers.

const std = @import("std");
const builtin = @import("builtin");
const zrt = @import("zrt");
pub const SieveSymbols = struct {
    webkit_web_view_get_user_content_manager: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_user_content_manager_remove_all_scripts: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_user_content_manager_remove_all_style_sheets: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_user_script_new: ?*const fn ([*:0]const u8, c_int, c_int, ?*const anyopaque, ?*const anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_user_content_manager_add_script: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void = null,
    webkit_user_script_unref: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_user_style_sheet_new: ?*const fn ([*:0]const u8, c_int, c_int, ?*const anyopaque, ?*const anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_user_content_manager_add_style_sheet: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void = null,
    webkit_user_style_sheet_unref: ?*const fn (?*anyopaque) callconv(.c) void = null,
};

const WpeSymbols = SieveSymbols;

// Keep in sync with MAX_URL_LEN in state.zig / engine.zig.
const MAX_URL_LEN: usize = 16384;

pub const WebKitCookieInserterFn = *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, i64, c_int, c_int) callconv(.c) void;
extern "c" fn Zawra_Register_WebKit_Cookie_Inserter(cb: ?WebKitCookieInserterFn) callconv(.c) void;
extern "c" fn Zawra_Import_Cookies(source: [*:0]const u8) callconv(.c) c_int;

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
var mock_sieve_disabled_domain_buf: [256]u8 = @splat(0);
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

pub const register_cookie_inserter_fn = if (builtin.is_test) mock_Zawra_Register_WebKit_Cookie_Inserter else Zawra_Register_WebKit_Cookie_Inserter;
pub const import_cookies_fn = if (builtin.is_test) mock_Zawra_Import_Cookies else Zawra_Import_Cookies;
const sieve_get_cosmetic_css_fn = if (builtin.is_test) mock_Zawra_Sieve_GetCosmeticCss else Zawra_Sieve_GetCosmeticCss;
const sieve_get_injected_script_fn = if (builtin.is_test) mock_Zawra_Sieve_GetInjectedScript else Zawra_Sieve_GetInjectedScript;
const sieve_free_string_fn = if (builtin.is_test) mock_Zawra_Sieve_FreeString else Zawra_Sieve_FreeString;
const sieve_get_blocked_count_fn = if (builtin.is_test) mock_Zawra_Sieve_GetBlockedCount else Zawra_Sieve_GetBlockedCount;
const sieve_get_total_requests_fn = if (builtin.is_test) mock_Zawra_Sieve_GetTotalRequests else Zawra_Sieve_GetTotalRequests;
const sieve_is_domain_enabled_fn = if (builtin.is_test) mock_Zawra_Sieve_IsDomainEnabled else Zawra_Sieve_IsDomainEnabled;
const sieve_set_domain_enabled_fn = if (builtin.is_test) mock_Zawra_Sieve_SetDomainEnabled else Zawra_Sieve_SetDomainEnabled;

const WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES: c_int = 0;
const WEBKIT_USER_CONTENT_INJECT_TOP_FRAME: c_int = 1;
const WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START: c_int = 0;
const WEBKIT_USER_STYLE_LEVEL_USER: c_int = 0;

fn isEnvVarTruthy(name: []const u8) bool {
    return zrt.env.isTruthy(name);
}

pub fn applySieveForUrlOnView(syms: *const WpeSymbols, view: *anyopaque, url: []const u8) void {
    if (isEnvVarTruthy("ZAWRA_DISABLE_SIEVE")) {
        return;
    }
    if (url.len == 0 or std.mem.startsWith(u8, url, "zawra://") or std.mem.startsWith(u8, url, "about:")) {
        return;
    }
    const get_ucm = syms.webkit_web_view_get_user_content_manager orelse return;
    const ucm = get_ucm(view) orelse return;

    var url_buf: [MAX_URL_LEN + 1:0]u8 = undefined;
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
