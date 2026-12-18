const std = @import("std");
const wpe = @import("../wpe.zig");
const storage_ffi = @import("storage_ffi.zig");
const types = @import("types.zig");
const url_nav = @import("url_nav.zig");

const MAX_URL_LEN = types.MAX_URL_LEN;
const warnUrlTruncation = types.warnUrlTruncation;
const getMonotonicNs = types.getMonotonicNs;
const stripUrlUserinfo = url_nav.stripUrlUserinfo;
const settingSetStorage = storage_ffi.settingSetStorage;
const settingGetStorage = storage_ffi.settingGetStorage;
const freeStorageBuffer = storage_ffi.freeStorageBuffer;

pub const DownloadStatus = enum {
    in_progress,
    completed,
    failed,
};

pub const DownloadItem = struct {
    id: u64,
    url_buf: [MAX_URL_LEN]u8 = [_]u8{0} ** MAX_URL_LEN,
    url_len: usize = 0,
    filename_buf: [256]u8 = [_]u8{0} ** 256,
    filename_len: usize = 0,
    dest_path_buf: [512]u8 = [_]u8{0} ** 512,
    dest_path_len: usize = 0,
    received_bytes: u64 = 0,
    progress: f64 = 0.0,
    status: DownloadStatus = .in_progress,
    hovered: bool = false,

    pub fn getUrl(self: *const DownloadItem) []const u8 {
        return self.url_buf[0..self.url_len];
    }

    pub fn setUrl(self: *DownloadItem, url: []const u8) void {
        warnUrlTruncation("DownloadItem.setUrl", url.len, self.url_buf.len);
        const n = @min(url.len, self.url_buf.len);
        @memcpy(self.url_buf[0..n], url[0..n]);
        self.url_len = n;
    }

    pub fn getFilename(self: *const DownloadItem) []const u8 {
        if (self.filename_len == 0) return "download";
        return self.filename_buf[0..self.filename_len];
    }

    pub fn setFilename(self: *DownloadItem, name: []const u8) void {
        const n = @min(name.len, self.filename_buf.len);
        @memcpy(self.filename_buf[0..n], name[0..n]);
        self.filename_len = n;
    }

    pub fn getDestPath(self: *const DownloadItem) []const u8 {
        return self.dest_path_buf[0..self.dest_path_len];
    }

    pub fn setDestPath(self: *DownloadItem, path: []const u8) void {
        const n = @min(path.len, self.dest_path_buf.len);
        @memcpy(self.dest_path_buf[0..n], path[0..n]);
        self.dest_path_len = n;
    }
};

// ── Downloads persistence ────────────────────────────────────────────────────
// BrowserDB has no dedicated downloads table and the C-ABI bridge exposes no
// download FFI, so records are stored as an escaped TSV payload under the
// `downloads` settings key (settings are BrowserDB-backed via `setting:`
// keys). All fields are escaped so URLs/paths containing tab/newline can
// never corrupt the encoding. Writes are throttled: state transitions
// (start / destination / finish / fail / clear) persist immediately, while
// per-frame progress updates persist at most once per second.

pub const DOWNLOADS_STORAGE_KEY = "downloads";
pub const DOWNLOADS_STORAGE_HEADER = "zawra-downloads-v1";
/// Upper bound on records rehydrated at startup (each DownloadItem embeds
/// ~17 KiB of fixed buffers; the downloads page renders 16 anyway).
pub const DOWNLOADS_RESTORE_LIMIT: usize = 64;
/// Minimum spacing between progress-only persistence writes.
pub const DOWNLOADS_SAVE_INTERVAL_NS: i64 = 1_000_000_000;

pub fn downloadStatusCode(status: DownloadStatus) u8 {
    return switch (status) {
        .in_progress => 0,
        .completed => 1,
        .failed => 2,
    };
}

pub fn downloadStatusFromCode(code: u8) ?DownloadStatus {
    return switch (code) {
        0 => .in_progress,
        1 => .completed,
        2 => .failed,
        else => null,
    };
}

pub fn appendDownloadField(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    field: []const u8,
) !void {
    for (field) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            0 => try out.appendSlice(allocator, "\\0"),
            else => try out.append(allocator, ch),
        }
    }
}

pub fn unescapeDownloadField(field: []const u8, out: []u8) []const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < field.len and len < out.len) {
        if (field[i] == '\\' and i + 1 < field.len) {
            out[len] = switch (field[i + 1]) {
                '\\' => '\\',
                't' => '\t',
                'n' => '\n',
                'r' => '\r',
                '0' => 0,
                else => field[i + 1],
            };
            i += 2;
        } else {
            out[len] = field[i];
            i += 1;
        }
        len += 1;
    }
    return out[0..len];
}

/// Serialize the current downloads list into the `downloads` settings key.
/// URL and destination path fields are persisted without userinfo.
pub fn saveDownloads(self: anytype) void {
    self.downloads_last_save_ns = getMonotonicNs();
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(self.allocator);

    payload.appendSlice(self.allocator, DOWNLOADS_STORAGE_HEADER ++ "\n") catch return;
    for (self.downloads.items) |item| {
        var url_buf: [MAX_URL_LEN]u8 = undefined;
        const safe_url = stripUrlUserinfo(item.getUrl(), &url_buf);
        var dest_buf: [512]u8 = undefined;
        const safe_dest = stripUrlUserinfo(item.getDestPath(), &dest_buf);

        var num_buf: [96]u8 = undefined;
        const nums = std.fmt.bufPrint(
            &num_buf,
            "{d}\t{d}\t{d}\t{d:.6}\t",
            .{ item.id, downloadStatusCode(item.status), item.received_bytes, item.progress },
        ) catch return;
        payload.appendSlice(self.allocator, nums) catch return;
        appendDownloadField(&payload, self.allocator, safe_dest) catch return;
        payload.append(self.allocator, '\t') catch return;
        appendDownloadField(&payload, self.allocator, item.getFilename()) catch return;
        payload.append(self.allocator, '\t') catch return;
        appendDownloadField(&payload, self.allocator, safe_url) catch return;
        payload.append(self.allocator, '\n') catch return;
    }
    // settingSetStorage takes a NUL-terminated string.
    payload.append(self.allocator, 0) catch return;
    const value: [:0]const u8 = payload.items[0 .. payload.items.len - 1 :0];
    _ = settingSetStorage(DOWNLOADS_STORAGE_KEY, value.ptr);
}

/// Rehydrate persisted download records (called once from `init`).
pub fn loadDownloads(self: anytype) void {
    var out_len: usize = 0;
    const ptr = settingGetStorage(DOWNLOADS_STORAGE_KEY, &out_len) orelse return;
    defer freeStorageBuffer(ptr, out_len);
    if (out_len == 0) return;

    var lines = std.mem.splitScalar(u8, ptr[0..out_len], '\n');
    const header = lines.next() orelse return;
    if (!std.mem.eql(u8, std.mem.trim(u8, header, " \r"), DOWNLOADS_STORAGE_HEADER)) return;

    var url_buf: [MAX_URL_LEN]u8 = undefined;
    var url_strip: [MAX_URL_LEN]u8 = undefined;
    var dest_buf: [512]u8 = undefined;
    var dest_strip: [512]u8 = undefined;
    var name_buf: [256]u8 = undefined;
    var restored: usize = 0;

    while (lines.next()) |line| {
        if (restored >= DOWNLOADS_RESTORE_LIMIT) break;
        if (line.len == 0) continue;
        var cols = std.mem.splitScalar(u8, line, '\t');
        const id_raw = cols.next() orelse continue;
        const status_raw = cols.next() orelse continue;
        const received_raw = cols.next() orelse continue;
        const progress_raw = cols.next() orelse continue;
        const dest_raw = cols.next() orelse continue;
        const name_raw = cols.next() orelse continue;
        const url_raw = cols.next() orelse continue;

        const id = std.fmt.parseInt(u64, id_raw, 10) catch continue;
        const status_code = std.fmt.parseInt(u8, status_raw, 10) catch continue;
        const status = downloadStatusFromCode(status_code) orelse continue;
        const received = std.fmt.parseInt(u64, received_raw, 10) catch continue;
        const progress = std.fmt.parseFloat(f64, progress_raw) catch continue;

        var item = DownloadItem{ .id = id };
        item.status = status;
        item.received_bytes = received;
        item.progress = @max(0.0, @min(1.0, progress));
        // Re-sanitize on load: payloads written before the userinfo fix
        // (or by a future caller) must not resurrect credentials.
        item.setUrl(stripUrlUserinfo(unescapeDownloadField(url_raw, &url_buf), &url_strip));
        item.setDestPath(stripUrlUserinfo(unescapeDownloadField(dest_raw, &dest_buf), &dest_strip));
        item.setFilename(unescapeDownloadField(name_raw, &name_buf));
        self.downloads.append(self.allocator, item) catch break;
        restored += 1;
    }
}

pub fn handleDownloadEvent(self: anytype, ev: wpe.DownloadEvent) void {
    var existing: ?*DownloadItem = null;
    for (self.downloads.items) |*item| {
        if (item.id == ev.id) {
            existing = item;
            break;
        }
    }
    var persist = false;
    if (existing == null) {
        var new_item = DownloadItem{ .id = ev.id };
        if (ev.url.len > 0) new_item.setUrl(ev.url);
        if (ev.filename.len > 0) new_item.setFilename(ev.filename);
        if (ev.dest_path.len > 0) new_item.setDestPath(ev.dest_path);
        new_item.received_bytes = ev.received_bytes;
        new_item.progress = ev.progress;
        new_item.status = switch (ev.kind) {
            .finished => .completed,
            .failed => .failed,
            else => .in_progress,
        };
        self.downloads.insert(self.allocator, 0, new_item) catch {
            return;
        };
        persist = true;
    } else if (existing) |item| {
        const prev_status = item.status;
        if (ev.url.len > 0) item.setUrl(ev.url);
        if (ev.filename.len > 0) item.setFilename(ev.filename);
        if (ev.dest_path.len > 0) item.setDestPath(ev.dest_path);
        if (ev.received_bytes > 0 or ev.kind == .started) {
            item.received_bytes = ev.received_bytes;
        }
        item.progress = switch (ev.kind) {
            .finished => 1.0,
            else => @max(0.0, @min(1.0, ev.progress)),
        };
        item.status = switch (ev.kind) {
            .finished => .completed,
            .failed => .failed,
            else => .in_progress,
        };
        persist = item.status != prev_status or ev.kind == .destination_decided;
    }
    // Transitions persist immediately; progress-only updates are
    // throttled to at most one write per DOWNLOADS_SAVE_INTERVAL_NS.
    if (persist or getMonotonicNs() - self.downloads_last_save_ns >= DOWNLOADS_SAVE_INTERVAL_NS) {
        saveDownloads(self);
    }
    self.ui_dirty = true;
    self.recomputeLayout();
}

pub fn clearCompletedDownloads(self: anytype) void {
    var removed = false;
    var i: usize = 0;
    while (i < self.downloads.items.len) {
        if (self.downloads.items[i].status != .in_progress) {
            _ = self.downloads.orderedRemove(i);
            removed = true;
        } else {
            i += 1;
        }
    }
    if (removed) saveDownloads(self);
    self.ui_dirty = true;
    self.recomputeLayout();
}

pub fn activeDownloadCount(self: anytype) usize {
    var count: usize = 0;
    for (self.downloads.items) |item| {
        if (item.status == .in_progress) count += 1;
    }
    return count;
}
