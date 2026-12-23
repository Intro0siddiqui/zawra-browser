//! Zawra Browser — WPE Input, Focus & Subsurface Viewport Forwarding
//!
//! Forwards Wayland pointer, scroll, and keyboard events to the active
//! `WPEView`, and handles viewport resize, focus, and subsurface positioning.

const std = @import("std");
const builtin = @import("builtin");
const context = @import("context.zig");
const keymap = @import("keymap.zig");

const State = context.State;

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

    const ev: ?*anyopaque = switch (event_type) {
        0 => if (ctx.syms.wpe_event_pointer_move_new) |f|
            f(3, view, 0, 0, 0, local_x, local_y, 0.0, 0.0)
        else
            null,
        1 => if (ctx.syms.wpe_event_pointer_button_new) |f|
            f(1, view, 0, 0, 0, if (button == 0) 1 else button, local_x, local_y, 1)
        else
            null,
        2 => if (ctx.syms.wpe_event_pointer_button_new) |f|
            f(2, view, 0, 0, 0, if (button == 0) 1 else button, local_x, local_y, 0)
        else
            null,
        3 => if (ctx.syms.wpe_event_scroll_new) |f| blk: {
            // `button` carries wl_pointer axis (0 = vertical, 1 = horizontal);
            // `state` carries wl_fixed_t (24.8 signed fixed point). WPE negates Wayland axis deltas.
            const fixed_val: i32 = @bitCast(state);
            const delta: f64 = -@as(f64, @floatFromInt(fixed_val)) / 256.0;
            const delta_x: f64 = if (button == 1) delta else 0.0;
            const delta_y: f64 = if (button == 0) delta else 0.0;
            break :blk f(view, 0, 0, 0, delta_x, delta_y, 1, 0, local_x, local_y);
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

    // `precise_deltas = 1` for Wayland wl_fixed_t pixel deltas; `is_stop = 1` triggers
    // WebKit kinetic/momentum coasting when `source == WPE_INPUT_SOURCE_TOUCHPAD` (4).
    const ev = scroll_new_fn(
        view,
        source,
        time_ms,
        0,
        delta_x,
        delta_y,
        1,
        if (is_stop) 1 else 0,
        local_x,
        local_y,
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
    const shift = (modifiers & (1 << 0)) != 0;
    const alt = (modifiers & (1 << 1)) != 0;
    const ctrl = (modifiers & (1 << 2)) != 0;

    var wpe_modifiers: u32 = 0;
    if (ctrl) wpe_modifiers |= (1 << 0); // WPE_MODIFIER_KEYBOARD_CONTROL
    if (shift) wpe_modifiers |= (1 << 1); // WPE_MODIFIER_KEYBOARD_SHIFT
    if (alt) wpe_modifiers |= (1 << 2); // WPE_MODIFIER_KEYBOARD_ALT

    const hardware_keycode: u32 = key + 8;
    const keysym: u32 = keymap.evdevToKeysym(key, shift);

    const ev = key_new(ev_type, view, 2, 0, wpe_modifiers, hardware_keycode, keysym);
    if (ev) |e| {
        event_fn(view, e);
        unref_fn(e);
    }
}
