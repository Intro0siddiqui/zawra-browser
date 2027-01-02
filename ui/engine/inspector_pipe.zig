//! Opt-in, non-blocking `--inspector-pipe` transport (fd 3 read / fd 4 write)
//! and C-ABI binding to `include/zawra_inspector.h` for the Rust InspectorRouter.
//!
//! Protocol: NUL-delimited (`\0`) UTF-8 JSON-RPC frames up to
//! `ZAWRA_INSPECTOR_MAX_FRAME_BYTES` (4 MiB).
//!
//! Styled after `ui/control_socket.zig`: non-blocking POSIX fds with
//! `O_NONBLOCK` + `FD_CLOEXEC`, bounded read draining per poll tick, and an
//! outbound write queue that absorbs `EAGAIN`/`WouldBlock` and partial writes
//! without dropping large frames.

const std = @import("std");
const builtin = @import("builtin");

/// Platform file descriptor type matching `ui/control_socket.zig`.
pub const RawFd = if (builtin.os.tag == .windows) i32 else std.c.fd_t;

// ============================================================================
// ABI Constants & Status Enum (matches include/zawra_inspector.h)
// ============================================================================

pub const ABI_VERSION: u32 = 1;
pub const MAX_FRAME_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_QUEUED_BYTES: usize = 16 * 1024 * 1024;

pub const DEFAULT_READ_FD: RawFd = 3;
pub const DEFAULT_WRITE_FD: RawFd = 4;

const READ_BUF_LEN: usize = 65536;
const MAX_READS_PER_POLL: usize = 16;
const MAX_WRITES_PER_FLUSH: usize = 32;
const FFI_ERR_BUF_LEN: usize = 1024;

pub const FfiStatus = enum(i32) {
    ok = 0,
    invalid_arg = 1,
    null_handle = 2,
    frame_too_large = 3,
    invalid_utf8 = 4,
    invalid_json = 5,
    unknown_target = 6,
    not_ready = 7,
    abi_mismatch = 8,
    internal_panic = 9,
    _,

    pub fn fromCode(code: i32) FfiStatus {
        return @enumFromInt(code);
    }

    pub fn isOk(code: i32) bool {
        return code == @intFromEnum(FfiStatus.ok);
    }
};

// ============================================================================
// Opaque Handle & C-ABI Callback Table (matches include/zawra_inspector.h)
// ============================================================================

pub const ZawraInspectorRouter = opaque {};

pub const SendPipeFn = *const fn (
    ptr: [*]const u8,
    len: usize,
    user_data: ?*anyopaque,
) callconv(.c) void;

pub const SendWebKitFn = *const fn (
    tab_id: u32,
    ptr: [*]const u8,
    len: usize,
    user_data: ?*anyopaque,
) callconv(.c) void;

pub const ShellCommandFn = *const fn (
    cmd_json: [*]const u8,
    len: usize,
    user_data: ?*anyopaque,
) callconv(.c) void;

pub const InspectorCallbacks = extern struct {
    abi_version: u32 = ABI_VERSION,
    struct_size: usize = @sizeOf(InspectorCallbacks),
    user_data: ?*anyopaque = null,
    on_send_pipe: ?SendPipeFn = null,
    on_send_webkit_inspector: ?SendWebKitFn = null,
    on_shell_command: ?ShellCommandFn = null,
};

// ============================================================================
// C-ABI Extern Declarations (from include/zawra_inspector.h)
// ============================================================================

pub extern "c" fn zawra_ffi_last_error_copy(out_buf: ?[*]u8, cap: usize) usize;
pub extern "c" fn zawra_ffi_abi_verify(abi_version: u32, callbacks_size: usize) i32;

pub extern "c" fn zawra_inspector_router_new(
    callbacks: ?*const InspectorCallbacks,
) ?*ZawraInspectorRouter;

pub extern "c" fn zawra_inspector_router_free(
    router: ?*ZawraInspectorRouter,
) void;

pub extern "c" fn zawra_inspector_router_feed_pipe(
    router: ?*ZawraInspectorRouter,
    data: ?[*]const u8,
    len: usize,
) i32;

pub extern "c" fn zawra_inspector_router_webkit_event(
    router: ?*ZawraInspectorRouter,
    tab_id: u32,
    data: ?[*]const u8,
    len: usize,
) i32;

pub extern "c" fn zawra_inspector_router_register_target(
    router: ?*ZawraInspectorRouter,
    tab_id: u32,
    context_id: u32,
    url_ptr: ?[*]const u8,
    url_len: usize,
) i32;

pub extern "c" fn zawra_inspector_router_unregister_target(
    router: ?*ZawraInspectorRouter,
    tab_id: u32,
) i32;

// ============================================================================
// FFI Error & ABI Verification Helpers
// ============================================================================

/// Fetches the calling thread's last Rust FFI error via `zawra_ffi_last_error_copy`
/// and logs it loudly with the provided callsite context.
pub fn logLastFfiError(comptime ctx: []const u8) void {
    if (comptime builtin.is_test) {
        std.debug.print("[ZAWRA-INSPECTOR] ERROR {s}: (test mode, FFI skipped)\n", .{ctx});
        return;
    }
    var buf: [FFI_ERR_BUF_LEN]u8 = @splat(0);
    const n = zawra_ffi_last_error_copy(&buf, buf.len);
    const msg_len = @min(n, buf.len - 1);
    if (msg_len > 0) {
        std.debug.print("[ZAWRA-INSPECTOR] ERROR {s}: {s}\n", .{ ctx, buf[0..msg_len] });
    } else {
        std.debug.print("[ZAWRA-INSPECTOR] ERROR {s}: (no detailed FFI error message)\n", .{ctx});
    }
}

/// Verifies `ABI_VERSION` and `@sizeOf(InspectorCallbacks)` against the Rust staticlib.
pub fn verifyAbi() bool {
    const rc = zawra_ffi_abi_verify(ABI_VERSION, @sizeOf(InspectorCallbacks));
    if (!FfiStatus.isOk(rc)) {
        std.debug.print(
            "[ZAWRA-INSPECTOR] FATAL ABI mismatch: status={d} version={d} struct_size={d}\n",
            .{ rc, ABI_VERSION, @sizeOf(InspectorCallbacks) },
        );
        logLastFfiError("zawra_ffi_abi_verify");
        return false;
    }
    return true;
}

// ============================================================================
// CLI Flag Parsing Helper
// ============================================================================

pub fn isInspectorPipeFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--inspector-pipe");
}

/// Returns true if `--inspector-pipe` appears in `args` before any `--` terminator.
pub fn parseInspectorPipeFlag(args: []const []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--")) break;
        if (isInspectorPipeFlag(arg)) return true;
    }
    return false;
}

// ============================================================================
// Shell Command Parsing Helper (for `on_shell_command`)
// ============================================================================

pub const ShellCommandKind = enum {
    create_context,
    create_page,
    delete_context,
    close_browser,
    screenshot,
};

pub const ShellCommand = struct {
    kind: ShellCommandKind,
    id: ?i64 = null,
    context_id: ?u32 = null,
    tab_id: ?u32 = null,
    url: ?[]const u8 = null,
    is_private: bool = false,
};

/// Parses a JSON command emitted by the Rust router's `on_shell_command` callback.
/// Recognized commands: `create_context`, `create_page`, `delete_context`,
/// `close_browser`, `screenshot`.
/// Note: returned `url` slices point into the parsed arena; callers should copy
/// if retaining beyond the immediate dispatch call.
pub fn parseShellCommand(allocator: std.mem.Allocator, cmd_json: []const u8) ?struct {
    parsed: std.json.Parsed(std.json.Value),
    cmd: ShellCommand,
} {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, cmd_json, .{}) catch |err| {
        std.debug.print("[ZAWRA-INSPECTOR] Failed to parse shell command JSON: {}\n", .{err});
        return null;
    };
    const root = switch (parsed.value) {
        .object => |obj| obj,
        else => {
            var p = parsed;
            p.deinit();
            return null;
        },
    };

    const cmd_str = blk: {
        if (root.get("cmd")) |v| if (v == .string) break :blk v.string;
        if (root.get("command")) |v| if (v == .string) break :blk v.string;
        if (root.get("type")) |v| if (v == .string) break :blk v.string;
        var p = parsed;
        p.deinit();
        return null;
    };

    const kind: ShellCommandKind = if (std.mem.eql(u8, cmd_str, "create_context"))
        .create_context
    else if (std.mem.eql(u8, cmd_str, "create_page"))
        .create_page
    else if (std.mem.eql(u8, cmd_str, "delete_context"))
        .delete_context
    else if (std.mem.eql(u8, cmd_str, "close_browser"))
        .close_browser
    else if (std.mem.eql(u8, cmd_str, "screenshot"))
        .screenshot
    else {
        var p = parsed;
        p.deinit();
        return null;
    };

    var cmd = ShellCommand{ .kind = kind };
    if (root.get("id")) |v| {
        if (v == .integer) cmd.id = v.integer;
    }
    if (root.get("context_id") orelse root.get("contextId")) |v| {
        if (v == .integer and v.integer >= 0 and v.integer <= std.math.maxInt(u32)) {
            cmd.context_id = @intCast(v.integer);
        }
    }
    if (root.get("tab_id") orelse root.get("tabId")) |v| {
        if (v == .integer and v.integer >= 0 and v.integer <= std.math.maxInt(u32)) {
            cmd.tab_id = @intCast(v.integer);
        }
    }
    if (root.get("url")) |v| {
        if (v == .string) cmd.url = v.string;
    }
    if (root.get("private") orelse root.get("is_private")) |v| {
        if (v == .bool) cmd.is_private = v.bool;
    }

    return .{ .parsed = parsed, .cmd = cmd };
}

// ============================================================================
// Non-Blocking Outbound NUL-Delimited Frame Queue
// ============================================================================

pub const WriteResult = union(enum) {
    bytes: usize,
    would_block,
    interrupted,
    failed,
};

pub const OutboundQueue = struct {
    allocator: std.mem.Allocator,
    frames: std.ArrayListUnmanaged([]u8) = .empty,
    head_offset: usize = 0,
    total_bytes: usize = 0,
    max_queued_bytes: usize = MAX_QUEUED_BYTES,

    pub fn init(allocator: std.mem.Allocator) OutboundQueue {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *OutboundQueue) void {
        for (self.frames.items) |buf| {
            self.allocator.free(buf);
        }
        self.frames.deinit(self.allocator);
        self.frames = .empty;
        self.head_offset = 0;
        self.total_bytes = 0;
    }

    pub fn hasPending(self: *const OutboundQueue) bool {
        return self.frames.items.len > 0;
    }

    pub fn pendingBytes(self: *const OutboundQueue) usize {
        return self.total_bytes;
    }

    /// Enqueues `payload` terminated by a single `\0` byte.
    pub fn enqueueFrame(self: *OutboundQueue, payload: []const u8) !void {
        if (payload.len > MAX_FRAME_BYTES) return error.FrameTooLarge;
        if (std.mem.indexOfScalar(u8, payload, 0) != null) return error.EmbeddedNul;

        const framed_len = payload.len + 1;
        if (self.total_bytes + framed_len > self.max_queued_bytes) {
            return error.OutboundQueueFull;
        }

        const buf = try self.allocator.alloc(u8, framed_len);
        errdefer self.allocator.free(buf);
        @memcpy(buf[0..payload.len], payload);
        buf[payload.len] = 0;

        try self.frames.append(self.allocator, buf);
        self.total_bytes += framed_len;
    }

    /// Drains queued frames using `write_fn` until empty, `would_block`, `failed`,
    /// or `MAX_WRITES_PER_FLUSH` calls are reached.
    /// Returns `false` if `write_fn` reported a fatal failure.
    pub fn flushWith(
        self: *OutboundQueue,
        ctx: anytype,
        write_fn: anytype,
    ) bool {
        var writes: usize = 0;
        while (self.frames.items.len > 0 and writes < MAX_WRITES_PER_FLUSH) {
            const head = self.frames.items[0];
            const rem = head[self.head_offset..];
            if (rem.len == 0) {
                self.popHead();
                continue;
            }
            const res = write_fn(ctx, rem);
            writes += 1;
            switch (res) {
                .bytes => |n| {
                    if (n == 0) return false;
                    const adv = @min(n, rem.len);
                    self.head_offset += adv;
                    self.total_bytes -= adv;
                    if (self.head_offset >= head.len) {
                        self.popHead();
                    }
                },
                .would_block => return true,
                .interrupted => continue,
                .failed => return false,
            }
        }
        return true;
    }

    fn popHead(self: *OutboundQueue) void {
        const done = self.frames.orderedRemove(0);
        self.allocator.free(done);
        self.head_offset = 0;
    }
};

// ============================================================================
// POSIX Non-Blocking Helpers (matching ui/control_socket.zig)
// ============================================================================

const ReadResult = union(enum) {
    bytes: usize,
    eof,
    would_block,
    interrupted,
    failed,
};

fn setNonBlockAndCloexec(fd: RawFd) !void {
    if (comptime builtin.os.tag == .windows) return;
    const c = std.c;
    const fl = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (fl < 0) return error.FcntlFailed;
    const o_nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
    if (c.fcntl(fd, c.F.SETFL, fl | o_nonblock) < 0) return error.FcntlFailed;

    const fd_flags = c.fcntl(fd, c.F.GETFD, @as(c_int, 0));
    if (fd_flags >= 0) {
        _ = c.fcntl(fd, c.F.SETFD, fd_flags | c.FD_CLOEXEC);
    }
}

fn posixReadNonBlocking(fd: RawFd, dst: []u8) ReadResult {
    if (comptime builtin.os.tag == .windows) return .failed;
    const c = std.c;
    const n = c.read(fd, dst.ptr, dst.len);
    if (n > 0) return .{ .bytes = @intCast(n) };
    if (n == 0) return .eof;
    const err = c.errno(n);
    if (err == .AGAIN) return .would_block;
    if (err == .INTR) return .interrupted;
    std.debug.print("[ZAWRA-INSPECTOR] read failed on fd {d}: {}\n", .{ fd, err });
    return .failed;
}

fn posixWriteNonBlocking(fd: RawFd, data: []const u8) WriteResult {
    if (comptime builtin.os.tag == .windows) return .failed;
    const c = std.c;
    const n = c.write(fd, data.ptr, data.len);
    if (n > 0) return .{ .bytes = @intCast(n) };
    if (n == 0) return .failed;
    const err = c.errno(n);
    if (err == .AGAIN) return .would_block;
    if (err == .INTR) return .interrupted;
    std.debug.print("[ZAWRA-INSPECTOR] write failed on fd {d}: {}\n", .{ fd, err });
    return .failed;
}

// ============================================================================
// InspectorPipe Transport & Router Owner
// ============================================================================

pub const InspectorPipe = struct {
    read_fd: RawFd = DEFAULT_READ_FD,
    write_fd: RawFd = DEFAULT_WRITE_FD,
    router: ?*ZawraInspectorRouter = null,
    read_dead: bool = false,
    write_dead: bool = false,
    out_queue: OutboundQueue,
    read_buf: [READ_BUF_LEN]u8 = undefined,

    /// Initializes non-blocking `--inspector-pipe` on `read_fd` (default 3) and
    /// `write_fd` (default 4). Does not close inherited fds on `deinit`.
    pub fn init(allocator: std.mem.Allocator, read_fd: RawFd, write_fd: RawFd) !InspectorPipe {
        if (read_fd >= 0) try setNonBlockAndCloexec(read_fd);
        if (write_fd >= 0) try setNonBlockAndCloexec(write_fd);
        return .{
            .read_fd = read_fd,
            .write_fd = write_fd,
            .out_queue = OutboundQueue.init(allocator),
            .read_dead = (read_fd < 0),
            .write_dead = (write_fd < 0),
        };
    }

    pub fn deinit(self: *InspectorPipe) void {
        self.detachRouter();
        self.out_queue.deinit();
        self.read_dead = true;
        self.write_dead = true;
    }

    /// Returns the read fd to register with `wpe.watchFd` / `poll()`, or `-1` if dead.
    pub fn pollFd(self: *const InspectorPipe) RawFd {
        return if (!self.read_dead) self.read_fd else -1;
    }

    /// Returns the write fd when backpressured with pending outbound bytes, or `-1`.
    pub fn writePollFd(self: *const InspectorPipe) RawFd {
        return if (!self.write_dead and self.out_queue.hasPending()) self.write_fd else -1;
    }

    /// Creates and attaches the Rust `ZawraInspectorRouter` after verifying ABI.
    pub fn initRouter(self: *InspectorPipe, callbacks: *const InspectorCallbacks) !void {
        if (!verifyAbi()) return error.AbiMismatch;
        const router = zawra_inspector_router_new(callbacks) orelse {
            logLastFfiError("zawra_inspector_router_new");
            return error.RouterInitFailed;
        };
        self.router = router;
    }

    pub fn detachRouter(self: *InspectorPipe) void {
        if (self.router) |r| {
            zawra_inspector_router_free(r);
            self.router = null;
        }
    }

    /// Reads up to `MAX_READS_PER_POLL` non-blocking chunks from fd 3 and feeds
    /// them into `zawra_inspector_router_feed_pipe`.
    pub fn drainRead(self: *InspectorPipe) void {
        if (self.read_dead or self.read_fd < 0) return;

        var reads: usize = 0;
        while (reads < MAX_READS_PER_POLL) : (reads += 1) {
            switch (posixReadNonBlocking(self.read_fd, &self.read_buf)) {
                .bytes => |n| {
                    if (self.router) |r| {
                        const rc = zawra_inspector_router_feed_pipe(r, &self.read_buf, n);
                        if (!FfiStatus.isOk(rc)) {
                            std.debug.print("[ZAWRA-INSPECTOR] feed_pipe failed: status={d}\n", .{rc});
                            logLastFfiError("zawra_inspector_router_feed_pipe");
                        }
                    }
                },
                .would_block => return,
                .interrupted => continue,
                .eof => {
                    std.debug.print("[ZAWRA-INSPECTOR] pipe read EOF on fd {d}; disarming read watch\n", .{self.read_fd});
                    self.read_dead = true;
                    return;
                },
                .failed => {
                    self.read_dead = true;
                    return;
                },
            }
        }
    }

    /// Queues a NUL-delimited JSON-RPC frame for fd 4 and immediately attempts
    /// a non-blocking flush. Partial writes / `WouldBlock` remain queued.
    pub fn writeFrame(self: *InspectorPipe, json_payload: []const u8) !void {
        if (self.write_dead) return error.PipeWriteDead;
        try self.out_queue.enqueueFrame(json_payload);
        self.flushWrite();
    }

    /// Flushes any pending outbound frames to fd 4 without blocking.
    pub fn flushWrite(self: *InspectorPipe) void {
        if (self.write_dead or self.write_fd < 0 or !self.out_queue.hasPending()) return;
        const ok = self.out_queue.flushWith(self.write_fd, posixWriteNonBlocking);
        if (!ok) {
            std.debug.print("[ZAWRA-INSPECTOR] pipe write failed on fd {d}; disarming write\n", .{self.write_fd});
            self.out_queue.deinit();
            self.write_dead = true;
        }
    }

    /// Forwards an outgoing WebKit Inspector JSON-RPC message into the Rust router.
    pub fn forwardWebKitEvent(self: *InspectorPipe, tab_id: u32, json: []const u8) void {
        const r = self.router orelse return;
        if (json.len == 0) return;
        const rc = zawra_inspector_router_webkit_event(r, tab_id, json.ptr, json.len);
        if (!FfiStatus.isOk(rc)) {
            std.debug.print("[ZAWRA-INSPECTOR] webkit_event failed tab_id={d} status={d}\n", .{ tab_id, rc });
            logLastFfiError("zawra_inspector_router_webkit_event");
        }
    }

    pub fn registerTarget(self: *InspectorPipe, tab_id: u32, context_id: u32, url: []const u8) void {
        const r = self.router orelse return;
        const ptr: ?[*]const u8 = if (url.len > 0) url.ptr else null;
        const rc = zawra_inspector_router_register_target(r, tab_id, context_id, ptr, url.len);
        if (!FfiStatus.isOk(rc)) {
            std.debug.print("[ZAWRA-INSPECTOR] register_target failed tab_id={d} status={d}\n", .{ tab_id, rc });
            logLastFfiError("zawra_inspector_router_register_target");
        }
    }

    pub fn unregisterTarget(self: *InspectorPipe, tab_id: u32) void {
        const r = self.router orelse return;
        const rc = zawra_inspector_router_unregister_target(r, tab_id);
        if (!FfiStatus.isOk(rc)) {
            std.debug.print("[ZAWRA-INSPECTOR] unregister_target failed tab_id={d} status={d}\n", .{ tab_id, rc });
            logLastFfiError("zawra_inspector_router_unregister_target");
        }
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

// Compile-time ABI guard: fails `zig build` immediately on any layout drift vs include/zawra_inspector.h
comptime {
    if (builtin.cpu.arch == .x86_64 and builtin.os.tag == .linux) {
        if (@sizeOf(InspectorCallbacks) != 48)
            @compileError("InspectorCallbacks size mismatch with include/zawra_inspector.h (expected 48 bytes)");
        if (@alignOf(InspectorCallbacks) != 8)
            @compileError("InspectorCallbacks alignment mismatch with include/zawra_inspector.h (expected 8 bytes)");
        if (@offsetOf(InspectorCallbacks, "abi_version") != 0)
            @compileError("InspectorCallbacks.abi_version offset mismatch (expected 0)");
        if (@offsetOf(InspectorCallbacks, "struct_size") != 8)
            @compileError("InspectorCallbacks.struct_size offset mismatch (expected 8)");
        if (@offsetOf(InspectorCallbacks, "user_data") != 16)
            @compileError("InspectorCallbacks.user_data offset mismatch (expected 16)");
        if (@offsetOf(InspectorCallbacks, "on_send_pipe") != 24)
            @compileError("InspectorCallbacks.on_send_pipe offset mismatch (expected 24)");
        if (@offsetOf(InspectorCallbacks, "on_send_webkit_inspector") != 32)
            @compileError("InspectorCallbacks.on_send_webkit_inspector offset mismatch (expected 32)");
        if (@offsetOf(InspectorCallbacks, "on_shell_command") != 40)
            @compileError("InspectorCallbacks.on_shell_command offset mismatch (expected 40)");
    }
    if (ABI_VERSION != 1)
        @compileError("ABI_VERSION drifted from include/zawra_inspector.h v1");
}

test "InspectorCallbacks C-ABI layout matches include/zawra_inspector.h on x86_64" {
    if (builtin.cpu.arch == .x86_64 and builtin.os.tag == .linux) {
        try std.testing.expectEqual(@as(usize, 48), @sizeOf(InspectorCallbacks));
        try std.testing.expectEqual(@as(usize, 8), @alignOf(InspectorCallbacks));
        try std.testing.expectEqual(@as(usize, 0), @offsetOf(InspectorCallbacks, "abi_version"));
        try std.testing.expectEqual(@as(usize, 8), @offsetOf(InspectorCallbacks, "struct_size"));
        try std.testing.expectEqual(@as(usize, 16), @offsetOf(InspectorCallbacks, "user_data"));
        try std.testing.expectEqual(@as(usize, 24), @offsetOf(InspectorCallbacks, "on_send_pipe"));
        try std.testing.expectEqual(@as(usize, 32), @offsetOf(InspectorCallbacks, "on_send_webkit_inspector"));
        try std.testing.expectEqual(@as(usize, 40), @offsetOf(InspectorCallbacks, "on_shell_command"));
    }
    const cb = InspectorCallbacks{};
    try std.testing.expectEqual(ABI_VERSION, cb.abi_version);
    try std.testing.expectEqual(@sizeOf(InspectorCallbacks), cb.struct_size);
}

test "parseInspectorPipeFlag detects flag before -- separator" {
    try std.testing.expect(parseInspectorPipeFlag(&.{ "zawra", "--headless", "--inspector-pipe" }));
    try std.testing.expect(!parseInspectorPipeFlag(&.{ "zawra", "--headless" }));
    try std.testing.expect(!parseInspectorPipeFlag(&.{ "zawra", "--", "--inspector-pipe" }));
    try std.testing.expect(!parseInspectorPipeFlag(&.{ "zawra", "--inspector-pipe=true" }));
}

test "OutboundQueue NUL-delimited framing and partial/WouldBlock writes" {
    const FakeWriter = struct {
        out: std.ArrayListUnmanaged(u8) = .empty,
        alloc: std.mem.Allocator,
        max_chunk: usize,
        block_after: usize,
        calls: usize = 0,

        fn write(self: *@This(), data: []const u8) WriteResult {
            self.calls += 1;
            if (self.calls > self.block_after) return .would_block;
            const n = @min(data.len, self.max_chunk);
            self.out.appendSlice(self.alloc, data[0..n]) catch return .failed;
            return .{ .bytes = n };
        }
    };

    const alloc = std.testing.allocator;
    var q = OutboundQueue.init(alloc);
    defer q.deinit();

    try q.enqueueFrame("{\"id\":1}");
    try q.enqueueFrame("{\"id\":2,\"ok\":true}");
    try std.testing.expectEqual(@as(usize, 9 + 19), q.pendingBytes());
    try std.testing.expect(q.hasPending());

    var writer = FakeWriter{ .alloc = alloc, .max_chunk = 5, .block_after = 2 };
    defer writer.out.deinit(alloc);

    // First flush: call 1 writes 5 bytes, call 2 writes remaining 4 bytes of frame 1, call 3 hits would_block
    try std.testing.expect(q.flushWith(&writer, FakeWriter.write));
    try std.testing.expectEqualStrings("{\"id\":1}\x00", writer.out.items);
    try std.testing.expectEqual(@as(usize, 19), q.pendingBytes());
    try std.testing.expect(q.hasPending());

    // Second flush: allow remaining chunks to drain completely
    writer.block_after = 100;
    try std.testing.expect(q.flushWith(&writer, FakeWriter.write));
    try std.testing.expectEqualStrings("{\"id\":1}\x00{\"id\":2,\"ok\":true}\x00", writer.out.items);
    try std.testing.expectEqual(@as(usize, 0), q.pendingBytes());
    try std.testing.expect(!q.hasPending());
}

test "OutboundQueue rejects embedded NUL and oversized frames" {
    const alloc = std.testing.allocator;
    var q = OutboundQueue.init(alloc);
    defer q.deinit();

    try std.testing.expectError(error.EmbeddedNul, q.enqueueFrame("abc\x00def"));

    var small_q = OutboundQueue.init(alloc);
    defer small_q.deinit();
    small_q.max_queued_bytes = 8;
    try small_q.enqueueFrame("12345"); // 6 bytes incl. NUL
    try std.testing.expectError(error.OutboundQueueFull, small_q.enqueueFrame("123")); // 4 bytes > remaining 2
}

test "parseShellCommand handles all five router shell commands" {
    const alloc = std.testing.allocator;
    {
        var res = parseShellCommand(alloc, "{\"cmd\":\"create_context\",\"id\":1,\"private\":true}").?;
        defer res.parsed.deinit();
        try std.testing.expectEqual(ShellCommandKind.create_context, res.cmd.kind);
        try std.testing.expectEqual(@as(?i64, 1), res.cmd.id);
        try std.testing.expect(res.cmd.is_private);
    }
    {
        var res = parseShellCommand(alloc, "{\"command\":\"create_page\",\"context_id\":2,\"tab_id\":7,\"url\":\"https://example.com\"}").?;
        defer res.parsed.deinit();
        try std.testing.expectEqual(ShellCommandKind.create_page, res.cmd.kind);
        try std.testing.expectEqual(@as(?u32, 2), res.cmd.context_id);
        try std.testing.expectEqual(@as(?u32, 7), res.cmd.tab_id);
        try std.testing.expectEqualStrings("https://example.com", res.cmd.url.?);
    }
    {
        var res = parseShellCommand(alloc, "{\"type\":\"delete_context\",\"contextId\":2}").?;
        defer res.parsed.deinit();
        try std.testing.expectEqual(ShellCommandKind.delete_context, res.cmd.kind);
        try std.testing.expectEqual(@as(?u32, 2), res.cmd.context_id);
    }
    {
        var res = parseShellCommand(alloc, "{\"cmd\":\"close_browser\"}").?;
        defer res.parsed.deinit();
        try std.testing.expectEqual(ShellCommandKind.close_browser, res.cmd.kind);
    }
    {
        var res = parseShellCommand(alloc, "{\"cmd\":\"screenshot\",\"tabId\":3}").?;
        defer res.parsed.deinit();
        try std.testing.expectEqual(ShellCommandKind.screenshot, res.cmd.kind);
        try std.testing.expectEqual(@as(?u32, 3), res.cmd.tab_id);
    }
    try std.testing.expect(parseShellCommand(alloc, "{\"cmd\":\"unknown\"}") == null);
}
