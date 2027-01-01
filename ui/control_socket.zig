//! Opt-in, non-blocking Unix-domain newline-delimited JSON control socket
//! for automated GUI and real-input testing of Zawra's Zig UI shell.
//!
//! Activated only when `--control-socket=<path>`, `--control-socket <path>`,
//! or environment variable `ZAWRA_CONTROL_SOCKET` is set. Off by default.

const std = @import("std");
const builtin = @import("builtin");
const zrt = @import("zrt");

const MAX_PATH_LEN: usize = 107; // Linux sockaddr_un.sun_path is 108 bytes incl. NUL
const MAX_CLIENTS: usize = 4;
const READ_BUF_LEN: usize = 8192;
const RESP_BUF_LEN: usize = 32768;
const MAX_READS_PER_POLL: usize = 8;
const MAX_CMDS_PER_POLL: usize = 16;

/// Platform handle type exposed to `ui/shell.zig` for event-loop polling.
/// Matches `std.c.fd_t` on POSIX and uses `-1` sentinel `i32` on Windows.
pub const RawFd = if (builtin.os.tag == .windows) i32 else std.c.fd_t;

const ReadResult = union(enum) {
    bytes: usize,
    eof,
    would_block,
    interrupted,
    failed,
};

const AcceptResult = union(enum) {
    client: Transport.Handle,
    would_block,
    interrupted,
    failed,
};

const Transport = if (builtin.os.tag == .windows) WindowsTransport else PosixTransport;

const PosixTransport = struct {
    const c = std.c;
    pub const Handle = c.fd_t;
    pub const invalid_handle: Handle = -1;

    extern "c" fn umask(mask: c.mode_t) c.mode_t;
    extern "c" fn chmod(path: [*:0]const u8, mode: c.mode_t) c_int;

    pub fn isValid(handle: Handle) bool {
        return handle >= 0;
    }

    pub fn rawFd(handle: Handle) RawFd {
        return handle;
    }

    pub fn listen(path: []const u8, path_z: [*:0]const u8) !Handle {
        // Only unlink an existing path if stat confirms it is a Unix domain socket.
        if (zrt.fs.statPath(path)) |st| {
            if (builtin.os.tag == .linux) {
                if ((st.mode & std.os.linux.S.IFMT) != std.os.linux.S.IFSOCK) {
                    return error.PathExistsNotSocket;
                }
            } else {
                if (st.is_regular or st.is_dir or st.is_symlink) {
                    return error.PathExistsNotSocket;
                }
            }
            if (c.unlink(path_z) != 0) {
                std.debug.print("[ZAWRA-CTRL] unlink failed for existing socket {s}\n", .{path});
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => {
                std.debug.print("[ZAWRA-CTRL] zrt.fs.statPath failed for {s}: {}\n", .{ path, err });
                return err;
            },
        }

        const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketCreateFailed;
        errdefer _ = c.close(fd);

        try setNonBlockAndCloexec(fd);

        var addr: c.sockaddr.un = .{
            .family = c.AF.UNIX,
            .path = @splat(0),
        };
        @memcpy(addr.path[0..path.len], path);

        // Restrict socket permissions to owner-only (0600) atomically at bind time.
        const prev_umask = umask(0o177);
        const bind_rc = c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un));
        _ = umask(prev_umask);
        if (bind_rc != 0) {
            return error.SocketBindFailed;
        }
        errdefer _ = c.unlink(path_z);
        _ = chmod(path_z, 0o600);

        if (c.listen(fd, 4) != 0) {
            return error.SocketListenFailed;
        }

        return fd;
    }

    pub fn close(handle: Handle) void {
        if (handle >= 0) {
            _ = c.close(handle);
        }
    }

    pub fn unlink(path_z: [*:0]const u8) void {
        _ = c.unlink(path_z);
    }

    pub fn accept(listen_handle: Handle) AcceptResult {
        const client_fd = c.accept(listen_handle, null, null);
        if (client_fd < 0) {
            const err = c.errno(client_fd);
            if (err == .AGAIN) return .would_block;
            if (err == .INTR) return .interrupted;
            std.debug.print("[ZAWRA-CTRL] accept failed on fd {d}: {}\n", .{ listen_handle, err });
            return .failed;
        }

        setNonBlockAndCloexec(client_fd) catch |err| {
            std.debug.print("[ZAWRA-CTRL] setNonBlockAndCloexec failed on client fd {d}: {}\n", .{ client_fd, err });
            _ = c.close(client_fd);
            return .failed;
        };

        return .{ .client = client_fd };
    }

    pub fn read(handle: Handle, dst: []u8) ReadResult {
        const n = c.read(handle, dst.ptr, dst.len);
        if (n > 0) return .{ .bytes = @intCast(n) };
        if (n == 0) return .eof;
        const err = c.errno(n);
        if (err == .AGAIN) return .would_block;
        if (err == .INTR) return .interrupted;
        std.debug.print("[ZAWRA-CTRL] read failed on fd {d}: {}\n", .{ handle, err });
        return .failed;
    }

    pub fn writeAllNonBlocking(handle: Handle, data: []const u8) bool {
        var written: usize = 0;
        var retries: usize = 0;
        while (written < data.len) {
            const rem = data[written..];
            if (comptime builtin.os.tag == .linux) {
                const rc = std.os.linux.sendto(handle, rem.ptr, rem.len, std.os.linux.MSG.NOSIGNAL, null, 0);
                const err = std.os.linux.errno(rc);
                if (err == .SUCCESS) {
                    if (rc == 0) return false;
                    written += rc;
                    retries = 0;
                } else if (err == .INTR) {
                    continue;
                } else if (err == .AGAIN and retries < 8) {
                    retries += 1;
                    zrt.time.sleepNs(250_000);
                    continue;
                } else {
                    std.debug.print("[ZAWRA-CTRL] writeAllNonBlocking sendto failed on fd {d}: {}\n", .{ handle, err });
                    return false;
                }
            } else {
                const flags: u32 = if (@hasDecl(c.MSG, "NOSIGNAL")) c.MSG.NOSIGNAL else 0;
                const rc = c.send(handle, rem.ptr, rem.len, flags);
                if (rc > 0) {
                    written += @intCast(rc);
                    retries = 0;
                } else if (rc == 0) {
                    return false;
                } else {
                    const err = c.errno(rc);
                    if (err == .INTR) {
                        continue;
                    } else if (err == .AGAIN and retries < 8) {
                        retries += 1;
                        zrt.time.sleepNs(250_000);
                        continue;
                    } else {
                        std.debug.print("[ZAWRA-CTRL] writeAllNonBlocking send failed on fd {d}: {}\n", .{ handle, err });
                        return false;
                    }
                }
            }
        }
        return true;
    }

    fn setNonBlockAndCloexec(fd: Handle) !void {
        const fl = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
        if (fl < 0) return error.FcntlFailed;
        const o_nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
        if (c.fcntl(fd, c.F.SETFL, fl | o_nonblock) < 0) return error.FcntlFailed;

        const fd_flags = c.fcntl(fd, c.F.GETFD, @as(c_int, 0));
        if (fd_flags >= 0) {
            _ = c.fcntl(fd, c.F.SETFD, fd_flags | c.FD_CLOEXEC);
        }
    }
};

const WindowsTransport = struct {
    pub const Handle = ?*anyopaque;
    pub const invalid_handle: Handle = null;

    const PIPE_ACCESS_DUPLEX: u32 = 0x0000_0003;
    const PIPE_TYPE_BYTE: u32 = 0x0000_0000;
    const PIPE_READMODE_BYTE: u32 = 0x0000_0000;
    const PIPE_NOWAIT: u32 = 0x0000_0001;
    const PIPE_UNLIMITED_INSTANCES: u32 = 255;
    const ERROR_PIPE_CONNECTED: u32 = 535;
    const ERROR_NO_DATA: u32 = 232;
    const ERROR_PIPE_LISTENING: u32 = 536;
    const ERROR_BROKEN_PIPE: u32 = 109;

    extern "kernel32" fn CreateNamedPipeA(
        lpName: [*:0]const u8,
        dwOpenMode: u32,
        dwPipeMode: u32,
        nMaxInstances: u32,
        nOutBufferSize: u32,
        nInBufferSize: u32,
        nDefaultTimeOut: u32,
        lpSecurityAttributes: ?*anyopaque,
    ) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn ConnectNamedPipe(hNamedPipe: *anyopaque, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn ReadFile(hFile: *anyopaque, lpBuffer: [*]u8, nNumberOfBytesToRead: u32, lpNumberOfBytesRead: *u32, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(hFile: *anyopaque, lpBuffer: [*]const u8, nNumberOfBytesToWrite: u32, lpNumberOfBytesWritten: *u32, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;

    const INVALID_HANDLE_VAL: usize = std.math.maxInt(usize);

    pub fn isValid(h: Handle) bool {
        const ptr = h orelse return false;
        return @intFromPtr(ptr) != INVALID_HANDLE_VAL;
    }

    pub fn rawFd(_: Handle) RawFd {
        return -1;
    }

    pub fn listen(path: []const u8, _: [*:0]const u8) !Handle {
        const leaf = if (std.mem.lastIndexOfAny(u8, path, "/\\")) |idx| path[idx + 1 ..] else path;
        var pipe_buf: [256:0]u8 = undefined;
        const pipe_name = std.fmt.bufPrintZ(&pipe_buf, "\\\\.\\pipe\\{s}", .{leaf}) catch return error.PathTooLong;
        const h = CreateNamedPipeA(
            pipe_name.ptr,
            PIPE_ACCESS_DUPLEX,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_NOWAIT,
            PIPE_UNLIMITED_INSTANCES,
            4096,
            4096,
            0,
            null,
        );
        if (!isValid(h)) {
            std.debug.print("[ZAWRA-CTRL] CreateNamedPipeA({s}) failed (err={d})\n", .{ pipe_name, GetLastError() });
            return error.SocketCreateFailed;
        }
        return h;
    }

    pub fn close(h: Handle) void {
        if (isValid(h)) {
            _ = CloseHandle(h.?);
        }
    }

    pub fn unlink(_: [*:0]const u8) void {}

    pub fn accept(listen_h: Handle) AcceptResult {
        if (!isValid(listen_h)) return .would_block;
        if (ConnectNamedPipe(listen_h.?, null) != 0) {
            return .{ .client = listen_h };
        }
        const err = GetLastError();
        if (err == ERROR_PIPE_CONNECTED) {
            return .{ .client = listen_h };
        }
        if (err == ERROR_PIPE_LISTENING or err == ERROR_NO_DATA) {
            return .would_block;
        }
        return .err;
    }

    pub fn read(h: Handle, buf: []u8) ReadResult {
        if (!isValid(h)) return .eof;
        var n_read: u32 = 0;
        if (ReadFile(h.?, buf.ptr, @intCast(buf.len), &n_read, null) != 0) {
            return if (n_read == 0) .eof else .{ .bytes = n_read };
        }
        const err = GetLastError();
        if (err == ERROR_NO_DATA or err == ERROR_PIPE_LISTENING) return .would_block;
        if (err == ERROR_BROKEN_PIPE) return .eof;
        return .err;
    }

    pub fn writeAllNonBlocking(h: Handle, data: []const u8) bool {
        if (!isValid(h)) return false;
        var offset: usize = 0;
        while (offset < data.len) {
            var n_written: u32 = 0;
            if (WriteFile(h.?, data[offset..].ptr, @intCast(data.len - offset), &n_written, null) != 0) {
                if (n_written == 0) return false;
                offset += n_written;
                continue;
            }
            return false;
        }
        return true;
    }
};

pub const Callbacks = struct {
    on_pointer: *const fn (event_type: u32, x: f32, y: f32, button: u32, state: u32) void,
    on_key: *const fn (key: u32, state: u32, modifiers: u32) void,
    on_scroll: *const fn (x: f32, y: f32, delta_x: f64, delta_y: f64, source: u32, time_ms: u32, is_stop: u32) void,
};

const Client = struct {
    handle: Transport.Handle = Transport.invalid_handle,
    read_buf: [READ_BUF_LEN]u8 = undefined,
    read_len: usize = 0,
    discarding_line: bool = false,

    fn isActive(self: *const Client) bool {
        return Transport.isValid(self.handle);
    }

    fn close(self: *Client) void {
        if (Transport.isValid(self.handle)) {
            Transport.close(self.handle);
            self.handle = Transport.invalid_handle;
        }
        self.read_len = 0;
        self.discarding_line = false;
    }
};

pub const ControlSocket = struct {
    listen_handle: Transport.Handle = Transport.invalid_handle,
    path_buf: [MAX_PATH_LEN + 1:0]u8 = @splat(0),
    path_len: usize = 0,
    clients: [MAX_CLIENTS]Client = @splat(.{}),
    quit_requested: bool = false,
    listen_dead: bool = false,

    pub fn init(path: []const u8) !ControlSocket {
        if (path.len == 0 or path.len > MAX_PATH_LEN) {
            return error.InvalidSocketPath;
        }
        if (std.mem.indexOfScalar(u8, path, 0) != null) {
            return error.InvalidSocketPath;
        }

        var self = ControlSocket{};
        @memcpy(self.path_buf[0..path.len], path);
        self.path_buf[path.len] = 0;
        self.path_len = path.len;

        self.listen_handle = try Transport.listen(path, &self.path_buf);
        return self;
    }

    pub fn deinit(self: *ControlSocket) void {
        for (&self.clients) |*client| {
            client.close();
        }
        if (Transport.isValid(self.listen_handle)) {
            Transport.close(self.listen_handle);
            self.listen_handle = Transport.invalid_handle;
        }
        if (self.path_len > 0) {
            Transport.unlink(&self.path_buf);
            self.path_len = 0;
        }
    }

    pub fn getPath(self: *const ControlSocket) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn getListenFd(self: *const ControlSocket) RawFd {
        return Transport.rawFd(self.listen_handle);
    }

    pub fn getActiveClientFds(self: *const ControlSocket, out: []RawFd) usize {
        var count: usize = 0;
        for (&self.clients) |*client| {
            if (client.isActive()) {
                if (count >= out.len) break;
                out[count] = Transport.rawFd(client.handle);
                count += 1;
            }
        }
        return count;
    }

    /// Non-blocking poll: accepts new clients and processes all complete
    /// newline-delimited JSON commands currently buffered.
    pub fn poll(self: *ControlSocket, shell: anytype, callbacks: Callbacks) void {
        if (!Transport.isValid(self.listen_handle)) return;

        if (comptime builtin.os.tag != .windows) {
            var pfds: [1 + MAX_CLIENTS]std.c.pollfd = undefined;
            var pfd_client_idx: [1 + MAX_CLIENTS]usize = undefined;
            pfds[0] = .{
                .fd = self.listen_handle,
                .events = std.c.POLL.IN,
                .revents = 0,
            };
            var n: usize = 1;
            for (&self.clients, 0..) |*client, idx| {
                if (!client.isActive()) continue;
                pfds[n] = .{
                    .fd = client.handle,
                    .events = std.c.POLL.IN,
                    .revents = 0,
                };
                pfd_client_idx[n] = idx;
                n += 1;
            }
            const rc = std.c.poll(pfds[0..n].ptr, @intCast(n), 0);
            if (rc <= 0) return;

            const lrev = pfds[0].revents;
            if ((lrev & (std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL)) != 0 and !self.listen_dead) {
                std.debug.print("[ZAWRA-CTRL] ERROR: control listen fd {d} reported revents=0x{x}; disarming watch to prevent spin\n", .{ self.listen_handle, lrev });
                self.listen_dead = true;
            } else if ((lrev & std.c.POLL.IN) != 0) {
                self.acceptPending();
            }

            var i: usize = 1;
            while (i < n) : (i += 1) {
                const crev = pfds[i].revents;
                if (crev == 0) continue;
                const client = &self.clients[pfd_client_idx[i]];
                if (!client.isActive()) continue;
                if ((crev & std.c.POLL.IN) != 0) {
                    self.serviceClient(client, shell, callbacks);
                }
                if (client.isActive() and (crev & (std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL)) != 0) {
                    client.close();
                }
            }
            return;
        }

        self.acceptPending();
        for (&self.clients) |*client| {
            if (!client.isActive()) continue;
            self.serviceClient(client, shell, callbacks);
        }
    }

    fn acceptPending(self: *ControlSocket) void {
        while (true) {
            const client_handle = switch (Transport.accept(self.listen_handle)) {
                .client => |h| h,
                .interrupted => continue,
                .would_block, .failed => break,
            };

            var stored = false;
            for (&self.clients) |*slot| {
                if (!slot.isActive()) {
                    slot.handle = client_handle;
                    slot.read_len = 0;
                    slot.discarding_line = false;
                    stored = true;
                    break;
                }
            }
            if (!stored) {
                _ = Transport.writeAllNonBlocking(client_handle, "{\"id\":null,\"ok\":false,\"error\":\"too_many_clients\"}\n");
                Transport.close(client_handle);
            }
        }
    }

    fn serviceClient(self: *ControlSocket, client: *Client, shell: anytype, callbacks: Callbacks) void {
        var reads: usize = 0;
        var cmds: usize = 0;
        // Drain any buffered complete lines left from a previous capped poll first.
        self.drainLines(client, shell, callbacks, &cmds);
        if (!client.isActive()) return;

        while (reads < MAX_READS_PER_POLL and cmds < MAX_CMDS_PER_POLL) {
            if (client.read_len >= client.read_buf.len) {
                if (!client.discarding_line) {
                    // Single command line exceeded bounded buffer: report once and discard until '\n'.
                    if (!Transport.writeAllNonBlocking(client.handle, "{\"id\":null,\"ok\":false,\"error\":\"line_too_long\"}\n")) {
                        client.close();
                        return;
                    }
                    client.discarding_line = true;
                }
                client.read_len = 0;
            }
            const dst = client.read_buf[client.read_len..];
            switch (Transport.read(client.handle, dst)) {
                .bytes => |n| {
                    reads += 1;
                    client.read_len += n;
                    self.drainLines(client, shell, callbacks, &cmds);
                    if (!client.isActive()) return;
                },
                .eof, .failed => {
                    client.close();
                    return;
                },
                .would_block => break,
                .interrupted => continue,
            }
        }
    }

    fn drainLines(self: *ControlSocket, client: *Client, shell: anytype, callbacks: Callbacks, cmds: *usize) void {
        while (client.read_len > 0 and cmds.* < MAX_CMDS_PER_POLL) {
            const buf = client.read_buf[0..client.read_len];
            if (client.discarding_line) {
                if (std.mem.indexOfScalar(u8, buf, '\n')) |nl_idx| {
                    const remaining = client.read_len - (nl_idx + 1);
                    if (remaining > 0) {
                        std.mem.copyForwards(u8, client.read_buf[0..remaining], client.read_buf[nl_idx + 1 .. client.read_len]);
                    }
                    client.read_len = remaining;
                    client.discarding_line = false;
                    continue;
                }
                client.read_len = 0;
                break;
            }

            const nl_idx = std.mem.indexOfScalar(u8, buf, '\n') orelse break;
            const raw_line = std.mem.trimEnd(u8, buf[0..nl_idx], "\r");
            const remaining = client.read_len - (nl_idx + 1);

            if (raw_line.len > 0) {
                cmds.* += 1;
                var resp_buf: [RESP_BUF_LEN]u8 = undefined;
                const resp = self.handleCommandLine(raw_line, &resp_buf, shell, callbacks);
                if (!Transport.writeAllNonBlocking(client.handle, resp)) {
                    client.close();
                    return;
                }
            }

            if (remaining > 0) {
                std.mem.copyForwards(u8, client.read_buf[0..remaining], client.read_buf[nl_idx + 1 .. client.read_len]);
            }
            client.read_len = remaining;
        }
    }

    fn handleCommandLine(
        self: *ControlSocket,
        line: []const u8,
        resp_buf: *[RESP_BUF_LEN]u8,
        shell: anytype,
        callbacks: Callbacks,
    ) []const u8 {
        var parsed = std.json.parseFromSlice(
            std.json.Value,
            std.heap.c_allocator,
            line,
            .{},
        ) catch {
            return formatError(resp_buf, null, "invalid_json");
        };
        defer parsed.deinit();

        const root = switch (parsed.value) {
            .object => |obj| obj,
            else => return formatError(resp_buf, null, "expected_object"),
        };

        const id_val: ?std.json.Value = root.get("id");
        const cmd_val = root.get("cmd") orelse return formatError(resp_buf, id_val, "missing_cmd");
        const cmd = switch (cmd_val) {
            .string => |s| s,
            else => return formatError(resp_buf, id_val, "invalid_cmd"),
        };

        if (std.mem.eql(u8, cmd, "ping")) {
            return formatPing(resp_buf, id_val);
        } else if (std.mem.eql(u8, cmd, "state")) {
            return formatState(resp_buf, id_val, shell);
        } else if (std.mem.eql(u8, cmd, "navigate")) {
            const url = getStringField(root, "url") orelse return formatError(resp_buf, id_val, "missing_url");
            if (url.len == 0) return formatError(resp_buf, id_val, "empty_url");
            shell.navigateToUrl(url);
            return formatOk(resp_buf, id_val);
        } else if (std.mem.eql(u8, cmd, "new_tab")) {
            shell.addNewTab() catch return formatError(resp_buf, id_val, "new_tab_failed");
            if (getStringField(root, "url")) |url| {
                if (url.len > 0) {
                    shell.navigateToUrl(url);
                }
            }
            const tab_idx: usize = if (shell.tabs.items.len > 0) shell.tabs.items.len - 1 else 0;
            const tab_id: u32 = if (shell.tabs.items.len > 0) shell.tabs.items[tab_idx].id else 0;
            var w = BufWriter.init(resp_buf);
            w.writeAll("{\"id\":");
            writeJsonId(&w, id_val);
            w.print(",\"ok\":true,\"tab_index\":{d},\"tab_id\":{d}}}\n", .{ tab_idx, tab_id });
            return w.slice();
        } else if (std.mem.eql(u8, cmd, "close_tab")) {
            const idx: usize = if (root.get("index")) |idx_val| blk: {
                const n = getIntFieldValue(idx_val) orelse return formatError(resp_buf, id_val, "invalid_index");
                if (n < 0) return formatError(resp_buf, id_val, "index_out_of_bounds");
                const u: usize = @intCast(n);
                if (u >= shell.tabs.items.len) return formatError(resp_buf, id_val, "index_out_of_bounds");
                break :blk u;
            } else blk: {
                var active_idx: ?usize = null;
                for (shell.tabs.items, 0..) |tab, i| {
                    if (tab.active) {
                        active_idx = i;
                        break;
                    }
                }
                break :blk active_idx orelse {
                    if (shell.tabs.items.len == 0) return formatError(resp_buf, id_val, "no_tabs");
                    break :blk 0;
                };
            };
            shell.closeTab(idx) catch return formatError(resp_buf, id_val, "close_tab_failed");
            return formatOk(resp_buf, id_val);
        } else if (std.mem.eql(u8, cmd, "pointer_move")) {
            const x = getFloatField(root, "x") orelse return formatError(resp_buf, id_val, "missing_x");
            const y = getFloatField(root, "y") orelse return formatError(resp_buf, id_val, "missing_y");
            callbacks.on_pointer(0, x, y, 0, 0);
            return formatOk(resp_buf, id_val);
        } else if (std.mem.eql(u8, cmd, "pointer_click")) {
            const x = getFloatField(root, "x") orelse return formatError(resp_buf, id_val, "missing_x");
            const y = getFloatField(root, "y") orelse return formatError(resp_buf, id_val, "missing_y");
            const button: u32 = if (root.get("button")) |bval| blk: {
                const n = getIntFieldValue(bval) orelse return formatError(resp_buf, id_val, "invalid_button");
                if (n < 0 or n > std.math.maxInt(u32)) return formatError(resp_buf, id_val, "invalid_button");
                break :blk @intCast(n);
            } else 1;
            callbacks.on_pointer(0, x, y, 0, 0);
            callbacks.on_pointer(1, x, y, button, 1);
            callbacks.on_pointer(2, x, y, button, 0);
            return formatOk(resp_buf, id_val);
        } else if (std.mem.eql(u8, cmd, "key")) {
            const maybe_keysym: ?u32 = if (root.get("keysym")) |kv| blk: {
                const n = getIntFieldValue(kv) orelse return formatError(resp_buf, id_val, "invalid_keysym");
                if (n < 0 or n > std.math.maxInt(u32)) return formatError(resp_buf, id_val, "invalid_keysym");
                break :blk @intCast(n);
            } else null;
            const modifiers: u32 = if (root.get("modifiers")) |mv| blk: {
                const n = getIntFieldValue(mv) orelse return formatError(resp_buf, id_val, "invalid_modifiers");
                if (n < 0 or n > std.math.maxInt(u32)) return formatError(resp_buf, id_val, "invalid_modifiers");
                break :blk @intCast(n);
            } else 0;
            const maybe_text = getStringField(root, "text");

            if (maybe_keysym == null and (maybe_text == null or maybe_text.?.len == 0)) {
                return formatError(resp_buf, id_val, "missing_keysym_or_text");
            }

            if (maybe_keysym) |ks| {
                const evdev_code = keysymToEvdev(ks);
                callbacks.on_key(evdev_code, 1, modifiers);
                callbacks.on_key(evdev_code, 0, modifiers);
            }
            if (maybe_text) |txt| {
                for (txt) |ch| {
                    if (asciiToEvdev(ch)) |mapped| {
                        const mod = if (mapped.shift) (modifiers | 1) else modifiers;
                        callbacks.on_key(mapped.code, 1, mod);
                        callbacks.on_key(mapped.code, 0, mod);
                    } else if (ch >= 32 and ch <= 126) {
                        callbacks.on_key(ch, 1, modifiers);
                        callbacks.on_key(ch, 0, modifiers);
                    }
                }
            }
            return formatOk(resp_buf, id_val);
        } else if (std.mem.eql(u8, cmd, "scroll")) {
            const x = getFloatField(root, "x") orelse return formatError(resp_buf, id_val, "missing_x");
            const y = getFloatField(root, "y") orelse return formatError(resp_buf, id_val, "missing_y");
            const dx: f64 = if (root.get("dx") != null) (getFloat64Field(root, "dx") orelse return formatError(resp_buf, id_val, "invalid_dx")) else 0.0;
            const dy: f64 = if (root.get("dy") != null) (getFloat64Field(root, "dy") orelse return formatError(resp_buf, id_val, "invalid_dy")) else 0.0;
            const source: u32 = if (root.get("source")) |sv| blk: {
                const n = getIntFieldValue(sv) orelse return formatError(resp_buf, id_val, "invalid_source");
                if (n < 0 or n > std.math.maxInt(u32)) return formatError(resp_buf, id_val, "invalid_source");
                break :blk @intCast(n);
            } else 0;
            const is_stop: u32 = if (root.get("is_stop")) |sv| switch (sv) {
                .bool => |b| if (b) 1 else 0,
                .integer => |n| if (n != 0) 1 else 0,
                else => return formatError(resp_buf, id_val, "invalid_is_stop"),
            } else 0;
            callbacks.on_scroll(x, y, dx, dy, source, 0, is_stop);
            return formatOk(resp_buf, id_val);
        } else if (std.mem.eql(u8, cmd, "quit")) {
            self.quit_requested = true;
            return formatOk(resp_buf, id_val);
        } else {
            return formatError(resp_buf, id_val, "unknown_cmd");
        }
    }
};

pub fn resolveControlSocketPath(
    allocator: std.mem.Allocator,
    cli_path: ?[]const u8,
) ?[]u8 {
    if (cli_path) |p| {
        if (p.len > 0) return allocator.dupe(u8, p) catch null;
        return null;
    }
    const env_val = zrt.env.get(allocator, "ZAWRA_CONTROL_SOCKET") catch return null;
    if (env_val) |p| {
        if (p.len == 0) {
            allocator.free(p);
            return null;
        }
        return p;
    }
    return null;
}

const EvdevKey = struct {
    code: u32,
    shift: bool,
};

pub fn asciiToEvdev(ch: u8) ?EvdevKey {
    return switch (ch) {
        'a' => .{ .code = 30, .shift = false },
        'b' => .{ .code = 48, .shift = false },
        'c' => .{ .code = 46, .shift = false },
        'd' => .{ .code = 32, .shift = false },
        'e' => .{ .code = 18, .shift = false },
        'f' => .{ .code = 33, .shift = false },
        'g' => .{ .code = 34, .shift = false },
        'h' => .{ .code = 35, .shift = false },
        'i' => .{ .code = 23, .shift = false },
        'j' => .{ .code = 36, .shift = false },
        'k' => .{ .code = 37, .shift = false },
        'l' => .{ .code = 38, .shift = false },
        'm' => .{ .code = 50, .shift = false },
        'n' => .{ .code = 49, .shift = false },
        'o' => .{ .code = 24, .shift = false },
        'p' => .{ .code = 25, .shift = false },
        'q' => .{ .code = 16, .shift = false },
        'r' => .{ .code = 19, .shift = false },
        's' => .{ .code = 31, .shift = false },
        't' => .{ .code = 20, .shift = false },
        'u' => .{ .code = 22, .shift = false },
        'v' => .{ .code = 47, .shift = false },
        'w' => .{ .code = 17, .shift = false },
        'x' => .{ .code = 45, .shift = false },
        'y' => .{ .code = 21, .shift = false },
        'z' => .{ .code = 44, .shift = false },
        'A' => .{ .code = 30, .shift = true },
        'B' => .{ .code = 48, .shift = true },
        'C' => .{ .code = 46, .shift = true },
        'D' => .{ .code = 32, .shift = true },
        'E' => .{ .code = 18, .shift = true },
        'F' => .{ .code = 33, .shift = true },
        'G' => .{ .code = 34, .shift = true },
        'H' => .{ .code = 35, .shift = true },
        'I' => .{ .code = 23, .shift = true },
        'J' => .{ .code = 36, .shift = true },
        'K' => .{ .code = 37, .shift = true },
        'L' => .{ .code = 38, .shift = true },
        'M' => .{ .code = 50, .shift = true },
        'N' => .{ .code = 49, .shift = true },
        'O' => .{ .code = 24, .shift = true },
        'P' => .{ .code = 25, .shift = true },
        'Q' => .{ .code = 16, .shift = true },
        'R' => .{ .code = 19, .shift = true },
        'S' => .{ .code = 31, .shift = true },
        'T' => .{ .code = 20, .shift = true },
        'U' => .{ .code = 22, .shift = true },
        'V' => .{ .code = 47, .shift = true },
        'W' => .{ .code = 17, .shift = true },
        'X' => .{ .code = 45, .shift = true },
        'Y' => .{ .code = 21, .shift = true },
        'Z' => .{ .code = 44, .shift = true },
        '1' => .{ .code = 2, .shift = false },
        '2' => .{ .code = 3, .shift = false },
        '3' => .{ .code = 4, .shift = false },
        '4' => .{ .code = 5, .shift = false },
        '5' => .{ .code = 6, .shift = false },
        '6' => .{ .code = 7, .shift = false },
        '7' => .{ .code = 8, .shift = false },
        '8' => .{ .code = 9, .shift = false },
        '9' => .{ .code = 10, .shift = false },
        '0' => .{ .code = 11, .shift = false },
        '!' => .{ .code = 2, .shift = true },
        '@' => .{ .code = 3, .shift = true },
        '#' => .{ .code = 4, .shift = true },
        '$' => .{ .code = 5, .shift = true },
        '%' => .{ .code = 6, .shift = true },
        '^' => .{ .code = 7, .shift = true },
        '&' => .{ .code = 8, .shift = true },
        '*' => .{ .code = 9, .shift = true },
        '(' => .{ .code = 10, .shift = true },
        ')' => .{ .code = 11, .shift = true },
        '-' => .{ .code = 12, .shift = false },
        '_' => .{ .code = 12, .shift = true },
        '=' => .{ .code = 13, .shift = false },
        '+' => .{ .code = 13, .shift = true },
        '[' => .{ .code = 26, .shift = false },
        '{' => .{ .code = 26, .shift = true },
        ']' => .{ .code = 27, .shift = false },
        '}' => .{ .code = 27, .shift = true },
        ';' => .{ .code = 39, .shift = false },
        ':' => .{ .code = 39, .shift = true },
        '\'' => .{ .code = 40, .shift = false },
        '"' => .{ .code = 40, .shift = true },
        '`' => .{ .code = 41, .shift = false },
        '~' => .{ .code = 41, .shift = true },
        '\\' => .{ .code = 43, .shift = false },
        '|' => .{ .code = 43, .shift = true },
        ',' => .{ .code = 51, .shift = false },
        '<' => .{ .code = 51, .shift = true },
        '.' => .{ .code = 52, .shift = false },
        '>' => .{ .code = 52, .shift = true },
        '/' => .{ .code = 53, .shift = false },
        '?' => .{ .code = 53, .shift = true },
        ' ' => .{ .code = 57, .shift = false },
        '\n', '\r' => .{ .code = 28, .shift = false },
        '\t' => .{ .code = 15, .shift = false },
        8 => .{ .code = 14, .shift = false },
        27 => .{ .code = 1, .shift = false },
        else => null,
    };
}

/// Translate common X11 keysyms (>= 0xFF00) to Linux evdev keycodes while
/// passing raw Linux evdev keycodes (< 0xFF00) through unchanged.
fn keysymToEvdev(ks: u32) u32 {
    return switch (ks) {
        0xFF08 => 14, // XK_BackSpace -> KEY_BACKSPACE
        0xFF09 => 15, // XK_Tab       -> KEY_TAB
        0xFF0D => 28, // XK_Return    -> KEY_ENTER
        0xFF1B => 1,  // XK_Escape    -> KEY_ESC
        0xFF50 => 102, // XK_Home     -> KEY_HOME
        0xFF51 => 105, // XK_Left     -> KEY_LEFT
        0xFF52 => 103, // XK_Up       -> KEY_UP
        0xFF53 => 106, // XK_Right    -> KEY_RIGHT
        0xFF54 => 108, // XK_Down     -> KEY_DOWN
        0xFF57 => 107, // XK_End      -> KEY_END
        0xFFFF => 111, // XK_Delete   -> KEY_DELETE
        0xFFBE => 59, // XK_F1        -> KEY_F1
        0xFFBF => 60, // XK_F2        -> KEY_F2
        0xFFC0 => 61, // XK_F3        -> KEY_F3
        0xFFC1 => 62, // XK_F4        -> KEY_F4
        0xFFC2 => 63, // XK_F5        -> KEY_F5
        0xFFC3 => 64, // XK_F6        -> KEY_F6
        0xFFC4 => 65, // XK_F7        -> KEY_F7
        0xFFC5 => 66, // XK_F8        -> KEY_F8
        0xFFC6 => 67, // XK_F9        -> KEY_F9
        0xFFC7 => 68, // XK_F10       -> KEY_F10
        0xFFC8 => 87, // XK_F11       -> KEY_F11
        0xFFC9 => 88, // XK_F12       -> KEY_F12
        else => ks,
    };
}

fn getStringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

fn getIntFieldValue(val: std.json.Value) ?i64 {
    return switch (val) {
        .integer => |i| i,
        else => null,
    };
}

fn getFloat64Field(obj: std.json.ObjectMap, key: []const u8) ?f64 {
    const val = obj.get(key) orelse return null;
    const f: f64 = switch (val) {
        .integer => |i| @floatFromInt(i),
        .float => |v| v,
        else => return null,
    };
    if (!std.math.isFinite(f)) return null;
    return f;
}

fn getFloatField(obj: std.json.ObjectMap, key: []const u8) ?f32 {
    const f64_val = getFloat64Field(obj, key) orelse return null;
    const f32_val: f32 = @floatCast(f64_val);
    if (!std.math.isFinite(f32_val)) return null;
    return f32_val;
}

const BufWriter = struct {
    buf: []u8,
    pos: usize = 0,
    overflowed: bool = false,

    fn init(buf: []u8) BufWriter {
        return .{ .buf = buf };
    }

    fn writeAll(self: *BufWriter, bytes: []const u8) void {
        if (self.overflowed or bytes.len > self.buf.len - self.pos) {
            self.overflowed = true;
            return;
        }
        @memcpy(self.buf[self.pos .. self.pos + bytes.len], bytes);
        self.pos += bytes.len;
    }

    fn writeByte(self: *BufWriter, b: u8) void {
        if (self.overflowed or self.pos >= self.buf.len) {
            self.overflowed = true;
            return;
        }
        self.buf[self.pos] = b;
        self.pos += 1;
    }

    fn print(self: *BufWriter, comptime fmt: []const u8, args: anytype) void {
        if (self.overflowed) return;
        const written = std.fmt.bufPrint(self.buf[self.pos..], fmt, args) catch {
            self.overflowed = true;
            return;
        };
        self.pos += written.len;
    }

    fn slice(self: *BufWriter) []const u8 {
        return self.sliceWithId(null);
    }

    fn sliceWithId(self: *BufWriter, id_val: ?std.json.Value) []const u8 {
        if (self.overflowed) {
            if (id_val != null) {
                var fallback = BufWriter.init(self.buf);
                fallback.writeAll("{\"id\":");
                writeJsonId(&fallback, id_val);
                fallback.writeAll(",\"ok\":false,\"error\":\"response_too_large\"}\n");
                if (!fallback.overflowed) return fallback.buf[0..fallback.pos];
            }
            return "{\"id\":null,\"ok\":false,\"error\":\"response_too_large\"}\n";
        }
        return self.buf[0..self.pos];
    }
};

pub fn writeJsonEscapedString(w: *BufWriter, s: []const u8) void {
    w.writeByte('"');
    for (s) |ch| {
        switch (ch) {
            '"' => w.writeAll("\\\""),
            '\\' => w.writeAll("\\\\"),
            '\n' => w.writeAll("\\n"),
            '\r' => w.writeAll("\\r"),
            '\t' => w.writeAll("\\t"),
            0x08 => w.writeAll("\\b"),
            0x0C => w.writeAll("\\f"),
            0x00...0x07, 0x0B, 0x0E...0x1F => w.print("\\u{x:0>4}", .{ch}),
            else => w.writeByte(ch),
        }
    }
    w.writeByte('"');
}

fn writeJsonId(w: *BufWriter, id_val: ?std.json.Value) void {
    const val = id_val orelse {
        w.writeAll("null");
        return;
    };
    switch (val) {
        .integer => |i| w.print("{d}", .{i}),
        .string => |s| writeJsonEscapedString(w, s),
        .bool => |b| w.writeAll(if (b) "true" else "false"),
        .null => w.writeAll("null"),
        else => w.writeAll("null"),
    }
}

fn formatOk(buf: *[RESP_BUF_LEN]u8, id_val: ?std.json.Value) []const u8 {
    var w = BufWriter.init(buf);
    w.writeAll("{\"id\":");
    writeJsonId(&w, id_val);
    w.writeAll(",\"ok\":true}\n");
    return w.slice();
}

fn formatPing(buf: *[RESP_BUF_LEN]u8, id_val: ?std.json.Value) []const u8 {
    var w = BufWriter.init(buf);
    w.writeAll("{\"id\":");
    writeJsonId(&w, id_val);
    w.writeAll(",\"ok\":true,\"pong\":true}\n");
    return w.slice();
}

fn formatError(buf: *[RESP_BUF_LEN]u8, id_val: ?std.json.Value, err_msg: []const u8) []const u8 {
    var w = BufWriter.init(buf);
    w.writeAll("{\"id\":");
    writeJsonId(&w, id_val);
    w.writeAll(",\"ok\":false,\"error\":");
    writeJsonEscapedString(&w, err_msg);
    w.writeAll("}\n");
    return w.slice();
}

fn formatState(buf: *[RESP_BUF_LEN]u8, id_val: ?std.json.Value, shell: anytype) []const u8 {
    var active_tab_idx: ?usize = null;
    for (shell.tabs.items, 0..) |tab, i| {
        if (tab.active) {
            active_tab_idx = i;
            break;
        }
    }
    if (active_tab_idx == null and shell.tabs.items.len > 0) {
        active_tab_idx = 0;
    }

    const vp = shell.layout.viewport_rect;
    var w = BufWriter.init(buf);
    w.writeAll("{\"id\":");
    writeJsonId(&w, id_val);
    w.print(",\"ok\":true,\"width\":{d},\"height\":{d},\"active_tab\":", .{
        shell.window_width,
        shell.window_height,
    });
    if (active_tab_idx) |idx| {
        w.print("{d}", .{idx});
    } else {
        w.writeAll("null");
    }
    w.writeAll(",\"tabs\":[");
    for (shell.tabs.items, 0..) |*tab, i| {
        if (i > 0) w.writeByte(',');
        w.print("{{\"id\":{d},\"url\":", .{tab.id});
        writeJsonEscapedString(&w, tab.getUrl());
        w.writeAll(",\"title\":");
        writeJsonEscapedString(&w, tab.getTitle());
        w.print(",\"active\":{},\"is_private\":{}}}", .{ tab.active, tab.is_private });
    }
    w.print(
        "],\"sidebar_expanded\":{},\"omnibar_focused\":{},\"find_bar_open\":{},\"find_query\":",
        .{
            !shell.sidebar_collapsed,
            shell.omnibar.focused or shell.focus == .omnibar,
            shell.find_open,
        },
    );
    writeJsonEscapedString(&w, shell.find_buf[0..@min(shell.find_len, shell.find_buf.len)]);
    const ShellT = @TypeOf(shell.*);
    const dev_console_open = if (@hasField(ShellT, "dev_console")) shell.dev_console.open else false;
    const dev_console_count: usize = if (@hasField(ShellT, "dev_console")) shell.dev_console.count else 0;
    const dev_console_filter: u8 = if (@hasField(ShellT, "dev_console")) @intFromEnum(shell.dev_console.filter) else 0;
    const dev_console_query: []const u8 = if (@hasField(ShellT, "dev_console")) shell.dev_console.getInputText() else "";
    w.print(
        ",\"history_open\":{},\"dev_console_open\":{},\"dev_console_count\":{d},\"dev_console_filter\":{d},\"dev_console_query\":",
        .{
            shell.history_open,
            dev_console_open,
            dev_console_count,
            dev_console_filter,
        },
    );
    writeJsonEscapedString(&w, dev_console_query);
    w.print(
        ",\"can_go_back\":{},\"can_go_forward\":{},\"viewport\":{{\"x\":{d:.2},\"y\":{d:.2},\"w\":{d:.2},\"h\":{d:.2}}}}}\n",
        .{
            shell.can_go_back,
            shell.can_go_forward,
            vp.x,
            vp.y,
            vp.w,
            vp.h,
        },
    );
    return w.sliceWithId(id_val);
}

// ── Headless unit tests ──────────────────────────────────────────────────────

const MockRect = struct { x: f32 = 260, y: f32 = 0, w: f32 = 1020, h: f32 = 800 };
const MockTab = struct {
    id: u32,
    url: []const u8,
    title: []const u8,
    active: bool,
    is_private: bool = false,

    pub fn getUrl(self: *const MockTab) []const u8 {
        return self.url;
    }
    pub fn getTitle(self: *const MockTab) []const u8 {
        return self.title;
    }
};
const MockFocus = enum { none, omnibar, search_hud };
const MockOmnibar = struct { focused: bool = false };
const MockLayout = struct { viewport_rect: MockRect = .{} };

const MockShell = struct {
    window_width: u32 = 1280,
    window_height: u32 = 800,
    tabs: std.ArrayList(MockTab) = .empty,
    next_tab_id: u32 = 1,
    sidebar_collapsed: bool = false,
    omnibar: MockOmnibar = .{},
    focus: MockFocus = .none,
    find_open: bool = false,
    find_buf: [128]u8 = @splat(0),
    find_len: usize = 0,
    history_open: bool = false,
    can_go_back: bool = false,
    can_go_forward: bool = false,
    layout: MockLayout = .{},
    allocator: std.mem.Allocator,
    last_nav: []const u8 = "",

    fn navigateToUrl(self: *MockShell, url: []const u8) void {
        self.last_nav = url;
        if (self.tabs.items.len > 0) {
            self.tabs.items[0].url = url;
        }
    }

    fn addNewTab(self: *MockShell) !void {
        for (self.tabs.items) |*t| t.active = false;
        try self.tabs.append(self.allocator, .{
            .id = self.next_tab_id,
            .url = "zawra://start",
            .title = "New Tab",
            .active = true,
        });
        self.next_tab_id += 1;
    }

    fn closeTab(self: *MockShell, idx: usize) !void {
        if (idx >= self.tabs.items.len) return error.OutOfBounds;
        _ = self.tabs.orderedRemove(idx);
        if (self.tabs.items.len > 0) self.tabs.items[0].active = true;
    }
};

var test_pointer_count: usize = 0;
var test_last_pointer_type: u32 = 99;
var test_last_pointer_x: f32 = -1;
var test_last_pointer_y: f32 = -1;
var test_last_pointer_btn: u32 = 99;
var test_key_count: usize = 0;
var test_last_key: u32 = 0;
var test_last_mod: u32 = 0;
var test_scroll_count: usize = 0;
var test_last_scroll_dy: f64 = 0.0;

fn testOnScroll(x: f32, y: f32, delta_x: f64, delta_y: f64, source: u32, time_ms: u32, is_stop: u32) void {
    _ = x;
    _ = y;
    _ = delta_x;
    _ = source;
    _ = time_ms;
    _ = is_stop;
    test_scroll_count += 1;
    test_last_scroll_dy = delta_y;
}

fn testOnPointer(event_type: u32, x: f32, y: f32, button: u32, state: u32) void {
    _ = state;
    test_pointer_count += 1;
    test_last_pointer_type = event_type;
    test_last_pointer_x = x;
    test_last_pointer_y = y;
    test_last_pointer_btn = button;
}

fn testOnKey(key: u32, state: u32, modifiers: u32) void {
    _ = state;
    test_key_count += 1;
    test_last_key = key;
    test_last_mod = modifiers;
}

test "control_socket JSON escaping" {
    var buf: [256]u8 = undefined;
    var w = BufWriter.init(&buf);
    writeJsonEscapedString(&w, "a\"b\\c\n\t\x01");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\t\\u0001\"", w.slice());
}

test "control_socket commands and malformed input" {
    var shell = MockShell{ .allocator = std.testing.allocator };
    defer shell.tabs.deinit(std.testing.allocator);
    try shell.tabs.append(std.testing.allocator, .{
        .id = 1,
        .url = "https://example.com/\"q\"",
        .title = "Title\nLine",
        .active = true,
    });
    shell.next_tab_id = 2;

    var sock = ControlSocket{};
    const cbs = Callbacks{
        .on_pointer = &testOnPointer,
        .on_key = &testOnKey,
        .on_scroll = &testOnScroll,
    };
    var resp: [RESP_BUF_LEN]u8 = undefined;

    // ping
    const ping_resp = sock.handleCommandLine("{\"id\":1,\"cmd\":\"ping\"}", &resp, &shell, cbs);
    try std.testing.expectEqualStrings("{\"id\":1,\"ok\":true,\"pong\":true}\n", ping_resp);

    // state
    const state_resp = sock.handleCommandLine("{\"id\":\"s1\",\"cmd\":\"state\"}", &resp, &shell, cbs);
    try std.testing.expect(std.mem.indexOf(u8, state_resp, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, state_resp, "\"url\":\"https://example.com/\\\"q\\\"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, state_resp, "\"title\":\"Title\\nLine\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, state_resp, "\"sidebar_expanded\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, state_resp, "\"viewport\":{\"x\":260.00,\"y\":0.00,\"w\":1020.00,\"h\":800.00}") != null);

    // pointer_click
    test_pointer_count = 0;
    const click_resp = sock.handleCommandLine("{\"id\":2,\"cmd\":\"pointer_click\",\"x\":100.5,\"y\":200.25}", &resp, &shell, cbs);
    try std.testing.expectEqualStrings("{\"id\":2,\"ok\":true}\n", click_resp);
    try std.testing.expectEqual(@as(usize, 3), test_pointer_count);
    try std.testing.expectEqual(@as(u32, 2), test_last_pointer_type);
    try std.testing.expectEqual(@as(u32, 1), test_last_pointer_btn);

    // key with text
    test_key_count = 0;
    const key_resp = sock.handleCommandLine("{\"id\":3,\"cmd\":\"key\",\"text\":\"aA\"}", &resp, &shell, cbs);
    try std.testing.expectEqualStrings("{\"id\":3,\"ok\":true}\n", key_resp);
    try std.testing.expectEqual(@as(usize, 4), test_key_count);
    try std.testing.expectEqual(@as(u32, 30), test_last_key);
    try std.testing.expectEqual(@as(u32, 1), test_last_mod);

    // scroll
    test_scroll_count = 0;
    const scroll_resp = sock.handleCommandLine("{\"id\":31,\"cmd\":\"scroll\",\"x\":400,\"y\":300,\"dy\":120.5}", &resp, &shell, cbs);
    try std.testing.expectEqualStrings("{\"id\":31,\"ok\":true}\n", scroll_resp);
    try std.testing.expectEqual(@as(usize, 1), test_scroll_count);
    try std.testing.expectEqual(@as(f64, 120.5), test_last_scroll_dy);

    // new_tab + close_tab
    const nt_resp = sock.handleCommandLine("{\"id\":4,\"cmd\":\"new_tab\"}", &resp, &shell, cbs);
    try std.testing.expect(std.mem.indexOf(u8, nt_resp, "\"ok\":true,\"tab_index\":1,\"tab_id\":2") != null);
    try std.testing.expectEqual(@as(usize, 2), shell.tabs.items.len);

    const ct_resp = sock.handleCommandLine("{\"id\":5,\"cmd\":\"close_tab\",\"index\":1}", &resp, &shell, cbs);
    try std.testing.expectEqualStrings("{\"id\":5,\"ok\":true}\n", ct_resp);
    try std.testing.expectEqual(@as(usize, 1), shell.tabs.items.len);

    // malformed JSON & unknown command
    const bad_resp = sock.handleCommandLine("{not json", &resp, &shell, cbs);
    try std.testing.expectEqualStrings("{\"id\":null,\"ok\":false,\"error\":\"invalid_json\"}\n", bad_resp);

    const unk_resp = sock.handleCommandLine("{\"id\":9,\"cmd\":\"bogus\"}", &resp, &shell, cbs);
    try std.testing.expectEqualStrings("{\"id\":9,\"ok\":false,\"error\":\"unknown_cmd\"}\n", unk_resp);

    // quit
    try std.testing.expect(!sock.quit_requested);
    const quit_resp = sock.handleCommandLine("{\"id\":10,\"cmd\":\"quit\"}", &resp, &shell, cbs);
    try std.testing.expectEqualStrings("{\"id\":10,\"ok\":true}\n", quit_resp);
    try std.testing.expect(sock.quit_requested);
}

test "control_socket AF_UNIX non-blocking bind, poll, unlink" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const c = std.c;

    var path_buf: [64]u8 = undefined;
    const pid = c.getpid();
    const sock_path = try std.fmt.bufPrint(&path_buf, "/tmp/zawra-ctrl-test-{d}.sock", .{pid});

    var server = try ControlSocket.init(sock_path);
    defer server.deinit();

    // Verify poll with no clients does not block.
    var shell = MockShell{ .allocator = std.testing.allocator };
    defer shell.tabs.deinit(std.testing.allocator);
    try shell.tabs.append(std.testing.allocator, .{
        .id = 1,
        .url = "zawra://start",
        .title = "New Tab",
        .active = true,
    });
    const cbs = Callbacks{ .on_pointer = &testOnPointer, .on_key = &testOnKey, .on_scroll = &testOnScroll };
    server.poll(&shell, cbs);

    // Connect a client socket, send ping, poll server, read response.
    const client_fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    try std.testing.expect(client_fd >= 0);
    defer _ = c.close(client_fd);

    var addr: c.sockaddr.un = .{
        .family = c.AF.UNIX,
        .path = @splat(0),
    };
    @memcpy(addr.path[0..sock_path.len], sock_path);
    try std.testing.expectEqual(@as(c_int, 0), c.connect(client_fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)));

    const req = "{\"id\":42,\"cmd\":\"ping\"}\n";
    _ = c.write(client_fd, req.ptr, req.len);

    server.poll(&shell, cbs);

    var read_buf: [256]u8 = undefined;
    const n = c.read(client_fd, &read_buf, read_buf.len);
    try std.testing.expect(n > 0);
    const got = read_buf[0..@intCast(n)];
    try std.testing.expectEqualStrings("{\"id\":42,\"ok\":true,\"pong\":true}\n", got);
}

test "ControlSocket enforces 0600 mode, refuses non-socket unlink, and recovers after line_too_long" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const c = std.c;

    const pid = zrt.process.pid();
    var reg_buf: [96]u8 = undefined;
    const reg_path = try std.fmt.bufPrint(&reg_buf, "/tmp/zawra-ctrl-reg-{d}.txt", .{pid});
    var reg_z: [97:0]u8 = @splat(0);
    @memcpy(reg_z[0..reg_path.len], reg_path);
    defer _ = c.unlink(&reg_z);

    // Create a regular file at reg_path and verify ControlSocket.init refuses to unlink it.
    {
        const fp = c.fopen(&reg_z, "wb") orelse return error.TestUnexpectedResult;
        _ = c.fclose(fp);
    }
    try std.testing.expectError(error.PathExistsNotSocket, ControlSocket.init(reg_path));

    // Create a real control socket and verify mode 0600 and oversized-line discard recovery.
    var sock_buf: [96]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&sock_buf, "/tmp/zawra-ctrl-sec-{d}.sock", .{pid});
    var ctrl = try ControlSocket.init(sock_path);
    defer ctrl.deinit();

    const st = try zrt.fs.statPath(sock_path);
    try std.testing.expectEqual(@as(u32, 0o600), st.mode & 0o777);

    var shell = MockShell{ .allocator = std.testing.allocator };
    defer shell.tabs.deinit(std.testing.allocator);
    try shell.addNewTab();

    const DummyCb = struct {
        fn onPtr(_: u32, _: f32, _: f32, _: u32, _: u32) void {}
        fn onKey(_: u32, _: u32, _: u32) void {}
        fn onScr(_: f32, _: f32, _: f64, _: f64, _: u32, _: u32, _: u32) void {}
    };
    const cbs = Callbacks{
        .on_pointer = &DummyCb.onPtr,
        .on_key = &DummyCb.onKey,
        .on_scroll = &DummyCb.onScr,
    };

    const cfd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    try std.testing.expect(cfd >= 0);
    defer _ = c.close(cfd);

    var addr: c.sockaddr.un = .{ .family = c.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..sock_path.len], sock_path);
    try std.testing.expectEqual(@as(c_int, 0), c.connect(cfd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)));

    // Send a 9000-byte oversized line followed by a valid ping command.
    var big_line: [9001]u8 = @splat('a');
    big_line[9000] = '\n';
    _ = c.write(cfd, &big_line, big_line.len);
    const ping = "{\"id\":77,\"cmd\":\"ping\"}\n";
    _ = c.write(cfd, ping.ptr, ping.len);

    var i: usize = 0;
    while (i < 4) : (i += 1) {
        ctrl.poll(&shell, cbs);
    }

    var rbuf: [1024]u8 = undefined;
    const rn = c.read(cfd, &rbuf, rbuf.len);
    try std.testing.expect(rn > 0);
    const resp = rbuf[0..@intCast(rn)];
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"error\":\"line_too_long\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"id\":77,\"ok\":true,\"pong\":true") != null);
}
