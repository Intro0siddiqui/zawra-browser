//! Zawra Browser — Sieve Content Blocker & Cookie Import FFI Bridge
//!
//! Declares C-ABI externs (with headless test mocks) for Zawra Sieve and cookie
//! import, and exposes sieve statistics and per-domain toggle wrappers.

const std = @import("std");
const builtin = @import("builtin");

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
pub var mock_sieve_cosmetic_css: ?[*:0]u8 = null;
pub var mock_sieve_injected_script: ?[*:0]u8 = null;
pub var mock_sieve_free_count: usize = 0;
var mock_sieve_disabled_domain_buf: [256]u8 = @splat(0);
var mock_sieve_disabled_domain_len: usize = 0;

pub fn resetMockSieveState() void {
    mock_sieve_blocked_count = 0;
    mock_sieve_total_requests = 0;
    mock_sieve_cosmetic_css = null;
    mock_sieve_injected_script = null;
    mock_sieve_free_count = 0;
    mock_sieve_disabled_domain_len = 0;
}

fn mock_Zawra_Sieve_GetCosmeticCss(_: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    return mock_sieve_cosmetic_css;
}

fn mock_Zawra_Sieve_GetInjectedScript(_: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    return mock_sieve_injected_script;
}

fn mock_Zawra_Sieve_FreeString(ptr: ?[*:0]u8) callconv(.c) void {
    if (ptr != null) mock_sieve_free_count += 1;
}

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

pub const MAX_SIEVE_URL_LEN: usize = 4096;

/// Returns a heap-allocated NUL-terminated CSS string for `url` from Zawra Sieve,
/// or `null` if no cosmetic rules match. Caller MUST free non-null results with `sieveFreeString`.
pub fn sieveGetCosmeticCss(url: []const u8) ?[*:0]u8 {
    if (url.len == 0) return null;
    if (url.len >= MAX_SIEVE_URL_LEN) {
        if (!builtin.is_test) {
            std.debug.print("[ZAWRA-SIEVE] sieveGetCosmeticCss rejected oversized URL ({d} bytes >= {d})\n", .{ url.len, MAX_SIEVE_URL_LEN });
        }
        return null;
    }
    var buf: [MAX_SIEVE_URL_LEN]u8 = undefined;
    @memcpy(buf[0..url.len], url);
    buf[url.len] = 0;
    return sieve_get_cosmetic_css_fn(@ptrCast(&buf));
}

/// Returns a heap-allocated NUL-terminated JS scriptlet bundle for `url` from Zawra Sieve,
/// or `null` if no scriptlets match. Caller MUST free non-null results with `sieveFreeString`.
pub fn sieveGetInjectedScript(url: []const u8) ?[*:0]u8 {
    if (url.len == 0) return null;
    if (url.len >= MAX_SIEVE_URL_LEN) {
        if (!builtin.is_test) {
            std.debug.print("[ZAWRA-SIEVE] sieveGetInjectedScript rejected oversized URL ({d} bytes >= {d})\n", .{ url.len, MAX_SIEVE_URL_LEN });
        }
        return null;
    }
    var buf: [MAX_SIEVE_URL_LEN]u8 = undefined;
    @memcpy(buf[0..url.len], url);
    buf[url.len] = 0;
    return sieve_get_injected_script_fn(@ptrCast(&buf));
}

/// Frees a C string previously returned by `sieveGetCosmeticCss` or `sieveGetInjectedScript`.
pub fn sieveFreeString(ptr: ?[*:0]u8) void {
    if (ptr) |p| {
        sieve_free_string_fn(p);
    }
}

test "sieveGetCosmeticCss and sieveGetInjectedScript round-trip and free" {
    resetMockSieveState();
    var css_buf = ".ytp-ad-module { display: none !important; }".*;
    var js_buf = "window.__sieve_test = 1;".*;
    mock_sieve_cosmetic_css = @ptrCast(&css_buf);
    mock_sieve_injected_script = @ptrCast(&js_buf);

    const css = sieveGetCosmeticCss("https://www.youtube.com/watch?v=123").?;
    try std.testing.expectEqualStrings(".ytp-ad-module { display: none !important; }", std.mem.span(css));
    sieveFreeString(css);

    const js = sieveGetInjectedScript("https://www.youtube.com/watch?v=123").?;
    try std.testing.expectEqualStrings("window.__sieve_test = 1;", std.mem.span(js));
    sieveFreeString(js);

    try std.testing.expectEqual(@as(usize, 2), mock_sieve_free_count);
    try std.testing.expect(sieveGetCosmeticCss("") == null);
    try std.testing.expect(sieveGetInjectedScript("") == null);
    resetMockSieveState();
}
