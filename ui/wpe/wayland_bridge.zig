//! Cross-platform child-surface / subsurface bridge for WPE WebKit.
//!
//! Delegates window/subsurface operations to `z-graphics` on desktop Linux
//! builds and compiles as zero-dependency no-op stubs in unit tests and on
//! non-Linux targets so `ui/` contains no `@cImport("wayland-client.h")`.

const builtin = @import("builtin");

const use_zgraphics = !builtin.is_test and builtin.os.tag == .linux;
const zg = if (use_zgraphics) @import("lib") else struct {};

pub fn setChildSurfaceDesync(subsurface: ?*anyopaque) void {
    if (!use_zgraphics) return;
    zg.setChildSurfaceDesync(subsurface);
}

pub fn setChildSurfacePassthroughInput(compositor: ?*anyopaque, child_surface: ?*anyopaque) void {
    if (!use_zgraphics) return;
    zg.setChildSurfacePassthroughInput(compositor, child_surface);
}

pub fn showChildSurface(subsurface: ?*anyopaque, parent_surface: ?*anyopaque, x: i32, y: i32) void {
    if (!use_zgraphics) return;
    zg.showChildSurface(subsurface, parent_surface, x, y);
}

pub fn hideChildSurface(subsurface: ?*anyopaque, parent_surface: ?*anyopaque) void {
    if (!use_zgraphics) return;
    zg.hideChildSurface(subsurface, parent_surface);
}

pub fn detachChildSurface(child_surface: ?*anyopaque) void {
    if (!use_zgraphics) return;
    zg.detachChildSurface(child_surface);
}
