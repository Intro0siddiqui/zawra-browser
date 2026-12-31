const std = @import("std");
const builtin = @import("builtin");
const zrt = @import("zrt");

pub var test_clipboard_buf: [2048]u8 = @splat(0);
pub var test_clipboard_len: usize = 0;

pub fn setTestClipboard(text: []const u8) void {
    const n = @min(text.len, test_clipboard_buf.len);
    if (n > 0) {
        @memcpy(test_clipboard_buf[0..n], text[0..n]);
    }
    test_clipboard_len = n;
}

/// Sanitizes pasted text for single-line inputs (e.g. omnibar, search HUD).
/// - Collapses `\r`, `\n`, and `\t` runs into a single ASCII space when placed
///   between printable characters (leading/trailing runs are dropped).
/// - Strips all other ASCII control characters (`< 0x20` or `0x7f`).
/// - Output is strictly bounded by `out_buf.len`.
pub fn sanitizeSingleLinePaste(src: []const u8, out_buf: []u8) []const u8 {
    if (out_buf.len == 0) return out_buf[0..0];

    var out_len: usize = 0;
    var pending_space = false;

    for (src) |c| {
        if (c == '\r' or c == '\n' or c == '\t') {
            if (out_len > 0) {
                pending_space = true;
            }
            continue;
        }
        if (c < 0x20 or c == 0x7f) {
            continue;
        }
        if (c == ' ') {
            if (pending_space) {
                continue;
            }
            if (out_len >= out_buf.len) break;
            out_buf[out_len] = ' ';
            out_len += 1;
            continue;
        }
        if (pending_space) {
            if (out_buf[out_len - 1] != ' ') {
                if (out_len >= out_buf.len) break;
                out_buf[out_len] = ' ';
                out_len += 1;
            }
            pending_space = false;
        }
        if (out_len >= out_buf.len) break;
        out_buf[out_len] = c;
        out_len += 1;
    }

    return out_buf[0..out_len];
}

pub fn readClipboardText(out_buf: []u8) ?[]const u8 {
    if (out_buf.len == 0) return null;

    if (builtin.is_test) {
        if (test_clipboard_len == 0) return null;
        const n = @min(test_clipboard_len, out_buf.len);
        @memcpy(out_buf[0..n], test_clipboard_buf[0..n]);
        return out_buf[0..n];
    }

    return zrt.clipboard.readText(out_buf) catch |err| {
        std.debug.print("[ZAWRA-CLIPBOARD] readClipboardText failed: {s}\n", .{@errorName(err)});
        return null;
    };
}

pub fn writeClipboardText(text: []const u8) bool {
    if (text.len == 0) return false;

    if (builtin.is_test) {
        setTestClipboard(text);
        return true;
    }

    zrt.clipboard.writeText(text) catch |err| {
        std.debug.print("[ZAWRA-CLIPBOARD] writeClipboardText failed: {s}\n", .{@errorName(err)});
        return false;
    };
    return true;
}

test "sanitizeSingleLinePaste strips controls and collapses newlines/tabs" {
    var out: [128]u8 = @splat(0);

    try std.testing.expectEqualStrings(
        "https://example.com",
        sanitizeSingleLinePaste("https://example.com", &out),
    );
    try std.testing.expectEqualStrings(
        "hello world",
        sanitizeSingleLinePaste("hello\r\n\tworld\r\n", &out),
    );
    try std.testing.expectEqualStrings(
        "abc def",
        sanitizeSingleLinePaste("\n\t\rabc\t\t\ndef\n", &out),
    );
    try std.testing.expectEqualStrings(
        "clean!",
        sanitizeSingleLinePaste("\x00\x07clean\x1b!\x7f", &out),
    );
    try std.testing.expectEqualStrings(
        "a b",
        sanitizeSingleLinePaste("a\n   b", &out),
    );
}

test "sanitizeSingleLinePaste respects output buffer bound" {
    var small: [5]u8 = @splat(0);
    try std.testing.expectEqualStrings(
        "hello",
        sanitizeSingleLinePaste("hello world", &small),
    );

    var empty: [0]u8 = .{};
    try std.testing.expectEqualStrings(
        "",
        sanitizeSingleLinePaste("hello", &empty),
    );
}

test "readClipboardText returns mock clipboard contents and handles bounds" {
    var out: [32]u8 = @splat(0);

    setTestClipboard("");
    try std.testing.expect(readClipboardText(&out) == null);

    setTestClipboard("https://zawra.dev");
    const got = readClipboardText(&out) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("https://zawra.dev", got);

    var tiny: [5]u8 = @splat(0);
    const truncated = readClipboardText(&tiny) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("https", truncated);

    var empty: [0]u8 = .{};
    try std.testing.expect(readClipboardText(&empty) == null);
}
