//! Zawra Browser — Native File Chooser Bridge
//!
//! Handles WebKit `run-file-chooser` signals via `zrt.dialog.openFile`
//! (XDG Desktop Portal on Linux, NSOpenPanel on macOS, GetOpenFileNameW on Windows)
//! on a background worker thread and forwards selected paths back to
//! `WebKitFileChooserRequest` on the main loop via a mutex-guarded completion queue (zero `g_idle_add`).

const std = @import("std");
const builtin = @import("builtin");
const zrt = @import("zrt");
pub const PortalSymbols = struct {
    webkit_file_chooser_request_select_files: ?*const fn (?*anyopaque, [*c]const [*c]const u8) callconv(.c) void = null,
    webkit_file_chooser_request_cancel: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_file_chooser_request_get_select_multiple: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    g_object_ref: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    g_object_unref: ?*const fn (?*anyopaque) callconv(.c) void = null,
};

const WpeSymbols = PortalSymbols;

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

fn dupeZ(allocator: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const out = try allocator.allocSentinel(u8, s.len, 0);
    @memcpy(out[0..s.len], s);
    return out;
}

pub fn percentDecodeFileUri(allocator: std.mem.Allocator, uri: []const u8) ![:0]u8 {
    const decoded = try zrt.dialog.percentDecodeFileUri(allocator, uri);
    defer allocator.free(decoded);
    return try dupeZ(allocator, decoded);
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

fn deliverFileChooserResult(
    syms: *const WpeSymbols,
    req: *anyopaque,
    allocator: std.mem.Allocator,
    result: *zrt.dialog.OpenFileResult,
) void {
    defer result.deinit(allocator);

    const select_files_fn = syms.webkit_file_chooser_request_select_files orelse {
        cancelAndUnrefFileChooser(syms, req);
        return;
    };

    if (result.cancelled or result.paths.len == 0) {
        cancelAndUnrefFileChooser(syms, req);
        return;
    }

    const c_files = allocator.alloc([*c]const u8, result.paths.len + 1) catch {
        cancelAndUnrefFileChooser(syms, req);
        return;
    };
    defer allocator.free(c_files);

    const z_paths = allocator.alloc(?[:0]u8, result.paths.len) catch {
        cancelAndUnrefFileChooser(syms, req);
        return;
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
        const z = dupeZ(allocator, p) catch |err| {
            if (!builtin.is_test) {
                std.debug.print("[ZAWRA-PORTAL] dupeZ failed for '{s}': {}\n", .{ p, err });
            }
            continue;
        };
        z_paths[count] = z;
        c_files[count] = z.ptr;
        count += 1;
    }
    if (count == 0) {
        cancelAndUnrefFileChooser(syms, req);
        return;
    }
    c_files[count] = null;

    select_files_fn(req, c_files.ptr);
    if (syms.g_object_unref) |unref_fn| {
        unref_fn(req);
    }
}

const FileChooserContext = struct {
    syms: *const WpeSymbols,
    request: *anyopaque,
    multiple: bool,
    allocator: std.mem.Allocator,
    result: ?zrt.dialog.OpenFileResult = null,
    failed: bool = false,
    next: ?*FileChooserContext = null,
};

const SpinLock = struct {
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    fn lock(self: *SpinLock) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
    fn unlock(self: *SpinLock) void {
        self.locked.store(false, .release);
    }
};
pub const WakeCallback = *const fn () void;

var wake_cb: std.atomic.Value(?WakeCallback) = std.atomic.Value(?WakeCallback).init(null);

pub fn setWakeCallback(cb: ?WakeCallback) void {
    wake_cb.store(cb, .release);
}

var completed_mutex: SpinLock = .{};
var completed_head: ?*FileChooserContext = null;
var completed_tail: ?*FileChooserContext = null;

fn enqueueCompleted(ctx: *FileChooserContext) void {
    ctx.next = null;
    {
        completed_mutex.lock();
        defer completed_mutex.unlock();
        if (completed_tail) |tail| {
            tail.next = ctx;
            completed_tail = ctx;
        } else {
            completed_head = ctx;
            completed_tail = ctx;
        }
    }
    if (wake_cb.load(.acquire)) |cb| {
        cb();
    }
}

/// Drain completed file-chooser dialogs on the main thread (replaces `g_idle_add`).
pub fn drainCompleted() void {
    var list: ?*FileChooserContext = null;
    {
        completed_mutex.lock();
        defer completed_mutex.unlock();
        list = completed_head;
        completed_head = null;
        completed_tail = null;
    }
    while (list) |ctx| {
        list = ctx.next;
        const allocator = ctx.allocator;
        defer allocator.destroy(ctx);
        if (ctx.failed or ctx.result == null) {
            cancelAndUnrefFileChooser(ctx.syms, ctx.request);
        } else {
            deliverFileChooserResult(ctx.syms, ctx.request, allocator, &ctx.result.?);
        }
    }
}

fn fileChooserWorker(ctx: *FileChooserContext) void {
    const res = zrt.dialog.openFile(ctx.allocator, .{
        .title = "Select File",
        .multiple = ctx.multiple,
    }) catch |err| {
        std.debug.print("[ZAWRA-PORTAL] zrt.dialog.openFile failed: {}\n", .{err});
        ctx.failed = true;
        enqueueCompleted(ctx);
        return;
    };

    ctx.result = res;
    enqueueCompleted(ctx);
}

pub fn onRunFileChooser(
    _: ?*anyopaque,
    request_ptr: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) c_int {
    const syms = bound_syms orelse {
        if (!builtin.is_test) std.debug.print("[ZAWRA-PORTAL] onRunFileChooser aborted: bound_syms is null\n", .{});
        return 0;
    };
    const req = request_ptr orelse {
        if (!builtin.is_test) std.debug.print("[ZAWRA-PORTAL] onRunFileChooser aborted: request_ptr is null\n", .{});
        return 0;
    };
    const ref_fn = syms.g_object_ref orelse {
        if (!builtin.is_test) std.debug.print("[ZAWRA-PORTAL] onRunFileChooser aborted: g_object_ref symbol is null\n", .{});
        return 0;
    };
    _ = ref_fn(req);

    if (syms.webkit_file_chooser_request_select_files == null) {
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    }

    const multiple = if (syms.webkit_file_chooser_request_get_select_multiple) |multi_fn|
        multi_fn(req) != 0
    else
        false;

    const allocator = std.heap.c_allocator;

    // Run native file dialog on a background thread so the main Wayland/z-runtime loop
    // stays responsive, then enqueue completion for `drainCompleted()` on the main thread.
    if (allocator.create(FileChooserContext)) |ctx| {
        ctx.* = .{
            .syms = syms,
            .request = req,
            .multiple = multiple,
            .allocator = allocator,
        };
        if (std.Thread.spawn(.{}, fileChooserWorker, .{ctx})) |thread| {
            thread.detach();
            return 1;
        } else |err| {
            std.debug.print("[ZAWRA-PORTAL] failed to spawn file chooser thread ({}), falling back to sync\n", .{err});
            allocator.destroy(ctx);
        }
    } else |_| {
        std.debug.print("[ZAWRA-PORTAL] failed to allocate file chooser context, falling back to sync\n", .{});
    }

    // Graceful synchronous fallback when thread spawn is unavailable.
    var result = zrt.dialog.openFile(allocator, .{
        .title = "Select File",
        .multiple = multiple,
    }) catch |err| {
        std.debug.print("[ZAWRA-PORTAL] zrt.dialog.openFile failed: {}\n", .{err});
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };

    deliverFileChooserResult(syms, req, allocator, &result);
    return 1;
}

test "portal: onFileChooserCompleteIdle delivers selected files and cancels cleanly" {
    const MockState = struct {
        var select_calls: usize = 0;
        var cancel_calls: usize = 0;
        var unref_calls: usize = 0;
        var last_first_file_len: usize = 0;

        fn selectFiles(_: ?*anyopaque, files: [*c]const [*c]const u8) callconv(.c) void {
            select_calls += 1;
            if (files != null and files[0] != null) {
                last_first_file_len = std.mem.len(files[0]);
            }
        }
        fn cancel(_: ?*anyopaque) callconv(.c) void {
            cancel_calls += 1;
        }
        fn unref(_: ?*anyopaque) callconv(.c) void {
            unref_calls += 1;
        }
    };

    const alloc = std.testing.allocator;
    var dummy_req: u8 = 0;
    const mock_syms = WpeSymbols{
        .webkit_file_chooser_request_select_files = &MockState.selectFiles,
        .webkit_file_chooser_request_cancel = &MockState.cancel,
        .g_object_unref = &MockState.unref,
    };

    // Case 1: successful selection
    {
        const ctx = try alloc.create(FileChooserContext);
        const paths = try alloc.alloc([]u8, 1);
        paths[0] = try alloc.dupe(u8, "/tmp/demo.txt");
        ctx.* = .{
            .syms = &mock_syms,
            .request = @ptrCast(&dummy_req),
            .multiple = false,
            .allocator = alloc,
            .result = .{ .cancelled = false, .paths = paths },
        };
        enqueueCompleted(ctx);
        drainCompleted();
        try std.testing.expectEqual(@as(usize, 1), MockState.select_calls);
        try std.testing.expectEqual(@as(usize, 0), MockState.cancel_calls);
        try std.testing.expectEqual(@as(usize, 1), MockState.unref_calls);
        try std.testing.expectEqual(@as(usize, "/tmp/demo.txt".len), MockState.last_first_file_len);
    }

    // Case 2: failed/cancelled
    {
        const ctx = try alloc.create(FileChooserContext);
        ctx.* = .{
            .syms = &mock_syms,
            .request = @ptrCast(&dummy_req),
            .multiple = false,
            .allocator = alloc,
            .failed = true,
        };
        enqueueCompleted(ctx);
        drainCompleted();
        try std.testing.expectEqual(@as(usize, 1), MockState.select_calls);
        try std.testing.expectEqual(@as(usize, 1), MockState.cancel_calls);
        try std.testing.expectEqual(@as(usize, 2), MockState.unref_calls);
    }
}
