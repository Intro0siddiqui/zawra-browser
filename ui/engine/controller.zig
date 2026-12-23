//! Zawra Browser — Thin Zig C-ABI Controller Bridge
//!
//! Zero-overhead enum mirrors and fail-loudly Zig wrappers over the pure-Rust
//! engine controller exported by `src/engine/controller.rs` (`include/zawra_ffi.h`).

const std = @import("std");
const builtin = @import("builtin");

fn logErr(comptime fmt: []const u8, args: anytype) void {
    if (!builtin.is_test) {
        std.log.err(fmt, args);
    }
}

/// Mozilla/Gecko-style `nsresult` success code (AGENTS.md §5).
pub const NS_OK: i32 = 0;

/// Mozilla/Gecko-style `nsresult` failure code (`0x8000_4005`, AGENTS.md §5).
pub const NS_ERROR_FAILURE: i32 = -2_147_467_259;

/// Outcome of evaluating a navigation request (`NavigationDecision` in `src/engine/controller.rs`).
pub const NavigationDecision = enum(u8) {
    /// Proceed with loading the URI in the current tab.
    allow = 0,
    /// Open the URI in a new tab (e.g. permitted `target="_blank"` / popup).
    open_new_tab = 1,
    /// Route the response to the download manager instead of rendering.
    download = 2,
    /// Hand the URI off to an external OS handler (e.g. `mailto:`, `tel:`).
    external_uri = 3,
    /// Reject the navigation (dangerous scheme, malformed URI, blocked popup).
    block = 4,

    pub fn fromRaw(raw: u8) ControllerBridgeError!NavigationDecision {
        return switch (raw) {
            0 => .allow,
            1 => .open_new_tab,
            2 => .download,
            3 => .external_uri,
            4 => .block,
            else => {
                logErr(
                    "[ZAWRA-CTRL] NavigationDecision.fromRaw: invalid decision value={d}",
                    .{raw},
                );
                return ControllerBridgeError.InvalidDecision;
            },
        };
    }
};

/// Errors returned by the Zig controller bridge wrappers.
pub const ControllerBridgeError = error{
    FfiFailure,
    InvalidDecision,
    BufferTooSmall,
};

// ---------------------------------------------------------------------------
// C-ABI Bindings (include/zawra_ffi.h / src/engine/controller.rs)
// ---------------------------------------------------------------------------

pub extern "c" fn Z_Ctrl_SanitizeFilename(
    suggested: ?[*:0]const u8,
    out_name: ?[*]u8,
    out_cap: usize,
) i32;

pub extern "c" fn Z_Ctrl_EvalNavigation(
    uri: ?[*:0]const u8,
    mime_type: ?[*:0]const u8,
    is_new_window: bool,
    has_user_gesture: bool,
    has_download_attr: bool,
    out_decision: ?*u8,
) i32;

pub extern "c" fn Z_Ctrl_MatchUserscriptPattern(
    pattern: ?[*:0]const u8,
    url: ?[*:0]const u8,
    out_matched: ?*bool,
) i32;

// ---------------------------------------------------------------------------
// Ergonomic Fail-Loudly Zig Wrappers
// ---------------------------------------------------------------------------

/// Sanitizes a suggested download filename into `dest` as a NUL-terminated
/// C string and returns the slice up to (excluding) the terminating NUL byte.
pub fn sanitizeFilename(
    suggested: [*:0]const u8,
    dest: []u8,
) ControllerBridgeError![]const u8 {
    if (dest.len == 0) {
        logErr(
            "[ZAWRA-CTRL] sanitizeFilename: destination buffer has zero capacity",
            .{},
        );
        return ControllerBridgeError.BufferTooSmall;
    }

    const rc = Z_Ctrl_SanitizeFilename(suggested, dest.ptr, dest.len);
    if (rc != NS_OK) {
        const is_valid_utf8 = std.unicode.utf8ValidateSlice(std.mem.span(suggested));
        if (is_valid_utf8) {
            logErr(
                "[ZAWRA-CTRL] Z_Ctrl_SanitizeFilename failed (buffer too small): rc=0x{x} out_cap={d}",
                .{ @as(u32, @bitCast(rc)), dest.len },
            );
            return ControllerBridgeError.BufferTooSmall;
        }
        logErr(
            "[ZAWRA-CTRL] Z_Ctrl_SanitizeFilename failed: rc=0x{x} out_cap={d}",
            .{ @as(u32, @bitCast(rc)), dest.len },
        );
        return ControllerBridgeError.FfiFailure;
    }

    const nul_idx = std.mem.indexOfScalar(u8, dest, 0) orelse {
        logErr(
            "[ZAWRA-CTRL] Z_Ctrl_SanitizeFilename returned NS_OK without NUL terminator (out_cap={d})",
            .{dest.len},
        );
        return ControllerBridgeError.FfiFailure;
    };
    return dest[0..nul_idx];
}

/// Evaluates a navigation request via Rust FFI and returns the mapped
/// `NavigationDecision`. `mime_type` may be `null`.
pub fn evalNavigation(
    uri: [*:0]const u8,
    mime_type: ?[*:0]const u8,
    is_new_window: bool,
    has_user_gesture: bool,
    has_download_attr: bool,
) ControllerBridgeError!NavigationDecision {
    var raw_decision: u8 = 0;
    const rc = Z_Ctrl_EvalNavigation(
        uri,
        mime_type,
        is_new_window,
        has_user_gesture,
        has_download_attr,
        &raw_decision,
    );
    if (rc != NS_OK) {
        logErr(
            "[ZAWRA-CTRL] Z_Ctrl_EvalNavigation failed: rc=0x{x} is_new_window={} has_user_gesture={} has_download_attr={}",
            .{ @as(u32, @bitCast(rc)), is_new_window, has_user_gesture, has_download_attr },
        );
        return ControllerBridgeError.FfiFailure;
    }
    return NavigationDecision.fromRaw(raw_decision);
}

/// Evaluates whether a userscript `@match`/`@include` pattern matches `url`.
pub fn matchUserscriptPattern(
    pattern: [*:0]const u8,
    url: [*:0]const u8,
) ControllerBridgeError!bool {
    var out_matched: bool = false;
    const rc = Z_Ctrl_MatchUserscriptPattern(pattern, url, &out_matched);
    if (rc != NS_OK) {
        logErr(
            "[ZAWRA-CTRL] Z_Ctrl_MatchUserscriptPattern failed: rc=0x{x}",
            .{@as(u32, @bitCast(rc))},
        );
        return ControllerBridgeError.FfiFailure;
    }
    return out_matched;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "NavigationDecision enum values match controller.rs 1-to-1" {
    try std.testing.expectEqual(@as(u8, 0), @backingInt(NavigationDecision.allow));
    try std.testing.expectEqual(@as(u8, 1), @backingInt(NavigationDecision.open_new_tab));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(NavigationDecision.download));
    try std.testing.expectEqual(@as(u8, 3), @backingInt(NavigationDecision.external_uri));
    try std.testing.expectEqual(@as(u8, 4), @backingInt(NavigationDecision.block));
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(NavigationDecision));

    try std.testing.expectEqual(NavigationDecision.allow, try NavigationDecision.fromRaw(0));
    try std.testing.expectEqual(NavigationDecision.open_new_tab, try NavigationDecision.fromRaw(1));
    try std.testing.expectEqual(NavigationDecision.download, try NavigationDecision.fromRaw(2));
    try std.testing.expectEqual(NavigationDecision.external_uri, try NavigationDecision.fromRaw(3));
    try std.testing.expectEqual(NavigationDecision.block, try NavigationDecision.fromRaw(4));
    try std.testing.expectError(ControllerBridgeError.InvalidDecision, NavigationDecision.fromRaw(5));
    try std.testing.expectError(ControllerBridgeError.InvalidDecision, NavigationDecision.fromRaw(255));
}

test "sanitizeFilename handles traversal, Windows reserved names, Unicode, and small buffers" {
    var out: [128]u8 = undefined;

    // Path traversal (POSIX & Windows separators)
    const from_posix = try sanitizeFilename("../../etc/passwd", &out);
    try std.testing.expectEqualStrings("passwd", from_posix);
    try std.testing.expectEqual(@as(u8, 0), out[from_posix.len]);

    const from_win = try sanitizeFilename("C:\\Users\\alice\\..\\secret.pdf", &out);
    try std.testing.expectEqualStrings("secret.pdf", from_win);
    try std.testing.expectEqual(@as(u8, 0), out[from_win.len]);

    const dots_only = try sanitizeFilename("..", &out);
    try std.testing.expectEqualStrings("download", dots_only);

    // Windows reserved device names
    const con_name = try sanitizeFilename("CON", &out);
    try std.testing.expectEqualStrings("download", con_name);

    const nul_ext = try sanitizeFilename("nul.txt", &out);
    try std.testing.expectEqualStrings("download.txt", nul_ext);

    const com1_name = try sanitizeFilename("COM1", &out);
    try std.testing.expectEqualStrings("download", com1_name);

    // Valid Unicode preserved
    const unicode_name = try sanitizeFilename("रिपोर्ट-日本語.pdf", &out);
    try std.testing.expectEqualStrings("रिपोर्ट-日本語.pdf", unicode_name);

    // Small buffer rejection
    var empty: [0]u8 = .{};
    try std.testing.expectError(ControllerBridgeError.BufferTooSmall, sanitizeFilename("a.txt", &empty));

    var tiny: [4]u8 = undefined;
    try std.testing.expectError(ControllerBridgeError.BufferTooSmall, sanitizeFilename("report.pdf", &tiny));

    // Exact-fit buffer succeeds ("abc" + NUL = 4 bytes)
    const exact = try sanitizeFilename("abc", &tiny);
    try std.testing.expectEqualStrings("abc", exact);
    try std.testing.expectEqual(@as(u8, 0), tiny[3]);

    // Direct C-ABI null-pointer rejection
    try std.testing.expectEqual(NS_ERROR_FAILURE, Z_Ctrl_SanitizeFilename(null, &out, out.len));
    try std.testing.expectEqual(NS_ERROR_FAILURE, Z_Ctrl_SanitizeFilename("ok.txt", null, out.len));
    try std.testing.expectEqual(NS_ERROR_FAILURE, Z_Ctrl_SanitizeFilename("ok.txt", &out, 0));
}

test "evalNavigation handles schemes, popups, downloads, and null checks" {
    // Standard allowed schemes
    try std.testing.expectEqual(
        NavigationDecision.allow,
        try evalNavigation("http://example.com/", null, false, true, false),
    );
    try std.testing.expectEqual(
        NavigationDecision.allow,
        try evalNavigation("https://example.com/page", "text/html", false, true, false),
    );

    // Dangerous script schemes are blocked
    try std.testing.expectEqual(
        NavigationDecision.block,
        try evalNavigation("javascript:alert(1)", null, false, true, false),
    );

    // External OS handler schemes
    try std.testing.expectEqual(
        NavigationDecision.external_uri,
        try evalNavigation("mailto:alice@example.com", null, false, true, false),
    );

    // Popup / target="_blank" policy
    try std.testing.expectEqual(
        NavigationDecision.block,
        try evalNavigation("https://example.com/popup", null, true, false, false),
    );
    try std.testing.expectEqual(
        NavigationDecision.open_new_tab,
        try evalNavigation("https://example.com/popup", null, true, true, false),
    );

    // Download triggers (attribute and MIME type)
    try std.testing.expectEqual(
        NavigationDecision.download,
        try evalNavigation("https://example.com/file", null, false, true, true),
    );
    try std.testing.expectEqual(
        NavigationDecision.download,
        try evalNavigation("https://example.com/archive", "application/zip", false, true, false),
    );

    // Direct C-ABI null-pointer rejection
    var decision: u8 = 0;
    try std.testing.expectEqual(
        NS_ERROR_FAILURE,
        Z_Ctrl_EvalNavigation(null, null, false, true, false, &decision),
    );
    try std.testing.expectEqual(
        NS_ERROR_FAILURE,
        Z_Ctrl_EvalNavigation("https://example.com/", null, false, true, false, null),
    );
}

test "matchUserscriptPattern handles all_urls, wildcards, and negative matches" {
    try std.testing.expect(try matchUserscriptPattern("<all_urls>", "https://example.com/path"));
    try std.testing.expect(try matchUserscriptPattern("<all_urls>", "http://sub.domain.org:8080/x"));
    try std.testing.expect(try matchUserscriptPattern("*://*.example.com/*", "https://www.example.com/index.html"));
    try std.testing.expect(try matchUserscriptPattern("*://*.example.com/*", "http://example.com/"));

    // Negative matches
    try std.testing.expect(!try matchUserscriptPattern("*://*.example.com/*", "https://notexample.com/"));
    try std.testing.expect(!try matchUserscriptPattern("*://*.example.com/*", "https://evil.org/example.com"));
    try std.testing.expect(!try matchUserscriptPattern("https://example.com/admin/*", "https://example.com/user/profile"));

    // Direct C-ABI null-pointer rejection
    var matched: bool = false;
    try std.testing.expectEqual(
        NS_ERROR_FAILURE,
        Z_Ctrl_MatchUserscriptPattern(null, "https://example.com/", &matched),
    );
    try std.testing.expectEqual(
        NS_ERROR_FAILURE,
        Z_Ctrl_MatchUserscriptPattern("<all_urls>", null, &matched),
    );
    try std.testing.expectEqual(
        NS_ERROR_FAILURE,
        Z_Ctrl_MatchUserscriptPattern("<all_urls>", "https://example.com/", null),
    );
}
