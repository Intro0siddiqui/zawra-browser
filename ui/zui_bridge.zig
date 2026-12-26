//! Runtime bridge connecting Zawra's `ShellState` / `UIRenderer` to ZUI
//! when launched with `ZAWRA_ZUI=1`. Zero overhead when unset.

const std = @import("std");
const zui = @import("zui");
const font = @import("font.zig");
const state_mod = @import("state.zig");
const wpe = @import("engine.zig");

pub const TabView = struct {
    title: []const u8,
    favicon_id: u32,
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

        const atlas = try zui.render.font_atlas.FontAtlas.create(allocator, null, null);
        errdefer atlas.destroy(allocator);

        const batcher = try allocator.create(zui.render.batcher.Batcher);
        errdefer allocator.destroy(batcher);
        batcher.* = zui.render.batcher.Batcher.init();
        batcher.atlas_texture_id = 1;

        self.* = .{
            .allocator = allocator,
            .arena = arena,
            .rt_state = zui.runtime.state.RuntimeState.init(),
            .atlas = atlas,
            .batcher = batcher,
        };
        return self;
    }

    pub fn deinit(self: *ZuiBridge) void {
        if (self.last_atlas_rgba) |buf| self.allocator.free(buf);
        self.allocator.destroy(self.batcher);
        self.atlas.destroy(self.allocator);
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

    /// Expand the 1024x1024 R8_Unorm glyph atlas to RGBA8 when dirty so it uploads
    /// directly into the existing Vulkan `font_texture` with zero shader changes.
    pub fn takeAtlasRGBA(self: *ZuiBridge) !?[]const u8 {
        if (self.atlas.takeDirtyRect() == null) return null;
        const total = @as(usize, zui.types.ATLAS_WIDTH) * @as(usize, zui.types.ATLAS_HEIGHT) * 4;
        if (self.last_atlas_rgba == null) {
            self.last_atlas_rgba = try self.allocator.alloc(u8, total);
        }
        const dst = self.last_atlas_rgba.?;
        for (self.atlas.pixels, 0..) |a, i| {
            const off = i * 4;
            dst[off + 0] = 255;
            dst[off + 1] = 255;
            dst[off + 2] = 255;
            dst[off + 3] = a;
        }
        return dst;
    }

    /// Convert ZUI `SdfQuad`s into the existing 6-vertex `font.UIVertex` format
    /// accepted by `shaders/ui_sdf.{vert,frag}`.
    pub fn appendQuadsAsVertices(
        quads: []const zui.types.SdfQuad,
        out_verts: *std.ArrayList(font.UIVertex),
        allocator: std.mem.Allocator,
    ) !void {
        for (quads) |q| {
            const x0 = q.rect.x;
            const y0 = q.rect.y;
            const x1 = q.rect.x + q.rect.w;
            const y1 = q.rect.y + q.rect.h;
            const half_w = q.rect.w * 0.5;
            const half_h = q.rect.h * 0.5;
            const uv_u0 = q.uv.x;
            const v0 = q.uv.y;
            const uv_u1 = q.uv.x + q.uv.w;
            const v1 = q.uv.y + q.uv.h;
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
            const mode: f32 = switch (q.kind) {
                @intFromEnum(zui.types.QuadKind.glyph_r8) => 1.0,
                @intFromEnum(zui.types.QuadKind.image_rgba) => 2.0,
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
            try out_verts.appendSlice(allocator, &verts);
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
