const std = @import("std");

var cached_renderer_debug_logs: i8 = -1;

fn rendererDebugLogsEnabled() bool {
    if (cached_renderer_debug_logs >= 0) return cached_renderer_debug_logs == 1;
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
                if (std.mem.eql(u8, t, "render") or std.mem.eql(u8, t, "shell") or std.mem.eql(u8, t, "all") or std.mem.eql(u8, t, "1")) {
                    enabled = true;
                    break;
                }
            }
        }
    }
    cached_renderer_debug_logs = if (enabled) 1 else 0;
    return enabled;
}


const zgraphics = @import("lib");
const shaders = @import("shaders");
const vertex = @import("vertex.zig");
const state_mod = @import("state.zig");
const zui_bridge_mod = @import("zui_bridge.zig");

/// Single-window global UIRenderer pointer used by the C-ABI `wpeTextureCallback`.
/// Ownership is single-instance: `setGlobalUIRenderer` guards against overwriting
/// a live instance, and `UIRenderer.deinit` clears `global_ui_renderer = null`.
pub var global_ui_renderer: ?*UIRenderer = null;

pub fn setGlobalUIRenderer(renderer: ?*UIRenderer) void {
    if (renderer) |new_renderer| {
        std.debug.assert(global_ui_renderer == null or global_ui_renderer == new_renderer);
    }
    global_ui_renderer = renderer;
}

pub fn wpeTextureCallback(tex: ?zgraphics.ZawraGraphicsTexture) callconv(.c) void {
    if (global_ui_renderer) |renderer| {
        renderer.setWpeTexture(tex);
    }
}

pub const UIRenderer = struct {
    surface: zgraphics.ZawraGraphicsHandle,
    pipeline: zgraphics.ZawraGraphicsPipeline,
    vert_module: zgraphics.ZawraGraphicsShaderModule,
    frag_module: zgraphics.ZawraGraphicsShaderModule,
    favicon_texture: zgraphics.ZawraGraphicsTexture,
    vertex_buffer: zgraphics.ZawraGraphicsBuffer,
    wpe_texture: ?zgraphics.ZawraGraphicsTexture = null,
    video_texture: ?zgraphics.ZawraGraphicsTexture = null,
    video_width: u32 = 0,
    video_height: u32 = 0,
    video_dest_x: f32 = 0,
    video_dest_y: f32 = 0,
    video_dest_w: f32 = 0,
    video_dest_h: f32 = 0,
    uploaded_favicon_gen: [16]u32 = @splat(0),

    zui_bridge: *zui_bridge_mod.ZuiBridge,
    zui_font_texture: zgraphics.ZawraGraphicsTexture,
    zui_vertices: std.ArrayList(vertex.UIVertex) = .empty,
    zui_favicon_vertices: std.ArrayList(vertex.UIVertex) = .empty,
    zui_chrome_dirty: bool = true,
    zui_has_cached_verts: bool = false,
    zui_cached_ui_vert_count: usize = 0,
    chrome_vb_dirty: bool = true,
    last_chrome_vert_count: usize = 0,
    last_total_vert_count: usize = 0,
    last_wpe_quad_valid: bool = false,
    last_wpe_vp: [4]f32 = .{ 0, 0, 0, 0 },
    last_video_quad_valid: bool = false,
    last_video_verts: [6]vertex.UIVertex = std.mem.zeroes([6]vertex.UIVertex),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, surface: zgraphics.ZawraGraphicsHandle) !UIRenderer {
        // 1. Compile shader modules
        const vert_module = zgraphics.ZG_CreateShaderModule(
            surface,
            shaders.ui_sdf_vert.ptr,
            shaders.ui_sdf_vert.len,
        ) orelse return error.ShaderModuleCreationFailed;
        errdefer zgraphics.ZG_DestroyShaderModule(surface, vert_module);

        const frag_module = zgraphics.ZG_CreateShaderModule(
            surface,
            shaders.ui_sdf_frag.ptr,
            shaders.ui_sdf_frag.len,
        ) orelse return error.ShaderModuleCreationFailed;
        errdefer zgraphics.ZG_DestroyShaderModule(surface, frag_module);

        // 2. Vertex layout bindings & attributes (Stride: 80 bytes, 7 attributes)
        const bindings = [_]zgraphics.ZawraGraphicsVertexBinding{
            .{ .binding = 0, .stride = @sizeOf(vertex.UIVertex), .input_rate = 0 },
        };
        const r32g32_sfloat: u32 = 103; // VK_FORMAT_R32G32_SFLOAT
        const r32g32b32a32_sfloat: u32 = 109; // VK_FORMAT_R32G32B32A32_SFLOAT

        const attributes = [_]zgraphics.ZawraGraphicsVertexAttribute{
            .{ .location = 0, .binding = 0, .format = r32g32_sfloat, .offset = @offsetOf(vertex.UIVertex, "position") },
            .{ .location = 1, .binding = 0, .format = r32g32_sfloat, .offset = @offsetOf(vertex.UIVertex, "tex_coord") },
            .{ .location = 2, .binding = 0, .format = r32g32_sfloat, .offset = @offsetOf(vertex.UIVertex, "local_pos") },
            .{ .location = 3, .binding = 0, .format = r32g32_sfloat, .offset = @offsetOf(vertex.UIVertex, "half_size") },
            .{ .location = 4, .binding = 0, .format = r32g32b32a32_sfloat, .offset = @offsetOf(vertex.UIVertex, "color") },
            .{ .location = 5, .binding = 0, .format = r32g32b32a32_sfloat, .offset = @offsetOf(vertex.UIVertex, "border_color") },
            .{ .location = 6, .binding = 0, .format = r32g32b32a32_sfloat, .offset = @offsetOf(vertex.UIVertex, "params") },
        };

        // 3. Pipeline blend description for premultiplied alpha blending
        const pipeline_desc = zgraphics.PipelineDesc{
            .vertex_shader = shaders.ui_sdf_vert.ptr,
            .vertex_shader_len = shaders.ui_sdf_vert.len,
            .pixel_shader = shaders.ui_sdf_frag.ptr,
            .pixel_shader_len = shaders.ui_sdf_frag.len,
            .blend_enable = 1,
            .src_color_blend_factor = 6, // VK_BLEND_FACTOR_SRC_ALPHA
            .dst_color_blend_factor = 7, // VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA
            .color_blend_op = 0, // VK_BLEND_OP_ADD
            .src_alpha_blend_factor = 1, // VK_BLEND_FACTOR_ONE
            .dst_alpha_blend_factor = 7, // VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA
            .alpha_blend_op = 0, // VK_BLEND_OP_ADD
        };

        const pipeline = zgraphics.ZG_CreatePipelineWithLayoutDesc(
            surface,
            vert_module,
            frag_module,
            &bindings,
            bindings.len,
            &attributes,
            attributes.len,
            &pipeline_desc,
        ) orelse return error.PipelineCreationFailed;
        errdefer zgraphics.ZG_DestroyPipeline(surface, pipeline);

        // 4. Create 128x128 (4x4 slots of 32x32) favicon atlas texture
        const fav_tex_desc = zgraphics.ZawraGraphicsTextureDesc{
            .format = .R8G8B8A8_Unorm,
            .width = 128,
            .height = 128,
            .external_handle = null,
        };
        const favicon_texture = zgraphics.ZG_CreateTexture(surface, &fav_tex_desc) orelse return error.TextureCreationFailed;
        errdefer zgraphics.ZG_DestroyTexture(surface, favicon_texture);

        var zero_fav_atlas: [128 * 128 * 4]u8 = @splat(0);
        _ = zgraphics.ZG_UploadTexture(surface, favicon_texture, &zero_fav_atlas, zero_fav_atlas.len);
        _ = zgraphics.ZG_SetTextureParams(surface, favicon_texture, 1, 1, 1, 1); // LINEAR, CLAMP_TO_EDGE

        // 5. Create vertex buffer (supports up to 16384 vertices = ~2730 quads)
        const vb_size: usize = vertex.MAX_VERTICES * @sizeOf(vertex.UIVertex);
        const vertex_buffer = zgraphics.ZG_CreateBuffer(surface, vb_size, .Vertex) orelse return error.BufferCreationFailed;
        errdefer zgraphics.ZG_DestroyBuffer(surface, vertex_buffer);

        // Register texture setter callback with zgraphics
        zgraphics.ZG_RegisterWpeTextureSetter(&wpeTextureCallback);

        // 6. Initialize ZUI runtime bridge and glyph atlas texture (unconditional default UI)
        const zui_bridge = try zui_bridge_mod.ZuiBridge.init(allocator);
        errdefer zui_bridge.deinit();

        const zui_atlas_w = zui_bridge_mod.ATLAS_WIDTH;
        const zui_atlas_h = zui_bridge_mod.ATLAS_HEIGHT;
        const use_r8_unorm = comptime @hasField(zgraphics.ZawraGraphicsTextureFormat, "R8_Unorm");
        const zui_tex_format: zgraphics.ZawraGraphicsTextureFormat = if (use_r8_unorm) .R8_Unorm else .R8G8B8A8_Unorm;
        const zui_tex_desc = zgraphics.ZawraGraphicsTextureDesc{
            .format = zui_tex_format,
            .width = zui_atlas_w,
            .height = zui_atlas_h,
            .external_handle = null,
        };
        const zui_font_texture = zgraphics.ZG_CreateTexture(surface, &zui_tex_desc) orelse return error.TextureCreationFailed;
        errdefer zgraphics.ZG_DestroyTexture(surface, zui_font_texture);

        const bytes_per_px: usize = if (use_r8_unorm) 1 else 4;
        const zero_buf = try allocator.alloc(u8, @as(usize, zui_atlas_w) * @as(usize, zui_atlas_h) * bytes_per_px);
        defer allocator.free(zero_buf);
        @memset(zero_buf, 0);
        _ = zgraphics.ZG_UploadTexture(surface, zui_font_texture, zero_buf.ptr, zero_buf.len);
        _ = zgraphics.ZG_SetTextureParams(surface, zui_font_texture, 1, 1, 1, 1); // LINEAR, CLAMP_TO_EDGE

        if (rendererDebugLogsEnabled()) std.debug.print("[ZAWRA-ZUI] initialized (r8_unorm={})\n", .{use_r8_unorm});

        return UIRenderer{
            .surface = surface,
            .pipeline = pipeline,
            .vert_module = vert_module,
            .frag_module = frag_module,
            .favicon_texture = favicon_texture,
            .vertex_buffer = vertex_buffer,
            .zui_bridge = zui_bridge,
            .zui_font_texture = zui_font_texture,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *UIRenderer) void {
        zgraphics.ZG_RegisterWpeTextureSetter(null);
        if (global_ui_renderer == self) {
            global_ui_renderer = null;
        }
        zgraphics.ZG_DestroyTexture(self.surface, self.zui_font_texture);
        self.zui_favicon_vertices.deinit(self.allocator);
        self.zui_vertices.deinit(self.allocator);
        self.zui_bridge.deinit();
        zgraphics.ZG_DestroyBuffer(self.surface, self.vertex_buffer);
        zgraphics.ZG_DestroyTexture(self.surface, self.favicon_texture);
        zgraphics.ZG_DestroyPipeline(self.surface, self.pipeline);
        zgraphics.ZG_DestroyShaderModule(self.surface, self.vert_module);
        zgraphics.ZG_DestroyShaderModule(self.surface, self.frag_module);
    }

    pub fn markChromeDirty(self: *UIRenderer) void {
        self.chrome_vb_dirty = true;
    }

    pub fn markZuiChromeDirty(self: *UIRenderer) void {
        self.zui_chrome_dirty = true;
        self.chrome_vb_dirty = true;
    }

    pub fn setWpeTexture(self: *UIRenderer, texture: ?zgraphics.ZawraGraphicsTexture) void {
        if (self.wpe_texture != texture) {
            self.wpe_texture = texture;
            self.chrome_vb_dirty = true;
        }
    }

    pub fn setVideoOverlay(
        self: *UIRenderer,
        texture: ?zgraphics.ZawraGraphicsTexture,
        width: u32,
        height: u32,
        dest_x: f32,
        dest_y: f32,
        dest_w: f32,
        dest_h: f32,
    ) void {
        self.video_texture = texture;
        self.video_width = width;
        self.video_height = height;
        self.video_dest_x = dest_x;
        self.video_dest_y = dest_y;
        self.video_dest_w = dest_w;
        self.video_dest_h = dest_h;
    }

    pub fn bindWpeDMABuf(self: *UIRenderer, fd: i32, width: u32, height: u32) bool {
        return zgraphics.ZG_BindWpeDMABuf(self.surface, fd, width, height);
    }

    pub fn render(self: *UIRenderer, state: *const state_mod.ShellState) void {
        self.syncFavicons(state);
        self.renderZui(self.zui_bridge, state);
    }

    fn renderZui(self: *UIRenderer, zb: *zui_bridge_mod.ZuiBridge, state: *const state_mod.ShellState) void {
        if (!self.zui_chrome_dirty and self.zui_has_cached_verts) {
            if (self.zui_cached_ui_vert_count <= self.zui_vertices.items.len) {
                self.zui_vertices.items.len = self.zui_cached_ui_vert_count;
            }
            self.submitFrame(state);
            return;
        }

        self.zui_vertices.clearRetainingCapacity();
        self.zui_favicon_vertices.clearRetainingCapacity();

        // Emit the 6 vertices at index 0 for the WPE viewport textured quad.
        const vp = state.layout.viewport_rect;
        const vx0 = vp.x;
        const vy0 = vp.y;
        const vx1 = vp.x + vp.w;
        const vy1 = vp.y + vp.h;
        const vhw = vp.w * 0.5;
        const vhh = vp.h * 0.5;
        const wcol = [4]f32{ 1.0, 1.0, 1.0, 1.0 };
        const zcol = [4]f32{ 0.0, 0.0, 0.0, 0.0 };
        const wparams = [4]f32{ 0.0, 0.0, 2.0, 0.0 };
        const wpe_verts = [_]vertex.UIVertex{
            .{ .position = .{ vx0, vy0 }, .tex_coord = .{ 0.0, 0.0 }, .local_pos = .{ -vhw, -vhh }, .half_size = .{ vhw, vhh }, .color = wcol, .border_color = zcol, .params = wparams },
            .{ .position = .{ vx1, vy0 }, .tex_coord = .{ 1.0, 0.0 }, .local_pos = .{ vhw, -vhh }, .half_size = .{ vhw, vhh }, .color = wcol, .border_color = zcol, .params = wparams },
            .{ .position = .{ vx1, vy1 }, .tex_coord = .{ 1.0, 1.0 }, .local_pos = .{ vhw, vhh }, .half_size = .{ vhw, vhh }, .color = wcol, .border_color = zcol, .params = wparams },
            .{ .position = .{ vx0, vy0 }, .tex_coord = .{ 0.0, 0.0 }, .local_pos = .{ -vhw, -vhh }, .half_size = .{ vhw, vhh }, .color = wcol, .border_color = zcol, .params = wparams },
            .{ .position = .{ vx1, vy1 }, .tex_coord = .{ 1.0, 1.0 }, .local_pos = .{ vhw, vhh }, .half_size = .{ vhw, vhh }, .color = wcol, .border_color = zcol, .params = wparams },
            .{ .position = .{ vx0, vy1 }, .tex_coord = .{ 0.0, 1.0 }, .local_pos = .{ -vhw, vhh }, .half_size = .{ vhw, vhh }, .color = wcol, .border_color = zcol, .params = wparams },
        };
        self.zui_vertices.appendSlice(self.allocator, &wpe_verts) catch |err| {
            std.debug.print("[ZAWRA-ZUI] failed appending WPE quad verts: {}\n", .{err});
            return;
        };

        const quads = zb.buildAndEmit(state, 1.0) catch |err| {
            std.debug.print("[ZAWRA-ZUI] buildAndEmit failed: {}; skipping frame\n", .{err});
            self.zui_has_cached_verts = false;
            self.zui_cached_ui_vert_count = 0;
            return;
        };

        if (zb.takeDirtyAtlasRows()) |rows| {
            if (comptime @hasField(zgraphics.ZawraGraphicsTextureFormat, "R8_Unorm")) {
                _ = zgraphics.ZG_UploadTextureRegion(
                    self.surface,
                    self.zui_font_texture,
                    0,
                    rows.y,
                    zui_bridge_mod.ATLAS_WIDTH,
                    rows.h,
                    rows.r8_pixels.ptr,
                    rows.r8_pixels.len,
                    zui_bridge_mod.ATLAS_WIDTH,
                    0,
                    0,
                );
            } else {
                if (zb.expandDirtyRowsToRGBA(rows.r8_pixels) catch null) |rgba| {
                    _ = zgraphics.ZG_UploadTextureRegion(
                        self.surface,
                        self.zui_font_texture,
                        0,
                        rows.y,
                        zui_bridge_mod.ATLAS_WIDTH,
                        rows.h,
                        rgba.ptr,
                        rgba.len,
                        zui_bridge_mod.ATLAS_WIDTH * 4,
                        0,
                        0,
                    );
                }
            }
        }

        zui_bridge_mod.ZuiBridge.appendQuadsAsVertices(
            quads,
            state,
            &self.zui_vertices,
            &self.zui_favicon_vertices,
            self.allocator,
        ) catch |err| {
            std.debug.print("[ZAWRA-ZUI] appendQuadsAsVertices failed: {}\n", .{err});
            return;
        };

        self.zui_cached_ui_vert_count = self.zui_vertices.items.len;
        self.zui_has_cached_verts = true;
        self.zui_chrome_dirty = false;
        self.chrome_vb_dirty = true;

        self.submitFrame(state);
    }

    fn syncFavicons(self: *UIRenderer, state: *const state_mod.ShellState) void {
        for (state.tabs.items, 0..) |tab, i| {
            if (i >= 16) break;
            if (tab.has_favicon and tab.favicon_gen != 0 and self.uploaded_favicon_gen[i] != tab.favicon_gen) {
                const slot_x: i32 = @intCast((i % 4) * 32);
                const slot_y: u32 = @intCast((i / 4) * 32);
                if (zgraphics.ZG_UploadTextureRegion(
                    self.surface,
                    self.favicon_texture,
                    slot_x,
                    slot_y,
                    32,
                    32,
                    &tab.favicon_rgba,
                    tab.favicon_rgba.len,
                    32 * 4,
                    0,
                    0,
                )) {
                    self.uploaded_favicon_gen[i] = tab.favicon_gen;
                }
            }
        }
    }

    fn submitFrame(self: *UIRenderer, state: *const state_mod.ShellState) void {
        var active_tex = self.wpe_texture;
        if (active_tex != null and active_tex == self.zui_font_texture) {
            std.debug.print("[ZAWRA-RENDERER] ERROR: rejecting wpe_texture matching zui_font_texture ({*})\n", .{active_tex});
            active_tex = null;
        }
        const active_tab = state.getActiveTabConst();
        const active_url = if (active_tab) |tab| tab.getUrl() else "";
        const is_internal = state_mod.isInternalPage(active_url);
        const show_wpe_quad = (active_tex != null and !is_internal and !state.history_open and !state.web_process_crashed);
        var wpe_vertex_count: u32 = 0;
        var wpe_vp: [4]f32 = .{ 0, 0, 0, 0 };

        const active_verts = &self.zui_vertices;
        const active_fav_verts = &self.zui_favicon_vertices;

        if (show_wpe_quad and active_verts.items.len >= 6) {
            const vp = state.layout.viewport_rect;
            wpe_vp = .{ vp.x, vp.y, vp.w, vp.h };
            const half_w = vp.w * 0.5;
            const half_h = vp.h * 0.5;
            const x0 = vp.x;
            const y0 = vp.y;
            const x1 = vp.x + vp.w;
            const y1 = vp.y + vp.h;
            const params = [4]f32{ 0.0, 0.0, 2.0, 0.0 }; // mode = 2 (textured quad)
            const tint = [4]f32{ 1.0, 1.0, 1.0, 1.0 };
            const bcol = [4]f32{ 0.0, 0.0, 0.0, 0.0 };
            const wpe_verts = [_]vertex.UIVertex{
                .{ .position = .{ x0, y0 }, .tex_coord = .{ 0.0, 0.0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
                .{ .position = .{ x1, y0 }, .tex_coord = .{ 1.0, 0.0 }, .local_pos = .{ half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
                .{ .position = .{ x1, y1 }, .tex_coord = .{ 1.0, 1.0 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
                .{ .position = .{ x0, y0 }, .tex_coord = .{ 0.0, 0.0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
                .{ .position = .{ x1, y1 }, .tex_coord = .{ 1.0, 1.0 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
                .{ .position = .{ x0, y1 }, .tex_coord = .{ 0.0, 1.0 }, .local_pos = .{ -half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            };
            @memcpy(active_verts.items[0..6], &wpe_verts);
            wpe_vertex_count = 6;
        }

        const max_verts = vertex.MAX_VERTICES;
        const ui_vertex_count_usize: usize = @min(active_verts.items.len, max_verts);
        const remaining_verts: usize = max_verts - ui_vertex_count_usize;
        const fav_vertex_count_usize: usize = @min(active_fav_verts.items.len, remaining_verts);
        var appended_fav: usize = fav_vertex_count_usize;
        if (fav_vertex_count_usize > 0) {
            active_verts.appendSlice(self.allocator, active_fav_verts.items[0..fav_vertex_count_usize]) catch |err| {
                std.debug.print("[ZAWRA-RENDERER] favicon vertex append failed ({d} verts): {}\n", .{ fav_vertex_count_usize, err });
                appended_fav = 0;
            };
        }
        const has_empty_video_rect = (self.video_texture != null and self.video_width > 0 and self.video_height > 0 and (self.video_dest_w <= 0 or self.video_dest_h <= 0) and !is_internal and !state.history_open and !state.web_process_crashed);
        {
            const S = struct {
                var logged_empty_rect: bool = false;
            };
            if (has_empty_video_rect and !S.logged_empty_rect) {
                S.logged_empty_rect = true;
                std.debug.print("[ZAWRA-RENDERER] WARN: skipping video overlay draw due to empty dest rect ({d:.1},{d:.1} {d:.1}x{d:.1}) for {d}x{d} texture\n", .{ self.video_dest_x, self.video_dest_y, self.video_dest_w, self.video_dest_h, self.video_width, self.video_height });
            } else if (!has_empty_video_rect and self.video_dest_w > 0 and self.video_dest_h > 0) {
                S.logged_empty_rect = false;
            }
        }
        const show_video_quad = (self.video_texture != null and self.video_width > 0 and self.video_height > 0 and self.video_dest_w > 0 and self.video_dest_h > 0 and !is_internal and !state.history_open and !state.web_process_crashed);
        var video_vertex_offset: u32 = 0;
        var video_vertex_count: u32 = 0;
        var current_video_verts: [6]vertex.UIVertex = std.mem.zeroes([6]vertex.UIVertex);
        if (show_video_quad and state.layout.viewport_rect.w > 0 and state.layout.viewport_rect.h > 0 and active_verts.items.len + 6 <= max_verts) {
            const vp = state.layout.viewport_rect;
            const vw: f32 = @floatFromInt(self.video_width);
            const vh: f32 = @floatFromInt(self.video_height);
            const box_x = vp.x + self.video_dest_x;
            const box_y = vp.y + self.video_dest_y;
            const scale = @min(self.video_dest_w / vw, self.video_dest_h / vh);
            const dst_w = vw * scale;
            const dst_h = vh * scale;
            const qx0 = box_x + (self.video_dest_w - dst_w) * 0.5;
            const qy0 = box_y + (self.video_dest_h - dst_h) * 0.5;
            const qx1 = qx0 + dst_w;
            const qy1 = qy0 + dst_h;
            const vp_x1 = vp.x + vp.w;
            const vp_y1 = vp.y + vp.h;
            const cx0 = @max(qx0, vp.x);
            const cy0 = @max(qy0, vp.y);
            const cx1 = @min(qx1, vp_x1);
            const cy1 = @min(qy1, vp_y1);
            if (cx1 > cx0 and cy1 > cy0 and dst_w > 0 and dst_h > 0) {
                const uv_x0 = (cx0 - qx0) / dst_w;
                const uv_y0 = (cy0 - qy0) / dst_h;
                const uv_x1 = (cx1 - qx0) / dst_w;
                const uv_y1 = (cy1 - qy0) / dst_h;
                const chalf_w = (cx1 - cx0) * 0.5;
                const chalf_h = (cy1 - cy0) * 0.5;
                const vparams = [4]f32{ 0.0, 0.0, 2.0, 0.0 }; // mode = 2 (textured quad)
                const vtint = [4]f32{ 1.0, 1.0, 1.0, 1.0 };
                const vbcol = [4]f32{ 0.0, 0.0, 0.0, 0.0 };
                current_video_verts = [_]vertex.UIVertex{
                    .{ .position = .{ cx0, cy0 }, .tex_coord = .{ uv_x0, uv_y0 }, .local_pos = .{ -chalf_w, -chalf_h }, .half_size = .{ chalf_w, chalf_h }, .color = vtint, .border_color = vbcol, .params = vparams },
                    .{ .position = .{ cx1, cy0 }, .tex_coord = .{ uv_x1, uv_y0 }, .local_pos = .{ chalf_w, -chalf_h }, .half_size = .{ chalf_w, chalf_h }, .color = vtint, .border_color = vbcol, .params = vparams },
                    .{ .position = .{ cx1, cy1 }, .tex_coord = .{ uv_x1, uv_y1 }, .local_pos = .{ chalf_w, chalf_h }, .half_size = .{ chalf_w, chalf_h }, .color = vtint, .border_color = vbcol, .params = vparams },
                    .{ .position = .{ cx0, cy0 }, .tex_coord = .{ uv_x0, uv_y0 }, .local_pos = .{ -chalf_w, -chalf_h }, .half_size = .{ chalf_w, chalf_h }, .color = vtint, .border_color = vbcol, .params = vparams },
                    .{ .position = .{ cx1, cy1 }, .tex_coord = .{ uv_x1, uv_y1 }, .local_pos = .{ chalf_w, chalf_h }, .half_size = .{ chalf_w, chalf_h }, .color = vtint, .border_color = vbcol, .params = vparams },
                    .{ .position = .{ cx0, cy1 }, .tex_coord = .{ uv_x0, uv_y1 }, .local_pos = .{ -chalf_w, chalf_h }, .half_size = .{ chalf_w, chalf_h }, .color = vtint, .border_color = vbcol, .params = vparams },
                };
                video_vertex_offset = @intCast(active_verts.items.len);
                if (active_verts.appendSlice(self.allocator, &current_video_verts)) |_| {
                    video_vertex_count = 6;
                } else |err| {
                    std.debug.print("[ZAWRA-RENDERER] video overlay vertex append failed: {}\n", .{err});
                    video_vertex_offset = 0;
                }
            }
        }

        const total_vertices: usize = @min(active_verts.items.len, max_verts);
        if (total_vertices == 0) return;

        // `ZG_UploadBuffer` writes from byte 0 with no offset parameter, and the single
        // `self.vertex_buffer` holds:
        //   [0..6)                                  WPE page quad (`wpe_verts`)
        //   [6..ui_vertex_count_usize)              static ZUI chrome vertices
        //   [ui_vertex_count_usize..+appended_fav)  favicon atlas quads
        //   [video_vertex_offset..+video_count)     dynamic video overlay quad
        // Only skip uploading when chrome is clean AND every count and dynamic quad matches.
        const chrome_vert_count: usize = ui_vertex_count_usize + appended_fav;
        const wpe_valid: bool = wpe_vertex_count > 0;
        const video_valid: bool = video_vertex_count > 0;
        const wpe_quad_changed: bool = (wpe_valid != self.last_wpe_quad_valid) or
            (wpe_valid and !std.mem.eql(u8, std.mem.asBytes(&wpe_vp), std.mem.asBytes(&self.last_wpe_vp)));
        const video_quad_changed: bool = (video_valid != self.last_video_quad_valid) or
            (video_valid and !std.mem.eql(u8, std.mem.asBytes(&current_video_verts), std.mem.asBytes(&self.last_video_verts)));
        const need_vb_upload: bool = self.chrome_vb_dirty or
            chrome_vert_count != self.last_chrome_vert_count or
            total_vertices != self.last_total_vert_count or
            wpe_quad_changed or
            video_quad_changed;

        if (need_vb_upload) {
            const upload_bytes: usize = total_vertices * @sizeOf(vertex.UIVertex);
            if (!zgraphics.ZG_UploadBuffer(
                self.surface,
                self.vertex_buffer,
                active_verts.items.ptr,
                upload_bytes,
            )) {
                std.debug.print("[ZAWRA-RENDERER] ZG_UploadBuffer failed ({d} bytes, {d} verts); skipping frame\n", .{ upload_bytes, total_vertices });
                return;
            }
            self.chrome_vb_dirty = false;
            self.last_chrome_vert_count = chrome_vert_count;
            self.last_total_vert_count = total_vertices;
            self.last_wpe_quad_valid = wpe_valid;
            if (wpe_valid) self.last_wpe_vp = wpe_vp;
            self.last_video_quad_valid = video_valid;
            if (video_valid) self.last_video_verts = current_video_verts;
        }

        const cmd = zgraphics.ZG_BeginCommandBuffer(self.surface) orelse {
            std.debug.print("[ZAWRA-RENDERER] ZG_BeginCommandBuffer returned null; skipping frame\n", .{});
            return;
        };

        zgraphics.ZG_CmdClearColor(
            cmd,
            state_mod.Color.bg_dark[0],
            state_mod.Color.bg_dark[1],
            state_mod.Color.bg_dark[2],
            1.0,
        );
        zgraphics.ZG_CmdBindPipeline(cmd, self.pipeline);
        zgraphics.ZG_BeginLayer(
            cmd,
            0,
            @floatFromInt(state.window_width),
            @floatFromInt(state.window_height),
            0.0,
            0.0,
            1.0,
        );

        const buf_ptrs = [_]zgraphics.ZawraGraphicsBuffer{self.vertex_buffer};
        const offsets = [_]u64{0};
        zgraphics.ZG_CmdBindVertexBuffers(cmd, 0, &buf_ptrs, &offsets, 1);

        const ui_draw_count: u32 = @intCast(ui_vertex_count_usize);
        const fav_draw_count: u32 = @intCast(appended_fav);

        const ui_font_tex = self.zui_font_texture;

        if (wpe_vertex_count > 0 and active_tex != null) {
            // Pass 3: draw video quad FIRST (underlay), then alpha-blend the WPE page texture
            // ON TOP so HTML/CSS hover controls, scrubber, subtitles, popups, and rounded corners
            // appear over the zero-copy video through its hole-punched (alpha = 0) region.
            if (video_vertex_count > 0) {
                const S = struct {
                    var logged: bool = false;
                };
                if (!S.logged) {
                    S.logged = true;
                    if (rendererDebugLogsEnabled()) std.debug.print("[ZAWRA-RENDERER] FIRST video underlay draw: {d}x{d} tex={*} wpe_verts={d} video_off={d} video_cnt={d}\n", .{ self.video_width, self.video_height, self.video_texture, wpe_vertex_count, video_vertex_offset, video_vertex_count });
                }
                zgraphics.ZG_BindTexture(cmd, self.video_texture.?, 0);
                zgraphics.ZG_CmdDraw(cmd, video_vertex_count, 1, video_vertex_offset, 0);
            }

            zgraphics.ZG_BindTexture(cmd, active_tex.?, 0);
            zgraphics.ZG_CmdDraw(cmd, wpe_vertex_count, 1, 0, 0);

            const ui_pass_count: u32 = ui_draw_count - wpe_vertex_count;
            if (ui_pass_count > 0) {
                zgraphics.ZG_BindTexture(cmd, ui_font_tex, 0);
                zgraphics.ZG_CmdDraw(cmd, ui_pass_count, 1, wpe_vertex_count, 0);
            }
        } else {
            if (video_vertex_count > 0) {
                const S = struct {
                    var logged: bool = false;
                };
                if (!S.logged) {
                    S.logged = true;
                    if (rendererDebugLogsEnabled()) std.debug.print("[ZAWRA-RENDERER] FIRST video underlay draw: {d}x{d} tex={*} wpe_verts={d} video_off={d} video_cnt={d}\n", .{ self.video_width, self.video_height, self.video_texture, wpe_vertex_count, video_vertex_offset, video_vertex_count });
                }
                zgraphics.ZG_BindTexture(cmd, self.video_texture.?, 0);
                zgraphics.ZG_CmdDraw(cmd, video_vertex_count, 1, video_vertex_offset, 0);
            }
            // Indices [0..6) are permanently reserved for the WPE web-page quad; never
            // draw them with ui_font_tex when show_wpe_quad is false (otherwise a stale
            // wpe_verts quad renders the raw font/icon atlas across the viewport).
            const ui_pass_start: u32 = if (ui_draw_count > 6) 6 else 0;
            const ui_pass_count: u32 = ui_draw_count - ui_pass_start;
            if (ui_pass_count > 0) {
                zgraphics.ZG_BindTexture(cmd, ui_font_tex, 0);
                zgraphics.ZG_CmdDraw(cmd, ui_pass_count, 1, ui_pass_start, 0);
            }
        }

        if (fav_draw_count > 0) {
            zgraphics.ZG_BindTexture(cmd, self.favicon_texture, 0);
            zgraphics.ZG_CmdDraw(cmd, fav_draw_count, 1, ui_draw_count, 0);
        }

        zgraphics.ZG_SubmitCommandBuffer(self.surface, cmd);
        zgraphics.ZG_SwapBuffers(self.surface);
    }
};
