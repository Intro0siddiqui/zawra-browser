//! Zawra Browser — Shared WPE Runtime Context & TabWebView Helpers
//!
//! Defines the shared `State` struct and `TabWebView` slot owned by `ui/webview.zig`
//! and passed into `wpe/input.zig`, `wpe/actions.zig`, and `wpe/signals.zig` to
//! avoid circular imports while keeping a single source of truth for runtime state.

const std = @import("std");
const builtin = @import("builtin");
const zrt = @import("zrt");
const symbols = @import("symbols.zig");
const wayland_bridge = @import("wayland_bridge.zig");

pub const WpeSymbols = symbols.WpeSymbols;
pub const GError = symbols.GError;

// Keep in sync with MAX_URL_LEN in state.zig (shared URL capacity).
pub const MAX_URL_LEN: usize = 16384;
pub const MAX_TAB_VIEWS: usize = 32;

pub const TabWebView = struct {
    in_use: bool = false,
    tab_id: u32 = 0,
    is_private: bool = false,
    web_view: ?*anyopaque = null,
    wpe_view: ?*anyopaque = null,
    toplevel: ?*anyopaque = null,
    child_surface: ?*anyopaque = null,
    subsurface: ?*anyopaque = null,
    signal_handler_ids: [16]c_ulong = @splat(0),
    visible: bool = false,
    pending_first_commit: bool = false,
    has_loaded: bool = false,
    last_w: u32 = 0,
    last_h: u32 = 0,
    last_x: i32 = 0,
    last_y: i32 = 0,
};

pub const State = struct {
    syms: WpeSymbols = .{},
    tab_views: [MAX_TAB_VIEWS]TabWebView = @splat(.{}),
    active_tab_id: u32 = 0,
    active_subsurface_allowed: bool = false,
    global_web_view: ?*anyopaque = null,

    // Shared process-wide Wayland + WPE + WebKit handles
    wl_display_handle: ?*anyopaque = null,
    wpe_owns_custom_wl_display: bool = false,
    wl_compositor_handle: ?*anyopaque = null,
    wl_subcompositor_handle: ?*anyopaque = null,
    parent_surface_handle: ?*anyopaque = null,
    wpe_display: ?*anyopaque = null,
    web_context: ?*anyopaque = null,
    owns_web_context: bool = false,
    network_session: ?*anyopaque = null,
    owns_network_session: bool = false,
    ephemeral_network_session: ?*anyopaque = null,
    download_started_handler_id: c_ulong = 0,
    default_vp_x: i32 = 260,
    default_vp_y: i32 = 0,
    default_vp_w: u32 = 1020,
    default_vp_h: u32 = 800,
    initialized: bool = false,
    is_headless_mode: bool = false,
    console_debug_enabled: bool = false,

    // Navigation lifecycle & timing
    active_tab_load_finished: bool = false,
    nav_t0_ns: i64 = 0,
    nav_started_ms: f64 = 0.0,
    nav_committed_ms: f64 = 0.0,
    nav_finished_ms: f64 = 0.0,
    nav_url_buf: [MAX_URL_LEN]u8 = undefined,
    nav_url_len: usize = 0,

    pub fn findTabView(self: *State, tab_id: u32) ?*TabWebView {
        if (tab_id == 0) return null;
        for (&self.tab_views) |*tv| {
            if (tv.in_use and tv.tab_id == tab_id) return tv;
        }
        return null;
    }

    pub fn findActiveTabView(self: *State) ?*TabWebView {
        if (self.active_tab_id != 0) {
            if (self.findTabView(self.active_tab_id)) |tv| return tv;
        }
        return null;
    }

    pub fn activeWebViewPtr(self: *State) ?*anyopaque {
        if (self.findActiveTabView()) |tv| {
            if (tv.web_view) |wv| return wv;
        }
        return self.global_web_view;
    }

    pub fn decodeTabId(self: *const State, user_data: ?*anyopaque) u32 {
        if (user_data) |ptr| {
            const raw = @intFromPtr(ptr);
            if (raw > 0 and raw <= std.math.maxInt(u32)) {
                return @intCast(raw);
            }
        }
        return self.active_tab_id;
    }

    pub fn gMainContextIteration(self: *const State, context: ?*anyopaque, may_block: c_int) c_int {
        if (builtin.is_test) return 0;
        if (self.syms.g_main_context_iteration) |f| {
            return f(context, may_block);
        }
        return 0;
    }

    pub fn unrefGObject(self: *const State, ptr: ?*anyopaque) void {
        const p = ptr orelse return;
        if (self.syms.g_object_unref) |f| f(p);
    }

    pub fn detachSurfaceBuffer(self: *const State, surface_ptr: ?*anyopaque) void {
        if (self.is_headless_mode) return;
        if (comptime builtin.os.tag == .linux) {
            wayland_bridge.detachChildSurface(surface_ptr);
        }
    }

    pub fn applyEmptyInputRegionForSurface(self: *const State, surface_ptr: ?*anyopaque) void {
        if (self.is_headless_mode) return;
        if (comptime builtin.os.tag == .linux) {
            wayland_bridge.setChildSurfacePassthroughInput(self.wl_compositor_handle, surface_ptr);
        }
    }

    pub fn showTabView(self: *const State, tv: *TabWebView) void {
        if (tv.wpe_view) |view| {
            if (self.syms.wpe_view_set_visible) |f| f(view, 1);
            if (self.syms.wpe_view_map) |f| f(view);
            if (self.syms.wpe_view_focus_in) |f| f(view);
        }

        if (!self.is_headless_mode) {
            if (tv.toplevel) |top| {
                if (self.syms.wpe_toplevel_wayland_set_subsurface_position) |f| {
                    f(top, tv.last_x, tv.last_y);
                } else if (!builtin.is_test) {
                    std.debug.print("[ZAWRA-WPE] showTabView: missing symbol wpe_toplevel_wayland_set_subsurface_position\n", .{});
                }
            }
            if (comptime builtin.os.tag == .linux) {
                wayland_bridge.showChildSurface(tv.subsurface, self.parent_surface_handle, tv.last_x, tv.last_y);
            }

            self.applyEmptyInputRegionForSurface(tv.child_surface);
        }

        // Nudge WPEViewWayland cached dimensions (w - 1 -> w) to force a fresh DMA-BUF commit
        // after unmap + null buffer detach in hideTabView(). In headless mode, apply final size directly.
        const target_w: u32 = if (tv.last_w > 0) tv.last_w else self.default_vp_w;
        const target_h: u32 = if (tv.last_h > 0) tv.last_h else self.default_vp_h;
        if (target_w > 0 and target_h > 0) {
            const max_dim: u32 = @intCast(std.math.maxInt(c_int));
            const clamped_w: u32 = @min(target_w, max_dim);
            const clamped_h: u32 = @min(target_h, max_dim);
            const final_w: c_int = @intCast(clamped_w);
            const final_h: c_int = @intCast(clamped_h);
            if (!self.is_headless_mode) {
                const nudge_w: c_int = if (clamped_w > 1)
                    @intCast(clamped_w - 1)
                else
                    @intCast(@min(clamped_w + 1, max_dim));
                if (tv.toplevel) |top| {
                    if (self.syms.wpe_toplevel_resize) |resize_top| {
                        resize_top(top, nudge_w, final_h);
                    } else if (!builtin.is_test) {
                        std.debug.print("[ZAWRA-WPE] showTabView: missing symbol wpe_toplevel_resize\n", .{});
                    }
                }
                if (tv.wpe_view) |view| {
                    if (self.syms.wpe_view_resized) |resized_view| {
                        resized_view(view, nudge_w, final_h);
                    } else if (!builtin.is_test) {
                        std.debug.print("[ZAWRA-WPE] showTabView: missing symbol wpe_view_resized\n", .{});
                    }
                }
            }
            if (tv.toplevel) |top| {
                if (self.syms.wpe_toplevel_resize) |resize_top| {
                    resize_top(top, final_w, final_h);
                } else if (!builtin.is_test) {
                    std.debug.print("[ZAWRA-WPE] showTabView: missing symbol wpe_toplevel_resize\n", .{});
                }
            }
            if (tv.wpe_view) |view| {
                if (self.syms.wpe_view_resized) |resized_view| {
                    resized_view(view, final_w, final_h);
                } else if (!builtin.is_test) {
                    std.debug.print("[ZAWRA-WPE] showTabView: missing symbol wpe_view_resized\n", .{});
                }
            }
        }

        tv.visible = true;
    }

    pub fn hideTabView(self: *const State, tv: *TabWebView) void {
        if (tv.wpe_view) |view| {
            if (self.syms.wpe_view_focus_out) |f| f(view);
            // Headless: keep the WPE view visible/mapped. WPEViewHeadless maps
            // itself on toplevel assignment and drives its own frame timer from
            // rendered buffers; unmapping it clears ActivityState::IsVisible,
            // which suspends painting in the WebProcess and stalls the rendering
            // updates that deliver ResizeObserver/IntersectionObserver callbacks.
            // There is no Wayland subsurface to hide headless, so the zawra-level
            // `visible` flag below is the only visibility bookkeeping needed.
            if (!self.is_headless_mode) {
                if (self.syms.wpe_view_set_visible) |f| f(view, 0);
            }
        }
        if (!self.is_headless_mode) {
            if (comptime builtin.os.tag == .linux) {
                wayland_bridge.hideChildSurface(tv.subsurface, self.parent_surface_handle);
            }
        }
        tv.visible = false;
    }
};

pub fn getMonotonicNs() i64 {
    return @intCast(zrt.time.monotonicNs());
}

pub fn dupeZ(allocator: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const out = try allocator.allocSentinel(u8, s.len, 0);
    if (s.len > 0) @memcpy(out[0..s.len], s);
    return out;
}
