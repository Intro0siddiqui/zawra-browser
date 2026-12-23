//! Zawra Browser — WebProcess Crash & Hajr Supervisor Tracking
//!
//! Records WPEWebProcess terminations, polls the Hajr supervisor status pipe,
//! appends crash diagnostics to `~/.zawra/crash.log`, and exposes crash state
//! accessors.

const std = @import("std");
const builtin = @import("builtin");
const zrt = @import("zrt");
const profile_cache = @import("profile_cache.zig");

var web_process_crashed: bool = false;
var web_process_crash_count: u32 = 0;
var last_web_process_termination_reason: ?c_int = null;
var last_supervisor_signal: ?i32 = null;
var last_supervisor_exit_code: ?i32 = null;

var active_tab_id_ptr: ?*const u32 = null;

pub fn bindActiveTabId(ptr: ?*const u32) void {
    active_tab_id_ptr = ptr;
}

fn decodeTabId(user_data: ?*anyopaque) u32 {
    if (user_data) |ptr| {
        const raw = @intFromPtr(ptr);
        if (raw > 0 and raw <= std.math.maxInt(u32)) {
            return @intCast(raw);
        }
    }
    return if (active_tab_id_ptr) |p| p.* else 0;
}

pub fn hasWebProcessCrashed() bool {
    return web_process_crashed;
}

pub fn getWebProcessCrashCount() u32 {
    return web_process_crash_count;
}

pub fn getLastWebProcessTerminationReason() ?c_int {
    return last_web_process_termination_reason;
}

pub fn getLastSupervisorSignal() ?i32 {
    return last_supervisor_signal;
}

pub fn getLastSupervisorExitCode() ?i32 {
    return last_supervisor_exit_code;
}

pub fn resetWebProcessCrashState() void {
    web_process_crashed = false;
    web_process_crash_count = 0;
    last_web_process_termination_reason = null;
    last_supervisor_signal = null;
    last_supervisor_exit_code = null;
}

pub fn appendCrashLog(process_name: []const u8, reason: []const u8) void {
    const alloc = std.heap.c_allocator;
    const base_dir = zrt.dirs.profileDir(alloc, "zawra") catch null;
    defer if (base_dir) |d| alloc.free(d);

    var log_path_buf: [512]u8 = undefined;
    const log_path: []const u8 = if (base_dir) |d| blk: {
        zrt.fs.createDirAll(d) catch |err| {
            std.debug.print("[ZAWRA-CRASH] zrt.fs.createDirAll failed for {s}: {}\n", .{ d, err });
        };
        break :blk std.fmt.bufPrint(&log_path_buf, "{s}/crash.log", .{d}) catch return;
    } else profile_cache.formatTmpFallback(&log_path_buf, "zawra-crash.log", "/tmp/zawra-crash.log");

    var line_buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "[CRASH] Process: {s} | Reason: {s}\n", .{
        process_name, reason,
    }) catch return;

    zrt.fs.appendFile(log_path, line) catch |err| {
        std.debug.print("[ZAWRA-CRASH] zrt.fs.appendFile failed for {s}: {}\n", .{ log_path, err });
    };
}

pub fn onWebProcessTerminated(
    _: ?*anyopaque,
    reason: c_int,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const tab_id = decodeTabId(user_data);
    // WebKit 2.54 WebKitWebProcessTerminationReason:
    // 0 = WEBKIT_WEB_PROCESS_CRASHED
    // 1 = WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT
    // 2 = WEBKIT_WEB_PROCESS_TERMINATED_BY_API
    if (reason == 2) {
        std.debug.print("[ZAWRA-WPE] Web process terminated for tab {d}: WEBKIT_WEB_PROCESS_TERMINATED_BY_API (2).\n", .{tab_id});
        return;
    }

    web_process_crashed = true;
    web_process_crash_count +|= 1;
    last_web_process_termination_reason = reason;

    const reason_str: []const u8 = switch (reason) {
        0 => "WEBKIT_WEB_PROCESS_CRASHED (Abnormal signal, abort, or GPF)",
        1 => "WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT (OOM)",
        else => "UNKNOWN_TERMINATION_REASON",
    };

    std.debug.print(
        "\n" ++
            "╔═════════════════════════════════════════════════════════════════════╗\n" ++
            "║ [ZAWRA-CRASH] WebKit Child Process Terminated!                      ║\n" ++
            "║   Process : WPEWebProcess (tab_id={d:<32})║\n" ++
            "║   Reason  : {s:<48}║\n" ++
            "║   Code    : {d:<48}║\n" ++
            "║   LogFile : ~/.zawra/crash.log                                      ║\n" ++
            "╚═════════════════════════════════════════════════════════════════════╝\n",
        .{ tab_id, reason_str, reason },
    );

    appendCrashLog("WPEWebProcess", reason_str);
}

pub const ExitPacket = extern struct {
    pid: u32,
    status: u32,
};

extern "c" fn hajr_get_supervisor_status_fd(process_type: u32) callconv(.c) c_int;

fn mock_hajr_get_supervisor_status_fd(_: u32) callconv(.c) c_int {
    return -1;
}

const getSupervisorStatusFd = if (builtin.is_test) mock_hajr_get_supervisor_status_fd else hajr_get_supervisor_status_fd;

pub fn checkSupervisorStatus() void {
    const fd = getSupervisorStatusFd(0); // 0 = web process
    if (fd < 0) return;

    var packet: ExitPacket = undefined;
    const poll_res = zrt.process.pollReadPipe(@as(i64, fd), std.mem.asBytes(&packet), 0) catch return;
    if (poll_res.state == .ready and poll_res.bytes_read == @sizeOf(ExitPacket)) {
        const exit_st = zrt.types.ExitStatus.decodePosixWaitStatus(@bitCast(packet.status));
        switch (exit_st.kind) {
            .signaled => {
                const sig = exit_st.code;
                web_process_crashed = true;
                web_process_crash_count +|= 1;
                last_supervisor_signal = sig;
                const sig_name: []const u8 = switch (sig) {
                    31 => "SIGSYS (Seccomp policy denial)",
                    11 => "SIGSEGV (Segmentation fault)",
                    6 => "SIGABRT (Abort / Assertion failure)",
                    9 => "SIGKILL (Killed)",
                    else => "SIGNAL",
                };
                std.debug.print(
                    "\n" ++
                        "╔═════════════════════════════════════════════════════════════════════╗\n" ++
                        "║ [HAJR-SUPERVISOR] WebKit Child Process Terminated by Signal!        ║\n" ++
                        "║   Process : WPEWebProcess (PID {d:<39})║\n" ++
                        "║   Signal  : {d:<4} ({s:<42})║\n" ++
                        "║   LogFile : ~/.zawra/crash.log                                      ║\n" ++
                        "╚═════════════════════════════════════════════════════════════════════╝\n",
                    .{ packet.pid, sig, sig_name },
                );
                var reason_buf: [128]u8 = undefined;
                const reason = std.fmt.bufPrint(&reason_buf, "Terminated by signal {d} ({s})", .{ sig, sig_name }) catch "Signal termination";
                appendCrashLog("WPEWebProcess", reason);
            },
            .exited => {
                const code = exit_st.code;
                if (code != 0) {
                    web_process_crashed = true;
                    web_process_crash_count +|= 1;
                    last_supervisor_exit_code = code;
                    std.debug.print("[HAJR-SUPERVISOR] WPEWebProcess exited with error code {d}\n", .{code});
                    var reason_buf: [128]u8 = undefined;
                    const reason = std.fmt.bufPrint(&reason_buf, "Exited with code {d}", .{code}) catch "Non-zero exit";
                    appendCrashLog("WPEWebProcess", reason);
                }
            },
            .unknown => {},
        }
    }
}

test "web process termination tracking ignores API termination and records crashes" {
    resetWebProcessCrashState();
    defer resetWebProcessCrashState();

    try std.testing.expect(!hasWebProcessCrashed());
    try std.testing.expectEqual(@as(u32, 0), getWebProcessCrashCount());

    // Reason 2 = WEBKIT_WEB_PROCESS_TERMINATED_BY_API (benign)
    onWebProcessTerminated(null, 2, null);
    try std.testing.expect(!hasWebProcessCrashed());
    try std.testing.expectEqual(@as(u32, 0), getWebProcessCrashCount());
    try std.testing.expectEqual(@as(?c_int, null), getLastWebProcessTerminationReason());

    // Reason 0 = WEBKIT_WEB_PROCESS_CRASHED
    onWebProcessTerminated(null, 0, @ptrFromInt(1));
    try std.testing.expect(hasWebProcessCrashed());
    try std.testing.expectEqual(@as(u32, 1), getWebProcessCrashCount());
    try std.testing.expectEqual(@as(?c_int, 0), getLastWebProcessTerminationReason());

    // Reason 1 = WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT
    onWebProcessTerminated(null, 1, @ptrFromInt(2));
    try std.testing.expect(hasWebProcessCrashed());
    try std.testing.expectEqual(@as(u32, 2), getWebProcessCrashCount());
    try std.testing.expectEqual(@as(?c_int, 1), getLastWebProcessTerminationReason());
}
