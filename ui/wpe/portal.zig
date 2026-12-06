//! Zawra Browser — XDG Desktop Portal GDBus File Chooser
//!
//! Handles WebKit `run-file-chooser` signals asynchronously over the session
//! D-Bus (`org.freedesktop.portal.FileChooser.OpenFile`) and decodes returned
//! `file://` URIs back to `WebKitFileChooserRequest`.

const std = @import("std");
const symbols = @import("symbols.zig");
const WpeSymbols = symbols.WpeSymbols;
const GError = symbols.GError;

pub const G_BUS_TYPE_SESSION: c_int = 2;
pub const G_DBUS_SIGNAL_FLAGS_NONE: u32 = 0;
pub const G_DBUS_CALL_FLAGS_NONE: u32 = 0;
pub const G_DBUS_TIMEOUT_DEFAULT: c_int = -1;

pub const FileChooserPortalCtx = struct {
    syms: *const WpeSymbols,
    conn: ?*anyopaque = null,
    request: ?*anyopaque = null,
    sub_id: u32 = 0,
    completed: bool = false,
    call_finished: bool = false,
};

var bound_syms: ?*const WpeSymbols = null;
var file_chooser_token_counter: u64 = 0;

pub fn bindSymbols(s: ?*const WpeSymbols) void {
    bound_syms = s;
}

fn hexNibble(ch: u8) ?u8 {
    if (ch >= '0' and ch <= '9') return ch - '0';
    if (ch >= 'a' and ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' and ch <= 'F') return ch - 'A' + 10;
    return null;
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
    var path_part = uri;
    if (std.mem.startsWith(u8, path_part, "file://localhost/")) {
        path_part = path_part["file://localhost".len..];
    } else if (std.mem.startsWith(u8, path_part, "file://")) {
        path_part = path_part["file://".len..];
    }

    var out = try allocator.allocSentinel(u8, path_part.len, 0);
    errdefer allocator.free(out);

    var r: usize = 0;
    var w: usize = 0;
    while (r < path_part.len) {
        if (path_part[r] == '%' and r + 2 < path_part.len) {
            if (hexNibble(path_part[r + 1])) |hi| {
                if (hexNibble(path_part[r + 2])) |lo| {
                    out[w] = (hi << 4) | lo;
                    w += 1;
                    r += 3;
                    continue;
                }
            }
        }
        out[w] = path_part[r];
        w += 1;
        r += 1;
    }
    out[w] = 0;
    if (w == path_part.len) {
        return out;
    }
    const shrunk = try allocator.dupeZ(u8, out[0..w]);
    allocator.free(out);
    return shrunk;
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

fn finishFileChooserCtx(ctx: *FileChooserPortalCtx, cancel_if_pending: bool) void {
    const syms = ctx.syms;
    if (!ctx.completed) {
        ctx.completed = true;
        if (ctx.sub_id != 0) {
            if (ctx.conn) |conn| {
                if (syms.g_dbus_connection_signal_unsubscribe) |unsub_fn| {
                    unsub_fn(conn, ctx.sub_id);
                }
            }
            ctx.sub_id = 0;
        }
        if (ctx.request) |req| {
            if (cancel_if_pending) {
                if (syms.webkit_file_chooser_request_cancel) |cancel_fn| {
                    cancel_fn(req);
                }
            }
            if (syms.g_object_unref) |unref_fn| {
                unref_fn(req);
            }
            ctx.request = null;
        }
    }

    if (ctx.completed and ctx.call_finished) {
        if (ctx.conn) |conn| {
            if (syms.g_object_unref) |unref_fn| {
                unref_fn(conn);
            }
            ctx.conn = null;
        }
        std.heap.c_allocator.destroy(ctx);
    }
}

fn selectFilesFromPortalResponse(syms: *const WpeSymbols, request: *anyopaque, parameters: *anyopaque) bool {
    const n_children_fn = syms.g_variant_n_children orelse return false;
    const get_child_fn = syms.g_variant_get_child_value orelse return false;
    const get_u32_fn = syms.g_variant_get_uint32 orelse return false;
    const lookup_val_fn = syms.g_variant_lookup_value orelse return false;
    const get_str_fn = syms.g_variant_get_string orelse return false;
    const unref_var_fn = syms.g_variant_unref orelse return false;
    const select_files_fn = syms.webkit_file_chooser_request_select_files orelse return false;

    if (n_children_fn(parameters) < 2) return false;

    const resp_var = get_child_fn(parameters, 0) orelse return false;
    defer unref_var_fn(resp_var);
    const response_code = get_u32_fn(resp_var);
    if (response_code != 0) return false;

    const results_var = get_child_fn(parameters, 1) orelse return false;
    defer unref_var_fn(results_var);

    var as_type: ?*anyopaque = null;
    if (syms.g_variant_type_new) |type_new_fn| {
        as_type = type_new_fn("as");
    }
    defer if (as_type) |t| {
        if (syms.g_variant_type_free) |type_free_fn| type_free_fn(t);
    };

    const uris_var = lookup_val_fn(results_var, "uris", as_type) orelse return false;
    defer unref_var_fn(uris_var);

    const uri_count = n_children_fn(uris_var);
    if (uri_count == 0) return false;

    const allocator = std.heap.c_allocator;
    const c_files = allocator.alloc([*c]const u8, uri_count + 1) catch |err| {
        std.debug.print("[ZAWRA-PORTAL] Failed to allocate file list: {}\n", .{err});
        return false;
    };
    @memset(c_files, null);

    const owned_paths = allocator.alloc(?[:0]u8, uri_count) catch |err| {
        std.debug.print("[ZAWRA-PORTAL] Failed to allocate owned paths: {}\n", .{err});
        allocator.free(c_files);
        return false;
    };
    @memset(owned_paths, null);
    defer {
        for (owned_paths) |maybe_path| {
            if (maybe_path) |p| allocator.free(p);
        }
        allocator.free(owned_paths);
        allocator.free(c_files);
    }

    var out_count: usize = 0;
    var i: usize = 0;
    while (i < uri_count) : (i += 1) {
        const uri_item = get_child_fn(uris_var, i) orelse continue;
        defer unref_var_fn(uri_item);

        const c_uri = get_str_fn(uri_item, null) orelse continue;
        var converted: ?[:0]u8 = null;

        if (syms.g_filename_from_uri) |from_uri_fn| {
            var ferr: ?*GError = null;
            if (from_uri_fn(c_uri, null, &ferr)) |g_path| {
                defer if (syms.g_free) |free_fn| free_fn(g_path);
                converted = allocator.dupeZ(u8, std.mem.span(g_path)) catch |err| blk: {
                    std.debug.print("[ZAWRA-PORTAL] Failed to copy path: {}\n", .{err});
                    break :blk null;
                };
            } else {
                if (ferr) |e| {
                    if (syms.g_error_free) |efree| efree(e);
                }
            }
        }

        if (converted == null) {
            converted = percentDecodeFileUri(allocator, std.mem.span(c_uri)) catch |err| blk: {
                std.debug.print("[ZAWRA-PORTAL] Failed to percent-decode URI: {}\n", .{err});
                break :blk null;
            };
        }

        if (converted) |path_z| {
            std.debug.print("[ZAWRA-PORTAL] selected file: {s}\n", .{path_z});
            owned_paths[out_count] = path_z;
            c_files[out_count] = path_z.ptr;
            out_count += 1;
        }
    }

    if (out_count == 0) return false;
    c_files[out_count] = null;
    select_files_fn(request, c_files.ptr);
    return true;
}

fn onPortalFileChooserResponse(
    _: ?*anyopaque,
    _: ?[*:0]const u8,
    _: ?[*:0]const u8,
    _: ?[*:0]const u8,
    _: ?[*:0]const u8,
    parameters: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const raw_ctx = user_data orelse return;
    const ctx: *FileChooserPortalCtx = @ptrCast(@alignCast(raw_ctx));
    if (ctx.completed) return;

    var selected = false;
    if (ctx.request) |req| {
        if (parameters) |params| {
            selected = selectFilesFromPortalResponse(ctx.syms, req, params);
        }
    }
    finishFileChooserCtx(ctx, !selected);
}

fn onPortalOpenFileReply(
    source_object: ?*anyopaque,
    res: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const raw_ctx = user_data orelse return;
    const ctx: *FileChooserPortalCtx = @ptrCast(@alignCast(raw_ctx));
    const syms = ctx.syms;
    ctx.call_finished = true;

    const conn = source_object orelse ctx.conn;
    var call_ok = false;
    if (conn) |c| {
        if (syms.g_dbus_connection_call_finish) |finish_fn| {
            var gerr: ?*GError = null;
            if (finish_fn(c, res, &gerr)) |reply_var| {
                if (syms.g_variant_unref) |unref_var| unref_var(reply_var);
                call_ok = true;
            } else {
                if (gerr) |e| {
                    const msg = if (e.message) |m| std.mem.span(m) else "Unknown GDBus error";
                    std.debug.print("[ZAWRA-PORTAL] FileChooser.OpenFile call failed: {s}\n", .{msg});
                    if (syms.g_error_free) |efree| efree(e);
                }
            }
        }
    }

    if (!call_ok) {
        finishFileChooserCtx(ctx, true);
    } else if (ctx.completed) {
        finishFileChooserCtx(ctx, false);
    }
}

fn buildOpenFileParams(syms: *const WpeSymbols, handle_token: [*:0]const u8, select_multiple: bool) ?*anyopaque {
    const type_new_fn = syms.g_variant_type_new orelse return null;
    const type_free_fn = syms.g_variant_type_free orelse return null;
    const builder_new_fn = syms.g_variant_builder_new orelse return null;
    const builder_add_fn = syms.g_variant_builder_add_value orelse return null;
    const builder_end_fn = syms.g_variant_builder_end orelse return null;
    const builder_unref_fn = syms.g_variant_builder_unref orelse return null;
    const new_str_fn = syms.g_variant_new_string orelse return null;
    const new_bool_fn = syms.g_variant_new_boolean orelse return null;
    const new_var_fn = syms.g_variant_new_variant orelse return null;
    const new_dict_fn = syms.g_variant_new_dict_entry orelse return null;
    const new_tuple_fn = syms.g_variant_new_tuple orelse return null;
    const unref_var_fn = syms.g_variant_unref orelse return null;

    const dict_type = type_new_fn("a{sv}") orelse return null;
    defer type_free_fn(dict_type);

    const builder = builder_new_fn(dict_type) orelse return null;
    defer builder_unref_fn(builder);

    const k_token = new_str_fn("handle_token") orelse return null;
    const v_token_raw = new_str_fn(handle_token) orelse {
        unref_var_fn(k_token);
        return null;
    };
    const v_token = new_var_fn(v_token_raw) orelse {
        unref_var_fn(v_token_raw);
        unref_var_fn(k_token);
        return null;
    };
    const e_token = new_dict_fn(k_token, v_token) orelse {
        unref_var_fn(v_token);
        unref_var_fn(k_token);
        return null;
    };
    builder_add_fn(builder, e_token);

    const k_mult = new_str_fn("multiple") orelse return null;
    const v_mult_raw = new_bool_fn(if (select_multiple) 1 else 0) orelse {
        unref_var_fn(k_mult);
        return null;
    };
    const v_mult = new_var_fn(v_mult_raw) orelse {
        unref_var_fn(v_mult_raw);
        unref_var_fn(k_mult);
        return null;
    };
    const e_mult = new_dict_fn(k_mult, v_mult) orelse {
        unref_var_fn(v_mult);
        unref_var_fn(k_mult);
        return null;
    };
    builder_add_fn(builder, e_mult);

    const options_dict = builder_end_fn(builder) orelse return null;
    const parent_window = new_str_fn("") orelse {
        unref_var_fn(options_dict);
        return null;
    };
    const title = new_str_fn("Select File") orelse {
        unref_var_fn(parent_window);
        unref_var_fn(options_dict);
        return null;
    };

    const children = [_]?*anyopaque{ parent_window, title, options_dict };
    const tuple = new_tuple_fn(&children, children.len) orelse {
        unref_var_fn(title);
        unref_var_fn(parent_window);
        unref_var_fn(options_dict);
        return null;
    };
    return tuple;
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

    const bus_get_fn = syms.g_bus_get_sync orelse {
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };
    const get_unique_fn = syms.g_dbus_connection_get_unique_name orelse {
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };
    const sub_fn = syms.g_dbus_connection_signal_subscribe orelse {
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };
    const call_fn = syms.g_dbus_connection_call orelse {
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };

    var bus_err: ?*GError = null;
    const conn = bus_get_fn(G_BUS_TYPE_SESSION, null, &bus_err) orelse {
        if (bus_err) |e| {
            const msg = if (e.message) |m| std.mem.span(m) else "Session bus unavailable";
            std.debug.print("[ZAWRA-PORTAL] g_bus_get_sync failed: {s}\n", .{msg});
            if (syms.g_error_free) |efree| efree(e);
        }
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };

    const unique_c = get_unique_fn(conn) orelse {
        if (syms.g_object_unref) |unref_fn| unref_fn(conn);
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };
    var sender_buf: [128]u8 = undefined;
    const sanitized_sender = sanitizeDbusUniqueName(std.mem.span(unique_c), &sender_buf);
    if (sanitized_sender.len == 0) {
        if (syms.g_object_unref) |unref_fn| unref_fn(conn);
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    }

    file_chooser_token_counter +%= 1;
    var token_buf: [64]u8 = undefined;
    const token_z = std.fmt.bufPrintZ(&token_buf, "zawra_fc_{d}", .{file_chooser_token_counter}) catch |err| {
        std.debug.print("[ZAWRA-PORTAL] Failed to format handle token: {}\n", .{err});
        if (syms.g_object_unref) |unref_fn| unref_fn(conn);
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };

    var req_path_buf: [256]u8 = undefined;
    const req_path_z = std.fmt.bufPrintZ(
        &req_path_buf,
        "/org/freedesktop/portal/desktop/request/{s}/{s}",
        .{ sanitized_sender, token_z },
    ) catch |err| {
        std.debug.print("[ZAWRA-PORTAL] Failed to format request path: {}\n", .{err});
        if (syms.g_object_unref) |unref_fn| unref_fn(conn);
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };

    const select_multiple = if (syms.webkit_file_chooser_request_get_select_multiple) |mult_fn|
        (mult_fn(req) != 0)
    else
        false;

    const params = buildOpenFileParams(syms, token_z.ptr, select_multiple) orelse {
        if (syms.g_object_unref) |unref_fn| unref_fn(conn);
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };

    const ctx = std.heap.c_allocator.create(FileChooserPortalCtx) catch |err| {
        std.debug.print("[ZAWRA-PORTAL] Failed to allocate portal context: {}\n", .{err});
        if (syms.g_variant_unref) |unref_var| unref_var(params);
        if (syms.g_object_unref) |unref_fn| unref_fn(conn);
        cancelAndUnrefFileChooser(syms, req);
        return 1;
    };
    ctx.* = .{
        .syms = syms,
        .conn = conn,
        .request = req,
        .sub_id = 0,
        .completed = false,
        .call_finished = false,
    };

    // Subscribe to org.freedesktop.portal.Request::Response BEFORE calling OpenFile
    ctx.sub_id = sub_fn(
        conn,
        "org.freedesktop.portal.Desktop",
        "org.freedesktop.portal.Request",
        "Response",
        req_path_z.ptr,
        null,
        G_DBUS_SIGNAL_FLAGS_NONE,
        @ptrCast(&onPortalFileChooserResponse),
        ctx,
        null,
    );
    if (ctx.sub_id == 0) {
        if (syms.g_variant_unref) |unref_var| unref_var(params);
        ctx.call_finished = true;
        finishFileChooserCtx(ctx, true);
        return 1;
    }

    call_fn(
        conn,
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.portal.FileChooser",
        "OpenFile",
        params,
        null,
        G_DBUS_CALL_FLAGS_NONE,
        G_DBUS_TIMEOUT_DEFAULT,
        null,
        @ptrCast(&onPortalOpenFileReply),
        ctx,
    );
    return 1;
}

test "sanitizeDbusUniqueName strips leading colon and replaces dots" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1_42", sanitizeDbusUniqueName(":1.42", &buf));
    try std.testing.expectEqualStrings("1_123_4", sanitizeDbusUniqueName(":1.123.4", &buf));
    try std.testing.expectEqualStrings("plain_name", sanitizeDbusUniqueName("plain.name", &buf));
}

test "percentDecodeFileUri decodes file URIs cleanly" {
    const allocator = std.testing.allocator;
    const p1 = try percentDecodeFileUri(allocator, "file:///home/intro/my%20doc%231.pdf");
    defer allocator.free(p1);
    try std.testing.expectEqualStrings("/home/intro/my doc#1.pdf", p1);

    const p2 = try percentDecodeFileUri(allocator, "file://localhost/tmp/test%2Bfile.txt");
    defer allocator.free(p2);
    try std.testing.expectEqualStrings("/tmp/test+file.txt", p2);
}
