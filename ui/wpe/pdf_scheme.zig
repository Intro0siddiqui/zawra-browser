//! Zawra Browser — Offline `zawra://pdf` URI Scheme Handler
//!
//! Serves the built-in PDF viewer HTML shell and locally staged `@embedpdf/pdfium`
//! WASM assets (`pdfium.wasm`, `index.browser.js`), plus token-gated local PDF
//! files (`zawra://pdf/doc?id=<token>`) with zero CDN fetches.

const std = @import("std");
const zrt = @import("zrt");
const symbols = @import("symbols.zig");
const WpeSymbols = symbols.WpeSymbols;

const PDF_VIEWER_HTML = @embedFile("../assets/pdf_viewer.html");
const PDF_VIEWER_JS = @embedFile("../assets/pdf_viewer.js");
const MAX_LOCAL_PDF_BYTES: usize = 128 * 1024 * 1024;
const MAX_PDFIUM_ASSET_BYTES: usize = 32 * 1024 * 1024;
const MAX_DOC_TOKENS: usize = 16;
const MAX_PENDING_REMOTE_PDFS: usize = 8;

const DocSlot = struct {
    in_use: bool = false,
    token: u64 = 0,
    delete_on_evict: bool = false,
    path_len: usize = 0,
    path: [1024]u8 = undefined,
    source_url_len: usize = 0,
    source_url: [2048]u8 = @splat(0),
};

const PendingRemotePdf = struct {
    in_use: bool = false,
    tab_id: u32 = 0,
    download_id: u64 = 0,
    uri_len: usize = 0,
    uri: [2048]u8 = undefined,
    dest_len: usize = 0,
    dest: [1024]u8 = undefined,
    name_len: usize = 0,
    name: [256]u8 = undefined,
};

pub const FinishedRemotePdf = struct {
    tab_id: u32,
    viewer_url: [:0]const u8,
};

var bound_syms: ?*const WpeSymbols = null;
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
var doc_mutex: SpinLock = .{};
var doc_slots: [MAX_DOC_TOKENS]DocSlot = @splat(.{});
var pending_remote_pdfs: [MAX_PENDING_REMOTE_PDFS]PendingRemotePdf = @splat(.{});
var next_token_id: u64 = 1;

pub fn bindSymbols(s: ?*const WpeSymbols) void {
    bound_syms = s;
}

fn unlinkPathBestEffort(path: []const u8) void {
    if (path.len == 0 or path.len >= 1025) return;
    var zbuf: [1025]u8 = undefined;
    @memcpy(zbuf[0..path.len], path);
    zbuf[path.len] = 0;
    _ = std.c.unlink(zbuf[0..path.len :0].ptr);
}

pub fn deinit() void {
    doc_mutex.lock();
    defer doc_mutex.unlock();
    for (&doc_slots) |*slot| {
        if (slot.in_use and slot.delete_on_evict) {
            unlinkPathBestEffort(slot.path[0..@min(slot.path_len, slot.path.len)]);
        }
        slot.* = .{};
    }
    for (&pending_remote_pdfs) |*p| {
        if (p.in_use and p.dest_len > 0) {
            unlinkPathBestEffort(p.dest[0..@min(p.dest_len, p.dest.len)]);
        }
        p.* = .{};
    }
}

fn registerLocalPdfPathInternal(path: []const u8, source_url: []const u8, delete_on_evict: bool) ?u64 {
    if (path.len == 0 or path.len > 1024) return null;
    const token = next_token_id;
    next_token_id +%= 1;
    if (next_token_id == 0) next_token_id = 1;

    const slot_idx: usize = @intCast((token - 1) % MAX_DOC_TOKENS);
    var slot = &doc_slots[slot_idx];
    if (slot.in_use and slot.delete_on_evict) {
        unlinkPathBestEffort(slot.path[0..@min(slot.path_len, slot.path.len)]);
    }
    slot.in_use = true;
    slot.token = token;
    slot.delete_on_evict = delete_on_evict;
    slot.path_len = path.len;
    @memcpy(slot.path[0..path.len], path);
    const src_len = @min(source_url.len, slot.source_url.len);
    slot.source_url_len = src_len;
    if (src_len > 0) {
        @memcpy(slot.source_url[0..src_len], source_url[0..src_len]);
    }
    return token;
}

/// Register a local filesystem PDF path behind an opaque numeric token for `zawra://pdf/doc?id=<token>`.
pub fn registerLocalPdfPath(path: []const u8) ?u64 {
    return registerLocalPdfPathWithSource(path, "");
}

/// Register a local filesystem PDF path along with its original `file://` or `http(s)://` URL
/// so session persistence can restore the real source instead of the ephemeral token URL.
pub fn registerLocalPdfPathWithSource(path: []const u8, source_url: []const u8) ?u64 {
    doc_mutex.lock();
    defer doc_mutex.unlock();
    return registerLocalPdfPathInternal(path, source_url, false);
}

/// Resolve an ephemeral `zawra://pdf/?id=<token>` URL back to its original source URL.
pub fn resolveSourceUrl(viewer_url: []const u8, out_buf: []u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, viewer_url, "zawra://pdf")) return null;
    const q_idx = std.mem.indexOfScalar(u8, viewer_url, '?') orelse return null;
    const query = viewer_url[q_idx + 1 ..];
    var it = std.mem.splitScalar(u8, query, '&');
    var token: ?u64 = null;
    while (it.next()) |pair| {
        if (std.mem.startsWith(u8, pair, "id=")) {
            token = std.fmt.parseInt(u64, pair[3..], 10) catch return null;
            break;
        }
    }
    const tok = token orelse return null;
    if (tok == 0) return null;

    doc_mutex.lock();
    defer doc_mutex.unlock();
    for (&doc_slots) |*slot| {
        if (slot.in_use and slot.token == tok) {
            if (slot.source_url_len > 0) {
                const src = slot.source_url[0..@min(slot.source_url_len, slot.source_url.len)];
                if (src.len > out_buf.len) return null;
                @memcpy(out_buf[0..src.len], src);
                return out_buf[0..src.len];
            }
            return null;
        }
    }
    return null;
}

fn percentEncodeAppend(out_buf: []u8, start_pos: usize, input: []const u8) ?usize {
    var pos = start_pos;
    const hex = "0123456789ABCDEF";
    for (input) |b| {
        const unreserved = std.ascii.isAlphanumeric(b) or b == '-' or b == '_' or b == '.' or b == '~';
        if (unreserved) {
            if (pos + 1 >= out_buf.len) return null;
            out_buf[pos] = b;
            pos += 1;
        } else {
            if (pos + 3 >= out_buf.len) return null;
            out_buf[pos] = '%';
            out_buf[pos + 1] = hex[b >> 4];
            out_buf[pos + 2] = hex[b & 0x0F];
            pos += 3;
        }
    }
    return pos;
}

/// Queue an inline HTTP/HTTPS PDF response to be streamed via WebKitDownload into a
/// private temp file and opened same-origin at `zawra://pdf/?id=<token>` (avoiding CORS).
pub fn registerPendingRemotePdf(uri: []const u8, tab_id: u32) bool {
    if (uri.len == 0 or uri.len > 2048 or tab_id == 0) return false;
    doc_mutex.lock();
    defer doc_mutex.unlock();

    for (&pending_remote_pdfs) |*p| {
        if (!p.in_use) {
            p.* = .{};
            p.in_use = true;
            p.tab_id = tab_id;
            p.uri_len = uri.len;
            @memcpy(p.uri[0..uri.len], uri);
            return true;
        }
    }
    return false;
}

pub fn attachPendingRemotePdf(uri: []const u8, download_id: u64) bool {
    if (uri.len == 0 or download_id == 0) return false;
    doc_mutex.lock();
    defer doc_mutex.unlock();

    for (&pending_remote_pdfs) |*p| {
        if (p.in_use and p.download_id == 0 and p.uri_len == uri.len and std.mem.eql(u8, p.uri[0..p.uri_len], uri)) {
            p.download_id = download_id;
            return true;
        }
    }
    return false;
}

pub fn isInlinePdfDownload(download_id: u64) bool {
    if (download_id == 0) return false;
    doc_mutex.lock();
    defer doc_mutex.unlock();

    for (&pending_remote_pdfs) |*p| {
        if (p.in_use and p.download_id == download_id) return true;
    }
    return false;
}

pub fn setInlinePdfDownloadDest(download_id: u64, dest_path: []const u8, filename: []const u8) bool {
    if (download_id == 0 or dest_path.len == 0 or dest_path.len > 1024) return false;
    doc_mutex.lock();
    defer doc_mutex.unlock();

    for (&pending_remote_pdfs) |*p| {
        if (p.in_use and p.download_id == download_id) {
            p.dest_len = dest_path.len;
            @memcpy(p.dest[0..dest_path.len], dest_path);
            const copy_name = @min(filename.len, p.name.len);
            p.name_len = copy_name;
            if (copy_name > 0) @memcpy(p.name[0..copy_name], filename[0..copy_name]);
            return true;
        }
    }
    return false;
}

pub fn finishInlinePdfDownload(download_id: u64, out_url_buf: []u8) ?FinishedRemotePdf {
    if (download_id == 0 or out_url_buf.len < 32) return null;
    doc_mutex.lock();
    defer doc_mutex.unlock();

    for (&pending_remote_pdfs) |*p| {
        if (p.in_use and p.download_id == download_id) {
            const tab_id = p.tab_id;
            const dest = p.dest[0..@min(p.dest_len, p.dest.len)];
            const name = p.name[0..@min(p.name_len, p.name.len)];
            const src_uri = p.uri[0..@min(p.uri_len, p.uri.len)];
            defer p.* = .{};

            if (dest.len == 0) return null;
            const token = registerLocalPdfPathInternal(dest, src_uri, true) orelse {
                unlinkPathBestEffort(dest);
                return null;
            };
            const head = std.fmt.bufPrint(out_url_buf[0 .. out_url_buf.len - 1], "zawra://pdf/?id={d}", .{token}) catch return null;
            var pos = head.len;
            if (name.len > 0) {
                const name_prefix = "&name=";
                if (pos + name_prefix.len < out_url_buf.len - 1) {
                    @memcpy(out_url_buf[pos .. pos + name_prefix.len], name_prefix);
                    if (percentEncodeAppend(out_url_buf[0 .. out_url_buf.len - 1], pos + name_prefix.len, name)) |new_pos| {
                        pos = new_pos;
                    }
                }
            }
            out_url_buf[pos] = 0;
            return .{
                .tab_id = tab_id,
                .viewer_url = out_url_buf[0..pos :0],
            };
        }
    }
    return null;
}

pub fn failInlinePdfDownload(download_id: u64) bool {
    if (download_id == 0) return false;
    doc_mutex.lock();
    defer doc_mutex.unlock();

    for (&pending_remote_pdfs) |*p| {
        if (p.in_use and p.download_id == download_id) {
            if (p.dest_len > 0) {
                unlinkPathBestEffort(p.dest[0..@min(p.dest_len, p.dest.len)]);
            }
            p.* = .{};
            return true;
        }
    }
    return false;
}

pub fn lookupLocalPdfPath(token: u64, out_buf: []u8) ?[]const u8 {
    if (token == 0) return null;
    doc_mutex.lock();
    defer doc_mutex.unlock();

    for (&doc_slots) |*slot| {
        if (slot.in_use and slot.token == token) {
            if (slot.path_len > out_buf.len) return null;
            @memcpy(out_buf[0..slot.path_len], slot.path[0..slot.path_len]);
            return out_buf[0..slot.path_len];
        }
    }
    return null;
}

/// Returns true when a response MIME type or URI indicates an inline PDF document
/// that should be handed to `zawra://pdf`.
pub fn isInlinePdfResponse(mime_type: []const u8, uri: []const u8) bool {
    if (std.mem.startsWith(u8, uri, "zawra://")) return false;
    const trimmed_mime = std.mem.trim(u8, mime_type, " \t");
    if (std.ascii.eqlIgnoreCase(trimmed_mime, "application/pdf") or
        std.ascii.eqlIgnoreCase(trimmed_mime, "application/x-pdf"))
    {
        return true;
    }
    if (std.mem.startsWith(u8, uri, "file://") or
        std.ascii.eqlIgnoreCase(trimmed_mime, "application/octet-stream"))
    {
        const no_frag = uri[0..(std.mem.indexOfScalar(u8, uri, '#') orelse uri.len)];
        const no_query = no_frag[0..(std.mem.indexOfScalar(u8, no_frag, '?') orelse no_frag.len)];
        if (no_query.len >= 4 and std.ascii.eqlIgnoreCase(no_query[no_query.len - 4 ..], ".pdf")) {
            return true;
        }
    }
    return false;
}

/// Build the `zawra://pdf?...` navigation URL for an intercepted PDF URI.
/// For `file://` URIs, registers the decoded local path behind a token so the viewer
/// fetches from `zawra://pdf/doc?id=<token>` without broad `file://` privileges.
pub fn buildViewerUrl(uri: []const u8, out_buf: []u8) ?[]const u8 {
    if (std.mem.startsWith(u8, uri, "file://")) {
        const decoded = zrt.dialog.percentDecodeFileUri(std.heap.c_allocator, uri) catch return null;
        defer std.heap.c_allocator.free(decoded);
        const token = registerLocalPdfPathWithSource(decoded, uri) orelse return null;
        return std.fmt.bufPrint(out_buf, "zawra://pdf/?id={d}", .{token}) catch null;
    }
    var pos: usize = 0;
    const prefix = "zawra://pdf/?src=";
    if (prefix.len >= out_buf.len) return null;
    @memcpy(out_buf[0..prefix.len], prefix);
    pos = prefix.len;
    const hex = "0123456789ABCDEF";
    for (uri) |b| {
        const unreserved = std.ascii.isAlphanumeric(b) or b == '-' or b == '_' or b == '.' or b == '~';
        if (unreserved) {
            if (pos + 1 >= out_buf.len) return null;
            out_buf[pos] = b;
            pos += 1;
        } else {
            if (pos + 3 >= out_buf.len) return null;
            out_buf[pos] = '%';
            out_buf[pos + 1] = hex[b >> 4];
            out_buf[pos + 2] = hex[b & 0x0F];
            pos += 3;
        }
    }
    return out_buf[0..pos];
}

pub const Route = union(enum) {
    viewer_html,
    viewer_js,
    pdfium_js,
    pdfium_wasm,
    local_doc: u64,
    not_found,
};

pub fn classifyUri(uri: []const u8) Route {
    if (!std.mem.startsWith(u8, uri, "zawra://pdf")) return .not_found;
    const rest = uri["zawra://pdf".len..];
    const q_idx = std.mem.indexOfScalar(u8, rest, '?');
    const path = if (q_idx) |qi| rest[0..qi] else rest;
    const query = if (q_idx) |qi| rest[qi + 1 ..] else "";

    if (path.len == 0 or std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html")) {
        return .viewer_html;
    }
    if (std.mem.eql(u8, path, "/viewer.js")) return .viewer_js;
    if (std.mem.eql(u8, path, "/pdfium.browser.js")) return .pdfium_js;
    if (std.mem.eql(u8, path, "/pdfium.wasm")) return .pdfium_wasm;
    if (std.mem.eql(u8, path, "/doc")) {
        var it = std.mem.splitScalar(u8, query, '&');
        while (it.next()) |kv| {
            if (std.mem.startsWith(u8, kv, "id=")) {
                const token = std.fmt.parseInt(u64, kv[3..], 10) catch return .not_found;
                return .{ .local_doc = token };
            }
        }
    }
    return .not_found;
}

fn freeOwnedSlice(ptr: ?*anyopaque) callconv(.c) void {
    const raw = ptr orelse return;
    std.c.free(raw);
}

fn finishStatic(syms: *const WpeSymbols, req: *anyopaque, bytes: []const u8, mime: [*:0]const u8) void {
    const new_stream = syms.g_memory_input_stream_new_from_data orelse return;
    const finish_fn = syms.webkit_uri_scheme_request_finish orelse return;
    const stream = new_stream(bytes.ptr, @intCast(bytes.len), null) orelse return;
    defer if (syms.g_object_unref) |unref| unref(stream);
    finish_fn(req, stream, @intCast(bytes.len), mime);
}

fn finishOwnedBytes(syms: *const WpeSymbols, req: *anyopaque, data: []u8, mime: [*:0]const u8) void {
    const new_stream = syms.g_memory_input_stream_new_from_data orelse {
        std.c.free(data.ptr);
        return;
    };
    const finish_fn = syms.webkit_uri_scheme_request_finish orelse {
        std.c.free(data.ptr);
        return;
    };
    const stream = new_stream(data.ptr, @intCast(data.len), @ptrCast(&freeOwnedSlice)) orelse {
        std.c.free(data.ptr);
        return;
    };
    defer if (syms.g_object_unref) |unref| unref(stream);
    finish_fn(req, stream, @intCast(data.len), mime);
}

fn finishNotFound(syms: *const WpeSymbols, req: *anyopaque, message: [*:0]const u8) void {
    if (syms.webkit_uri_scheme_request_finish_error) |finish_err| {
        if (syms.g_error_new_literal) |new_err| {
            if (new_err(1, 404, message)) |err_obj| {
                defer if (syms.g_error_free) |free_err| free_err(err_obj);
                finish_err(req, err_obj);
                return;
            }
        }
    }
    finishStatic(syms, req, "Not found", "text/plain; charset=utf-8");
}

extern "c" fn fseek(stream: *std.c.FILE, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: *std.c.FILE) c_long;
extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*]u8;

fn readFileIntoCAlloc(path: []const u8, max_bytes: usize) ?[]u8 {
    var path_z_buf: [1025]u8 = undefined;
    if (path.len >= path_z_buf.len) return null;
    @memcpy(path_z_buf[0..path.len], path);
    path_z_buf[path.len] = 0;

    const fp = std.c.fopen(path_z_buf[0..path.len :0].ptr, "rb") orelse return null;
    defer _ = std.c.fclose(fp);
    if (fseek(fp, 0, std.c.SEEK.END) != 0) return null;
    const end_pos = ftell(fp);
    if (end_pos <= 0 or end_pos > max_bytes) return null;
    if (fseek(fp, 0, std.c.SEEK.SET) != 0) return null;

    const size: usize = @intCast(end_pos);
    const raw = std.c.malloc(size) orelse return null;
    const buf: [*]u8 = @ptrCast(raw);
    const slice = buf[0..@min(size, max_bytes)];
    var total: usize = 0;
    while (total < slice.len) {
        const read_n = std.c.fread(buf + total, 1, slice.len - total, fp);
        if (read_n == 0) {
            std.c.free(raw);
            return null;
        }
        total += read_n;
    }
    return slice;
}

fn selfExeDirPath(out_buf: []u8) ?[]const u8 {
    if (out_buf.len == 0) return null;
    const n = std.c.readlink("/proc/self/exe", out_buf.ptr, out_buf.len);
    if (n <= 0 or @as(usize, @intCast(n)) >= out_buf.len) return null;
    const exe_path = out_buf[0..@intCast(n)];
    const slash = std.mem.lastIndexOfScalar(u8, exe_path, '/') orelse return null;
    return exe_path[0..slash];
}

fn readPdfiumAsset(filename: []const u8) ?[]u8 {
    var path_buf: [1024]u8 = undefined;

    if (zrt.env.getNonEmpty(std.heap.c_allocator, "ZAWRA_PDFIUM_DIR") catch null) |env_dir| {
        defer std.heap.c_allocator.free(env_dir);
        if (std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ env_dir, filename })) |p| {
            if (readFileIntoCAlloc(p, MAX_PDFIUM_ASSET_BYTES)) |data| return data;
        } else |_| {}
    }

    var exe_buf: [1024]u8 = undefined;
    if (selfExeDirPath(&exe_buf)) |exe_dir| {
        const candidates = [_][]const u8{
            "{s}/resources/pdfium/{s}",
            "{s}/../bin/resources/pdfium/{s}",
            "{s}/../share/zawra/pdfium/{s}",
            "{s}/../resources/pdfium/{s}",
        };
        inline for (candidates) |fmt| {
            if (std.fmt.bufPrint(&path_buf, fmt, .{ exe_dir, filename })) |p| {
                if (readFileIntoCAlloc(p, MAX_PDFIUM_ASSET_BYTES)) |data| return data;
            } else |_| {}
        }
    }

    var cwd_buf: [1024]u8 = undefined;
    if (getcwd(&cwd_buf, cwd_buf.len)) |cwd_ptr| {
        const res_dir = std.mem.span(@as([*:0]const u8, @ptrCast(cwd_ptr)));
        if (std.fmt.bufPrint(&path_buf, "{s}/resources/pdfium/{s}", .{ res_dir, filename })) |p| {
            if (readFileIntoCAlloc(p, MAX_PDFIUM_ASSET_BYTES)) |data| return data;
        } else |_| {}
    }

    return null;
}

pub fn onZawraUriSchemeRequest(request_ptr: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const syms = bound_syms orelse return;
    const req = request_ptr orelse return;
    const get_uri = syms.webkit_uri_scheme_request_get_uri orelse return;
    const uri_c = get_uri(req) orelse {
        finishNotFound(syms, req, "Missing URI");
        return;
    };
    const uri = std.mem.span(uri_c);

    switch (classifyUri(uri)) {
        .viewer_html => finishStatic(syms, req, PDF_VIEWER_HTML, "text/html; charset=utf-8"),
        .viewer_js => finishStatic(syms, req, PDF_VIEWER_JS, "application/javascript; charset=utf-8"),
        .pdfium_js => {
            if (readPdfiumAsset("index.browser.js")) |data| {
                finishOwnedBytes(syms, req, data, "application/javascript; charset=utf-8");
            } else {
                finishNotFound(syms, req, "Missing pdfium index.browser.js (run tools/fetch_pdfium.sh)");
            }
        },
        .pdfium_wasm => {
            if (readPdfiumAsset("pdfium.wasm")) |data| {
                finishOwnedBytes(syms, req, data, "application/wasm");
            } else {
                finishNotFound(syms, req, "Missing pdfium.wasm (run tools/fetch_pdfium.sh)");
            }
        },
        .local_doc => |token| {
            var path_buf: [1024]u8 = undefined;
            const path = lookupLocalPdfPath(token, &path_buf) orelse {
                finishNotFound(syms, req, "Unknown or expired PDF document token");
                return;
            };
            if (readFileIntoCAlloc(path, MAX_LOCAL_PDF_BYTES)) |data| {
                finishOwnedBytes(syms, req, data, "application/pdf");
            } else {
                finishNotFound(syms, req, "Failed to read local PDF file");
            }
        },
        .not_found => finishNotFound(syms, req, "Unknown zawra:// resource"),
    }
}

pub fn registerScheme(web_context: ?*anyopaque) void {
    const syms = bound_syms orelse return;
    const ctx = web_context orelse return;
    if (syms.webkit_web_context_register_uri_scheme) |reg| {
        reg(ctx, "zawra", @ptrCast(&onZawraUriSchemeRequest), null, null);
        std.debug.print("[ZAWRA-PDF] Registered offline zawra:// URI scheme handler\n", .{});
    }
    if (syms.webkit_web_context_get_security_manager) |get_sm| {
        if (get_sm(ctx)) |sm| {
            if (syms.webkit_security_manager_register_uri_scheme_as_secure) |reg_sec| {
                reg_sec(sm, "zawra");
            }
            if (syms.webkit_security_manager_register_uri_scheme_as_cors_enabled) |reg_cors| {
                reg_cors(sm, "zawra");
            }
        }
    }
}

test "pdf_scheme route classification and MIME detection" {
    try std.testing.expectEqual(Route.viewer_html, classifyUri("zawra://pdf"));
    try std.testing.expectEqual(Route.viewer_html, classifyUri("zawra://pdf/?src=https%3A%2F%2Fexample.com%2Fa.pdf"));
    try std.testing.expectEqual(Route.pdfium_js, classifyUri("zawra://pdf/pdfium.browser.js"));
    try std.testing.expectEqual(Route.pdfium_wasm, classifyUri("zawra://pdf/pdfium.wasm"));
    try std.testing.expectEqual(Route{ .local_doc = 42 }, classifyUri("zawra://pdf/doc?id=42"));
    try std.testing.expectEqual(Route.not_found, classifyUri("zawra://start"));

    try std.testing.expect(isInlinePdfResponse("application/pdf", "https://example.com/paper"));
    try std.testing.expect(isInlinePdfResponse("application/octet-stream", "https://example.com/paper.PDF?dl=0"));
    try std.testing.expect(isInlinePdfResponse("", "file:///tmp/test.pdf"));
    try std.testing.expect(!isInlinePdfResponse("application/pdf", "zawra://pdf/doc?id=1"));
    try std.testing.expect(!isInlinePdfResponse("text/html", "https://example.com/index.html"));
}

test "pdf_scheme local token registration and lookup" {
    const tok = registerLocalPdfPath("/tmp/sample.pdf").?;
    var buf: [256]u8 = undefined;
    const found = lookupLocalPdfPath(tok, &buf).?;
    try std.testing.expectEqualStrings("/tmp/sample.pdf", found);
    try std.testing.expect(lookupLocalPdfPath(0, &buf) == null);
}

test "pdf_scheme remote PDF staging lifecycle avoids cross-origin fetch" {
    defer deinit();
    try std.testing.expect(registerPendingRemotePdf("https://example.com/report.pdf", 7));
    try std.testing.expect(attachPendingRemotePdf("https://example.com/report.pdf", 999));
    try std.testing.expect(isInlinePdfDownload(999));
    try std.testing.expect(setInlinePdfDownloadDest(999, "/tmp/nonexistent-zawra-test.pdf", "report.pdf"));

    var url_buf: [512]u8 = undefined;
    const done = finishInlinePdfDownload(999, &url_buf).?;
    try std.testing.expectEqual(@as(u32, 7), done.tab_id);
    try std.testing.expect(std.mem.startsWith(u8, done.viewer_url, "zawra://pdf/?id="));
    try std.testing.expect(std.mem.endsWith(u8, done.viewer_url, "&name=report.pdf"));
    var src_buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("https://example.com/report.pdf", resolveSourceUrl(done.viewer_url, &src_buf).?);
    try std.testing.expect(!isInlinePdfDownload(999));

    var local_viewer_buf: [256]u8 = undefined;
    const local_viewer = buildViewerUrl("file:///home/intro/study/Calculus%20made%20easy.pdf", &local_viewer_buf).?;
    try std.testing.expectEqualStrings(
        "file:///home/intro/study/Calculus%20made%20easy.pdf",
        resolveSourceUrl(local_viewer, &src_buf).?,
    );
    try std.testing.expect(resolveSourceUrl("zawra://pdf/?id=999999", &src_buf) == null);

    try std.testing.expect(registerPendingRemotePdf("https://example.com/fail.pdf", 8));
    try std.testing.expect(attachPendingRemotePdf("https://example.com/fail.pdf", 1000));
    try std.testing.expect(failInlinePdfDownload(1000));
    try std.testing.expect(!isInlinePdfDownload(1000));
}
