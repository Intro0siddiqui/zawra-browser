const std = @import("std");
const zrt = @import("zrt");
const zgraphics = @import("lib");
const state_mod = @import("state.zig");
const zui_bridge_mod = @import("zui_bridge.zig");
const renderer_mod = @import("renderer.zig");
const wpe = @import("engine.zig");
const control_socket_mod = @import("control_socket.zig");
const inspector_pipe_mod = @import("engine/inspector_pipe.zig");

pub fn installFatalSignalHandler() void {
    const alloc = std.heap.c_allocator;
    const base_dir = zrt.dirs.profileDir(alloc, "zawra") catch null;
    defer if (base_dir) |d| alloc.free(d);

    var path_buf: [512]u8 = undefined;
    const log_path: []const u8 = if (base_dir) |d| blk: {
        zrt.fs.createDirAll(d) catch |err| {
            std.debug.print("[ZAWRA-SHELL] zrt.fs.createDirAll failed for {s}: {}\n", .{ d, err });
        };
        break :blk std.fmt.bufPrint(&path_buf, "{s}/crash.log", .{d}) catch |err| {
            std.debug.print("[ZAWRA-SHELL] crash.log path formatting failed for '{s}': {}; falling back to /tmp/zawra-crash.log\n", .{ d, err });
            break :blk "/tmp/zawra-crash.log";
        };
    } else blk: {
        const tmp_owned = zrt.dirs.tempDir(alloc) catch null;
        defer if (tmp_owned) |t| alloc.free(t);
        const tmp_base = std.mem.trimEnd(u8, tmp_owned orelse "/tmp", "/\\");
        break :blk std.fmt.bufPrint(&path_buf, "{s}/zawra-crash.log", .{tmp_base}) catch "/tmp/zawra-crash.log";
    };

    zrt.signal.installCrashHandler(log_path) catch |err| {
        std.debug.print("[ZAWRA-SHELL] zrt.signal.installCrashHandler failed for {s}: {}\n", .{ log_path, err });
    };
}

// Track A (z-graphics C ABI): compositor-driven Wayland frame callback & suspension state.
extern "c" fn ZG_RequestFrameCallback(win: ?*anyopaque) bool;
extern "c" fn ZG_HasFrameCallbackPending(win: ?*anyopaque) bool;
extern "c" fn ZG_ConsumeFrameReady(win: ?*anyopaque) bool;
extern "c" fn ZG_IsWindowSuspended(win: ?*anyopaque) bool;

var cached_shell_debug_logs: i8 = -1;

var cached_target_frame_ns_initialized: bool = false;
var cached_target_frame_ns: ?i64 = null;

/// Optional user FPS cap (`ZAWRA_TARGET_FPS`, integer 24..240 Hz).
/// Default is `null` (compositor/content-driven via `wl_surface.frame`, adapts
/// automatically to 60/120/144/240 Hz).
fn targetFrameIntervalNs() ?i64 {
    if (cached_target_frame_ns_initialized) return cached_target_frame_ns;
    cached_target_frame_ns_initialized = true;
    var result: ?i64 = null;
    if (std.c.getenv("ZAWRA_TARGET_FPS")) |raw| {
        const val = std.mem.span(raw);
        const trimmed = std.mem.trim(u8, val, " \t");
        if (trimmed.len > 0) {
            if (std.fmt.parseInt(i64, trimmed, 10)) |parsed| {
                if (parsed >= 24 and parsed <= 240) {
                    result = @divTrunc(1_000_000_000, parsed);
                } else {
                    std.debug.print("[ZAWRA-SHELL] WARNING: ignoring out-of-range ZAWRA_TARGET_FPS='{s}' (expected 24..240); using compositor-driven pacing\n", .{val});
                }
            } else |_| {
                std.debug.print("[ZAWRA-SHELL] WARNING: ignoring invalid ZAWRA_TARGET_FPS='{s}' (expected integer 24..240); using compositor-driven pacing\n", .{val});
            }
        }
    }
    cached_target_frame_ns = result;
    return result;
}

/// Cached runtime check for shell informational logs (`ZAWRA_DEBUG_LOGS=shell|all`
/// or `ZAWRA_DEBUG=1`). Errors, warnings, and crash diagnostics stay always-on.
fn shellDebugLogsEnabled() bool {
    if (cached_shell_debug_logs >= 0) return cached_shell_debug_logs == 1;
    var enabled = false;
    if (std.c.getenv("ZAWRA_DEBUG")) |raw| {
        const val = std.mem.span(raw);
        if (val.len > 0 and !std.mem.eql(u8, val, "0")) enabled = true;
    }
    if (!enabled) {
        if (std.c.getenv("ZAWRA_DEBUG_LOGS")) |raw| {
            const val = std.mem.span(raw);
            var it = std.mem.splitScalar(u8, val, ',');
            while (it.next()) |tok| {
                const t = std.mem.trim(u8, tok, " \t");
                if (std.mem.eql(u8, t, "shell") or std.mem.eql(u8, t, "all") or std.mem.eql(u8, t, "1")) {
                    enabled = true;
                    break;
                }
            }
        }
    }
    cached_shell_debug_logs = if (enabled) 1 else 0;
    return enabled;
}

fn getMonotonicNs() i64 {
    return @intCast(zrt.time.monotonicNs());
}

const MetricStats = struct {
    avg_ms: f64,
    max_ms: f64,
    p99_ms: f64,
};

fn computeMetricStats(samples: []u64) MetricStats {
    if (samples.len == 0) {
        return .{ .avg_ms = 0.0, .max_ms = 0.0, .p99_ms = 0.0 };
    }
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    var sum: u128 = 0;
    for (samples) |s| {
        sum += s;
    }
    const avg_ns = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(samples.len));
    const max_ns = @as(f64, @floatFromInt(samples[samples.len - 1]));
    const p99_idx = (samples.len * 99) / 100;
    const p99_ns = @as(f64, @floatFromInt(samples[p99_idx]));
    return .{
        .avg_ms = avg_ns / 1_000_000.0,
        .max_ms = max_ns / 1_000_000.0,
        .p99_ms = p99_ns / 1_000_000.0,
    };
}

const LoopTelemetry = struct {
    pump_samples: [512]u64 = undefined,
    pump_count: usize = 0,
    wl_samples: [512]u64 = undefined,
    wl_count: usize = 0,
    render_samples: [512]u64 = undefined,
    render_count: usize = 0,
    loop_frames: usize = 0,
    rendered_frames: usize = 0,
    vid_frames: usize = 0,
    page_frames: usize = 0,
    chrome_frames: usize = 0,
    wl_cb_frames: usize = 0,
    window_start_ns: i64,

    fn init(now_ns: i64) LoopTelemetry {
        return .{ .window_start_ns = now_ns };
    }

    fn recordSample(buf: *[512]u64, count: *usize, duration_ns: i64) void {
        const clamped: u64 = @intCast(@max(0, duration_ns));
        buf[count.* % buf.len] = clamped;
        count.* += 1;
    }

    fn recordPump(self: *LoopTelemetry, duration_ns: i64) void {
        recordSample(&self.pump_samples, &self.pump_count, duration_ns);
    }

    fn recordWl(self: *LoopTelemetry, duration_ns: i64) void {
        recordSample(&self.wl_samples, &self.wl_count, duration_ns);
    }

    fn recordRender(self: *LoopTelemetry, duration_ns: i64, video_dirty: bool, page_dirty: bool, chrome_dirty: bool, wl_cb: bool) void {
        recordSample(&self.render_samples, &self.render_count, duration_ns);
        self.rendered_frames += 1;
        if (video_dirty) self.vid_frames += 1;
        if (page_dirty) self.page_frames += 1;
        if (chrome_dirty) self.chrome_frames += 1;
        if (wl_cb) self.wl_cb_frames += 1;
    }

    fn maybeReport(self: *LoopTelemetry, now_ns: i64) void {
        const elapsed_ns = now_ns - self.window_start_ns;
        if (elapsed_ns < 1_000_000_000) return;

        const elapsed_s = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;
        const loop_hz: usize = @intFromFloat(@round(@as(f64, @floatFromInt(self.loop_frames)) / elapsed_s));
        const render_fps: usize = @intFromFloat(@round(@as(f64, @floatFromInt(self.rendered_frames)) / elapsed_s));

        const pump_stats = computeMetricStats(self.pump_samples[0..@min(self.pump_count, self.pump_samples.len)]);
        const wl_stats = computeMetricStats(self.wl_samples[0..@min(self.wl_count, self.wl_samples.len)]);
        const render_stats = computeMetricStats(self.render_samples[0..@min(self.render_count, self.render_samples.len)]);

        std.debug.print(
            "[PERF-LOOP] {d} render_fps ({d} loop/s) | vid={d} page={d} chrome={d} wl_cb={d} | pump: avg {d:.2}ms max {d:.2}ms p99 {d:.2}ms | wl: avg {d:.2}ms max {d:.2}ms | render: avg {d:.2}ms max {d:.2}ms\n",
            .{
                render_fps,
                loop_hz,
                self.vid_frames,
                self.page_frames,
                self.chrome_frames,
                self.wl_cb_frames,
                pump_stats.avg_ms,
                pump_stats.max_ms,
                pump_stats.p99_ms,
                wl_stats.avg_ms,
                wl_stats.max_ms,
                render_stats.avg_ms,
                render_stats.max_ms,
            },
        );

        self.pump_count = 0;
        self.wl_count = 0;
        self.render_count = 0;
        self.loop_frames = 0;
        self.rendered_frames = 0;
        self.vid_frames = 0;
        self.page_frames = 0;
        self.chrome_frames = 0;
        self.wl_cb_frames = 0;
        self.window_start_ns = now_ns;
    }
};

var global_shell_state: ?*state_mod.ShellState = null;
var pointer_captured_by_web: bool = false;
var global_zui_bridge: ?*zui_bridge_mod.ZuiBridge = null;

var pending_chrome_dirty: bool = true;

fn markZuiChromeDirty() void {
    pending_chrome_dirty = true;
    if (renderer_mod.global_ui_renderer) |r| {
        r.markZuiChromeDirty();
        r.markChromeDirty();
    }
}

fn onPointerEvent(event_type: u32, x: f32, y: f32, button: u32, state: u32) callconv(.c) void {
    if (global_shell_state) |shell| {
        const vp = shell.layout.viewport_rect;
        const active_tab = shell.getActiveTabConst();
        shell.mouse_x = x;
        shell.mouse_y = y;
        const is_internal = if (active_tab) |tab| state_mod.isNativeInternalPage(tab.getUrl()) else true;
        const overlay_active = shell.history_open or shell.context_menu.open or shell.hasPendingPrompt();
        const zui_overlay_hit = if (global_zui_bridge) |zb| zb.hitsOverlay(x, y) else false;
        const web_active = vp.contains(x, y) and !is_internal and !overlay_active and !zui_overlay_hit;

        // Event types: 0 = motion, 1 = button down, 2 = button up, 3 = axis/scroll
        if (event_type == 1) {
            cancelScrollInertia();
            if (web_active) {
                pointer_captured_by_web = true;
                wpe.setFocus(true);
                const local_x: f64 = @floatCast(x - vp.x);
                const local_y: f64 = @floatCast(y - vp.y);
                wpe.sendPointer(event_type, local_x, local_y, button, state);
            } else {
                pointer_captured_by_web = false;
                if (button == 274) {
                    shell.handleMiddleClick(x, y);
                } else if (global_zui_bridge) |zb| {
                    if (!zb.handlePointerDown(x, y, shell)) shell.handleMouseDown(x, y);
                } else {
                    shell.handleMouseDown(x, y);
                }
                markZuiChromeDirty();
                const zui_focused = if (global_zui_bridge) |zb| zb.hasFocusedInput() else false;
                if (shell.focus != .none or zui_focused) {
                    wpe.setFocus(false);
                }
            }
        } else if (event_type == 0) {
            if (pointer_captured_by_web) {
                const local_x: f64 = @floatCast(x - vp.x);
                const local_y: f64 = @floatCast(y - vp.y);
                wpe.sendPointer(event_type, local_x, local_y, button, state);
            } else if (web_active) {
                shell.handleMouseMove(-1.0, -1.0);
                const local_x: f64 = @floatCast(x - vp.x);
                const local_y: f64 = @floatCast(y - vp.y);
                wpe.sendPointer(event_type, local_x, local_y, button, state);
            } else if (global_zui_bridge) |zb| {
                if (zb.handlePointerMove(x, y, shell)) markZuiChromeDirty();
            } else {
                const was_dirty = shell.ui_dirty;
                shell.ui_dirty = false;
                shell.handleMouseMove(x, y);
                if (shell.ui_dirty) {
                    markZuiChromeDirty();
                } else {
                    shell.ui_dirty = was_dirty;
                }
            }
        } else if (event_type == 2) {
            if (pointer_captured_by_web) {
                const local_x: f64 = @floatCast(x - vp.x);
                const local_y: f64 = @floatCast(y - vp.y);
                wpe.sendPointer(event_type, local_x, local_y, button, state);
                pointer_captured_by_web = false;
            } else {
                shell.handleMouseUp(x, y);
                markZuiChromeDirty();
            }
        } else if (event_type == 3) {
            if (web_active) {
                const local_x: f64 = @floatCast(x - vp.x);
                const local_y: f64 = @floatCast(y - vp.y);
                wpe.sendPointer(event_type, local_x, local_y, button, state);
            }
        }
    }
}

fn onScrollEvent(x: f32, y: f32, delta_x: f64, delta_y: f64, source: u32, time_ms: u32, is_stop: u32) callconv(.c) void {
    if (global_shell_state) |shell| {
        const vp = shell.layout.viewport_rect;
        const active_tab = shell.getActiveTabConst();
        const is_internal = if (active_tab) |tab| state_mod.isNativeInternalPage(tab.getUrl()) else true;
        const zui_overlay_hit = if (global_zui_bridge) |zb| zb.hitsOverlay(x, y) else false;
        const web_active = vp.contains(x, y) and !is_internal and !shell.history_open and !zui_overlay_hit;
        if (web_active) {
            const local_x: f64 = @floatCast(x - vp.x);
            const local_y: f64 = @floatCast(y - vp.y);
            const now_ns = getMonotonicNs();
            scroll_last_x = local_x;
            scroll_last_y = local_y;
            scroll_last_source = source;

            // Touchpad (WPE_INPUT_SOURCE_TOUCHPAD = 4) and trackpoint (5):
            // 1:1 zero-lag finger tracking while touching, true velocity-based
            // exponential kinetic coasting on lift-off (is_stop == 1).
            if (source == 4 or source == 5) {
                if (is_stop == 0) {
                    // Any new finger motion immediately catches/cancels ongoing coasting.
                    scroll_mode = .none;
                    scroll_rem_x = 0.0;
                    scroll_rem_y = 0.0;

                    wpe.sendScroll(local_x, local_y, delta_x, delta_y, source, time_ms, false);

                    if (delta_x != 0.0 or delta_y != 0.0) {
                        const raw_dt_ns: i64 = if (scroll_last_sample_ns > 0) now_ns - scroll_last_sample_ns else 0;
                        const is_fresh_gesture = (scroll_last_sample_ns == 0 or raw_dt_ns > 80_000_000);
                        const dt_s: f64 = if (is_fresh_gesture)
                            0.012
                        else
                            std.math.clamp(@as(f64, @floatFromInt(raw_dt_ns)) / 1_000_000_000.0, 0.004, 0.05);

                        const inst_vx = std.math.clamp(delta_x / dt_s, -5500.0, 5500.0);
                        const inst_vy = std.math.clamp(delta_y / dt_s, -5500.0, 5500.0);
                        if (is_fresh_gesture) {
                            scroll_vel_x = inst_vx;
                            scroll_vel_y = inst_vy;
                        } else {
                            // Snap immediately on direction reversal; otherwise EMA-smooth jitter.
                            scroll_vel_x = if (delta_x * scroll_vel_x < 0.0) inst_vx else scroll_vel_x * 0.45 + inst_vx * 0.55;
                            scroll_vel_y = if (delta_y * scroll_vel_y < 0.0) inst_vy else scroll_vel_y * 0.45 + inst_vy * 0.55;
                        }
                        scroll_last_sample_ns = now_ns;
                    }
                } else {
                    // Finger lift: only coast if finger was moving right before lift-off.
                    const stale_ns: i64 = if (scroll_last_sample_ns > 0) now_ns - scroll_last_sample_ns else 1_000_000_000;
                    const speed = std.math.hypot(scroll_vel_x, scroll_vel_y);
                    scroll_last_sample_ns = 0;
                    if (stale_ns <= 60_000_000 and speed >= 80.0) {
                        scroll_mode = .kinetic;
                        scroll_last_tick_ns = now_ns;
                    } else {
                        scroll_vel_x = 0.0;
                        scroll_vel_y = 0.0;
                        scroll_mode = .none;
                        wpe.sendScroll(local_x, local_y, 0.0, 0.0, source, time_ms, true);
                    }
                }
            } else {
                // Discrete mouse wheel: 1:1 distance, crisp framerate-independent smoothing,
                // and immediate cancellation on direction reversal.
                if (is_stop == 0) {
                    if (delta_x * scroll_rem_x < 0.0) scroll_rem_x = 0.0;
                    if (delta_y * scroll_rem_y < 0.0) scroll_rem_y = 0.0;
                    scroll_rem_x += delta_x;
                    scroll_rem_y += delta_y;
                    if (scroll_mode != .wheel) {
                        scroll_last_tick_ns = now_ns;
                        scroll_mode = .wheel;
                    }
                }
            }
        } else if (global_zui_bridge) |zb| {
            if (is_stop == 0 and zb.handleWheel(x, y, @floatCast(delta_y), shell)) {
                markZuiChromeDirty();
            }
        }
    }
}

fn onKeyboardEvent(key: u32, state: u32, modifiers: u32) callconv(.c) void {
    if (global_shell_state) |shell| {
        const is_down = (state == 1);

        const shift = (modifiers & 1) != 0;
        const alt = (modifiers & 2) != 0;
        const ctrl = (modifiers & 4) != 0;
        const meta = (modifiers & 8) != 0;
        const caps = (modifiers & (1 << 4)) != 0;

        var effective_mods: u32 = 0;
        if (shift) effective_mods |= (1 << 0);
        if (alt) effective_mods |= (1 << 1);
        if (ctrl) effective_mods |= (1 << 2);
        if (meta) effective_mods |= (1 << 3);
        if (caps) effective_mods |= (1 << 4);

        shell.shift_pressed = shift;
        shell.alt_pressed = alt;

        // Global Dev Console toggle (F12 or Ctrl+Shift+I) bypasses ZUI input capture so it always toggles.
        const is_dev_console_toggle = is_down and (
            (key == 88 and !ctrl and !alt and !shift) or
            (ctrl and shift and key == 23)
        );
        if (!is_dev_console_toggle) {
            if (global_zui_bridge) |zb| {
                if (zb.handleKey(key, is_down, shift, ctrl, shell)) {
                    markZuiChromeDirty();
                    return;
                }
            }
        } else if (global_zui_bridge) |zb| {
            if (shell.dev_console.open) zb.clearFocusedInput();
        }

        const focus_before = shell.focus;
        const overlay_before = shell.history_open or shell.context_menu.open or shell.find_open or shell.dev_console.open or shell.hasPendingPrompt();
        const ui_dirty_before = shell.ui_dirty;
        shell.ui_dirty = false;
        shell.handleKey(key, is_down, ctrl);
        const key_mutated_chrome = shell.ui_dirty;
        if (key_mutated_chrome) {
            markZuiChromeDirty();
        } else {
            shell.ui_dirty = ui_dirty_before;
            if (focus_before != .none or shell.focus != .none or overlay_before or
                shell.history_open or shell.context_menu.open or shell.find_open or shell.dev_console.open or shell.hasPendingPrompt())
            {
                markZuiChromeDirty();
            }
        }

        // Forward keystrokes to WPE only when neither shell nor ZUI owns text focus and history drawer is closed
        const zui_focused = if (global_zui_bridge) |zb| zb.hasFocusedInput() else false;
        if (shell.focus == .none and !zui_focused and !shell.history_open) {
            const active_tab = shell.getActiveTabConst();
            const is_internal = if (active_tab) |tab| state_mod.isNativeInternalPage(tab.getUrl()) else true;
            if (!is_internal) {
                wpe.sendKeyboard(key, state, effective_mods);
            }
        }
    }
}

const ScrollInertiaMode = enum { none, kinetic, wheel };

// Scroll inertia state: velocity-based exponential kinetic deceleration for
// touchpad flicks + framerate-independent smooth stepping for mouse wheels.
var scroll_mode: ScrollInertiaMode = .none;
var scroll_vel_x: f64 = 0.0;
var scroll_vel_y: f64 = 0.0;
var scroll_rem_x: f64 = 0.0;
var scroll_rem_y: f64 = 0.0;
var scroll_last_x: f64 = 0.0;
var scroll_last_y: f64 = 0.0;
var scroll_last_source: u32 = 0;
var scroll_last_tick_ns: i64 = 0;
var scroll_last_sample_ns: i64 = 0;

fn cancelScrollInertia() void {
    scroll_mode = .none;
    scroll_vel_x = 0.0;
    scroll_vel_y = 0.0;
    scroll_rem_x = 0.0;
    scroll_rem_y = 0.0;
    scroll_last_tick_ns = 0;
    scroll_last_sample_ns = 0;
}

fn stepScrollInertia(now_ns: i64) void {
    if (scroll_mode == .none) return;
    const raw_dt_ns: i64 = if (scroll_last_tick_ns > 0) now_ns - scroll_last_tick_ns else 8_000_000;
    scroll_last_tick_ns = now_ns;
    const dt_s: f64 = std.math.clamp(@as(f64, @floatFromInt(raw_dt_ns)) / 1_000_000_000.0, 0.001, 0.05);
    const time_ms: u32 = @truncate(@as(u64, @intCast(@max(now_ns, 0) / 1_000_000)));

    switch (scroll_mode) {
        .none => return,
        .kinetic => {
            // Exact analytical integral of v(t) = v0 * exp(-friction * t)
            const friction: f64 = 4.2;
            const decay: f64 = @exp(-friction * dt_s);
            const factor: f64 = (1.0 - decay) / friction;
            const step_x: f64 = scroll_vel_x * factor;
            const step_y: f64 = scroll_vel_y * factor;
            scroll_vel_x *= decay;
            scroll_vel_y *= decay;

            if (std.math.hypot(scroll_vel_x, scroll_vel_y) < 15.0) {
                wpe.sendScroll(scroll_last_x, scroll_last_y, step_x, step_y, scroll_last_source, time_ms, true);
                cancelScrollInertia();
            } else {
                wpe.sendScroll(scroll_last_x, scroll_last_y, step_x, step_y, scroll_last_source, time_ms, false);
            }
        },
        .wheel => {
            const alpha: f64 = 1.0 - @exp(-16.0 * dt_s);
            const step_x: f64 = scroll_rem_x * alpha;
            const step_y: f64 = scroll_rem_y * alpha;
            scroll_rem_x -= step_x;
            scroll_rem_y -= step_y;
            if (@abs(scroll_rem_x) < 0.4 and @abs(scroll_rem_y) < 0.4) {
                wpe.sendScroll(scroll_last_x, scroll_last_y, step_x + scroll_rem_x, step_y + scroll_rem_y, scroll_last_source, time_ms, true);
                cancelScrollInertia();
            } else {
                wpe.sendScroll(scroll_last_x, scroll_last_y, step_x, step_y, scroll_last_source, time_ms, false);
            }
        },
    }
}

fn onFaviconReceived(tab_id: u32, page_uri: []const u8, rgba: *const [32 * 32 * 4]u8) void {
    if (global_shell_state) |shell| {
        if (tab_id != 0) {
            for (shell.tabs.items, 0..) |*tab, i| {
                if (tab.id == tab_id) {
                    shell.setTabFavicon(i, rgba);
                    markZuiChromeDirty();
                    return;
                }
            }
            return;
        }
        if (page_uri.len > 0) {
            for (shell.tabs.items, 0..) |*tab, i| {
                if (std.mem.eql(u8, tab.getUrl(), page_uri)) {
                    shell.setTabFavicon(i, rgba);
                    markZuiChromeDirty();
                    return;
                }
            }
        }
        for (shell.tabs.items, 0..) |*tab, i| {
            if (tab.active) {
                shell.setTabFavicon(i, rgba);
                markZuiChromeDirty();
                return;
            }
        }
        if (shell.tabs.items.len > 0) {
            shell.setTabFavicon(0, rgba);
            markZuiChromeDirty();
        }
    }
}

fn onPageMetadataChanged(tab_id: u32, maybe_uri: ?[]const u8, maybe_title: ?[]const u8) void {
    if (shellDebugLogsEnabled()) std.debug.print("[ZAWRA-NAV] onPageMetadataChanged tab={d} uri='{s}' title='{s}'\n", .{ tab_id, maybe_uri orelse "<null>", maybe_title orelse "<null>" });
    if (global_shell_state) |shell| {
        var target_tab: ?*state_mod.TabItem = null;
        if (tab_id != 0) {
            for (shell.tabs.items) |*tab| {
                if (tab.id == tab_id) {
                    target_tab = tab;
                    break;
                }
            }
        } else {
            target_tab = shell.getActiveTab();
        }

        if (target_tab) |tab| {
            if (maybe_uri) |uri| {
                if (uri.len > 0) {
                    tab.setUrl(uri);
                    if (!state_mod.isInternalPage(uri)) {
                        shell.recordLastWebDomain(uri);
                    }
                    if (tab.active) {
                        shell.omnibar.setText(uri);
                    }
                    if (!tab.is_private) {
                        shell.saveSession();
                    }
                }
            }
            if (maybe_title) |title| {
                if (title.len > 0) {
                    tab.setTitle(title);
                }
            }
            if (tab.active) {
                shell.syncNavState();
                shell.refreshBookmarkStatus();
            }
            shell.ui_dirty = true;
            markZuiChromeDirty();
        }
    }
}

fn onDownloadEvent(ev: wpe.DownloadEvent) void {
    if (global_shell_state) |shell| {
        shell.handleDownloadEvent(ev);
    }
}

fn onWpeHover(maybe_uri: ?[]const u8) void {
    if (global_shell_state) |shell| {
        shell.setHoverPreviewUrl(maybe_uri);
    }
}

fn onWpeFullscreen(entering: bool) void {
    if (global_shell_state) |shell| {
        shell.onFullscreenChanged(entering);
    }
}

fn onWpeConsoleMessage(level: u8, source: []const u8, line: u32, message: []const u8) void {
    if (global_shell_state) |shell| {
        const log_level: state_mod.dev_console_mod.LogLevel = switch (level) {
            1 => .info,
            2 => .warn,
            3 => .err,
            4 => .debug,
            else => .log,
        };
        shell.dev_console.push(log_level, source, line, message);
        if (shell.dev_console.open) {
            shell.ui_dirty = true;
            markZuiChromeDirty();
        }
    }
}

fn onWpeContextMenu(link_uri: []const u8, image_uri: []const u8, has_selection: bool) void {
    if (global_shell_state) |shell| {
        shell.openContextMenu(shell.mouse_x, shell.mouse_y, link_uri, image_uri, has_selection);
    }
}

fn onWpePermission(tab_id: u32, kind: wpe.permissions.PermissionKind, origin: []const u8, request_ptr: ?*anyopaque) void {
    if (global_shell_state) |shell| {
        shell.beginPermissionPrompt(tab_id, kind, origin, request_ptr);
    }
}

fn onWpeAuthPrompt(tab_id: u32, host: []const u8, realm: []const u8, port: u16, is_proxy: bool, request_ptr: ?*anyopaque) void {
    if (global_shell_state) |shell| {
        shell.beginAuthPrompt(tab_id, host, realm, port, is_proxy, request_ptr);
    }
}

fn onWpeTlsError(tab_id: u32, host: []const u8, uri: []const u8, tls_errors: u32, cert_ptr: ?*anyopaque) void {
    if (global_shell_state) |shell| {
        shell.beginTlsErrorPromptWithCert(tab_id, host, uri, tls_errors, cert_ptr);
    }
}

fn onNewTabRequested(url: []const u8, is_private: bool) void {
    if (global_shell_state) |shell| {
        shell.openUrlInNewTab(url, is_private) catch |err| {
            std.debug.print("[ZAWRA-SHELL] openUrlInNewTab failed: {}\n", .{err});
        };
    }
}

fn injectPointerEvent(event_type: u32, x: f32, y: f32, button: u32, state: u32) void {
    onPointerEvent(event_type, x, y, button, state);
}

fn injectKeyEvent(key: u32, state: u32, modifiers: u32) void {
    onKeyboardEvent(key, state, modifiers);
}

fn injectScrollEvent(x: f32, y: f32, delta_x: f64, delta_y: f64, source: u32, time_ms: u32, is_stop: u32) void {
    onScrollEvent(x, y, delta_x, delta_y, source, time_ms, is_stop);
}

// Opt-in `--inspector-pipe` global bridge state (active only when flag is passed).
var g_inspector_pipe: ?*inspector_pipe_mod.InspectorPipe = null;
var g_inspector_quit_requested: bool = false;
var g_inspector_shell_state: ?*state_mod.ShellState = null;

fn onInspectorSendPipe(ptr: [*]const u8, len: usize, _: ?*anyopaque) callconv(.c) void {
    const pipe = g_inspector_pipe orelse return;
    pipe.writeFrame(ptr[0..len]) catch |err| {
        std.debug.print("[ZAWRA-INSPECTOR] writeFrame failed: {}\n", .{err});
    };
}

fn onInspectorSendWebKit(tab_id: u32, ptr: [*]const u8, len: usize, _: ?*anyopaque) callconv(.c) void {
    wpe.inspectorSendMessageForTab(tab_id, ptr[0..len]);
}

fn onInspectorShellCommand(cmd_json: [*]const u8, len: usize, _: ?*anyopaque) callconv(.c) void {
    var parsed = inspector_pipe_mod.parseShellCommand(std.heap.c_allocator, cmd_json[0..len]) orelse return;
    defer parsed.parsed.deinit();
    const cmd = parsed.cmd;
    switch (cmd.kind) {
        .create_context => {
            std.debug.print("[ZAWRA-INSPECTOR] shell cmd create_context private={}\n", .{cmd.is_private});
        },
        .create_page => {
            if (g_inspector_shell_state) |ss| {
                const url = cmd.url orelse "about:blank";
                ss.addTab("New Tab", url) catch |err| {
                    std.debug.print("[ZAWRA-INSPECTOR] create_page addTab failed: {}\n", .{err});
                    return;
                };
                if (g_inspector_pipe) |pipe| {
                    if (ss.getActiveTabConst()) |tab| {
                        pipe.registerTarget(tab.id, cmd.context_id orelse 0, url);
                    }
                }
            }
        },
        .delete_context => {
            std.debug.print("[ZAWRA-INSPECTOR] shell cmd delete_context context_id={?d}\n", .{cmd.context_id});
        },
        .close_browser => {
            g_inspector_quit_requested = true;
        },
        .screenshot => {
            std.debug.print("[ZAWRA-INSPECTOR] shell cmd screenshot tab_id={?d}\n", .{cmd.tab_id});
        },
    }
}

fn onEngineInspectorMessage(tab_id: u32, json: []const u8) void {
    if (g_inspector_shell_state) |ss| {
        if (ss.dev_console.handleInspectorResponse(json)) {
            ss.ui_dirty = true;
            markZuiChromeDirty();
        }
    }
    if (g_inspector_pipe) |pipe| {
        pipe.forwardWebKitEvent(tab_id, json);
    }
}

pub fn runShell(width: u32, height: u32, headless: bool, max_frames: ?usize, target_url: ?[]const u8, initial_find: ?[]const u8, control_socket_path: ?[]const u8, inspector_pipe_enabled: bool) !void {
    // Defense in depth: both CLI parsers already reject these values via
    // parseShellDimension, but runShell is the shared choke point for every
    // caller, and a zero extent must never reach z-graphics/Vulkan.
    if (width == 0 or height == 0 or width > MAX_SHELL_DIMENSION or height > MAX_SHELL_DIMENSION) {
        std.debug.print("[ZAWRA-SHELL] Invalid dimensions: {}x{} (expected integer 1..{d} per dimension)\n", .{ width, height, MAX_SHELL_DIMENSION });
        return error.InvalidDimension;
    }
    installFatalSignalHandler();
    const allocator = std.heap.c_allocator;
    if (shellDebugLogsEnabled()) std.debug.print("[ZAWRA-SHELL] Initializing native Zig UI Shell ({}x{})...\n", .{ width, height });

    if (!zgraphics.ZG_Initialize()) {
        std.debug.print("[ZAWRA-SHELL] ERROR: Failed to initialize z-graphics\n", .{});
        return error.GraphicsInitFailed;
    }

    // Symmetric ownership & explicit LIFO defer teardown order:
    // 1. wpe.deinit() runs first (unmaps/unrefs WPE WebView & display while surface/wl_display are alive)
    // 2. ZG_DestroySurface(surface) runs second (destroys Vulkan surface/swapchain before window)
    // 3. ZG_DestroyWindow(win) runs last (destroys Wayland window/wl_display)
    var window = if (!headless) zgraphics.ZG_CreateWindow(width, height) else null;
    defer if (window) |win| zgraphics.ZG_DestroyWindow(win);
    // z-graphics falls back to a headless surface (window == null) when no
    // display is available even without --headless; gate pacing/crash checks
    // on the actual window state so such limited runs are not unpaced.
    const effective_headless = headless or window == null;
    if (effective_headless) {
        if (window) |win| {
            zgraphics.ZG_DestroyWindow(win);
            window = null;
        }
    }

    const surface = zgraphics.ZG_CreateSurface(window, width, height) orelse {
        std.debug.print("[ZAWRA-SHELL] ERROR: Failed to create graphics surface\n", .{});
        return error.SurfaceCreationFailed;
    };
    defer zgraphics.ZG_DestroySurface(surface);

    if (@import("builtin").os.tag == .linux and std.c.getenv("WEBKIT_GST_DMABUF_FORMATS") == null) {
        var dmabuf_fmt_buf: [1024]u8 = @splat(0);
        const fmt_len = zgraphics.ZG_QuerySupportedDMABufFormats(surface, &dmabuf_fmt_buf, dmabuf_fmt_buf.len);
        if (fmt_len > 0) {
            const c_setenv = struct {
                extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
            };
            const rc = c_setenv.setenv("WEBKIT_GST_DMABUF_FORMATS", @ptrCast(&dmabuf_fmt_buf), 0);
            if (rc == 0) {
                if (shellDebugLogsEnabled()) std.debug.print("[ZAWRA-GST-VA] Auto-negotiated WEBKIT_GST_DMABUF_FORMATS={s}\n", .{dmabuf_fmt_buf[0..fmt_len]});
            } else {
                std.debug.print("[ZAWRA-GST-VA] WARNING: setenv(WEBKIT_GST_DMABUF_FORMATS) failed (rc={d})\n", .{rc});
            }
        } else {
            if (shellDebugLogsEnabled()) std.debug.print("[ZAWRA-GST-VA] Vulkan DRM format modifier query returned no formats; using default DMA-BUF caps\n", .{});
        }
    }
    defer wpe.deinit();

    var shell_state = try state_mod.ShellState.init(allocator, width, height);
    defer shell_state.deinit();
    // Layout reads shell_state.headless (sidebar width / viewport rect),
    // so it must track the effective mode, not just the CLI flag:
    // auto-headless runs get the same (0,0,W,H) viewport as --headless.
    shell_state.headless = effective_headless;
    shell_state.recomputeLayout();

    var ui_renderer = try renderer_mod.UIRenderer.init(allocator, surface);
    global_zui_bridge = ui_renderer.zui_bridge;
    defer {
        global_zui_bridge = null;
        ui_renderer.deinit();
    }

    // Register global shell state & callbacks for input
    global_shell_state = &shell_state;
    renderer_mod.setGlobalUIRenderer(&ui_renderer);
    zgraphics.ZG_SetPointerCallback(&onPointerEvent);
    zgraphics.ZG_SetScrollCallback(&onScrollEvent);
    zgraphics.ZG_SetKeyboardCallback(&onKeyboardEvent);
    wpe.setMetadataCallback(&onPageMetadataChanged);
    wpe.setFaviconCallback(&onFaviconReceived);
    wpe.setDownloadCallback(&onDownloadEvent);
    wpe.setNewTabCallback(&onNewTabRequested);
    wpe.setHoverCallback(&onWpeHover);
    wpe.setContextMenuCallback(&onWpeContextMenu);
    wpe.setPermissionCallback(&onWpePermission);
    wpe.setAuthPromptCallback(&onWpeAuthPrompt);
    wpe.setTlsErrorCallback(&onWpeTlsError);
    wpe.setFullscreenCallback(&onWpeFullscreen);
    wpe.setConsoleMessageCallback(&onWpeConsoleMessage);
    _ = wpe.loadUserscriptsFromProfile();
    defer {
        wpe.setConsoleMessageCallback(null);
        wpe.setFullscreenCallback(null);
        wpe.setTlsErrorCallback(null);
        wpe.setAuthPromptCallback(null);
        wpe.setPermissionCallback(null);
        wpe.setContextMenuCallback(null);
        wpe.setHoverCallback(null);
        wpe.setNewTabCallback(null);
        wpe.setDownloadCallback(null);
        wpe.setFaviconCallback(null);
        wpe.setMetadataCallback(null);
        zgraphics.ZG_SetPointerCallback(null);
        zgraphics.ZG_SetScrollCallback(null);
        zgraphics.ZG_SetKeyboardCallback(null);
        renderer_mod.setGlobalUIRenderer(null);
        global_shell_state = null;
    }

    const initial_is_internal = if (target_url) |url| state_mod.isNativeInternalPage(url) else true;
    const init_vp_x: i32 = @intFromFloat(@max(0.0, shell_state.layout.viewport_rect.x));
    const init_vp_w: u32 = if (shell_state.layout.viewport_rect.w > 0) @intFromFloat(shell_state.layout.viewport_rect.w) else 1;
    const init_vp_h: u32 = if (shell_state.layout.viewport_rect.h > 0) @intFromFloat(shell_state.layout.viewport_rect.h) else 1;

    if (shellDebugLogsEnabled()) std.debug.print("[ZAWRA-SHELL] Initializing OS-agnostic Engine ({}x{}, headless={})...\n", .{ init_vp_w, init_vp_h, effective_headless });
    wpe.init(surface, init_vp_w, init_vp_h, effective_headless) catch |err| {
        if (effective_headless) {
            std.debug.print("[ZAWRA-SHELL] FATAL: Headless engine init failed ({}) — exiting.\n", .{err});
            return err;
        }
        std.debug.print("[ZAWRA-SHELL] Engine init failed: {}\n", .{err});
    };
    wpe.setDarkMode(shell_state.web_dark_mode);
    if (shell_state.getActiveTabConst()) |first_tab| {
        wpe.createTabView(first_tab.id, init_vp_w, init_vp_h) catch |err| {
            if (effective_headless) {
                std.debug.print("[ZAWRA-SHELL] FATAL: Headless mode failed to create initial tab view ({d}): {} — exiting.\n", .{ first_tab.id, err });
                return err;
            }
            std.debug.print("[ZAWRA-SHELL] Initial createTabView({d}) failed: {}\n", .{ first_tab.id, err });
        };
        wpe.setActiveTab(first_tab.id, !initial_is_internal, init_vp_x, 0, init_vp_w, init_vp_h);
    }

    if (target_url) |url| {
        shell_state.navigateToUrl(url);
    } else {
        shell_state.restoreSession();
    }

    const ctrl_sock_path_owned = control_socket_mod.resolveControlSocketPath(allocator, control_socket_path);
    defer if (ctrl_sock_path_owned) |p| allocator.free(p);
    var ctrl_sock: ?control_socket_mod.ControlSocket = if (ctrl_sock_path_owned) |p| blk: {
        const cs = control_socket_mod.ControlSocket.init(p) catch |err| {
            std.debug.print("[ZAWRA-SHELL] WARNING: Failed to open control socket '{s}': {}\n", .{ p, err });
            break :blk null;
        };
        if (shellDebugLogsEnabled()) std.debug.print("[ZAWRA-SHELL] Control socket listening on {s}\n", .{cs.getPath()});
        break :blk cs;
    } else null;
    defer if (ctrl_sock) |*cs| cs.deinit();
    const ctrl_callbacks = control_socket_mod.Callbacks{
        .on_pointer = &injectPointerEvent,
        .on_key = &injectKeyEvent,
        .on_scroll = &injectScrollEvent,
    };

    var insp_pipe: ?inspector_pipe_mod.InspectorPipe = if (inspector_pipe_enabled) blk: {
        var p = inspector_pipe_mod.InspectorPipe.init(
            allocator,
            inspector_pipe_mod.DEFAULT_READ_FD,
            inspector_pipe_mod.DEFAULT_WRITE_FD,
        ) catch |err| {
            std.debug.print("[ZAWRA-INSPECTOR] ERROR: Failed to init --inspector-pipe: {}\n", .{err});
            return err;
        };
        const insp_cbs = inspector_pipe_mod.InspectorCallbacks{
            .on_send_pipe = &onInspectorSendPipe,
            .on_send_webkit_inspector = &onInspectorSendWebKit,
            .on_shell_command = &onInspectorShellCommand,
        };
        p.initRouter(&insp_cbs) catch |err| {
            std.debug.print("[ZAWRA-INSPECTOR] ERROR: Failed to init InspectorRouter: {}\n", .{err});
            p.deinit();
            return err;
        };
        break :blk p;
    } else null;
    defer {
        g_inspector_pipe = null;
        g_inspector_shell_state = null;
        wpe.setInspectorMessageCallback(null);
        if (insp_pipe) |*p| p.deinit();
    }
    g_inspector_shell_state = &shell_state;
    wpe.setInspectorMessageCallback(&onEngineInspectorMessage);
    if (insp_pipe) |*p| {
        g_inspector_pipe = p;
        if (shell_state.getActiveTabConst()) |first_tab| {
            p.registerTarget(first_tab.id, 0, first_tab.getUrl());
        }
    }

    var insp_read_fd: i32 = if (insp_pipe) |*p| @intCast(p.pollFd()) else -1;
    if (insp_read_fd >= 0) wpe.watchFd(insp_read_fd);
    defer if (insp_read_fd >= 0) wpe.unwatchFd(insp_read_fd);

    var insp_write_fd: i32 = -1;
    defer if (insp_write_fd >= 0) wpe.unwatchFd(insp_write_fd);

    const win_poll_fd: i32 = if (!effective_headless) blk: {
        if (window) |win| {
            const fd = zgraphics.ZG_GetWindowPollFd(win);
            if (fd >= 0) wpe.watchFd(fd);
            break :blk fd;
        }
        break :blk -1;
    } else -1;
    defer if (win_poll_fd >= 0) wpe.unwatchFd(win_poll_fd);

    var ctrl_listen_fd: i32 = if (ctrl_sock) |*cs| @intCast(cs.getListenFd()) else -1;
    if (ctrl_listen_fd >= 0) wpe.watchFd(ctrl_listen_fd);
    defer if (ctrl_listen_fd >= 0) wpe.unwatchFd(ctrl_listen_fd);

    var watched_ctrl_clients: [8]i32 = @splat(-1);
    defer {
        for (watched_ctrl_clients) |cfd| {
            if (cfd >= 0) wpe.unwatchFd(cfd);
        }
    }

    if (shellDebugLogsEnabled()) std.debug.print("[ZAWRA-SHELL] UI Shell initialized successfully! Entering frame loop...\n", .{});

    var frame_count: usize = 0;
    var pending_find: ?[]const u8 = initial_find;
    const is_limited = (max_frames != null);
    const limit = max_frames orelse 0;
    var current_hide_subsurface: bool = initial_is_internal;
    var current_active_tab_ptr: ?*const anyopaque = if (shell_state.getActiveTabConst()) |tab| @ptrCast(tab) else null;
    var current_vp_x: i32 = @intFromFloat(@max(0.0, shell_state.layout.viewport_rect.x));
    var current_vp_w: u32 = @intFromFloat(@max(0.0, shell_state.layout.viewport_rect.w));
    var current_vp_h: u32 = @intFromFloat(@max(0.0, shell_state.layout.viewport_rect.h));
    var telemetry = LoopTelemetry.init(getMonotonicNs());
    var last_render_ns: i64 = 0;
    const OCCLUDED_FALLBACK_NS: i64 = 250_000_000;
    var occluded_fallback_logged: bool = false;
    var wl_cb_armed: bool = false;
    var video_dirty: bool = false;
    var page_dirty: bool = false;
    var chrome_dirty: bool = true;
    var already_pumped: bool = false;

    while (!is_limited or frame_count < limit) {
        const frame_start_ns = getMonotonicNs();

        // 1. Pump WebKit (z-runtime) event loop on Thread 1 only when the previous
        //    iteration did not already pump via wpe.pumpEventsTimeout(...).
        const pump_start_ns = getMonotonicNs();
        if (!already_pumped) {
            wpe.pumpEvents();
        }
        already_pumped = false;
        telemetry.recordPump(getMonotonicNs() - pump_start_ns);

        // 1c. Drain --inspector-pipe fd 3 and flush pending fd 4 frames (if enabled)
        if (insp_pipe) |*p| {
            p.drainRead();
            p.flushWrite();
            if (p.read_dead and insp_read_fd >= 0) {
                wpe.unwatchFd(insp_read_fd);
                insp_read_fd = -1;
            }
            const want_write_fd: i32 = if (!p.write_dead and p.out_queue.hasPending()) @intCast(p.writePollFd()) else -1;
            if (want_write_fd != insp_write_fd) {
                if (insp_write_fd >= 0) wpe.unwatchFd(insp_write_fd);
                if (want_write_fd >= 0) wpe.watchFd(want_write_fd);
                insp_write_fd = want_write_fd;
            }
            if (g_inspector_quit_requested) {
                std.debug.print("[ZAWRA-INSPECTOR] close_browser requested via inspector pipe; exiting cleanly.\n", .{});
                break;
            }
        }

        // 1b. Poll opt-in non-blocking control socket (if enabled)
        if (ctrl_sock) |*cs| {
            cs.poll(&shell_state, ctrl_callbacks);
            if (cs.quit_requested) {
                std.debug.print("[ZAWRA-SHELL] Quit requested via control socket; exiting cleanly.\n", .{});
                break;
            }
            if (cs.listen_dead and ctrl_listen_fd >= 0) {
                wpe.unwatchFd(ctrl_listen_fd);
                ctrl_listen_fd = -1;
            }
            var active_raw: [8]std.c.fd_t = @splat(-1);
            const active_count = cs.getActiveClientFds(&active_raw);
            var active_fds: [8]i32 = @splat(-1);
            for (0..active_count) |i| {
                active_fds[i] = @intCast(active_raw[i]);
            }
            for (&watched_ctrl_clients) |*old_fd| {
                if (old_fd.* < 0) continue;
                var still_active = false;
                for (active_fds[0..active_count]) |new_fd| {
                    if (new_fd == old_fd.*) {
                        still_active = true;
                        break;
                    }
                }
                if (!still_active) {
                    wpe.unwatchFd(old_fd.*);
                    old_fd.* = -1;
                }
            }
            for (active_fds[0..active_count]) |new_fd| {
                if (new_fd < 0) continue;
                var already_watched = false;
                for (watched_ctrl_clients) |old_fd| {
                    if (old_fd == new_fd) {
                        already_watched = true;
                        break;
                    }
                }
                if (!already_watched) {
                    wpe.watchFd(new_fd);
                    for (&watched_ctrl_clients) |*slot| {
                        if (slot.* < 0) {
                            slot.* = new_fd;
                            break;
                        }
                    }
                }
            }
        }

        if (effective_headless and wpe.hasWebProcessCrashed()) {
            std.debug.print("[ZAWRA-SHELL] Headless WPEWebProcess crashed; stopping frame loop.\n", .{});
            break;
        }

        // 2. Poll window events unconditionally (engine no longer owns a custom Wayland display).
        //    ZG_Flush is issued once right before sleeping in poll() (56a7136b invariant).
        if (!effective_headless) {
            if (window) |win| {
                const wl_start_ns = getMonotonicNs();
                zgraphics.ZG_PollEvents(win);
                if (zgraphics.ZG_ShouldClose(win)) {
                    std.debug.print("[ZAWRA-SHELL] Close requested by compositor (xdg_toplevel::close); exiting cleanly.\n", .{});
                    break;
                }
                telemetry.recordWl(getMonotonicNs() - wl_start_ns);
                var new_w: u32 = 0;
                var new_h: u32 = 0;
                if (zgraphics.ZG_CheckWindowResize(win, &new_w, &new_h)) {
                    if (new_w > 0 and new_h > 0 and (new_w != shell_state.window_width or new_h != shell_state.window_height)) {
                        shell_state.setWindowSize(new_w, new_h);
                        if (!zgraphics.ZG_RecreateSwapchain(surface, new_w, new_h)) {
                            std.debug.print("[ZAWRA-SHELL] WARNING: ZG_RecreateSwapchain failed for {}x{}\n", .{ new_w, new_h });
                        }
                        current_vp_w = 0;
                        current_vp_h = 0;
                        shell_state.ui_dirty = true;
                        markZuiChromeDirty();
                        if (shellDebugLogsEnabled()) std.debug.print("[ZAWRA-SHELL] Window resized to {}x{}\n", .{ new_w, new_h });
                    }
                }
            }
        }

        // Keep engine viewport size synchronized with viewport_rect (window resize + sidebar collapse)
        const vp_rect = shell_state.layout.viewport_rect;
        const vp_x: i32 = @intFromFloat(vp_rect.x);
        const vp_w: u32 = if (vp_rect.w > 0) @intFromFloat(vp_rect.w) else 1;
        const vp_h: u32 = if (vp_rect.h > 0) @intFromFloat(vp_rect.h) else 1;
        if (vp_x != current_vp_x or vp_w != current_vp_w or vp_h != current_vp_h) {
            current_vp_x = vp_x;
            current_vp_w = vp_w;
            current_vp_h = vp_h;
            wpe.resize(vp_w, vp_h);
        }

        // 3. Keep engine page visibility synchronized with internal pages & drawer visibility
        const active_tab = shell_state.getActiveTabConst();
        const active_tab_ptr: ?*const anyopaque = if (active_tab) |tab| @ptrCast(tab) else null;
        if (active_tab_ptr != current_active_tab_ptr) {
            current_active_tab_ptr = active_tab_ptr;
            pointer_captured_by_web = false;
            wpe.clearVideoOverlay();
            ui_renderer.setVideoOverlay(null, 0, 0, 0, 0, 0, 0);
            markZuiChromeDirty();
        }
        const is_internal = if (active_tab) |tab| state_mod.isNativeInternalPage(tab.getUrl()) else true;
        const hide_subsurface = is_internal or shell_state.history_open or shell_state.context_menu.open or shell_state.hasPendingPrompt() or shell_state.web_process_crashed;
        if (hide_subsurface != current_hide_subsurface) {
            pointer_captured_by_web = false;
            current_hide_subsurface = hide_subsurface;
            wpe.setVisible(!hide_subsurface);
            shell_state.ui_dirty = true;
            markZuiChromeDirty();
        }

        // 3b. Consume split engine dirty flags (video vs page) without tainting chrome_dirty.
        const df = wpe.consumeDirtyFlags();
        if (df.any()) {
            if (df.video) video_dirty = true;
            if (df.page) page_dirty = true;
            ui_renderer.setWpeTexture(wpe.getFrameTexture());
            const vdims = wpe.getVideoDimensions();
            ui_renderer.setVideoOverlay(wpe.getVideoTexture(), vdims.width, vdims.height, vdims.dest_x, vdims.dest_y, vdims.dest_w, vdims.dest_h);
        }
        const now_loading = wpe.isLoading();
        if (shell_state.is_loading != now_loading) {
            shell_state.is_loading = now_loading;
            shell_state.ui_dirty = true;
            markZuiChromeDirty();
        }
        const now_crashed = wpe.hasWebProcessCrashed();
        if (shell_state.web_process_crashed != now_crashed) {
            shell_state.web_process_crashed = now_crashed;
            shell_state.ui_dirty = true;
            markZuiChromeDirty();
            if (now_crashed) {
                ui_renderer.setWpeTexture(null);
                ui_renderer.setVideoOverlay(null, 0, 0, 0, 0, 0, 0);
            } else {
                // Re-sync viewport dimensions after process relaunch so hit-testing matches render size.
                wpe.resize(vp_w, vp_h);
            }
            if (now_crashed and !effective_headless) {
                std.debug.print(
                    "[ZAWRA-SHELL] WPEWebProcess crashed (count={d}, reason={d}, signal={d}, exit_code={d})\n",
                    .{
                        wpe.getWebProcessCrashCount(),
                        wpe.getLastWebProcessTerminationReason() orelse -1,
                        wpe.getLastSupervisorSignal() orelse -1,
                        wpe.getLastSupervisorExitCode() orelse -1,
                    },
                );
            }
        }

        // Fold state.zig / callback chrome mutations into chrome_dirty and tell renderer.
        if (shell_state.ui_dirty or pending_chrome_dirty) {
            chrome_dirty = true;
            shell_state.ui_dirty = false;
            pending_chrome_dirty = false;
            ui_renderer.markZuiChromeDirty();
            ui_renderer.markChromeDirty();
        }

        const any_dirty = video_dirty or page_dirty or chrome_dirty;

        // 4. Compositor-driven pacing (wl_surface.frame) + optional ZAWRA_TARGET_FPS cap
        //    + hidden-workspace suspension safety (0 FPS while suspended).
        var wait_for_cap_ms: i32 = 0;
        var waiting_for_frame_cb: bool = false;
        var win_suspended: bool = false;

        if (any_dirty or scroll_mode != .none) {
            const render_start_ns = getMonotonicNs();
            const target_frame_ns: ?i64 = targetFrameIntervalNs();
            const since_last_render_ns: i64 = if (last_render_ns > 0) render_start_ns - last_render_ns else std.math.maxInt(i64);
            const cap_ok = is_limited or last_render_ns == 0 or target_frame_ns == null or since_last_render_ns >= target_frame_ns.?;

            var can_render = false;
            var used_wl_cb = false;

            if (!cap_ok) {
                const remaining_ns = target_frame_ns.? - since_last_render_ns;
                wait_for_cap_ms = @max(@as(i32, 1), @as(i32, @intCast(@divTrunc(remaining_ns + 999_999, 1_000_000))));
            } else if (is_limited or effective_headless or window == null) {
                can_render = true;
            } else {
                const win = window.?;
                win_suspended = ZG_IsWindowSuspended(win);
                const cb_pending = ZG_HasFrameCallbackPending(win);
                if (!cb_pending) {
                    _ = ZG_ConsumeFrameReady(win);
                    if (wl_cb_armed) {
                        used_wl_cb = true;
                        wl_cb_armed = false;
                        occluded_fallback_logged = false;
                    }
                    can_render = !win_suspended;
                } else if (!win_suspended and since_last_render_ns >= OCCLUDED_FALLBACK_NS) {
                    can_render = true;
                    if (!occluded_fallback_logged) {
                        occluded_fallback_logged = true;
                        std.debug.print("[ZAWRA-SHELL] Compositor frame callback stalled >=250ms while active; using occluded safety fallback\n", .{});
                    }
                } else {
                    waiting_for_frame_cb = true;
                }
            }

            if (can_render) {
                // Pace scroll inertia to the frame-ready / render tick instead of 125 Hz.
                if (scroll_mode != .none) {
                    stepScrollInertia(render_start_ns);
                }

                if (any_dirty) {
                    const render_vid = video_dirty;
                    const render_page = page_dirty;
                    const render_chrome = chrome_dirty;
                    video_dirty = false;
                    page_dirty = false;
                    chrome_dirty = false;
                    last_render_ns = render_start_ns;

                    // Critical Wayland + Vulkan rule: attach wl_surface.frame BEFORE
                    // renderer.render(...) / ZG_SwapBuffers / vkQueuePresentKHR commits.
                    if (!effective_headless) {
                        if (window) |win| {
                            wl_cb_armed = ZG_RequestFrameCallback(win);
                        }
                    }
                    ui_renderer.render(&shell_state);
                    telemetry.recordRender(getMonotonicNs() - render_start_ns, render_vid, render_page, render_chrome, used_wl_cb);
                }
            }
        }

        // Internal pages (zawra://*, about:blank) bypass WebKit load-changed,
        // so emit their [PERF-NAV] here, on the first frame shown.
        shell_state.flushPendingInternalNavPerf();

        if (pending_find) |query| {
            if (wpe.isActiveTabLoaded() or frame_count >= 25) {
                wpe.findText(query);
                pending_find = null;
            }
        }
        frame_count += 1;
        telemetry.loop_frames += 1;
        telemetry.maybeReport(getMonotonicNs());

        if (is_limited and frame_count >= limit) break;

        // Event-driven kernel sleep (zero busy-spin, single ZG_Flush right before poll()):
        // - Optional ZAWRA_TARGET_FPS cap waiting -> sleep wait_for_cap_ms.
        // - Waiting on compositor wl_surface.frame:
        //     - suspended/hidden window -> sleep -1 (0 FPS; poll still serves events/audio/network).
        //     - active window -> sleep until the 250ms occluded safety fallback (no 1ms/16ms polling).
        // - Idle (nothing dirty) -> sleep indefinitely (-1) or until key-repeat timeout.
        // - Headless limited (--frames) runs -> pace at 16ms budget so smoke runs exit cleanly.
        const still_dirty = video_dirty or page_dirty or chrome_dirty or shell_state.ui_dirty or pending_chrome_dirty;
        const need_sleep = (wait_for_cap_ms > 0) or waiting_for_frame_cb or win_suspended or (!still_dirty);
        if (need_sleep) {
            if (!is_limited) {
                if (!effective_headless) {
                    if (window) |win| {
                        zgraphics.ZG_Flush(win);
                        // 56a7136b invariant: re-check close, resize, and dirty state before blocking.
                        if (zgraphics.ZG_ShouldClose(win)) {
                            std.debug.print("[ZAWRA-SHELL] Close requested by compositor (xdg_toplevel::close); exiting cleanly.\n", .{});
                            break;
                        }
                        var pending_w: u32 = 0;
                        var pending_h: u32 = 0;
                        if (zgraphics.ZG_CheckWindowResize(win, &pending_w, &pending_h)) {
                            if (pending_w > 0 and pending_h > 0 and (pending_w != shell_state.window_width or pending_h != shell_state.window_height)) {
                                shell_state.setWindowSize(pending_w, pending_h);
                                if (!zgraphics.ZG_RecreateSwapchain(surface, pending_w, pending_h)) {
                                    std.debug.print("[ZAWRA-SHELL] WARNING: ZG_RecreateSwapchain failed for {}x{}\n", .{ pending_w, pending_h });
                                }
                                current_vp_w = 0;
                                current_vp_h = 0;
                                shell_state.ui_dirty = true;
                                markZuiChromeDirty();
                                continue;
                            }
                        }
                        if (!waiting_for_frame_cb and !win_suspended and wait_for_cap_ms == 0 and (shell_state.ui_dirty or pending_chrome_dirty)) {
                            continue;
                        }

                        const raw_timeout_ms: i32 = zgraphics.ZG_GetNextRepeatTimeoutMs(win);
                        const base_timeout_ms: i32 = if (raw_timeout_ms == 0) 1 else raw_timeout_ms;
                        var next_timeout_ms: i32 = base_timeout_ms;

                        if (wait_for_cap_ms > 0) {
                            next_timeout_ms = if (next_timeout_ms < 0) wait_for_cap_ms else @min(next_timeout_ms, wait_for_cap_ms);
                        } else if (waiting_for_frame_cb and !win_suspended) {
                            const now_ns = getMonotonicNs();
                            const elapsed_ns: i64 = if (last_render_ns > 0) now_ns - last_render_ns else 0;
                            const fallback_rem_ns = OCCLUDED_FALLBACK_NS - elapsed_ns;
                            const fallback_ms: i32 = if (fallback_rem_ns > 0)
                                @max(@as(i32, 1), @as(i32, @intCast(@divTrunc(fallback_rem_ns + 999_999, 1_000_000))))
                            else
                                1;
                            next_timeout_ms = if (next_timeout_ms < 0) fallback_ms else @min(next_timeout_ms, fallback_ms);
                        }

                        wpe.pumpEventsTimeout(next_timeout_ms);
                        already_pumped = true;
                    } else {
                        wpe.pumpEventsTimeout(-1);
                        already_pumped = true;
                    }
                } else {
                    wpe.pumpEventsTimeout(-1);
                    already_pumped = true;
                }
            } else if (effective_headless) {
                const frame_budget_ns: i64 = 16 * 1000 * 1000;
                const elapsed_ns = getMonotonicNs() - frame_start_ns;
                const remaining_ns = frame_budget_ns - elapsed_ns;
                const remaining_ms: i32 = if (remaining_ns > 0)
                    @max(@as(i32, 1), @as(i32, @intCast(@divTrunc(remaining_ns + 999_999, 1_000_000))))
                else
                    1;
                wpe.pumpEventsTimeout(remaining_ms);
                already_pumped = true;
            }
        }
    }

    // Limited (smoke/frames) headless runs can finish the frame budget before the
    // supervisor callback for a WebProcess crash is pumped; grace-poll briefly so
    // a crash landing right at loop exit is not masked by a clean exit code.
    if (effective_headless and is_limited) {
        const grace_deadline_ns = getMonotonicNs() + 1_000_000_000;
        while (!wpe.hasWebProcessCrashed()) {
            const remaining_ns = grace_deadline_ns - getMonotonicNs();
            if (remaining_ns <= 0) break;
            const remaining_ms: i32 = @max(@as(i32, 1), @as(i32, @intCast(@divTrunc(remaining_ns + 999_999, 1_000_000))));
            wpe.pumpEventsTimeout(remaining_ms);
        }
    }

    shell_state.saveSession();
    if (shellDebugLogsEnabled()) std.debug.print("[ZAWRA-SHELL] Frame loop finished after {} frames.\n", .{frame_count});
    if (effective_headless and wpe.hasWebProcessCrashed()) {
        const reason_code: i64 = if (wpe.getLastWebProcessTerminationReason()) |r| r else -1;
        const sig_code: i64 = if (wpe.getLastSupervisorSignal()) |s| s else -1;
        const exit_code: i64 = if (wpe.getLastSupervisorExitCode()) |c| c else -1;
        std.debug.print(
            "[ZAWRA-SHELL] ERROR: WPEWebProcess terminated abnormally during headless run (crashes={d}, reason={d}, signal={d}, exit_code={d}); exiting with error.\n",
            .{ wpe.getWebProcessCrashCount(), reason_code, sig_code, exit_code },
        );
        return error.WebProcessCrashed;
    }
}

fn printShellUsage() void {
    const usage =
        \\Zawra Browser UI Shell
        \\
        \\USAGE:
        \\    zawra [OPTIONS] [URL]
        \\
        \\OPTIONS:
        \\    -h, --help         Print this help message and exit
        \\    --headless         Run without a Wayland window (WPE headless mode)
        \\    --smoke            Run a 10-frame smoke test and exit
        \\    --frames=<N>       Exit after N frame loop iterations
        \\    --find=<QUERY>     Run Find-in-Page once page load finishes
        \\    --width=<W>        Initial viewport width (default: 1280)
        \\    --height=<H>       Initial viewport height (default: 800)
        \\    --control-socket=<PATH>  Enable non-blocking Unix JSON control socket
        \\
    ;
    zrt.process.writeStdout(usage) catch |err| {
        std.debug.print("[ZAWRA-SHELL] zrt.process.writeStdout failed for usage: {}\n", .{err});
    };
}

pub export fn Zawra_UI_PrewarmFontconfigCache() void {
    wpe.prewarmWebProcessFontconfigCache();
}

/// Largest window dimension accepted from the CLI. 16384 matches the
/// maxImageDimension2D reported by virtually all desktop Vulkan drivers and
/// keeps absurd values from reaching the graphics layer.
const MAX_SHELL_DIMENSION: u32 = 16384;

/// Parses a --width=/--height= value. Returns null for any value that is not
/// a plain decimal integer in 1..MAX_SHELL_DIMENSION: empty, non-numeric,
/// negative, overflowing u32, zero, or above the sanity bound are all
/// rejected (callers print an error and exit nonzero rather than silently
/// substituting a default).
fn parseShellDimension(value: []const u8) ?u32 {
    const parsed = std.fmt.parseInt(u32, value, 10) catch return null;
    if (parsed == 0 or parsed > MAX_SHELL_DIMENSION) return null;
    return parsed;
}

pub export fn Zawra_UI_Run(argc: c_int, argv: ?[*]const ?[*:0]const u8) c_int {
    var width: u32 = 1280;
    var height: u32 = 800;
    var headless: bool = false;
    var max_frames: ?usize = null;
    var target_url: ?[]const u8 = null;
    var initial_find: ?[]const u8 = null;
    var control_socket_path: ?[]const u8 = null;
    var inspector_pipe_enabled: bool = false;
    var seen_double_dash: bool = false;

    if (argv) |args| {
        var i: usize = 1;
        const count: usize = if (argc > 0) @intCast(argc) else 0;
        while (i < count) : (i += 1) {
            if (args[i]) |arg_ptr| {
                const arg = std.mem.span(arg_ptr);
                if (seen_double_dash) {
                    target_url = arg;
                } else if (std.mem.eql(u8, arg, "--")) {
                    seen_double_dash = true;
                } else if (target_url == null and (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help"))) {
                    printShellUsage();
                    return 0;
                } else if (std.mem.eql(u8, arg, "--headless")) {
                    headless = true;
                } else if (inspector_pipe_mod.isInspectorPipeFlag(arg)) {
                    inspector_pipe_enabled = true;
                } else if (std.mem.eql(u8, arg, "--smoke")) {
                    max_frames = 10;
                } else if (std.mem.startsWith(u8, arg, "--frames=")) {
                    max_frames = std.fmt.parseInt(usize, arg[9..], 10) catch {
                        std.debug.print("[ZAWRA-SHELL] Invalid value for --frames=: '{s}' (expected non-negative integer)\n", .{arg});
                        return 1;
                    };
                } else if (std.mem.startsWith(u8, arg, "--width=")) {
                    width = parseShellDimension(arg[8..]) orelse {
                        std.debug.print("[ZAWRA-SHELL] Invalid value for --width=: '{s}' (expected integer 1..{d})\n", .{ arg, MAX_SHELL_DIMENSION });
                        return 1;
                    };
                } else if (std.mem.startsWith(u8, arg, "--height=")) {
                    height = parseShellDimension(arg[9..]) orelse {
                        std.debug.print("[ZAWRA-SHELL] Invalid value for --height=: '{s}' (expected integer 1..{d})\n", .{ arg, MAX_SHELL_DIMENSION });
                        return 1;
                    };
                } else if (std.mem.startsWith(u8, arg, "--find=")) {
                    const q = arg[7..];
                    if (q.len == 0 or q.len > 128) {
                        std.debug.print("[ZAWRA-SHELL] Invalid value for --find=: expected 1..128 bytes\n", .{});
                        return 1;
                    }
                    initial_find = q;
                } else if (std.mem.startsWith(u8, arg, "--control-socket=")) {
                    control_socket_path = arg[17..];
                } else if (std.mem.eql(u8, arg, "--control-socket")) {
                    if (i + 1 >= count or args[i + 1] == null) {
                        std.debug.print("[ZAWRA-SHELL] Missing path for --control-socket\n", .{});
                        return 1;
                    }
                    i += 1;
                    control_socket_path = std.mem.span(args[i].?);
                } else if (std.mem.startsWith(u8, arg, "-")) {
                    std.debug.print("[ZAWRA-SHELL] Unknown option: {s}\n", .{arg});
                    return 1;
                } else {
                    target_url = arg;
                }
            }
        }
    }

    runShell(width, height, headless, max_frames, target_url, initial_find, control_socket_path, inspector_pipe_enabled) catch |err| {
        std.debug.print("[ZAWRA-SHELL] Error: {}\n", .{err});
        return 1;
    };
    return 0;
}

pub export fn roundq(x: f128) f128 {
    return @round(x);
}

pub fn runShellFromArgs(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.c_allocator;

    var args = try init.args.iterateAllocator(allocator);
    defer args.deinit();

    var width: u32 = 1280;
    var height: u32 = 800;
    var headless: bool = false;
    var max_frames: ?usize = null;
    var target_url_buf: [state_mod.MAX_URL_LEN]u8 = undefined;
    var target_url: ?[]const u8 = null;
    var initial_find: ?[]const u8 = null;
    var control_socket_path: ?[]const u8 = null;
    var inspector_pipe_enabled: bool = false;
    var seen_double_dash: bool = false;

    _ = args.next(); // skip exe name
    while (args.next()) |arg| {
        if (seen_double_dash) {
            if (arg.len > target_url_buf.len) std.debug.print("[ZAWRA-URL] shell target_url_buf: input {d} bytes exceeds capacity {d} bytes; truncating\n", .{ arg.len, target_url_buf.len });
            const copy_len = @min(arg.len, target_url_buf.len);
            @memcpy(target_url_buf[0..copy_len], arg[0..copy_len]);
            target_url = target_url_buf[0..copy_len];
        } else if (std.mem.eql(u8, arg, "--")) {
            seen_double_dash = true;
        } else if (target_url == null and (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help"))) {
            printShellUsage();
            return;
        } else if (std.mem.eql(u8, arg, "--headless")) {
            headless = true;
        } else if (inspector_pipe_mod.isInspectorPipeFlag(arg)) {
            inspector_pipe_enabled = true;
        } else if (std.mem.eql(u8, arg, "--smoke")) {
            max_frames = 10;
        } else if (std.mem.startsWith(u8, arg, "--frames=")) {
            max_frames = std.fmt.parseInt(usize, arg[9..], 10) catch {
                std.debug.print("[ZAWRA-SHELL] Invalid value for --frames=: '{s}' (expected non-negative integer)\n", .{arg});
                return error.InvalidFrames;
            };
        } else if (std.mem.startsWith(u8, arg, "--width=")) {
            width = parseShellDimension(arg[8..]) orelse {
                std.debug.print("[ZAWRA-SHELL] Invalid value for --width=: '{s}' (expected integer 1..{d})\n", .{ arg, MAX_SHELL_DIMENSION });
                return error.InvalidDimension;
            };
        } else if (std.mem.startsWith(u8, arg, "--height=")) {
            height = parseShellDimension(arg[9..]) orelse {
                std.debug.print("[ZAWRA-SHELL] Invalid value for --height=: '{s}' (expected integer 1..{d})\n", .{ arg, MAX_SHELL_DIMENSION });
                return error.InvalidDimension;
            };
        } else if (std.mem.startsWith(u8, arg, "--find=")) {
            const q = arg[7..];
            if (q.len == 0 or q.len > 128) {
                std.debug.print("[ZAWRA-SHELL] Invalid value for --find=: expected 1..128 bytes\n", .{});
                return error.InvalidFindQuery;
            }
            initial_find = q;
        } else if (std.mem.startsWith(u8, arg, "--control-socket=")) {
            control_socket_path = arg[17..];
        } else if (std.mem.eql(u8, arg, "--control-socket")) {
            control_socket_path = args.next() orelse {
                std.debug.print("[ZAWRA-SHELL] Missing path for --control-socket\n", .{});
                return error.InvalidControlSocket;
            };
        } else if (std.mem.startsWith(u8, arg, "-")) {
            std.debug.print("[ZAWRA-SHELL] Unknown option: {s}\n", .{arg});
            return error.UnknownOption;
        } else {
            if (arg.len > target_url_buf.len) std.debug.print("[ZAWRA-URL] shell target_url_buf: input {d} bytes exceeds capacity {d} bytes; truncating\n", .{ arg.len, target_url_buf.len });
            const copy_len = @min(arg.len, target_url_buf.len);
            @memcpy(target_url_buf[0..copy_len], arg[0..copy_len]);
            target_url = target_url_buf[0..copy_len];
        }
    }

    try runShell(width, height, headless, max_frames, target_url, initial_find, control_socket_path, inspector_pipe_enabled);
}
