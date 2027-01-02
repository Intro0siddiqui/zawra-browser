//! Runtime bridge connecting Zawra's `ShellState` / `UIRenderer` to ZUI.

const std = @import("std");
const zui = @import("zui");

// Compile-time slot guard: Dev Console uses text_inputs[3] (filter) and text_inputs[4] (REPL)
comptime {
    if (@hasField(zui.runtime.state.RuntimeState, "text_inputs")) {
        const ti = @typeInfo(@FieldType(zui.runtime.state.RuntimeState, "text_inputs"));
        if (ti == .array and ti.array.len < 5)
            @compileError("ZUI RuntimeState.text_inputs must have at least 5 slots for Dev Console Stage 2");
    }
}

const shell_view = @import("views/zawra_shell_gen.zig");
const pages_view = @import("views/pages_gen.zig");
const modals_view = @import("views/modals_gen.zig");
const dev_console_view = @import("views/dev_console_gen.zig");
const dev_console_mod = @import("dev_console.zig");
const vertex = @import("vertex.zig");
const state_mod = @import("state.zig");
const clipboard = @import("state/clipboard.zig");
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
    native_icon: ?zui.types.IconId = null,
};

pub const SuggestionView = struct {
    title: []const u8,
    url: []const u8,
};

pub const HistoryView = struct {
    title: []const u8,
    url: []const u8,
    time: []const u8 = "",
};

pub const BookmarkView = struct {
    title: []const u8,
    url: []const u8,
};

pub const DownloadView = struct {
    filename: []const u8,
    status: []const u8,
    progress: f32 = 0.0,
};

/// Zero-copy slice view wrapping `zui.runtime.arena.Arena` with live `text_inputs`
/// so `zui.render.batcher.Batcher.emitArena` renders live omnibar/find text
/// and the cursor caret without modifying `zui/runtime/arena.zig`.
const ArenaWithInputs = struct {
    node_len: u16,
    layouts: []const zui.types.LayoutInput,
    styles: []const zui.types.VisualStyle,
    rects: []const zui.types.Rect,
    text_scratch: []const u8,
    text_inputs: []const zui.types.TextInputState,
};

fn syncTextInput(dst: *zui.types.TextInputState, text: []const u8, cursor_pos: usize) void {
    const n = @min(text.len, dst.buf.len);
    if (n > 0) @memcpy(dst.buf[0..n], text[0..n]);
    dst.len = n;
    dst.cursor = @min(cursor_pos, n);
    dst.sel_anchor = dst.cursor;
    dst.used = true;
}

fn findInputWidgetId(arena: *const zui.runtime.arena.Arena, input_slot: u8) u32 {
    var i: u16 = 0;
    while (i < arena.node_len) : (i += 1) {
        const li = arena.layouts[i];
        const st = arena.styles[i];
        if (li.kind == .input and st.input_slot == input_slot and li.id != 0) {
            return li.id;
        }
    }
    return 0x3000;
}

/// Reparent `child_idx` under `parent_idx` inside the SoA layout arena so a
/// `pages_view.build*Page` root participates directly in the shell's root row.
fn attachChild(arena: *zui.runtime.arena.Arena, parent_idx: u16, child_idx: u16) void {
    if (parent_idx >= arena.node_len or child_idx >= arena.node_len or parent_idx == child_idx) return;
    var parent = &arena.layouts[parent_idx];
    var child = &arena.layouts[child_idx];
    child.parent = parent_idx;
    child.next_sibling = zui.types.NO_NODE;
    if (parent.first_child == zui.types.NO_NODE) {
        parent.first_child = child_idx;
        parent.last_child = child_idx;
        return;
    }
    const prev_last = parent.last_child;
    if (prev_last != zui.types.NO_NODE and prev_last < arena.node_len) {
        arena.layouts[prev_last].next_sibling = child_idx;
        parent.last_child = child_idx;
        return;
    }
    var cur = parent.first_child;
    while (cur < arena.node_len) {
        if (arena.layouts[cur].next_sibling == zui.types.NO_NODE) {
            arena.layouts[cur].next_sibling = child_idx;
            parent.last_child = child_idx;
            return;
        }
        cur = arena.layouts[cur].next_sibling;
    }
}

fn itemSlice(comptime method: []const u8, comptime field: []const u8, item: anytype) []const u8 {
    const T = @TypeOf(item.*);
    if (@hasDecl(T, method)) return @field(T, method)(item);
    if (@hasField(T, field)) return @field(item.*, field);
    return "";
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

        // Sync live omnibar (slot 0) and find bar (slot 1) text + cursor caret.
        syncTextInput(&self.rt_state.text_inputs[0], state.omnibar.getText(), state.omnibar.cursor_pos);
        if (state.find_open or state.focus == .find_bar) {
            syncTextInput(&self.rt_state.text_inputs[1], state.getFindText(), state.find_len);
        } else {
            syncTextInput(&self.rt_state.text_inputs[1], state.search_hud_input.getText(), state.search_hud_input.cursor_pos);
        }
        if (!state.dev_console.open and self.rt_state.focused_input_slot != null and self.rt_state.focused_input_slot.? >= 3) {
            self.rt_state.focusWebView();
        }
        if (self.rt_state.text_inputs.len > 3 and self.rt_state.focused_input_slot != 3) {
            const filter_text = switch (state.dev_console.active_tab) {
                .console => state.dev_console.getInputText(),
                .network => state.dev_console.getNetworkFilter(),
            };
            syncTextInput(&self.rt_state.text_inputs[3], filter_text, filter_text.len);
        }
        if (self.rt_state.text_inputs.len > 4 and self.rt_state.focused_input_slot != 4) {
            syncTextInput(&self.rt_state.text_inputs[4], state.dev_console.getReplText(), state.dev_console.repl_len);
        }

        var tab_views: [64]TabView = undefined;
        const active_ptr = state.getActiveTabConst();
        var active_idx: usize = 0;
        const tab_count = @min(state.tabs.items.len, tab_views.len);
        for (state.tabs.items[0..tab_count], 0..) |*tab, i| {
            const url = tab.getUrl();
            const native_icon: ?zui.types.IconId = if (std.mem.startsWith(u8, url, "zawra://settings"))
                .settings
            else if (std.mem.startsWith(u8, url, "zawra://history"))
                .history
            else if (std.mem.startsWith(u8, url, "zawra://bookmarks"))
                .bookmarks
            else if (std.mem.startsWith(u8, url, "zawra://downloads"))
                .downloads
            else if (std.mem.startsWith(u8, url, "zawra://"))
                .globe
            else
                null;
            tab_views[i] = .{
                .title = tab.getTitle(),
                .favicon_id = @intCast(i),
                .has_favicon = tab.has_favicon,
                .native_icon = native_icon,
            };
            if (active_ptr != null and active_ptr.? == tab) active_idx = i;
        }

        var sug_views: [4]SuggestionView = undefined;
        const sug_count = @min(state.autocomplete_count, sug_views.len);
        for (state.autocomplete_items[0..sug_count], 0..) |*item, i| {
            sug_views[i] = .{
                .title = item.getTitle(),
                .url = item.getUrl(),
            };
        }

        const active_url = if (active_ptr) |t| t.getUrl() else "";
        const theme_idx: u1 = if (state.web_dark_mode) 0 else 1;
        const show_omnibar = (state.focus == .omnibar);
        const show_find = (state.find_open or state.focus == .find_bar);

        const root_idx = try shell_view.buildZawraShell(
            self.arena,
            theme_idx,
            tab_views[0..tab_count],
            active_idx,
            sug_views[0..sug_count],
            active_url,
            state.sidebar_collapsed,
            state.headless,
            show_omnibar,
            show_find,
        );

        // Attach built-in zawra://* pages as a fill child of root_idx.
        if (state.history_open or state_mod.url_nav.isHistoryPage(active_url)) {
            var hist_views: [64]HistoryView = undefined;
            const hist_count = @min(state.history_items.items.len, hist_views.len);
            for (state.history_items.items[0..hist_count], 0..) |*entry, i| {
                hist_views[i] = .{
                    .title = itemSlice("getTitle", "title", entry),
                    .url = itemSlice("getUrl", "url", entry),
                    .time = "",
                };
            }
            const page_idx = try pages_view.buildHistoryPage(self.arena, theme_idx, hist_views[0..hist_count]);
            attachChild(self.arena, root_idx, page_idx);
        } else if (state_mod.url_nav.isStartPage(active_url) or std.mem.eql(u8, active_url, "about:blank") or active_url.len == 0) {
            var shortcut_views: [4]SuggestionView = undefined;
            const sc_count = @min(state.shortcuts.len, shortcut_views.len);
            for (state.shortcuts[0..sc_count], 0..) |sc, i| {
                shortcut_views[i] = .{
                    .title = sc.name,
                    .url = sc.url,
                };
            }
            const page_idx = try pages_view.buildNewTabPage(self.arena, theme_idx, shortcut_views[0..sc_count]);
            attachChild(self.arena, root_idx, page_idx);
        } else if (state_mod.url_nav.isBookmarksPage(active_url)) {
            var bm_views: [64]BookmarkView = undefined;
            const bm_count = @min(state.bookmarks.items.len, bm_views.len);
            for (state.bookmarks.items[0..bm_count], 0..) |*entry, i| {
                bm_views[i] = .{
                    .title = itemSlice("getTitle", "title", entry),
                    .url = itemSlice("getUrl", "url", entry),
                };
            }
            const page_idx = try pages_view.buildBookmarksPage(self.arena, theme_idx, bm_views[0..bm_count]);
            attachChild(self.arena, root_idx, page_idx);
        } else if (state_mod.url_nav.isDownloadsPage(active_url)) {
            var dl_views: [64]DownloadView = undefined;
            const dl_count = @min(state.downloads.items.len, dl_views.len);
            for (state.downloads.items[0..dl_count], 0..) |*item, i| {
                dl_views[i] = .{
                    .filename = itemSlice("getFilename", "filename", item),
                    .status = @tagName(item.status),
                    .progress = if (@hasField(@TypeOf(item.*), "progress")) @floatCast(item.progress) else 0.0,
                };
            }
            const page_idx = try pages_view.buildDownloadsPage(self.arena, theme_idx, dl_views[0..dl_count]);
            attachChild(self.arena, root_idx, page_idx);
        } else if (state_mod.url_nav.isSettingsPage(active_url)) {
            const page_idx = try pages_view.buildSettingsPage(self.arena, theme_idx, state.web_dark_mode, state.sidebar_collapsed);
            attachChild(self.arena, root_idx, page_idx);
        }

        if (state.dev_console.open) {
            var console_views: [64]dev_console_mod.ConsoleEntryView = undefined;
            const console_count = state.dev_console.collectVisible(&console_views);
            var network_views: [64]dev_console_mod.NetworkEntryView = undefined;
            const network_count = state.dev_console.collectVisibleNetwork(&network_views);
            _ = try dev_console_view.buildDevConsolePanel(
                self.arena,
                theme_idx,
                console_views[0..console_count],
                network_views[0..network_count],
                @intFromEnum(state.dev_console.active_tab),
                @intFromEnum(state.dev_console.filter),
            );
        }

        if (state.context_menu.open) {
            const items = state.context_menu.activeItems();
            if (items.len > 0) {
                _ = try modals_view.buildContextMenuModal(self.arena, theme_idx, items);
            }
        }

        if (state.hasPendingPrompt()) {
            var msg_buf: [256]u8 = undefined;
            var prompt_title: []const u8 = "Permission Request";
            var prompt_msg: []const u8 = "Allow this site to proceed?";
            if (state.pending_permission.in_use) {
                prompt_title = switch (state.pending_permission.kind) {
                    .geolocation => "Allow Location Access?",
                    .camera => "Allow Camera Access?",
                    .microphone => "Allow Microphone Access?",
                    .notifications => "Allow Notifications?",
                    .clipboard => "Allow Clipboard Access?",
                    .media_key_system => "Allow Protected Media?",
                    .device_info => "Allow Device Access?",
                };
                const origin = state.pending_permission.originSlice();
                if (origin.len > 0) prompt_msg = origin;
            } else if (state.pending_auth.in_use) {
                prompt_title = if (state.pending_auth.is_proxy) "Proxy Authentication Required" else "Authentication Required";
                const host = state.pending_auth.hostSlice();
                const user = state.auth_input.username();
                var mask_buf: [32]u8 = @splat('*');
                const mask_len = @min(state.auth_input.password().len, mask_buf.len);
                prompt_msg = std.fmt.bufPrint(&msg_buf, "{s} | User: {s} | Pass: {s}", .{ host, user, mask_buf[0..mask_len] }) catch host;
            } else if (state.pending_tls.in_use) {
                prompt_title = "TLS Certificate Warning";
                const host = state.pending_tls.hostSlice();
                prompt_msg = std.fmt.bufPrint(&msg_buf, "Untrusted certificate for {s}", .{host}) catch host;
            }
            _ = try modals_view.buildPromptModal(self.arena, theme_idx, prompt_title, prompt_msg);
        } else if (state.web_process_crashed) {
            _ = try modals_view.buildPromptModal(
                self.arena,
                theme_idx,
                "Page Crashed",
                "The web renderer process terminated unexpectedly. Press Ctrl+R to reload.",
            );
        }

        const focus_target: zui.types.FocusTarget = switch (state.focus) {
            .omnibar => .{ .input = findInputWidgetId(self.arena, 0) },
            .search_hud, .find_bar => .{ .input = findInputWidgetId(self.arena, 1) },
            else => blk: {
                if (self.rt_state.focused_input_slot) |slot| {
                    if (slot >= 2) {
                        const wid = findInputWidgetId(self.arena, slot);
                        if (wid != 0) break :blk .{ .input = wid };
                        self.rt_state.focused_input_slot = null;
                    }
                }
                break :blk .web_view;
            },
        };
        self.rt_state.focus = focus_target;

        zui.runtime.layout.computeLayout(self.arena, &self.rt_state, .{
            .viewport_w = @floatFromInt(state.window_width),
            .viewport_h = @floatFromInt(state.window_height),
            .dpi_scale = scale,
            .measure_text = zui.render.font_atlas.FontAtlas.measureTextCallback,
            .measure_ctx = self.atlas,
        });

        const arena_view = ArenaWithInputs{
            .node_len = self.arena.node_len,
            .layouts = &self.arena.layouts,
            .styles = &self.arena.styles,
            .rects = &self.arena.rects,
            .text_scratch = &self.arena.text_scratch,
            .text_inputs = &self.rt_state.text_inputs,
        };

        try self.batcher.emitArena(
            &arena_view,
            self.atlas,
            scale,
            self.hovered_widget_id,
            self.active_widget_id,
            focus_target,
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

    /// Convert ZUI `SdfQuad`s into the existing 6-vertex `vertex.UIVertex` format
    /// accepted by `shaders/ui_sdf.{vert,frag}`, routing live favicons into
    /// `out_fav_verts` with 4x4 atlas UVs.
    pub fn appendQuadsAsVertices(
        quads: []const zui.types.SdfQuad,
        state: *const state_mod.ShellState,
        out_verts: *std.ArrayList(vertex.UIVertex),
        out_fav_verts: *std.ArrayList(vertex.UIVertex),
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
                    const fallback_col = [4]f32{ 0.56, 0.59, 0.64, 0.75 };
                    const fallback_params = [4]f32{ half_w, 1.0, 0.0, 0.0 };
                    const fallback_verts = [_]vertex.UIVertex{
                        .{ .position = .{ x0, y0 }, .tex_coord = .{ 0.0, 0.0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = .{ 0.0, 0.0, 0.0, 0.0 }, .border_color = fallback_col, .params = fallback_params },
                        .{ .position = .{ x1, y0 }, .tex_coord = .{ 0.0, 0.0 }, .local_pos = .{ half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = .{ 0.0, 0.0, 0.0, 0.0 }, .border_color = fallback_col, .params = fallback_params },
                        .{ .position = .{ x1, y1 }, .tex_coord = .{ 0.0, 0.0 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = .{ 0.0, 0.0, 0.0, 0.0 }, .border_color = fallback_col, .params = fallback_params },
                        .{ .position = .{ x0, y0 }, .tex_coord = .{ 0.0, 0.0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = .{ 0.0, 0.0, 0.0, 0.0 }, .border_color = fallback_col, .params = fallback_params },
                        .{ .position = .{ x1, y1 }, .tex_coord = .{ 0.0, 0.0 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = .{ 0.0, 0.0, 0.0, 0.0 }, .border_color = fallback_col, .params = fallback_params },
                        .{ .position = .{ x0, y1 }, .tex_coord = .{ 0.0, 0.0 }, .local_pos = .{ -half_w, half_h }, .half_size = .{ half_w, half_h }, .color = .{ 0.0, 0.0, 0.0, 0.0 }, .border_color = fallback_col, .params = fallback_params },
                    };
                    out_verts.appendSliceAssumeCapacity(&fallback_verts);
                    continue;
                }
                const fcol: f32 = @floatFromInt(slot % 4);
                const frow: f32 = @floatFromInt(slot / 4);
                const fav_u0: f32 = fcol * 0.25;
                const fav_v0: f32 = frow * 0.25;
                const fav_u1: f32 = fav_u0 + 0.25;
                const fav_v1: f32 = fav_v0 + 0.25;
                const params = [4]f32{ q.radius, q.border_width, 2.0, 0.0 };
                const verts = [_]vertex.UIVertex{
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
            const verts = [_]vertex.UIVertex{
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

    pub fn handlePointerMove(self: *ZuiBridge, x: f32, y: f32, shell: *state_mod.ShellState) bool {
        const hit = zui.runtime.hit_test.hitTest(self.arena, x, y);
        if (hit.hovered_widget_id != self.hovered_widget_id) {
            self.hovered_widget_id = hit.hovered_widget_id;
            shell.ui_dirty = true;
            return true;
        }
        return false;
    }

    pub fn hitsOverlay(self: *const ZuiBridge, x: f32, y: f32) bool {
        const hit = zui.runtime.hit_test.hitTest(self.arena, x, y);
        return hit.has_hit and (hit.layer == .overlay or hit.layer == .modal);
    }

    pub fn hasFocusedInput(self: *const ZuiBridge) bool {
        return self.rt_state.focused_input_slot != null;
    }

    pub fn clearFocusedInput(self: *ZuiBridge) void {
        self.rt_state.focusWebView();
    }

    pub fn handlePointerDown(self: *ZuiBridge, x: f32, y: f32, shell: *state_mod.ShellState) bool {
        const hit = zui.runtime.hit_test.hitTest(self.arena, x, y);
        const action = zui.runtime.hit_test.dispatchClick(self.arena, &self.rt_state, x, y);
        if (hit.is_input and hit.input_slot == 0) {
            shell.focus = .omnibar;
            shell.ui_dirty = true;
            return true;
        } else if (hit.is_input and hit.input_slot == 1) {
            shell.focus = if (shell.find_open) .find_bar else .search_hud;
            shell.ui_dirty = true;
            return true;
        } else if (hit.is_input) {
            // ZUI-owned text input slot (e.g. Dev Console filter bar slot 3).
            shell.focus = .none;
            shell.ui_dirty = true;
            return true;
        }
        if (action.kind != .none) {
            dispatchAction(action, shell);
            shell.ui_dirty = true;
            return true;
        }
        if (hit.has_hit and (hit.layer == .overlay or hit.layer == .modal)) {
            if (hit.is_text) {
                shell.ui_dirty = true;
            }
            return true;
        }
        return false;
    }

    pub fn handleKey(self: *ZuiBridge, key: u32, is_down: bool, shift: bool, ctrl: bool, shell: *state_mod.ShellState) bool {
        const zui_slot = self.rt_state.focused_input_slot;
        const zui_owns_input = (zui_slot != null and zui_slot.? >= 2);

        if (!is_down) return zui_owns_input;

        // Ctrl+V paste into a ZUI-owned input slot.
        if (zui_owns_input and ctrl and key == 47) {
            var raw_buf: [2048]u8 = undefined;
            if (clipboard.readClipboardText(&raw_buf)) |raw| {
                var clean_buf: [2048]u8 = undefined;
                const clean = clipboard.sanitizeSingleLinePaste(raw, &clean_buf);
                if (self.rt_state.pasteIntoFocusedInput(clean)) {
                    if (zui_slot.? == 3 and self.rt_state.text_inputs.len > 3) {
                        const txt = self.rt_state.text_inputs[3].slice();
                        switch (shell.dev_console.active_tab) {
                            .console => shell.dev_console.setInputText(txt),
                            .network => shell.dev_console.setNetworkFilter(txt),
                        }
                    } else if (zui_slot.? == 4 and self.rt_state.text_inputs.len > 4) {
                        shell.dev_console.setReplText(self.rt_state.text_inputs[4].slice());
                    }
                    shell.ui_dirty = true;
                }
            }
            return true;
        }

        // Only dispatch to ZUI when ZUI owns a slot >= 2 or when Ctrl+C copies a selected `.text` node.
        if (!zui_owns_input and !(ctrl and key == 46 and self.rt_state.selected_text_len > 0)) {
            return false;
        }

        switch (self.rt_state.handleInputKey(key, shift, ctrl)) {
            .edited => {
                if (zui_slot) |slot| {
                    if (slot == 3 and self.rt_state.text_inputs.len > 3) {
                        const txt = self.rt_state.text_inputs[3].slice();
                        switch (shell.dev_console.active_tab) {
                            .console => shell.dev_console.setInputText(txt),
                            .network => shell.dev_console.setNetworkFilter(txt),
                        }
                    } else if (slot == 4 and self.rt_state.text_inputs.len > 4) {
                        shell.dev_console.setReplText(self.rt_state.text_inputs[4].slice());
                    }
                }
                shell.ui_dirty = true;
                return true;
            },
            .submit => {
                if (zui_slot) |slot| {
                    if (slot == 4) {
                        submitReplEval(shell);
                    }
                }
                shell.ui_dirty = true;
                return true;
            },
            .moved, .escape => {
                shell.ui_dirty = true;
                return true;
            },
            .copy_requested => {
                const sel = self.rt_state.getSelectedText();
                if (sel.len > 0) {
                    _ = clipboard.writeClipboardText(sel);
                }
                return true;
            },
            .unhandled => return zui_owns_input,
        }
    }

    pub fn handleWheel(self: *ZuiBridge, x: f32, y: f32, dy: f32, shell: *state_mod.ShellState) bool {
        const scrolled = zui.runtime.hit_test.dispatchWheel(self.arena, &self.rt_state, x, y, dy);
        if (scrolled) shell.ui_dirty = true;
        return scrolled;
    }
};

var g_network_enabled: bool = false;

fn submitReplEval(shell: *state_mod.ShellState) void {
    const expr = shell.dev_console.getReplText();
    if (expr.len == 0) return;
    var eval_buf: [2048]u8 = undefined;
    const req = shell.dev_console.formatEvalRequest(&eval_buf, expr) catch |err| {
        std.debug.print("[ZAWRA-ZUI] formatEvalRequest failed: {}\n", .{err});
        return;
    };
    wpe.inspectorSendMessage(req);
}

fn ensureNetworkEnabled() void {
    if (g_network_enabled) return;
    wpe.inspectorSendMessage("{\"id\":999999,\"method\":\"Network.enable\"}");
    g_network_enabled = true;
}

pub fn dispatchAction(action: zui.types.Action, shell: *state_mod.ShellState) void {
    switch (action.kind) {
        .none => {},
        .custom => {
            if (action.payload == dev_console_mod.ACTION_REPL_SUBMIT) {
                submitReplEval(shell);
                shell.ui_dirty = true;
            } else {
                if (shell.dev_console.handleCustomAction(action.payload)) {
                    shell.ui_dirty = true;
                }
                if (action.payload == dev_console_mod.ACTION_TAB_NETWORK) {
                    ensureNetworkEnabled();
                }
            }
        },
        .nav_back => wpe.goBack(),
        .nav_forward => wpe.goForward(),
        .nav_reload => wpe.reload(),
        .nav_home => shell.navigateToUrl("zawra://start"),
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
            if (shell.find_open or shell.focus == .find_bar) shell.closeFindBar() else shell.openFindBar();
        },
        .dismiss_overlay => {
            if (shell.context_menu.open) shell.dismissContextMenu();
            shell.focus = .none;
        },
        .toggle_theme => shell.toggleDarkMode(),
        .select_suggestion => {
            const idx: usize = @intCast(action.payload);
            if (idx < shell.autocomplete_count) {
                shell.navigateToUrl(shell.autocomplete_items[idx].getUrl());
                shell.focus = .none;
                shell.clearAutocomplete();
            }
        },
        .open_shortcut => {
            const idx: usize = @intCast(action.payload);
            if (idx < shell.shortcuts.len) {
                shell.navigateToUrl(shell.shortcuts[idx].url);
            }
        },
        .open_history_item => {
            const idx: usize = @intCast(action.payload);
            if (idx < shell.history_items.items.len) {
                shell.history_open = false;
                shell.navigateToUrl(itemSlice("getUrl", "url", &shell.history_items.items[idx]));
            }
        },
        .open_bookmark_item => {
            const idx: usize = @intCast(action.payload);
            if (idx < shell.bookmarks.items.len) {
                shell.navigateToUrl(itemSlice("getUrl", "url", &shell.bookmarks.items[idx]));
            }
        },
        .add_bookmark => shell.toggleBookmark(),
        .find_next => wpe.findNext(),
        .find_prev => wpe.findPrev(),
        .prompt_allow => shell.resolveActivePrompt(true),
        .prompt_deny => shell.resolveActivePrompt(false),
        .context_menu_item => {
            const idx: usize = @intCast(action.payload);
            const items = shell.context_menu.activeItems();
            if (idx < items.len and items[idx].enabled) {
                shell.executeContextAction(items[idx].action);
            } else {
                shell.dismissContextMenu();
            }
        },
    }
}
