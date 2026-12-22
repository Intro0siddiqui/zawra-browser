const std = @import("std");
const builtin = @import("builtin");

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

const c_linux = struct {
    extern "c" fn pipe2(fds: *[2]c_int, flags: c_int) c_int;
    extern "c" fn fork() c_int;
    extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn read(fd: c_int, data: [*]u8, count: usize) isize;
    extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn _exit(status: c_int) noreturn;
    extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
};

fn readFromCommand(argv: [*:null]const ?[*:0]const u8, out_buf: []u8) ?[]const u8 {
    if (out_buf.len == 0) return null;

    const O_CLOEXEC: c_int = 0o2000000;
    var fds: [2]c_int = .{ -1, -1 };
    if (c_linux.pipe2(&fds, O_CLOEXEC) != 0) return null;

    const pid = c_linux.fork();
    if (pid < 0) {
        _ = c_linux.close(fds[0]);
        _ = c_linux.close(fds[1]);
        return null;
    }

    if (pid == 0) {
        _ = c_linux.dup2(fds[1], 1);
        _ = c_linux.close(fds[0]);
        _ = c_linux.close(fds[1]);
        const cmd = argv[0] orelse c_linux._exit(127);
        _ = c_linux.execvp(cmd, argv);
        c_linux._exit(127);
    }

    _ = c_linux.close(fds[1]);

    var total: usize = 0;
    while (total < out_buf.len) {
        const remaining = out_buf.len - total;
        const n = c_linux.read(fds[0], out_buf[total..].ptr, remaining);
        if (n <= 0) break;
        total += @intCast(n);
    }

    _ = c_linux.close(fds[0]);

    var status: c_int = 0;
    _ = c_linux.waitpid(pid, &status, 0);

    const exited_ok = (status & 0x7f) == 0 and ((status >> 8) & 0xff) == 0;
    if (!exited_ok or total == 0) return null;

    return out_buf[0..total];
}

pub fn readClipboardText(out_buf: []u8) ?[]const u8 {
    if (out_buf.len == 0) return null;

    if (builtin.is_test) {
        if (test_clipboard_len == 0) return null;
        const n = @min(test_clipboard_len, out_buf.len);
        @memcpy(out_buf[0..n], test_clipboard_buf[0..n]);
        return out_buf[0..n];
    }

    if (builtin.os.tag == .linux) {
        const wl_args = [_:null]?[*:0]const u8{ "wl-paste", "--no-newline" };
        if (readFromCommand(&wl_args, out_buf)) |text| {
            return text;
        }
        const xclip_args = [_:null]?[*:0]const u8{ "xclip", "-o", "-selection", "clipboard" };
        return readFromCommand(&xclip_args, out_buf);
    }

    return null;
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
