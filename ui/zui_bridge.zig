//! Runtime bridge connecting Zawra's `ShellState` / `UIRenderer` to ZUI
//! when launched with `ZAWRA_ZUI=1`. Zero overhead when unset.

const std = @import("std");
const zui = @import("zui");
const font = @import("font.zig");
const state_mod = @import("state.zig");
const wpe = @import("engine.zig");

pub const ATLAS_WIDTH: u32 = zui.types.ATLAS_WIDTH;
pub const ATLAS_HEIGHT: u32 = zui.types.ATLAS_HEIGHT;

pub const DirtyAtlasRows = struct {
    y: u32,
    h: u32,
    r8_pixels: []const u8,
};

pub const TabView = struct {
    title: []const u8,
    favicon_id: u32,
    has_favicon: bool = false,
};

pub const SuggestionView = struct {
    title: []const u8,
    url: []const u8,
};

pub fn isEnabled() bool {
    const val = std.c.getenv("ZAWRA_ZUI") orelse return false;
    return val[0] == '1';
}

pub const ZuiBridge = struct {
    allocator: std.mem.Allocator,
    arena: *zui.runtime.arena.Arena,
    rt_state: zui.runtime.state.RuntimeState,
    ttf_rasterizer: ?*zui.render.ttf_rasterizer.TtfRasterizer = null,
    atlas: *zui.render.font_atlas.FontAtlas,
    batcher: *zui.render.batcher.Batcher,
    hovered_widget_id: u32 = 0,
    active_widget_id: u32 = 0,
    last_atlas_rgba: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator) !*ZuiBridge {
        const self = try allocator.create(ZuiBridge);
        errdefer allocator.destroy(self);

        const arena = try allocator.create(zui.runtime.arena.Arena);
        errdefer allocator.destroy(arena);
        arena.* = zui.runtime.arena.Arena.init();

        var ttf_rasterizer: ?*zui.render.ttf_rasterizer.TtfRasterizer = null;
        if (allocator.create(zui.render.ttf_rasterizer.TtfRasterizer)) |rast| {
            if (zui.render.ttf_rasterizer.TtfRasterizer.init()) |initialized| {
                rast.* = initialized;
                ttf_rasterizer = rast;
            } else |err| {
                std.debug.print("[ZAWRA-ZUI] ERROR: TtfRasterizer.init failed: {}; falling back to null rasterizer\n", .{err});
                allocator.destroy(rast);
            }
        } else |err| {
            std.debug.print("[ZAWRA-ZUI] ERROR: TtfRasterizer alloc failed: {}; falling back to null rasterizer\n", .{err});
        }
        errdefer if (ttf_rasterizer) |rast| allocator.destroy(rast);

        const atlas = if (ttf_rasterizer) |rast|
            try zui.render.font_atlas.FontAtlas.create(
                allocator,
                zui.render.ttf_rasterizer.TtfRasterizer.rasterizeCallback,
                rast,
            )
        else
            try zui.render.font_atlas.FontAtlas.create(allocator, null, null);
        errdefer atlas.destroy(allocator);

        const batcher = try allocator.create(zui.render.batcher.Batcher);
        errdefer allocator.destroy(batcher);
        batcher.* = zui.render.batcher.Batcher.init();
        batcher.atlas_texture_id = 1;

        self.* = .{
            .allocator = allocator,
            .arena = arena,
            .rt_state = zui.runtime.state.RuntimeState.init(),
            .ttf_rasterizer = ttf_rasterizer,
            .atlas = atlas,
            .batcher = batcher,
        };
        return self;
    }

    pub fn deinit(self: *ZuiBridge) void {
        if (self.last_atlas_rgba) |buf| self.allocator.free(buf);
        self.allocator.destroy(self.batcher);
        self.atlas.destroy(self.allocator);
        if (self.ttf_rasterizer) |rast| self.allocator.destroy(rast);
        self.allocator.destroy(self.arena);
        self.allocator.destroy(self);
    }

    /// Build the ZUI frame from live `ShellState`, run two-sweep O(N) layout,
    /// and emit HiDPI-scaled `SdfQuad` instances into `self.batcher`.
    pub fn buildAndEmit(self: *ZuiBridge, state: *const state_mod.ShellState, scale: f32) ![]const zui.types.SdfQuad {
        self.arena.reset();
        self.batcher.reset();

        var tab_views: [64]TabView = undefined;
        const active_ptr = state.getActiveTabConst();
        var active_idx: usize = 0;
        const tab_count = @min(state.tabs.items.len, tab_views.len);
        for (state.tabs.items[0..tab_count], 0..) |*tab, i| {
            tab_views[i] = .{
                .title = tab.getTitle(),
                .favicon_id = @intCast(i),
                .has_favicon = tab.has_favicon,
            };
            if (active_ptr != null and active_ptr.? == tab) active_idx = i;
        }

        const current_url = if (active_ptr) |t| t.getUrl() else "";
        const theme_idx: u1 = if (state.web_dark_mode) 0 else 1;
        const show_omnibar = (state.focus == .omnibar);
        const show_find = (state.focus == .search_hud);
        const empty_sugs: []const SuggestionView = &.{};

        _ = try zui.shell.buildZawraShell(
            self.arena,
            theme_idx,
            tab_views[0..tab_count],
            active_idx,
            empty_sugs,
            current_url,
            state.sidebar_collapsed,
            show_omnibar,
            show_find,
        );

        zui.runtime.layout.computeLayout(self.arena, &self.rt_state, .{
            .viewport_w = @floatFromInt(state.window_width),
            .viewport_h = @floatFromInt(state.window_height),
            .dpi_scale = scale,
            .measure_text = zui.render.font_atlas.FontAtlas.measureTextCallback,
            .measure_ctx = self.atlas,
        });

        try self.batcher.emitArena(
            self.arena,
            self.atlas,
            scale,
            self.hovered_widget_id,
            self.active_widget_id,
            .web_view,
        );
        return self.batcher.slice();
    }

    /// Return only the dirty horizontal row slice from the R8_Unorm glyph atlas
    /// so uploads copy ~4 KB instead of the full 1024x1024 atlas.
    pub fn takeDirtyAtlasRows(self: *ZuiBridge) ?DirtyAtlasRows {
        const dirty = self.atlas.takeDirtyRect() orelse return null;
        const y: u32 = @min(dirty.y, zui.types.ATLAS_HEIGHT);
        const max_h: u32 = zui.types.ATLAS_HEIGHT - y;
        const h: u32 = @min(dirty.h, max_h);
        if (h == 0) return null;
        const start: usize = @as(usize, y) * @as(usize, zui.types.ATLAS_WIDTH);
        const end: usize = @as(usize, y + h) * @as(usize, zui.types.ATLAS_WIDTH);
        return .{
            .y = y,
            .h = h,
            .r8_pixels = self.atlas.pixels[start..end],
        };
    }

    /// Fallback helper when `z-graphics` lacks `R8_Unorm`: expand only the dirty
    /// R8 row bytes into a reusable RGBA8 scratch buffer.
    pub fn expandDirtyRowsToRGBA(self: *ZuiBridge, r8_rows: []const u8) ![]const u8 {
        const needed = r8_rows.len * 4;
        if (self.last_atlas_rgba == null or self.last_atlas_rgba.?.len < needed) {
            if (self.last_atlas_rgba) |old| self.allocator.free(old);
            self.last_atlas_rgba = try self.allocator.alloc(u8, needed);
        }
        const dst = self.last_atlas_rgba.?[0..needed];
        for (r8_rows, 0..) |a, i| {
            const off = i * 4;
            dst[off + 0] = 255;
            dst[off + 1] = 255;
            dst[off + 2] = 255;
            dst[off + 3] = a;
        }
        return dst;
    }

    /// Convert ZUI `SdfQuad`s into the existing 6-vertex `font.UIVertex` format
    /// accepted by `shaders/ui_sdf.{vert,frag}`, routing live favicons into
    /// `out_fav_verts` with 4x4 atlas UVs.
    pub fn appendQuadsAsVertices(
        quads: []const zui.types.SdfQuad,
        state: *const state_mod.ShellState,
        out_verts: *std.ArrayList(font.UIVertex),
        out_fav_verts: *std.ArrayList(font.UIVertex),
        allocator: std.mem.Allocator,
    ) !void {
        try out_verts.ensureTotalCapacity(allocator, out_verts.items.len + quads.len * 6);
        try out_fav_verts.ensureTotalCapacity(allocator, out_fav_verts.items.len + @min(quads.len, 16) * 6);

        for (quads) |q| {
            const x0 = q.rect.x;
            const y0 = q.rect.y;
            const x1 = q.rect.x + q.rect.w;
            const y1 = q.rect.y + q.rect.h;
            const half_w = q.rect.w * 0.5;
            const half_h = q.rect.h * 0.5;
            const col = [4]f32{
                zui.types.colorR(q.color),
                zui.types.colorG(q.color),
                zui.types.colorB(q.color),
                zui.types.colorA(q.color),
            };
            const bcol = [4]f32{
                zui.types.colorR(q.border_color),
                zui.types.colorG(q.border_color),
                zui.types.colorB(q.border_color),
                zui.types.colorA(q.border_color),
            };

            if (q.kind == @intFromEnum(zui.types.QuadKind.image_rgba)) {
                const slot: usize = q.texture_id;
                if (slot >= 16 or slot >= state.tabs.items.len or !state.tabs.items[slot].has_favicon) {
                    continue;
                }
                const fcol: f32 = @floatFromInt(slot % 4);
                const frow: f32 = @floatFromInt(slot / 4);
                const fav_u0: f32 = fcol * 0.25;
                const fav_v0: f32 = frow * 0.25;
                const fav_u1: f32 = fav_u0 + 0.25;
                const fav_v1: f32 = fav_v0 + 0.25;
                const params = [4]f32{ q.radius, q.border_width, 2.0, 0.0 };
                const verts = [_]font.UIVertex{
                    .{ .position = .{ x0, y0 }, .tex_coord = .{ fav_u0, fav_v0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = col, .border_color = bcol, .params = params },
                    .{ .position = .{ x1, y0 }, .tex_coord = .{ fav_u1, fav_v0 }, .local_pos = .{ half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = col, .border_color = bcol, .params = params },
                    .{ .position = .{ x1, y1 }, .tex_coord = .{ fav_u1, fav_v1 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = col, .border_color = bcol, .params = params },
                    .{ .position = .{ x0, y0 }, .tex_coord = .{ fav_u0, fav_v0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = col, .border_color = bcol, .params = params },
                    .{ .position = .{ x1, y1 }, .tex_coord = .{ fav_u1, fav_v1 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = col, .border_color = bcol, .params = params },
                    .{ .position = .{ x0, y1 }, .tex_coord = .{ fav_u0, fav_v1 }, .local_pos = .{ -half_w, half_h }, .half_size = .{ half_w, half_h }, .color = col, .border_color = bcol, .params = params },
                };
                try out_fav_verts.ensureUnusedCapacity(allocator, 6);
                out_fav_verts.appendSliceAssumeCapacity(&verts);
                continue;
            }

            const uv_u0 = q.uv.x;
            const v0 = q.uv.y;
            const uv_u1 = q.uv.x + q.uv.w;
            const v1 = q.uv.y + q.uv.h;
            const mode: f32 = switch (q.kind) {
                @intFromEnum(zui.types.QuadKind.glyph_r8) => 1.0,
                else => 0.0,
            };
            const params = [4]f32{ q.radius, q.border_width, mode, 0.0 };
            const verts = [_]font.UIVertex{
                .{ .position = .{ x0, y0 }, .tex_coord = .{ uv_u0, v0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = col, .border_color = bcol, .params = params },
                .{ .position = .{ x1, y0 }, .tex_coord = .{ uv_u1, v0 }, .local_pos = .{ half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = col, .border_color = bcol, .params = params },
                .{ .position = .{ x1, y1 }, .tex_coord = .{ uv_u1, v1 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = col, .border_color = bcol, .params = params },
                .{ .position = .{ x0, y0 }, .tex_coord = .{ uv_u0, v0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = col, .border_color = bcol, .params = params },
                .{ .position = .{ x1, y1 }, .tex_coord = .{ uv_u1, v1 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = col, .border_color = bcol, .params = params },
                .{ .position = .{ x0, y1 }, .tex_coord = .{ uv_u0, v1 }, .local_pos = .{ -half_w, half_h }, .half_size = .{ half_w, half_h }, .color = col, .border_color = bcol, .params = params },
            };
            out_verts.appendSliceAssumeCapacity(&verts);
        }
    }

    pub fn handlePointerMove(self: *ZuiBridge, x: f32, y: f32, shell: *state_mod.ShellState) void {
        const hit = zui.runtime.hit_test.hitTest(self.arena, x, y);
        if (hit.hovered_widget_id != self.hovered_widget_id) {
            self.hovered_widget_id = hit.hovered_widget_id;
            shell.ui_dirty = true;
        }
    }

    pub fn handlePointerDown(self: *ZuiBridge, x: f32, y: f32, shell: *state_mod.ShellState) bool {
        const action = zui.runtime.hit_test.dispatchClick(self.arena, &self.rt_state, x, y);
        if (action.kind == .none) return false;
        dispatchAction(action, shell);
        shell.ui_dirty = true;
        return true;
    }

    pub fn handleWheel(self: *ZuiBridge, x: f32, y: f32, dy: f32, shell: *state_mod.ShellState) bool {
        const scrolled = zui.runtime.hit_test.dispatchWheel(self.arena, &self.rt_state, x, y, dy);
        if (scrolled) shell.ui_dirty = true;
        return scrolled;
    }
};

pub fn dispatchAction(action: zui.types.Action, shell: *state_mod.ShellState) void {
    switch (action.kind) {
        .none, .custom => {},
        .nav_back => wpe.goBack(),
        .nav_forward => wpe.goForward(),
        .nav_reload => wpe.reload(),
        .nav_home => shell.navigateToUrl("zawra://newtab"),
        .toggle_sidebar => shell.toggleSidebar(),
        .select_tab => shell.switchToTab(@intCast(action.payload)),
        .close_tab => shell.closeTab(@intCast(action.payload)) catch |err| {
            std.debug.print("[ZAWRA-ZUI] closeTab failed: {}\n", .{err});
        },
        .new_tab => shell.addNewTab() catch |err| {
            std.debug.print("[ZAWRA-ZUI] addNewTab failed: {}\n", .{err});
        },
        .open_history => shell.toggleHistory(),
        .open_bookmarks => shell.navigateToUrl("zawra://bookmarks"),
        .open_downloads => shell.navigateToUrl("zawra://downloads"),
        .open_settings => shell.navigateToUrl("zawra://settings"),
        .focus_omnibar => shell.focus = .omnibar,
        .submit_omnibar => shell.focus = .none,
        .toggle_find => {
            if (shell.focus == .search_hud) shell.closeFindBar() else shell.openFindBar();
        },
        .dismiss_overlay => shell.focus = .none,
        .toggle_theme => shell.toggleDarkMode(),
    }
}
