//! Isolated Wayland child-surface / subsurface bridge for WPE WebKit.
//!
//! Keeps `@cImport("wayland-client.h")` out of `ui/wpe.zig` so headless unit
//! tests and non-Linux targets compile without Wayland headers or
//! `libwayland-client`.

const builtin = @import("builtin");

const use_wayland = !builtin.is_test and builtin.os.tag == .linux;

const wayland = if (use_wayland) @cImport({
    @cInclude("wayland-client.h");
}) else struct {};

pub fn setChildSurfaceDesync(subsurface: ?*anyopaque) void {
    if (!use_wayland) return;
    const sub = subsurface orelse return;
    const wl_sub: *wayland.wl_subsurface = @ptrCast(@alignCast(sub));
    wayland.wl_subsurface_set_desync(wl_sub);
}

pub fn setChildSurfacePassthroughInput(compositor: ?*anyopaque, child_surface: ?*anyopaque) void {
    if (!use_wayland) return;
    const comp_ptr = compositor orelse return;
    const cs_ptr = child_surface orelse return;
    const wl_comp: *wayland.wl_compositor = @ptrCast(@alignCast(comp_ptr));
    const wl_surf: *wayland.wl_surface = @ptrCast(@alignCast(cs_ptr));
    const empty_region = wayland.wl_compositor_create_region(wl_comp) orelse return;
    wayland.wl_surface_set_input_region(wl_surf, empty_region);
    wayland.wl_surface_commit(wl_surf);
    wayland.wl_region_destroy(empty_region);
}

pub fn showChildSurface(subsurface: ?*anyopaque, parent_surface: ?*anyopaque, x: i32, y: i32) void {
    if (!use_wayland) return;
    if (subsurface) |sub| {
        const wl_sub: *wayland.wl_subsurface = @ptrCast(@alignCast(sub));
        wayland.wl_subsurface_set_desync(wl_sub);
        wayland.wl_subsurface_set_position(wl_sub, x, y);
        if (parent_surface) |ps| {
            const wl_parent: *wayland.wl_surface = @ptrCast(@alignCast(ps));
            wayland.wl_subsurface_place_above(wl_sub, wl_parent);
        }
    }
    if (parent_surface) |ps| {
        const wl_parent: *wayland.wl_surface = @ptrCast(@alignCast(ps));
        wayland.wl_surface_commit(wl_parent);
    }
}

pub fn hideChildSurface(subsurface: ?*anyopaque, parent_surface: ?*anyopaque) void {
    if (!use_wayland) return;
    const sub = subsurface orelse return;
    const ps = parent_surface orelse return;
    const wl_sub: *wayland.wl_subsurface = @ptrCast(@alignCast(sub));
    const wl_parent: *wayland.wl_surface = @ptrCast(@alignCast(ps));
    wayland.wl_subsurface_place_below(wl_sub, wl_parent);
    wayland.wl_surface_commit(wl_parent);
}

pub fn detachChildSurface(child_surface: ?*anyopaque) void {
    if (!use_wayland) return;
    const cs = child_surface orelse return;
    const wl_surf: *wayland.wl_surface = @ptrCast(@alignCast(cs));
    wayland.wl_surface_attach(wl_surf, null, 0, 0);
    wayland.wl_surface_commit(wl_surf);
}
