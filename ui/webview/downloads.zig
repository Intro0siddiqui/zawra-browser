//! Zawra Browser — WebKit Download Bridge
//!
//! Handles WebKit `download-started` and per-download GLib signal callbacks,
//! sanitizing suggested filenames and deduplicating destination paths.

const std = @import("std");
const builtin = @import("builtin");
const zrt = @import("zrt");
const symbols = @import("symbols.zig");
const pdf_scheme = @import("pdf_scheme.zig");
const engine_ctrl = if (builtin.is_test) struct {} else @import("../engine/controller.zig");
const WpeSymbols = symbols.WpeSymbols;
const GError = symbols.GError;

pub const InlinePdfReadyCallback = *const fn (tab_id: u32, viewer_url: [:0]const u8) void;

pub const MAX_ACTIVE_DOWNLOADS: usize = 64;
const MAX_OPEN_PATH_LEN: usize = 4096;

pub var test_cancel_download_count: u32 = 0;
pub var test_open_download_count: u32 = 0;
pub var test_show_folder_count: u32 = 0;

var bound_syms: ?*const WpeSymbols = null;
var inline_pdf_ready_callback: ?InlinePdfReadyCallback = null;

const ActiveDownloadLock = struct {
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    fn lock(self: *ActiveDownloadLock) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
    fn unlock(self: *ActiveDownloadLock) void {
        self.locked.store(false, .release);
    }
};

const ActiveDownloadEntry = struct {
    in_use: bool = false,
    id: u32 = 0,
    dl_ptr: ?*anyopaque = null,
};

var active_downloads_lock: ActiveDownloadLock = .{};
var active_downloads: [MAX_ACTIVE_DOWNLOADS]ActiveDownloadEntry = @splat(.{});

fn trackActiveDownload(download_id: u32, dl_ptr: ?*anyopaque) void {
    const ptr = dl_ptr orelse return;
    active_downloads_lock.lock();
    defer active_downloads_lock.unlock();

    for (&active_downloads) |*entry| {
        if (entry.in_use and entry.id == download_id) {
            entry.dl_ptr = ptr;
            return;
        }
    }
    for (&active_downloads) |*entry| {
        if (!entry.in_use) {
            entry.* = .{
                .in_use = true,
                .id = download_id,
                .dl_ptr = ptr,
            };
            return;
        }
    }
}

fn untrackActiveDownload(download_id: u32) void {
    active_downloads_lock.lock();
    defer active_downloads_lock.unlock();

    for (&active_downloads) |*entry| {
        if (entry.in_use and entry.id == download_id) {
            entry.* = .{};
            return;
        }
    }
}

fn lookupActiveDownload(download_id: u32) ?*anyopaque {
    active_downloads_lock.lock();
    defer active_downloads_lock.unlock();

    for (&active_downloads) |*entry| {
        if (entry.in_use and entry.id == download_id) {
            return entry.dl_ptr;
        }
    }
    return null;
}

/// Cancel an active WebKit download by its tracked `download_id`.
/// Returns `true` if an active download entry was found and cancel was dispatched.
pub fn cancelDownload(download_id: u32) bool {
    const dl = lookupActiveDownload(download_id) orelse return false;
    test_cancel_download_count += 1;
    if (bound_syms) |syms| {
        if (syms.webkit_download_cancel) |cancel_fn| {
            cancel_fn(dl);
        }
    }
    return true;
}

fn isValidOpenPath(path: []const u8) bool {
    if (path.len == 0 or path.len >= MAX_OPEN_PATH_LEN) return false;
    for (path) |ch| {
        if (ch < 0x20 or ch == 0x7f) return false;
    }
    return true;
}

fn parentDirectory(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| {
        if (slash == 0) return "/";
        return path[0..slash];
    }
    return path;
}

fn openTargetDetached(target: []const u8) bool {
    if (target.len == 0 or target.len >= MAX_OPEN_PATH_LEN) return false;
    zrt.process.openUri(target) catch |err| {
        std.debug.print("[ZAWRA-DOWNLOAD] openTargetDetached failed for '{s}': {s}\n", .{ target, @errorName(err) });
        return false;
    };
    return true;
}

/// Open a downloaded file using `xdg-open` (detached) after validating the path.
pub fn openDownloadFile(path: []const u8) bool {
    if (!isValidOpenPath(path)) return false;
    test_open_download_count += 1;
    if (builtin.is_test) return true;
    return openTargetDetached(path);
}

/// Show a downloaded file's containing directory using `xdg-open` (detached).
/// Falls back to `path` itself when no `/` separator is present.
pub fn showDownloadInFolder(path: []const u8) bool {
    if (!isValidOpenPath(path)) return false;
    const dir = parentDirectory(path);
    test_show_folder_count += 1;
    if (builtin.is_test) return true;
    return openTargetDetached(dir);
}

pub fn bindSymbols(s: ?*const WpeSymbols) void {
    bound_syms = s;
}

pub fn setInlinePdfReadyCallback(cb: ?InlinePdfReadyCallback) void {
    inline_pdf_ready_callback = cb;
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

fn sanitizeFilenameZig(suggested: []const u8, out_buf: []u8) []const u8 {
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

pub fn sanitizeFilename(suggested: []const u8, out_buf: []u8) []const u8 {
    if (out_buf.len == 0) return "";
    if (comptime builtin.is_test) {
        return sanitizeFilenameZig(suggested, out_buf);
    }
    if (std.mem.indexOfScalar(u8, suggested, 0) != null) {
        std.log.err(
            "[ZAWRA-DOWNLOAD] sanitizeFilename: suggested filename contains interior NUL byte; falling back to pure-Zig sanitizer",
            .{},
        );
        return sanitizeFilenameZig(suggested, out_buf);
    }
    var suggested_z_buf: [1024]u8 = undefined;
    const suggested_z = bufPrintZ(&suggested_z_buf, "{s}", .{suggested}) catch |err| {
        std.log.err(
            "[ZAWRA-DOWNLOAD] sanitizeFilename: failed to NUL-terminate suggested filename (len={d}): {}; falling back to pure-Zig sanitizer",
            .{ suggested.len, err },
        );
        return sanitizeFilenameZig(suggested, out_buf);
    };
    return engine_ctrl.sanitizeFilename(suggested_z.ptr, out_buf) catch |err| {
        std.log.err(
            "[ZAWRA-DOWNLOAD] engine_ctrl.sanitizeFilename failed (len={d}, out_cap={d}): {}; falling back to pure-Zig sanitizer",
            .{ suggested.len, out_buf.len, err },
        );
        return sanitizeFilenameZig(suggested, out_buf);
    };
}

fn getDownloadUri(download: ?*anyopaque) []const u8 {
    const syms = bound_syms orelse return "";
    const dl = download orelse return "";
    const get_req = syms.webkit_download_get_request orelse return "";
    const get_uri = syms.webkit_uri_request_get_uri orelse return "";
    const req = get_req(dl) orelse return "";
    if (get_uri(req)) |u| {
        return std.mem.span(u);
    }
    return "";
}

fn bufPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    if (buf.len == 0) return error.NoSpaceLeft;
    const s = try std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

fn formatDownloadDestination(buf: []u8, dir: []const u8, name: []const u8, attempt: usize) ![:0]u8 {
    if (attempt == 0)
        return bufPrintZ(buf, "{s}/{s}", .{ dir, name });
    // Insert the dedup suffix before the extension: same.txt -> "same (1).txt"
    // (a leading dot is a hidden-file prefix, not an extension).
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
        if (dot > 0 and dot + 1 < name.len)
            return bufPrintZ(buf, "{s}/{s} ({d}){s}", .{ dir, name[0..dot], attempt, name[dot..] });
    }
    return bufPrintZ(buf, "{s}/{s} ({d})", .{ dir, name, attempt });
}

fn onDownloadDecideDestination(
    download: ?*anyopaque,
    suggested_filename: ?[*:0]const u8,
    _: ?*anyopaque,
) callconv(.c) c_int {
    const syms = bound_syms orelse return 0;
    const dl = download orelse return 0;
    const raw_name = if (suggested_filename) |sf| std.mem.span(sf) else "";

    var safe_name_buf: [256]u8 = undefined;
    const safe_name = sanitizeFilename(raw_name, &safe_name_buf);

    const dl_id: u64 = @intFromPtr(dl);
    if (pdf_scheme.isInlinePdfDownload(dl_id)) {
        const alloc = std.heap.c_allocator;
        const tmp_dir = zrt.dirs.tempDir(alloc) catch null;
        defer if (tmp_dir) |t| alloc.free(t);
        const base_dir = tmp_dir orelse "/tmp";
        var dest_buf: [1024]u8 = undefined;
        const dest_z = bufPrintZ(&dest_buf, "{s}/zawra-pdf-{d}-{x}.pdf", .{
            base_dir,
            zrt.process.pid(),
            dl_id,
        }) catch return 0;
        if (pdf_scheme.setInlinePdfDownloadDest(dl_id, dest_z, safe_name)) {
            if (syms.webkit_download_set_destination) |set_dest| {
                set_dest(dl, dest_z.ptr);
            }
            return 1;
        }
        return 0;
    }

    const alloc = std.heap.c_allocator;
    const dl_dir = zrt.dirs.downloadsDir(alloc) catch null;
    defer if (dl_dir) |d| alloc.free(d);
    const tmp_dir = if (dl_dir == null) zrt.dirs.tempDir(alloc) catch null else null;
    defer if (tmp_dir) |t| alloc.free(t);
    const downloads_dir = dl_dir orelse tmp_dir orelse "/tmp";
    zrt.fs.createDirAll(downloads_dir) catch |err| {
        std.debug.print("[ZAWRA-DOWNLOADS] zrt.fs.createDirAll failed for {s}: {}\n", .{ downloads_dir, err });
    };
    var dir_buf: [512]u8 = undefined;
    const downloads_dir_z = bufPrintZ(&dir_buf, "{s}", .{downloads_dir}) catch return 0;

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
    const syms = bound_syms orelse return;
    const dl = download orelse return;
    if (pdf_scheme.isInlinePdfDownload(@intFromPtr(dl))) return;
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
    const syms = bound_syms orelse return;
    const dl = download orelse return;
    untrackActiveDownload(@truncate(@intFromPtr(dl)));
    var pdf_url_buf: [1024]u8 = undefined;
    if (pdf_scheme.finishInlinePdfDownload(@intFromPtr(dl), &pdf_url_buf)) |ready| {
        if (inline_pdf_ready_callback) |cb| {
            cb(ready.tab_id, ready.viewer_url);
        }
        return;
    }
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
    const syms = bound_syms orelse return;
    const dl = download orelse return;
    untrackActiveDownload(@truncate(@intFromPtr(dl)));
    if (pdf_scheme.failInlinePdfDownload(@intFromPtr(dl))) return;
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

pub fn onDownloadStarted(
    _: ?*anyopaque,
    download: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const syms = bound_syms orelse return;
    const dl = download orelse return;
    trackActiveDownload(@truncate(@intFromPtr(dl)), dl);
    if (syms.g_signal_connect_data) |connect_sig| {
        _ = connect_sig(dl, "decide-destination", @ptrCast(&onDownloadDecideDestination), null, null, 0);
        _ = connect_sig(dl, "received-data", @ptrCast(&onDownloadReceivedData), null, null, 0);
        _ = connect_sig(dl, "finished", @ptrCast(&onDownloadFinished), null, null, 0);
        _ = connect_sig(dl, "failed", @ptrCast(&onDownloadFailed), null, null, 0);
    }
    if (pdf_scheme.attachPendingRemotePdf(getDownloadUri(dl), @intFromPtr(dl))) return;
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

test "sanitizeFilename strips path separators and traversal" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("report.pdf", sanitizeFilename("../../etc/report.pdf", &buf));
    try std.testing.expectEqualStrings("archive.tar.gz", sanitizeFilename("/tmp/dir/archive.tar.gz", &buf));
    try std.testing.expectEqualStrings("download", sanitizeFilename("../../..", &buf));
    try std.testing.expectEqualStrings("download", sanitizeFilename("", &buf));
}

test "openDownloadFile and showDownloadInFolder validate paths and update counters" {
    test_open_download_count = 0;
    test_show_folder_count = 0;

    // Valid paths
    try std.testing.expect(openDownloadFile("/home/user/Downloads/report.pdf"));
    try std.testing.expectEqual(@as(u32, 1), test_open_download_count);

    try std.testing.expect(showDownloadInFolder("/home/user/Downloads/report.pdf"));
    try std.testing.expectEqual(@as(u32, 1), test_show_folder_count);

    // Fallback when no '/' is present
    try std.testing.expect(showDownloadInFolder("report.pdf"));
    try std.testing.expectEqual(@as(u32, 2), test_show_folder_count);

    // Parent directory helper checks
    try std.testing.expectEqualStrings("/home/user/Downloads", parentDirectory("/home/user/Downloads/report.pdf"));
    try std.testing.expectEqualStrings("/", parentDirectory("/report.pdf"));
    try std.testing.expectEqualStrings("report.pdf", parentDirectory("report.pdf"));

    // Empty and control-byte rejection
    try std.testing.expect(!openDownloadFile(""));
    try std.testing.expect(!openDownloadFile("/tmp/bad\nfile.pdf"));
    try std.testing.expect(!openDownloadFile("/tmp/bad\x00file.pdf"));
    try std.testing.expect(!openDownloadFile("/tmp/bad\x7ffile.pdf"));
    try std.testing.expectEqual(@as(u32, 1), test_open_download_count);

    try std.testing.expect(!showDownloadInFolder(""));
    try std.testing.expect(!showDownloadInFolder("/tmp/bad\rfile.pdf"));
    try std.testing.expect(!showDownloadInFolder("/tmp/bad\tfile.pdf"));
    try std.testing.expectEqual(@as(u32, 2), test_show_folder_count);
}

test "cancelDownload dispatches webkit_download_cancel and tracks active downloads" {
    const Hooks = struct {
        var cancel_calls: u32 = 0;
        var last_ptr: ?*anyopaque = null;
        fn onCancel(ptr: ?*anyopaque) callconv(.c) void {
            cancel_calls += 1;
            last_ptr = ptr;
        }
    };

    var mock_syms: WpeSymbols = .{
        .webkit_download_cancel = Hooks.onCancel,
    };
    bindSymbols(&mock_syms);
    defer bindSymbols(null);

    test_cancel_download_count = 0;
    try std.testing.expect(!cancelDownload(999));
    try std.testing.expectEqual(@as(u32, 0), test_cancel_download_count);

    var dummy_dl: u8 = 0;
    const dl_ptr: ?*anyopaque = @ptrCast(&dummy_dl);
    const dl_id: u32 = 42;
    trackActiveDownload(dl_id, dl_ptr);
    defer untrackActiveDownload(dl_id);

    try std.testing.expect(cancelDownload(dl_id));
    try std.testing.expectEqual(@as(u32, 1), test_cancel_download_count);
    try std.testing.expectEqual(@as(u32, 1), Hooks.cancel_calls);
    try std.testing.expectEqual(dl_ptr, Hooks.last_ptr);

    untrackActiveDownload(dl_id);
    try std.testing.expect(!cancelDownload(dl_id));
    try std.testing.expectEqual(@as(u32, 1), test_cancel_download_count);
}
