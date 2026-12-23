//! Zawra Browser — WPE Input, Focus & Subsurface Viewport Forwarding
//!
//! Forwards Wayland pointer, scroll, and keyboard events to the active
//! `WPEView`, and handles viewport resize, focus, and subsurface positioning.

const std = @import("std");
const builtin = @import("builtin");
const context = @import("context.zig");
const keymap = @import("keymap.zig");
const engine_input = if (builtin.is_test) struct {
    pub const MOD_NONE: u32 = 0;
    pub const MOD_SHIFT: u32 = 1 << 0;
    pub const MOD_CONTROL: u32 = 1 << 1;
    pub const MOD_ALT: u32 = 1 << 2;

    pub const InputBridgeError = error{
        FfiFailure,
        InvalidScale,
        NullPointer,
    };

    pub const ModifierFlags = extern struct {
        bits: u32 = MOD_NONE,

        pub fn hasShift(self: ModifierFlags) bool {
            return (self.bits & MOD_SHIFT) != 0;
        }

        pub fn hasControl(self: ModifierFlags) bool {
            return (self.bits & MOD_CONTROL) != 0;
        }

        pub fn hasAlt(self: ModifierFlags) bool {
            return (self.bits & MOD_ALT) != 0;
        }

        pub fn fromUiModifiers(raw: u32) ModifierFlags {
            var out_bits: u32 = MOD_NONE;
            if ((raw & (1 << 0)) != 0) out_bits |= MOD_SHIFT;
            if ((raw & (1 << 1)) != 0) out_bits |= MOD_ALT;
            if ((raw & (1 << 2)) != 0) out_bits |= MOD_CONTROL;
            return .{ .bits = out_bits };
        }

        pub fn toWpeModifiers(self: ModifierFlags) u32 {
            var out_bits: u32 = 0;
            if (self.hasControl()) out_bits |= (1 << 0);
            if (self.hasShift()) out_bits |= (1 << 1);
            if (self.hasAlt()) out_bits |= (1 << 2);
            return out_bits;
        }
    };

    pub const ScrollEvent = extern struct {
        x: f64 = 0.0,
        y: f64 = 0.0,
        delta_x: f64 = 0.0,
        delta_y: f64 = 0.0,
        source: u32 = 0,
        precise_deltas: bool = false,
        is_stop: bool = false,
        timestamp_ms: u32 = 0,
    };

    pub const PointerPoint = struct {
        x: f64,
        y: f64,
    };

    pub const ViewportTransform = struct {
        offset_x: f64 = 0.0,
        offset_y: f64 = 0.0,
        width: f64 = 0.0,
        height: f64 = 0.0,
        dpi_scale: f64 = 1.0,
        clamp: bool = true,

        pub fn validate(self: ViewportTransform) InputBridgeError!void {
            if (!std.math.isFinite(self.dpi_scale) or self.dpi_scale <= 0.0) {
                return InputBridgeError.InvalidScale;
            }
            if (!std.math.isFinite(self.offset_x) or !std.math.isFinite(self.offset_y) or
                !std.math.isFinite(self.width) or !std.math.isFinite(self.height) or
                self.width < 0.0 or self.height < 0.0)
            {
                return InputBridgeError.FfiFailure;
            }
        }
    };
} else @import("../engine/input.zig");

const State = context.State;

const NormalizedKeyEvent = struct {
    hardware_keycode: u32,
    keysym: u32,
    wpe_modifiers: u32,
};

fn viewportTransformFor(tv: *const context.TabWebView, ctx: *const State) engine_input.ViewportTransform {
    const vp_w: u32 = if (tv.last_w > 0) tv.last_w else ctx.default_vp_w;
    const vp_h: u32 = if (tv.last_h > 0) tv.last_h else ctx.default_vp_h;
    return .{
        .offset_x = 0.0,
        .offset_y = 0.0,
        .width = @floatFromInt(vp_w),
        .height = @floatFromInt(vp_h),
        .dpi_scale = 1.0,
        .clamp = vp_w > 0 and vp_h > 0,
    };
}

fn normalizeKeyEvent(key: u32, modifiers: u32) NormalizedKeyEvent {
    const mod_flags = engine_input.ModifierFlags.fromUiModifiers(modifiers);
    const wpe_modifiers = mod_flags.toWpeModifiers();
    if (comptime builtin.is_test) {
        return .{
            .hardware_keycode = key + 8,
            .keysym = keymap.evdevToKeysym(key, mod_flags.hasShift()),
            .wpe_modifiers = wpe_modifiers,
        };
    }
    const normalized = engine_input.normalizeEvdevKey(key, mod_flags) catch |err| {
        std.log.err("[ZAWRA-WPE] normalizeEvdevKey failed for key={d} mods=0x{x}: {}; falling back to keymap", .{ key, modifiers, err });
        return .{
            .hardware_keycode = key + 8,
            .keysym = keymap.evdevToKeysym(key, mod_flags.hasShift()),
            .wpe_modifiers = wpe_modifiers,
        };
    };
    return .{
        .hardware_keycode = normalized.hardware_keycode,
        .keysym = normalized.keysym,
        .wpe_modifiers = wpe_modifiers,
    };
}

fn transformPointerPoint(local_x: f64, local_y: f64, viewport: engine_input.ViewportTransform) engine_input.PointerPoint {
    if (comptime builtin.is_test) {
        viewport.validate() catch |err| {
            std.log.err("[ZAWRA-WPE] transformPointerPoint invalid viewport: {}", .{err});
            return .{ .x = local_x, .y = local_y };
        };
        const dx = (local_x - viewport.offset_x) * viewport.dpi_scale;
        const dy = (local_y - viewport.offset_y) * viewport.dpi_scale;
        if (viewport.clamp) {
            return .{
                .x = @max(0.0, @min(dx, viewport.width * viewport.dpi_scale)),
                .y = @max(0.0, @min(dy, viewport.height * viewport.dpi_scale)),
            };
        }
        return .{ .x = dx, .y = dy };
    }
    return engine_input.transformPointer(local_x, local_y, viewport) catch |err| {
        std.log.err(
            "[ZAWRA-WPE] transformPointer failed for pos=({d},{d}) size=({d},{d}) dpi={d}: {}",
            .{ local_x, local_y, viewport.width, viewport.height, viewport.dpi_scale, err },
        );
        return .{ .x = local_x, .y = local_y };
    };
}

fn scaleScrollEvent(scroll_in: engine_input.ScrollEvent, viewport: engine_input.ViewportTransform) engine_input.ScrollEvent {
    if (comptime builtin.is_test) {
        viewport.validate() catch |err| {
            std.log.err("[ZAWRA-WPE] scaleScrollEvent invalid viewport: {}", .{err});
            return scroll_in;
        };
        var out = scroll_in;
        out.x = (scroll_in.x - viewport.offset_x) * viewport.dpi_scale;
        out.y = (scroll_in.y - viewport.offset_y) * viewport.dpi_scale;
        out.delta_x = scroll_in.delta_x * viewport.dpi_scale;
        out.delta_y = scroll_in.delta_y * viewport.dpi_scale;
        return out;
    }
    return engine_input.scaleScroll(scroll_in, viewport) catch |err| {
        std.log.err(
            "[ZAWRA-WPE] scaleScroll failed for pos=({d},{d}) delta=({d},{d}) dpi={d}: {}",
            .{ scroll_in.x, scroll_in.y, scroll_in.delta_x, scroll_in.delta_y, viewport.dpi_scale, err },
        );
        return scroll_in;
    };
}

pub fn resize(ctx: *State, width: u32, height: u32) void {
    const safe_w: u32 = if (width > 0) width else 1;
    const safe_h: u32 = if (height > 0) height else 1;
    ctx.default_vp_w = safe_w;
    ctx.default_vp_h = safe_h;
    const tv = ctx.findActiveTabView() orelse return;
    if (tv.toplevel) |top| {
        if (ctx.syms.wpe_toplevel_resize) |f| {
            f(top, @intCast(@min(safe_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(safe_h, @as(u32, std.math.maxInt(c_int)))));
        } else if (!builtin.is_test) {
            std.debug.print("[ZAWRA-WPE] resize: missing symbol wpe_toplevel_resize\n", .{});
        }
    }
    if (tv.wpe_view) |v| {
        if (ctx.syms.wpe_view_resized) |resized_view| {
            resized_view(v, @intCast(@min(safe_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(safe_h, @as(u32, std.math.maxInt(c_int)))));
        } else if (!builtin.is_test) {
            std.debug.print("[ZAWRA-WPE] resize: missing symbol wpe_view_resized\n", .{});
        }
    }
    tv.last_w = safe_w;
    tv.last_h = safe_h;
    ctx.applyEmptyInputRegionForSurface(tv.child_surface);
}

pub fn setFocus(ctx: *State, focused: bool) void {
    const tv = ctx.findActiveTabView() orelse return;
    const view = tv.wpe_view orelse return;
    if (focused) {
        if (ctx.syms.wpe_view_focus_in) |f| f(view);
    } else {
        if (ctx.syms.wpe_view_focus_out) |f| f(view);
    }
}

pub fn setSubsurfacePosition(ctx: *State, x: i32, y: i32) void {
    ctx.default_vp_x = x;
    ctx.default_vp_y = y;
    const tv = ctx.findActiveTabView() orelse return;
    tv.last_x = x;
    tv.last_y = y;
    if (ctx.is_headless_mode) return;
    const top = tv.toplevel orelse return;
    if (ctx.syms.wpe_toplevel_wayland_set_subsurface_position) |f| {
        f(top, x, y);
    } else if (!builtin.is_test) {
        std.debug.print("[ZAWRA-WPE] setSubsurfacePosition: missing symbol wpe_toplevel_wayland_set_subsurface_position\n", .{});
    }
}

pub fn setSubsurfaceVisible(ctx: *State, visible: bool) void {
    ctx.active_subsurface_allowed = visible;
    const tv = ctx.findActiveTabView() orelse return;
    if (visible) {
        if (tv.pending_first_commit) return;
        ctx.showTabView(tv);
    } else {
        tv.pending_first_commit = false;
        ctx.hideTabView(tv);
    }
}

pub fn sendPointer(ctx: *State, event_type: u32, local_x: f64, local_y: f64, button: u32, state: u32) void {
    const tv = ctx.findActiveTabView() orelse return;
    const view = tv.wpe_view orelse return;
    const event_fn = ctx.syms.wpe_view_event orelse return;
    const unref_fn = ctx.syms.wpe_event_unref orelse return;

    const vp = viewportTransformFor(tv, ctx);
    const pt = transformPointerPoint(local_x, local_y, vp);

    const ev: ?*anyopaque = switch (event_type) {
        0 => if (ctx.syms.wpe_event_pointer_move_new) |f|
            f(3, view, 0, 0, 0, pt.x, pt.y, 0.0, 0.0)
        else
            null,
        1 => if (ctx.syms.wpe_event_pointer_button_new) |f|
            f(1, view, 0, 0, 0, if (button == 0) 1 else button, pt.x, pt.y, 1)
        else
            null,
        2 => if (ctx.syms.wpe_event_pointer_button_new) |f|
            f(2, view, 0, 0, 0, if (button == 0) 1 else button, pt.x, pt.y, 0)
        else
            null,
        3 => if (ctx.syms.wpe_event_scroll_new) |f| blk: {
            // `button` carries wl_pointer axis (0 = vertical, 1 = horizontal);
            // `state` carries wl_fixed_t (24.8 signed fixed point). WPE negates Wayland axis deltas.
            const fixed_val: i32 = @bitCast(state);
            const delta: f64 = -@as(f64, @floatFromInt(fixed_val)) / 256.0;
            const scaled = scaleScrollEvent(.{
                .x = pt.x,
                .y = pt.y,
                .delta_x = if (button == 1) delta else 0.0,
                .delta_y = if (button == 0) delta else 0.0,
                .source = 0,
                .precise_deltas = true,
                .is_stop = false,
                .timestamp_ms = 0,
            }, vp);
            break :blk f(view, scaled.source, scaled.timestamp_ms, 0, scaled.delta_x, scaled.delta_y, if (scaled.precise_deltas) 1 else 0, if (scaled.is_stop) 1 else 0, scaled.x, scaled.y);
        } else null,
        else => null,
    };

    if (ev) |e| {
        event_fn(view, e);
        unref_fn(e);
    }
}

pub fn sendScroll(ctx: *State, local_x: f64, local_y: f64, delta_x: f64, delta_y: f64, source: u32, time_ms: u32, is_stop: bool) void {
    const tv = ctx.findActiveTabView() orelse return;
    const view = tv.wpe_view orelse return;
    const event_fn = ctx.syms.wpe_view_event orelse return;
    const unref_fn = ctx.syms.wpe_event_unref orelse return;
    const scroll_new_fn = ctx.syms.wpe_event_scroll_new orelse return;

    const vp = viewportTransformFor(tv, ctx);
    const scaled = scaleScrollEvent(.{
        .x = local_x,
        .y = local_y,
        .delta_x = delta_x,
        .delta_y = delta_y,
        .source = source,
        .precise_deltas = true,
        .is_stop = is_stop,
        .timestamp_ms = time_ms,
    }, vp);

    // `precise_deltas = 1` for Wayland wl_fixed_t pixel deltas; `is_stop = 1` triggers
    // WebKit kinetic/momentum coasting when `source == WPE_INPUT_SOURCE_TOUCHPAD` (4).
    const ev = scroll_new_fn(
        view,
        scaled.source,
        scaled.timestamp_ms,
        0,
        scaled.delta_x,
        scaled.delta_y,
        if (scaled.precise_deltas) 1 else 0,
        if (scaled.is_stop) 1 else 0,
        scaled.x,
        scaled.y,
    ) orelse return;
    event_fn(view, ev);
    unref_fn(ev);
}

pub fn sendKeyboard(ctx: *State, key: u32, state: u32, modifiers: u32) void {
    const tv = ctx.findActiveTabView() orelse return;
    const view = tv.wpe_view orelse return;
    const event_fn = ctx.syms.wpe_view_event orelse return;
    const unref_fn = ctx.syms.wpe_event_unref orelse return;
    const key_new = ctx.syms.wpe_event_keyboard_new orelse return;

    const ev_type: u32 = if (state == 1) 7 else 8;
    const normalized = normalizeKeyEvent(key, modifiers);

    const ev = key_new(ev_type, view, 2, 0, normalized.wpe_modifiers, normalized.hardware_keycode, normalized.keysym);
    if (ev) |e| {
        event_fn(view, e);
        unref_fn(e);
    }
}

test "normalizeKeyEvent converts modifiers and maps evdev keys under builtin.is_test" {
    const plain = normalizeKeyEvent(30, 0);
    try std.testing.expectEqual(@as(u32, 38), plain.hardware_keycode);
    try std.testing.expectEqual(@as(u32, 'a'), plain.keysym);
    try std.testing.expectEqual(@as(u32, 0), plain.wpe_modifiers);

    // UI layout: bit 0 = Shift, bit 1 = Alt, bit 2 = Control
    // WPE layout: bit 0 = Control, bit 1 = Shift, bit 2 = Alt
    const shifted_ctrl_alt = normalizeKeyEvent(30, (1 << 0) | (1 << 1) | (1 << 2));
    try std.testing.expectEqual(@as(u32, 38), shifted_ctrl_alt.hardware_keycode);
    try std.testing.expectEqual(@as(u32, 'A'), shifted_ctrl_alt.keysym);
    try std.testing.expectEqual(@as(u32, (1 << 0) | (1 << 1) | (1 << 2)), shifted_ctrl_alt.wpe_modifiers);

    const ctrl_only = normalizeKeyEvent(30, 1 << 2);
    try std.testing.expectEqual(@as(u32, 1 << 0), ctrl_only.wpe_modifiers);
}

test "transformPointerPoint and scaleScrollEvent under builtin.is_test" {
    const vp = engine_input.ViewportTransform{
        .offset_x = 0.0,
        .offset_y = 0.0,
        .width = 800.0,
        .height = 600.0,
        .dpi_scale = 2.0,
        .clamp = true,
    };
    const pt = transformPointerPoint(100.0, 200.0, vp);
    try std.testing.expectEqual(@as(f64, 200.0), pt.x);
    try std.testing.expectEqual(@as(f64, 400.0), pt.y);

    const clamped = transformPointerPoint(1000.0, -10.0, vp);
    try std.testing.expectEqual(@as(f64, 1600.0), clamped.x);
    try std.testing.expectEqual(@as(f64, 0.0), clamped.y);

    const scroll_out = scaleScrollEvent(.{
        .x = 50.0,
        .y = 75.0,
        .delta_x = 1.5,
        .delta_y = -2.5,
        .source = 4,
        .precise_deltas = true,
        .is_stop = true,
        .timestamp_ms = 999,
    }, vp);
    try std.testing.expectEqual(@as(f64, 100.0), scroll_out.x);
    try std.testing.expectEqual(@as(f64, 150.0), scroll_out.y);
    try std.testing.expectEqual(@as(f64, 3.0), scroll_out.delta_x);
    try std.testing.expectEqual(@as(f64, -5.0), scroll_out.delta_y);
    try std.testing.expectEqual(@as(u32, 4), scroll_out.source);
    try std.testing.expect(scroll_out.is_stop);
    try std.testing.expectEqual(@as(u32, 999), scroll_out.timestamp_ms);
}
