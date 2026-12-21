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

const DocSlot = struct {
    in_use: bool = false,
    token: u64 = 0,
    path_len: usize = 0,
    path: [1024]u8 = undefined,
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
var next_token_id: u64 = 1;

pub fn bindSymbols(s: ?*const WpeSymbols) void {
    bound_syms = s;
}

/// Register a local filesystem PDF path behind an opaque numeric token for `zawra://pdf/doc?id=<token>`.
pub fn registerLocalPdfPath(path: []const u8) ?u64 {
    if (path.len == 0 or path.len > 1024) return null;
    doc_mutex.lock();
    defer doc_mutex.unlock();

    const token = next_token_id;
    next_token_id +%= 1;
    if (next_token_id == 0) next_token_id = 1;

    const slot_idx: usize = @intCast((token - 1) % MAX_DOC_TOKENS);
    var slot = &doc_slots[slot_idx];
    slot.in_use = true;
    slot.token = token;
    slot.path_len = path.len;
    @memcpy(slot.path[0..path.len], path);
    return token;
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
        const token = registerLocalPdfPath(decoded) orelse return null;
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
    const read_n = std.c.fread(buf, 1, slice.len, fp);
    if (read_n == 0) {
        std.c.free(raw);
        return null;
    }
    return slice[0..@min(read_n, slice.len)];
}

fn selfExeDirPath(out_buf: []u8) ?[]const u8 {
    const n = std.c.readlink("/proc/self/exe", out_buf.ptr, out_buf.len);
    if (n <= 0) return null;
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
