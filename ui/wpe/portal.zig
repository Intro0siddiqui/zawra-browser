//! Zawra Browser — Native File Chooser Bridge
//!
//! Handles WebKit `run-file-chooser` signals via `zrt.dialog.openFile`
//! (XDG Desktop Portal on Linux, NSOpenPanel on macOS, GetOpenFileNameW on Windows)
//! and forwards selected paths back to `WebKitFileChooserRequest`.

const std = @import("std");
const zrt = @import("zrt");
const symbols = @import("symbols.zig");
const WpeSymbols = symbols.WpeSymbols;

var bound_syms: ?*const WpeSymbols = null;

pub fn bindSymbols(s: ?*const WpeSymbols) void {
    bound_syms = s;
}

pub fn sanitizeDbusUniqueName(unique_name: []const u8, out_buf: []u8) []const u8 {
    if (out_buf.len == 0) return "";
    var src = unique_name;
    if (src.len > 0 and src[0] == ':') {
        src = src[1..];
    }
    const copy_len = @min(src.len, out_buf.len);
    for (src[0..copy_len], 0..) |ch, i| {
        out_buf[i] = if (ch == '.') '_' else ch;
    }
    return out_buf[0..copy_len];
}

pub fn percentDecodeFileUri(allocator: std.mem.Allocator, uri: []const u8) ![:0]u8 {
    const decoded = try zrt.dialog.percentDecodeFileUri(allocator, uri);
    defer allocator.free(decoded);
    return try allocator.dupeZ(u8, decoded);
}

fn cancelAndUnrefFileChooser(syms: *const WpeSymbols, request: ?*anyopaque) void {
    const req = request orelse return;
    if (syms.webkit_file_chooser_request_cancel) |cancel_fn| {
        cancel_fn(req);
    }
    if (syms.g_object_unref) |unref_fn| {
        unref_fn(req);
    }
}

pub fn onRunFileChooser(
    _: ?*anyopaque,
    request_ptr: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) c_int {
    const syms = bound_syms orelse return 0;
    const req = request_ptr orelse return 0;
    const ref_fn = syms.g_object_ref orelse return 0;
    _ = ref_fn(req);

    const select_files_fn = syms.webkit_file_chooser_request_select_files orelse {
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };

    const multiple = if (syms.webkit_file_chooser_request_get_select_multiple) |multi_fn|
        multi_fn(req) != 0
    else
        false;

    const allocator = std.heap.page_allocator;
    var result = zrt.dialog.openFile(allocator, .{
        .title = "Select File",
        .multiple = multiple,
    }) catch |err| {
        std.debug.print("[ZAWRA-PORTAL] zrt.dialog.openFile failed: {}\n", .{err});
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };
    defer result.deinit(allocator);

    if (result.cancelled or result.paths.len == 0) {
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    }

    const c_files = allocator.alloc(?[*:0]const u8, result.paths.len + 1) catch {
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };
    defer allocator.free(c_files);

    const z_paths = allocator.alloc(?[:0]u8, result.paths.len) catch {
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };
    @memset(z_paths, null);
    defer {
        for (z_paths) |maybe_p| {
            if (maybe_p) |p| allocator.free(p);
        }
        allocator.free(z_paths);
    }

    var count: usize = 0;
    for (result.paths) |p| {
        const z = allocator.dupeZ(u8, p) catch continue;
        z_paths[count] = z;
        c_files[count] = z.ptr;
        count += 1;
    }
    if (count == 0) {
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    }
    c_files[count] = null;

    select_files_fn(req, c_files.ptr);
    if (syms.g_object_unref) |unref_fn| {
        unref_fn(req);
    }
    return 1;
}
