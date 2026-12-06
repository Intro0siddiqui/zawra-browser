const std = @import("std");
const zgraphics = @import("lib");
const shaders = @import("shaders");
const font = @import("font.zig");
const state_mod = @import("state.zig");
const widgets = @import("renderer/widgets.zig");
const pages = @import("renderer/pages.zig");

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
    font_texture: zgraphics.ZawraGraphicsTexture,
    favicon_texture: zgraphics.ZawraGraphicsTexture,
    vertex_buffer: zgraphics.ZawraGraphicsBuffer,
    wpe_texture: ?zgraphics.ZawraGraphicsTexture = null,
    uploaded_favicon_gen: [16]u32 = [_]u32{0} ** 16,

    vertices: std.ArrayList(font.UIVertex) = .empty,
    favicon_vertices: std.ArrayList(font.UIVertex) = .empty,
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
            .{ .binding = 0, .stride = @sizeOf(font.UIVertex), .input_rate = 0 },
        };
        const r32g32_sfloat: u32 = 101; // VK_FORMAT_R32G32_SFLOAT
        const r32g32b32a32_sfloat: u32 = 107; // VK_FORMAT_R32G32B32A32_SFLOAT

        const attributes = [_]zgraphics.ZawraGraphicsVertexAttribute{
            .{ .location = 0, .binding = 0, .format = r32g32_sfloat, .offset = @offsetOf(font.UIVertex, "position") },
            .{ .location = 1, .binding = 0, .format = r32g32_sfloat, .offset = @offsetOf(font.UIVertex, "tex_coord") },
            .{ .location = 2, .binding = 0, .format = r32g32_sfloat, .offset = @offsetOf(font.UIVertex, "local_pos") },
            .{ .location = 3, .binding = 0, .format = r32g32_sfloat, .offset = @offsetOf(font.UIVertex, "half_size") },
            .{ .location = 4, .binding = 0, .format = r32g32b32a32_sfloat, .offset = @offsetOf(font.UIVertex, "color") },
            .{ .location = 5, .binding = 0, .format = r32g32b32a32_sfloat, .offset = @offsetOf(font.UIVertex, "border_color") },
            .{ .location = 6, .binding = 0, .format = r32g32b32a32_sfloat, .offset = @offsetOf(font.UIVertex, "params") },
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

        // 4. Create and upload font atlas texture
        const tex_desc = zgraphics.ZawraGraphicsTextureDesc{
            .format = .R8G8B8A8_Unorm,
            .width = font.ATLAS_WIDTH,
            .height = font.ATLAS_HEIGHT,
            .external_handle = null,
        };
        const font_texture = zgraphics.ZG_CreateTexture(surface, &tex_desc) orelse return error.TextureCreationFailed;
        errdefer zgraphics.ZG_DestroyTexture(surface, font_texture);

        const atlas_pixels = font.getAtlasRGBA();
        _ = zgraphics.ZG_UploadTexture(surface, font_texture, atlas_pixels.ptr, atlas_pixels.len);
        _ = zgraphics.ZG_SetTextureParams(surface, font_texture, 0, 0, 0, 0); // Linear/Repeat

        // 4b. Create 128x128 (4x4 slots of 32x32) favicon atlas texture
        const fav_tex_desc = zgraphics.ZawraGraphicsTextureDesc{
            .format = .R8G8B8A8_Unorm,
            .width = 128,
            .height = 128,
            .external_handle = null,
        };
        const favicon_texture = zgraphics.ZG_CreateTexture(surface, &fav_tex_desc) orelse return error.TextureCreationFailed;
        errdefer zgraphics.ZG_DestroyTexture(surface, favicon_texture);

        var zero_fav_atlas = [_]u8{0} ** (128 * 128 * 4);
        _ = zgraphics.ZG_UploadTexture(surface, favicon_texture, &zero_fav_atlas, zero_fav_atlas.len);
        _ = zgraphics.ZG_SetTextureParams(surface, favicon_texture, 1, 1, 1, 1); // LINEAR, CLAMP_TO_EDGE

        // 5. Create vertex buffer (supports up to 16384 vertices = ~2730 quads)
        const vb_size: usize = 16384 * @sizeOf(font.UIVertex);
        const vertex_buffer = zgraphics.ZG_CreateBuffer(surface, vb_size, .Vertex) orelse return error.BufferCreationFailed;

        // Register texture setter callback with zgraphics
        zgraphics.ZG_RegisterWpeTextureSetter(&wpeTextureCallback);

        return UIRenderer{
            .surface = surface,
            .pipeline = pipeline,
            .vert_module = vert_module,
            .frag_module = frag_module,
            .font_texture = font_texture,
            .favicon_texture = favicon_texture,
            .vertex_buffer = vertex_buffer,
            .vertices = .empty,
            .favicon_vertices = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *UIRenderer) void {
        zgraphics.ZG_RegisterWpeTextureSetter(null);
        if (global_ui_renderer == self) {
            global_ui_renderer = null;
        }
        self.favicon_vertices.deinit(self.allocator);
        self.vertices.deinit(self.allocator);
        zgraphics.ZG_DestroyBuffer(self.surface, self.vertex_buffer);
        zgraphics.ZG_DestroyTexture(self.surface, self.favicon_texture);
        zgraphics.ZG_DestroyTexture(self.surface, self.font_texture);
        zgraphics.ZG_DestroyPipeline(self.surface, self.pipeline);
        zgraphics.ZG_DestroyShaderModule(self.surface, self.vert_module);
        zgraphics.ZG_DestroyShaderModule(self.surface, self.frag_module);
    }

    pub fn setWpeTexture(self: *UIRenderer, texture: ?zgraphics.ZawraGraphicsTexture) void {
        self.wpe_texture = texture;
    }

    pub fn bindWpeDMABuf(self: *UIRenderer, fd: i32, width: u32, height: u32) bool {
        return zgraphics.ZG_BindWpeDMABuf(self.surface, fd, width, height);
    }

    fn appendQuad(
        self: *UIRenderer,
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        half_w: f32,
        half_h: f32,
        dummy_uv: [2]f32,
        fill_color: [4]f32,
        border_color: [4]f32,
        params: [4]f32,
    ) void {
        const verts = [_]font.UIVertex{
            .{ .position = .{ x0, y0 }, .tex_coord = dummy_uv, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = fill_color, .border_color = border_color, .params = params },
            .{ .position = .{ x1, y0 }, .tex_coord = dummy_uv, .local_pos = .{ half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = fill_color, .border_color = border_color, .params = params },
            .{ .position = .{ x1, y1 }, .tex_coord = dummy_uv, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = fill_color, .border_color = border_color, .params = params },
            .{ .position = .{ x0, y0 }, .tex_coord = dummy_uv, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = fill_color, .border_color = border_color, .params = params },
            .{ .position = .{ x1, y1 }, .tex_coord = dummy_uv, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = fill_color, .border_color = border_color, .params = params },
            .{ .position = .{ x0, y1 }, .tex_coord = dummy_uv, .local_pos = .{ -half_w, half_h }, .half_size = .{ half_w, half_h }, .color = fill_color, .border_color = border_color, .params = params },
        };
        self.vertices.appendSlice(self.allocator, &verts) catch return;
    }

    pub fn drawRoundedRect(
        self: *UIRenderer,
        rect: state_mod.Rect,
        radius: f32,
        fill_color: [4]f32,
        border_width: f32,
        border_color: [4]f32,
    ) void {
        const params = [4]f32{ radius, border_width, 0.0, 0.0 }; // mode = 0 (SDF shape)
        self.appendQuad(rect.x, rect.y, rect.x + rect.w, rect.y + rect.h, rect.w * 0.5, rect.h * 0.5, .{ 0.0, 0.0 }, fill_color, border_color, params);
    }

    pub fn drawGlassCard(
        self: *UIRenderer,
        rect: state_mod.Rect,
        radius: f32,
        fill_color: [4]f32,
        border_width: f32,
        border_color: [4]f32,
    ) void {
        const params = [4]f32{ radius, border_width, 4.0, 0.0 }; // mode = 4 (Neumorphic Glass)
        self.appendQuad(rect.x, rect.y, rect.x + rect.w, rect.y + rect.h, rect.w * 0.5, rect.h * 0.5, .{ 0.0, 0.0 }, fill_color, border_color, params);
    }

    pub fn drawHalo(
        self: *UIRenderer,
        rect: state_mod.Rect,
        radius: f32,
        glow_color: [4]f32,
        spread: f32,
    ) void {
        const params = [4]f32{ radius, 0.0, 3.0, spread }; // mode = 3 (Halo glow)
        const fill_col = widgets.withAlpha(glow_color, 0.0);
        self.appendQuad(
            rect.x - spread,
            rect.y - spread,
            rect.x + rect.w + spread,
            rect.y + rect.h + spread,
            rect.w * 0.5 + spread,
            rect.h * 0.5 + spread,
            .{ 0.0, 0.0 },
            fill_col,
            glow_color,
            params,
        );
    }

    pub fn drawRadialGlow(
        self: *UIRenderer,
        rect: state_mod.Rect,
        radius: f32,
        glow_color: [4]f32,
        spread: f32,
    ) void {
        const params = [4]f32{ radius, 0.0, 3.0, spread }; // mode = 3 (Halo glow)
        const fill_col = widgets.withAlpha(glow_color, glow_color[3] * 0.6);
        self.appendQuad(
            rect.x - spread,
            rect.y - spread,
            rect.x + rect.w + spread,
            rect.y + rect.h + spread,
            rect.w * 0.5 + spread,
            rect.h * 0.5 + spread,
            .{ 0.0, 0.0 },
            fill_col,
            glow_color,
            params,
        );
    }

    pub fn drawDropShadow(
        self: *UIRenderer,
        rect: state_mod.Rect,
        radius: f32,
        offset_y: f32,
        spread: f32,
        opacity: f32,
    ) void {
        const shadow_rect = state_mod.Rect{
            .x = rect.x,
            .y = rect.y + offset_y,
            .w = rect.w,
            .h = rect.h,
        };
        self.drawHalo(shadow_rect, radius, .{ 0.0, 0.0, 0.0, opacity }, spread);
    }

    pub fn drawTexturedQuad(
        self: *UIRenderer,
        rect: state_mod.Rect,
        uv: font.AtlasUV,
        tint: [4]f32,
        radius: f32,
    ) void {
        const half_w = rect.w * 0.5;
        const half_h = rect.h * 0.5;
        const x0 = rect.x;
        const y0 = rect.y;
        const x1 = rect.x + rect.w;
        const y1 = rect.y + rect.h;
        const params = [4]f32{ radius, 0.0, 2.0, 0.0 }; // mode = 2 (textured quad)
        const bcol = widgets.transparent;

        const verts = [_]font.UIVertex{
            .{ .position = .{ x0, y0 }, .tex_coord = .{ uv.u0, uv.v0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x1, y0 }, .tex_coord = .{ uv.u1, uv.v0 }, .local_pos = .{ half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x1, y1 }, .tex_coord = .{ uv.u1, uv.v1 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x0, y0 }, .tex_coord = .{ uv.u0, uv.v0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x1, y1 }, .tex_coord = .{ uv.u1, uv.v1 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x0, y1 }, .tex_coord = .{ uv.u0, uv.v1 }, .local_pos = .{ -half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
        };
        self.vertices.appendSlice(self.allocator, &verts) catch return;
    }

    pub fn drawText(self: *UIRenderer, text: []const u8, x: f32, y: f32, color: [4]f32, scale: f32) void {
        font.appendTextQuads(self.allocator, &self.vertices, text, x, y, color, scale) catch return;
    }

    fn drawFaviconQuad(self: *UIRenderer, rect: state_mod.Rect, slot_idx: usize, radius: f32) void {
        if (slot_idx >= 16) return;
        const col: f32 = @floatFromInt(slot_idx % 4);
        const row: f32 = @floatFromInt(slot_idx / 4);
        const uv_u0 = col * 0.25;
        const v0 = row * 0.25;
        const uv_u1 = uv_u0 + 0.25;
        const v1 = v0 + 0.25;

        const half_w = rect.w * 0.5;
        const half_h = rect.h * 0.5;
        const x0 = rect.x;
        const y0 = rect.y;
        const x1 = rect.x + rect.w;
        const y1 = rect.y + rect.h;
        const params = [4]f32{ radius, 0.0, 2.0, 0.0 };
        const tint = widgets.white;
        const bcol = widgets.transparent;

        const verts = [_]font.UIVertex{
            .{ .position = .{ x0, y0 }, .tex_coord = .{ uv_u0, v0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x1, y0 }, .tex_coord = .{ uv_u1, v0 }, .local_pos = .{ half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x1, y1 }, .tex_coord = .{ uv_u1, v1 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x0, y0 }, .tex_coord = .{ uv_u0, v0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x1, y1 }, .tex_coord = .{ uv_u1, v1 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x0, y1 }, .tex_coord = .{ uv_u0, v1 }, .local_pos = .{ -half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
        };
        self.favicon_vertices.appendSlice(self.allocator, &verts) catch return;
    }

    fn drawTabLetterBadge(self: *UIRenderer, rect: state_mod.Rect, tab: *const state_mod.TabItem) void {
        const bg_col = if (tab.active) state_mod.Color.active_bg else state_mod.Color.pill_bg;
        const border_col = if (tab.active) state_mod.Color.accent_amber else state_mod.Color.border_subtle;
        self.drawRoundedRect(rect, 4.0, bg_col, 1.0, border_col);

        const title = tab.getTitle();
        const ch: u8 = if (title.len > 0 and title[0] >= 32 and title[0] < 127) std.ascii.toUpper(title[0]) else 'Z';
        const badge_text = [1]u8{ch};
        const scale: f32 = if (rect.w >= 20.0) 0.72 else 0.62;
        const text_col = if (tab.active) state_mod.Color.text_gold else state_mod.Color.text_muted;
        widgets.drawCenteredLabel(self, rect, &badge_text, null, text_col, scale);
    }

    pub fn drawZawraLogo(self: *UIRenderer, rect: state_mod.Rect) void {
        const logo_col: [4]f32 = .{ 0.796, 0.835, 0.882, 1.0 };
        const thick: f32 = 2.0;

        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + 4, .y = rect.y + 4, .w = 16, .h = thick }, 1.0, logo_col, 0.0, widgets.transparent);
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + 4, .y = rect.y + 20, .w = 16, .h = thick }, 1.0, logo_col, 0.0, widgets.transparent);
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + 8, .y = rect.y + 6, .w = thick, .h = 12 }, 1.0, logo_col, 0.0, widgets.transparent);
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + 14, .y = rect.y + 6, .w = thick, .h = 12 }, 1.0, logo_col, 0.0, widgets.transparent);
    }

    pub fn drawLargeZawraLogo(self: *UIRenderer, rect: state_mod.Rect) void {
        const logo_col = state_mod.Color.text_gold;
        const thick: f32 = 4.0;
        const pad_x = rect.w * 0.15;
        const w = rect.w - 2.0 * pad_x;

        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + pad_x, .y = rect.y + 12.0, .w = w, .h = thick }, 2.0, logo_col, 0.0, widgets.transparent);
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + pad_x, .y = rect.y + rect.h - 16.0, .w = w, .h = thick }, 2.0, logo_col, 0.0, widgets.transparent);
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + rect.w * 0.32, .y = rect.y + 18.0, .w = thick, .h = rect.h - 36.0 }, 2.0, logo_col, 0.0, widgets.transparent);
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + rect.w * 0.62, .y = rect.y + 18.0, .w = thick, .h = rect.h - 36.0 }, 2.0, logo_col, 0.0, widgets.transparent);
    }

    pub fn drawSearchIcon(self: *UIRenderer, rect: state_mod.Rect) void {
        const icon_col = state_mod.Color.text_muted;
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x, .y = rect.y, .w = 10, .h = 10 }, 5.0, widgets.transparent, 1.5, icon_col);
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + 8, .y = rect.y + 8, .w = 5, .h = 1.5 }, 0.75, icon_col, 0.0, widgets.transparent);
    }

    pub fn drawClockIcon(self: *UIRenderer, rect: state_mod.Rect) void {
        const icon_col = state_mod.Color.text_muted;
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x, .y = rect.y, .w = 14.0, .h = 14.0 }, 7.0, widgets.transparent, 1.5, icon_col);
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + 6.25, .y = rect.y + 3.5, .w = 1.5, .h = 4.0 }, 0.75, icon_col, 0.0, widgets.transparent);
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + 6.25, .y = rect.y + 6.25, .w = 4.5, .h = 1.5 }, 0.75, icon_col, 0.0, widgets.transparent);
    }

    pub fn drawStarIcon(self: *UIRenderer, rect: state_mod.Rect, filled: bool, color: [4]f32) void {
        const bg = if (filled) widgets.withAlpha(color, 0.22) else widgets.transparent;
        const border_col = if (filled) color else widgets.withAlpha(color, 0.45);
        self.drawRoundedRect(rect, 4.0, bg, 1.0, border_col);
        const scale: f32 = if (rect.w >= 24.0) 1.1 else 0.9;
        const ty = rect.y + (rect.h - 14.0 * scale) * 0.5 + 1.0;
        widgets.drawCenteredLabel(self, rect, "*", ty, color, scale);
    }

    pub fn drawDownloadIcon(self: *UIRenderer, rect: state_mod.Rect, color: [4]f32) void {
        const cx = rect.x + rect.w * 0.5;
        self.drawRoundedRect(state_mod.Rect{ .x = cx - 1.25, .y = rect.y + 2.0, .w = 2.5, .h = rect.h * 0.52 }, 1.0, color, 0.0, widgets.transparent);
        self.drawRoundedRect(state_mod.Rect{ .x = cx - 4.0, .y = rect.y + rect.h * 0.48, .w = 8.0, .h = 2.0 }, 1.0, color, 0.0, widgets.transparent);
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + 2.0, .y = rect.y + rect.h - 3.5, .w = rect.w - 4.0, .h = 2.0 }, 1.0, color, 0.0, widgets.transparent);
    }

    pub fn drawSettingsIcon(self: *UIRenderer, rect: state_mod.Rect, color: [4]f32) void {
        const cx = rect.x + rect.w * 0.5;
        const cy = rect.y + rect.h * 0.5;
        self.drawRoundedRect(rect, rect.w * 0.5, widgets.transparent, 2.0, color);
        const inner = rect.w * 0.36;
        self.drawRoundedRect(state_mod.Rect{ .x = cx - inner * 0.5, .y = cy - inner * 0.5, .w = inner, .h = inner }, inner * 0.5, widgets.transparent, 1.8, color);
        const tooth_w: f32 = 3.0;
        const tooth_h: f32 = 4.0;
        self.drawRoundedRect(state_mod.Rect{ .x = cx - tooth_w * 0.5, .y = rect.y - 2.0, .w = tooth_w, .h = tooth_h }, 1.0, color, 0.0, widgets.transparent);
        self.drawRoundedRect(state_mod.Rect{ .x = cx - tooth_w * 0.5, .y = rect.y + rect.h - 2.0, .w = tooth_w, .h = tooth_h }, 1.0, color, 0.0, widgets.transparent);
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x - 2.0, .y = cy - tooth_w * 0.5, .w = tooth_h, .h = tooth_w }, 1.0, color, 0.0, widgets.transparent);
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + rect.w - 2.0, .y = cy - tooth_w * 0.5, .w = tooth_h, .h = tooth_w }, 1.0, color, 0.0, widgets.transparent);
    }

    pub fn render(self: *UIRenderer, state: *const state_mod.ShellState) void {
        self.vertices.clearRetainingCapacity();
        self.favicon_vertices.clearRetainingCapacity();

        self.syncFavicons(state);

        const active_tab = state.getActiveTabConst();
        const active_url = if (active_tab) |tab| tab.getUrl() else "";
        const is_internal = state_mod.isInternalPage(active_url);

        // 1. Viewport: Native WebKit Subsurface (wl_subsurface) vs Internal Pages
        if (!is_internal) {
            self.drawRoundedRect(state.layout.viewport_rect, 0.0, state_mod.Color.bg_dark, 0.0, widgets.transparent);
        } else {
            pages.renderInternalPage(self, state, active_url);
        }

        // 2. Sidebar Background & Contents
        self.drawRoundedRect(
            state.layout.sidebar_rect,
            0.0,
            state_mod.Color.sidebar_bg,
            1.0,
            state_mod.Color.border_subtle,
        );
        if (state.sidebar_collapsed) {
            self.renderSidebarCollapsed(state);
        } else {
            self.renderSidebarExpanded(state, active_tab, state_mod.isSettingsPage(active_url));
        }

        // 3. Slide-out Glassmorphic History Drawer
        if (state.history_open) {
            self.renderHistoryDrawer(state);
        }

        // 4. Floating Notification Pill (bottom right in viewport)
        if (state.layout.notification_visible) {
            widgets.drawPill(self, state.layout.notification_rect, state.notification_text, .{
                .radius = 19.0,
                .bg = state_mod.Color.sidebar_bg,
                .border = state_mod.Color.border_pill,
                .text_color = state_mod.Color.text_main,
                .text_scale = 0.85,
                .text_offset = .{ 16.0, 11.0 },
            });
        }

        // 5. Upload Vertices and Submit Draw Passes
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

    fn renderSidebarCollapsed(self: *UIRenderer, state: *const state_mod.ShellState) void {
        for (state.tabs.items, 0..) |*tab, i| {
            if (i >= state.layout.tab_count) break;
            const rail_y = 12.0 + @as(f32, @floatFromInt(i)) * 32.0;
            const rail_rect = state_mod.Rect{ .x = 6.0, .y = rail_y, .w = 24.0, .h = 24.0 };
            if (tab.active) {
                const active_fill = if (tab.is_private) state_mod.Color.private_bg else state_mod.Color.active_bg;
                const active_border = if (tab.is_private) state_mod.Color.private_violet else state_mod.Color.accent_amber;
                self.drawRoundedRect(rail_rect, 6.0, active_fill, 1.0, active_border);
            } else if (tab.hovered) {
                const hov_border = if (tab.is_private) state_mod.Color.private_border else state_mod.Color.border_pill;
                self.drawRoundedRect(rail_rect, 6.0, state_mod.Color.hover_bg, 1.0, hov_border);
            } else if (tab.is_private) {
                self.drawRoundedRect(rail_rect, 6.0, state_mod.Color.private_bg, 1.0, state_mod.Color.private_border);
            }
            const icon_rect = state_mod.Rect{ .x = rail_rect.x + 2.0, .y = rail_rect.y + 2.0, .w = 20.0, .h = 20.0 };
            if (tab.has_favicon) {
                self.drawFaviconQuad(icon_rect, i, 3.0);
            } else {
                self.drawTabLetterBadge(icon_rect, tab);
            }
        }
        widgets.drawButton(self, state.layout.collapse_btn_rect, ">", state.collapse_btn_hovered, .{
            .radius = 4.0,
            .bg = state_mod.Color.bg_dark,
            .hover_border = state_mod.Color.border_pill,
            .hover_text_color = state_mod.Color.text_gold,
            .text_scale = 0.85,
            .text_offset = .{ 9.0, 6.0 },
        });
    }

    fn renderSidebarExpanded(
        self: *UIRenderer,
        state: *const state_mod.ShellState,
        active_tab: ?*const state_mod.TabItem,
        is_settings: bool,
    ) void {
        // Window Control Dots (12px diameter)
        const dot_r = 6.0;
        self.drawRoundedRect(state.layout.dot_close_rect, dot_r, state_mod.Color.dot_close, 0.0, widgets.transparent);
        self.drawRoundedRect(state.layout.dot_minimize_rect, dot_r, state_mod.Color.dot_minimize, 0.0, widgets.transparent);
        self.drawRoundedRect(state.layout.dot_maximize_rect, dot_r, state_mod.Color.dot_maximize, 0.0, widgets.transparent);

        // Header Area (Zawra emblem ~26x26 + bold white "Zawra")
        self.drawTexturedQuad(state.layout.header_logo_rect, font.AtlasUV.logo_sidebar, widgets.white, 0.0);
        self.drawText("Zawra", state.layout.header_title_pos[0], state.layout.header_title_pos[1], state_mod.Color.text_white, 1.25);

        // Nav Cluster: Back, Forward, Reload
        const nav_base = widgets.ButtonStyle{
            .radius = 4.0,
            .bg = state_mod.Color.bg_dark,
            .hover_text_color = state_mod.Color.text_gold,
            .text_scale = 0.85,
        };
        var back_style = nav_base;
        back_style.text_color = if (state.can_go_back) state_mod.Color.text_main else state_mod.Color.text_muted;
        widgets.drawButton(self, state.layout.nav_back_rect, "<", state.nav_back_hovered, back_style);

        var fwd_style = nav_base;
        fwd_style.text_color = if (state.can_go_forward) state_mod.Color.text_main else state_mod.Color.text_muted;
        widgets.drawButton(self, state.layout.nav_fwd_rect, ">", state.nav_fwd_hovered, fwd_style);

        var reload_style = nav_base;
        reload_style.text_color = state_mod.Color.text_main;
        widgets.drawButton(self, state.layout.nav_reload_rect, "r", state.nav_reload_hovered, reload_style);

        // Omnibar / Address Container
        const active_is_private = if (active_tab) |t| t.is_private else false;
        const omnibar_fill: widgets.RGBA = if (active_is_private) .{ 0.085, 0.055, 0.145, 1.0 } else state_mod.Color.bg_dark;
        const omnibar_border = if (active_is_private)
            (if (state.focus == .omnibar) state_mod.Color.private_violet else state_mod.Color.private_border)
        else
            (if (state.focus == .omnibar) state_mod.Color.accent_amber else state_mod.Color.border_subtle);
        self.drawRoundedRect(
            state.layout.omnibar_rect,
            16.0,
            omnibar_fill,
            if (active_is_private or state.focus == .omnibar) 1.3 else 1.0,
            omnibar_border,
        );
        if (active_is_private) {
            widgets.drawPill(self, state_mod.Rect{
                .x = state.layout.omnibar_rect.x + 7.0,
                .y = state.layout.omnibar_rect.y + 8.0,
                .w = 22.0,
                .h = 18.0,
            }, "P", .{
                .radius = 5.0,
                .bg = state_mod.Color.private_bg,
                .border = state_mod.Color.private_violet,
                .text_color = state_mod.Color.private_text,
                .text_scale = 0.72,
                .text_offset = .{ 7.0, 2.0 },
            });
        } else {
            self.drawSearchIcon(state.layout.search_icon_rect);
        }

        const omnibar_text = state.omnibar.getText();
        const addr_x = state.layout.address_text_pos[0];
        const addr_y = state.layout.address_text_pos[1];
        if (omnibar_text.len > 0) {
            const max_text_w = state.layout.omnibar_star_rect.x - addr_x - 6.0;
            if (state.focus == .omnibar) {
                widgets.drawScrollableInputText(self, omnibar_text, addr_x, addr_y, max_text_w, 12.0, 2.0, true, state_mod.Color.text_white, 0.82);
            } else {
                widgets.drawEllipsizedText(self, omnibar_text, addr_x, addr_y, max_text_w, state_mod.Color.text_white, 0.82);
            }
        } else if (state.focus == .omnibar) {
            self.drawText("|", addr_x, addr_y, state_mod.Color.accent_amber, 0.82);
            self.drawText(state.omnibar.placeholder, addr_x + 8.0, addr_y, state_mod.Color.text_muted, 0.82);
        } else {
            self.drawText(state.omnibar.placeholder, addr_x, addr_y, state_mod.Color.text_muted, 0.82);
        }

        // Omnibar Bookmark Star Toggle Indicator
        const star_color = if (state.is_current_bookmarked)
            state_mod.Color.accent_amber
        else if (state.omnibar_star_hovered)
            state_mod.Color.text_gold
        else
            state_mod.Color.text_muted;
        self.drawStarIcon(state.layout.omnibar_star_rect, state.is_current_bookmarked, star_color);

        // Find in Page Bar (inside sidebar, x < 260)
        if (state.find_open) {
            const frect = state.layout.find_bar_rect;
            const f_focused = (state.focus == .find_bar);
            self.drawRoundedRect(
                frect,
                8.0,
                state_mod.Color.bg_dark,
                if (f_focused) 1.4 else 1.0,
                if (f_focused) state_mod.Color.accent_amber else state_mod.Color.border_pill,
            );
            const find_text = state.getFindText();
            const ftx = frect.x + 8.0;
            const fty = frect.y + 7.0;
            const max_find_w = state.layout.find_prev_rect.x - ftx - 6.0;
            if (find_text.len > 0) {
                widgets.drawScrollableInputText(self, find_text, ftx, fty, max_find_w, 8.0, 1.0, f_focused, state_mod.Color.text_white, 0.78);
            } else if (f_focused) {
                self.drawText("|", ftx, fty, state_mod.Color.accent_amber, 0.78);
                self.drawText("Find in page...", ftx + 7.0, fty, state_mod.Color.text_muted, 0.75);
            } else {
                self.drawText("Find in page...", ftx, fty, state_mod.Color.text_muted, 0.75);
            }
            const find_nav_style = widgets.ButtonStyle{
                .radius = 4.0,
                .text_color = state_mod.Color.text_gold,
                .text_scale = 0.75,
                .text_offset = .{ 5.0, 2.0 },
            };
            widgets.drawButton(self, state.layout.find_prev_rect, "<", false, find_nav_style);
            widgets.drawButton(self, state.layout.find_next_rect, ">", false, find_nav_style);
            widgets.drawButton(self, state.layout.find_close_rect, "x", false, .{
                .radius = 4.0,
                .text_scale = 0.75,
                .text_offset = .{ 5.0, 2.0 },
            });
        }

        // Navigation Explore Section
        self.drawText("Explore", state.layout.explore_heading_pos[0], state.layout.explore_heading_pos[1], state_mod.Color.text_muted, 0.75);

        for (state.explore_items, 0..) |item, i| {
            if (i >= 4) break;
            const irect = state.layout.explore_item_rects[i];
            if (item.active) {
                self.drawRoundedRect(irect, 6.0, state_mod.Color.active_bg, 0.0, widgets.transparent);
            } else if (item.hovered) {
                self.drawRoundedRect(irect, 6.0, state_mod.Color.hover_bg, 0.0, widgets.transparent);
            }

            const col = if (item.active) state_mod.Color.text_white else state_mod.Color.text_main;
            self.drawText(item.name, irect.x + 12.0, irect.y + 6.0, col, 0.82);

            if (std.mem.eql(u8, item.name, "Downloads")) {
                const active_dl = state.activeDownloadCount();
                if (active_dl > 0) {
                    const badge_rect = state_mod.Rect{
                        .x = irect.x + irect.w - 30.0,
                        .y = irect.y + 5.0,
                        .w = 22.0,
                        .h = 18.0,
                    };
                    self.drawRoundedRect(badge_rect, 9.0, state_mod.Color.active_bg, 1.0, state_mod.Color.accent_amber);
                    var cnt_buf: [8]u8 = undefined;
                    const cnt_str = std.fmt.bufPrint(&cnt_buf, "{d}", .{active_dl}) catch "+";
                    widgets.drawCenteredLabel(self, badge_rect, cnt_str, badge_rect.y + 2.0, state_mod.Color.accent_amber, 0.72);
                }
            }
        }

        // Tabs Section
        self.drawText("Tabs", state.layout.tabs_heading_pos[0], state.layout.tabs_heading_pos[1], state_mod.Color.text_muted, 0.75);
        widgets.drawButton(self, state.layout.tab_new_btn_rect, "+", state.tab_new_btn_hovered, .{
            .radius = 4.0,
            .text_color = state_mod.Color.text_white,
            .hover_text_color = state_mod.Color.text_gold,
            .text_scale = 0.85,
            .text_offset = .{ 8.0, 2.0 },
        });

        for (state.tabs.items, 0..) |tab, i| {
            if (i >= state.layout.tab_count) break;
            const trect = state.layout.tab_rects[i];
            const crect = state.layout.tab_close_rects[i];

            if (tab.active) {
                if (tab.is_private) {
                    self.drawHalo(trect, 8.0, state_mod.Color.private_violet, 6.0);
                    self.drawRoundedRect(trect, 8.0, state_mod.Color.private_bg, 1.5, state_mod.Color.private_violet);
                } else {
                    self.drawHalo(trect, 8.0, state_mod.Color.accent_amber, 6.0);
                    self.drawRoundedRect(trect, 8.0, .{ 0.90, 0.60, 0.22, 0.15 }, 1.5, state_mod.Color.accent_amber);
                }
            } else {
                const bg_col = if (tab.hovered) state_mod.Color.hover_bg else state_mod.Color.bg_dark;
                const border_col = if (tab.is_private)
                    state_mod.Color.private_border
                else if (tab.hovered)
                    state_mod.Color.border_pill
                else
                    state_mod.Color.border_subtle;
                self.drawRoundedRect(trect, 6.0, bg_col, 1.0, border_col);
            }

            // Tab Favicon (16x16) or letter badge fallback
            const fav_rect = state_mod.Rect{
                .x = trect.x + 8.0,
                .y = trect.y + (trect.h - 16.0) * 0.5,
                .w = 16.0,
                .h = 16.0,
            };
            if (tab.has_favicon) {
                self.drawFaviconQuad(fav_rect, i, 3.0);
            } else {
                self.drawTabLetterBadge(fav_rect, &tab);
            }

            var title_x = trect.x + 30.0;
            if (tab.is_private) {
                const p_rect = state_mod.Rect{
                    .x = trect.x + 28.0,
                    .y = trect.y + 7.0,
                    .w = 24.0,
                    .h = 18.0,
                };
                widgets.drawPill(self, p_rect, "[P]", .{
                    .radius = 4.0,
                    .bg = state_mod.Color.private_bg,
                    .border = state_mod.Color.private_violet,
                    .text_color = state_mod.Color.private_text,
                    .text_scale = 0.68,
                    .text_offset = .{ 3.0, 2.0 },
                });
                title_x = p_rect.x + p_rect.w + 5.0;
            }

            // Tab Title (pixel-measured and truncated to fit before close button)
            const col = if (tab.active or tab.hovered) state_mod.Color.text_white else state_mod.Color.text_muted;
            const max_title_w = crect.x - title_x - 6.0;
            widgets.drawEllipsizedText(self, tab.getTitle(), title_x, trect.y + 8.0, max_title_w, col, 0.8);

            // Tab [x] Close button
            const close_bg = if (tab.close_hovered) state_mod.Color.tab_close_hover_bg else widgets.transparent;
            const close_border = if (tab.close_hovered) state_mod.Color.dot_close else widgets.transparent;
            self.drawRoundedRect(crect, 3.0, close_bg, if (tab.close_hovered) 1.0 else 0.0, close_border);
            self.drawText("x", crect.x + 4.5, crect.y + 1.0, if (tab.close_hovered) state_mod.Color.text_white else state_mod.Color.text_muted, 0.75);
        }

        // Sidebar Footer: History, Settings, Collapse
        const footer_style = widgets.ButtonStyle{
            .radius = 4.0,
            .bg = state_mod.Color.bg_dark,
            .hover_border = state_mod.Color.border_pill,
            .hover_text_color = state_mod.Color.text_gold,
            .text_scale = 0.75,
        };

        const hrect = state.layout.history_btn_rect;
        const h_active = state.history_open or state.history_btn_hovered;
        var hist_style = footer_style;
        hist_style.text_offset = .{ 22.0, 6.0 };
        widgets.drawButton(self, hrect, "History", h_active, hist_style);
        self.drawClockIcon(state_mod.Rect{ .x = hrect.x + 6.0, .y = hrect.y + 7.0, .w = 12.0, .h = 12.0 });

        var settings_style = footer_style;
        settings_style.text_offset = .{ 10.0, 6.0 };
        widgets.drawButton(self, state.layout.settings_btn_rect, "Settings", is_settings or state.settings_btn_hovered, settings_style);

        var collapse_style = footer_style;
        collapse_style.text_offset = .{ 8.0, 6.0 };
        widgets.drawButton(self, state.layout.collapse_btn_rect, "Collapse", state.collapse_btn_hovered, collapse_style);

        // Omnibar Autocomplete Suggestion List (inside sidebar, x < 260)
        if (state.omnibar.focused and state.autocomplete_count > 0) {
            const ac_box = state.layout.autocomplete_container_rect;
            const ac_border = if (active_is_private) state_mod.Color.private_violet else state_mod.Color.accent_amber;
            self.drawDropShadow(ac_box, 8.0, 4.0, 10.0, 0.55);
            self.drawRoundedRect(ac_box, 8.0, .{ 0.043, 0.063, 0.106, 0.98 }, 1.2, ac_border);
            for (0..state.autocomplete_count) |i| {
                const item = &state.autocomplete_items[i];
                const irect = state.layout.autocomplete_item_rects[i];
                const is_sel = (state.autocomplete_selected != null and state.autocomplete_selected.? == i);
                const is_hov = (state.autocomplete_hovered != null and state.autocomplete_hovered.? == i);
                if (is_sel or is_hov) {
                    const row_bg = if (active_is_private) state_mod.Color.private_bg else state_mod.Color.active_bg;
                    const row_border = if (active_is_private) state_mod.Color.private_violet else state_mod.Color.accent_amber;
                    self.drawRoundedRect(irect, 6.0, row_bg, 1.0, row_border);
                } else {
                    self.drawRoundedRect(irect, 6.0, state_mod.Color.pill_bg, 0.0, widgets.transparent);
                }
                const src_tag: []const u8 = if (item.source == .bookmark) "*" else "H";
                const src_col = if (item.source == .bookmark) state_mod.Color.accent_amber else state_mod.Color.text_muted;
                self.drawText(src_tag, irect.x + 6.0, irect.y + 4.0, src_col, 0.74);
                self.drawText(widgets.clampText(item.getTitle(), 24), irect.x + 18.0, irect.y + 3.0, if (is_sel or is_hov) state_mod.Color.text_gold else state_mod.Color.text_white, 0.74);
                self.drawText(widgets.clampText(item.getUrl(), 28), irect.x + 18.0, irect.y + 18.0, state_mod.Color.text_muted, 0.64);
            }
        }
    }

    fn renderHistoryDrawer(self: *UIRenderer, state: *const state_mod.ShellState) void {
        const drect = state.layout.history_drawer_rect;

        // Frosted glass background
        self.drawGlassCard(drect, 0.0, state_mod.Color.sidebar_bg, 1.0, state_mod.Color.border_pill);

        // Drawer Header
        self.drawClockIcon(state_mod.Rect{ .x = drect.x + 16.0, .y = 18.0, .w = 14.0, .h = 14.0 });
        self.drawText("Browsing History", drect.x + 36.0, 18.0, state_mod.Color.text_white, 1.0);
        self.drawText("Recent visits from BrowserDB", drect.x + 16.0, 42.0, state_mod.Color.text_muted, 0.72);

        // Clear 1h, Clear All, and Close buttons
        widgets.drawButton(self, state.layout.history_drawer_clear_1h_rect, "1h", false, .{
            .radius = 4.0,
            .text_scale = 0.75,
            .text_offset = .{ 7.0, 4.0 },
        });
        widgets.drawButton(self, state.layout.history_drawer_clear_all_rect, "Clear", false, .{
            .radius = 4.0,
            .text_scale = 0.75,
            .text_offset = .{ 8.0, 4.0 },
        });
        widgets.drawButton(self, state.layout.history_close_btn_rect, "x", state.history_close_hovered, .{
            .radius = 4.0,
            .hover_bg = state_mod.Color.tab_close_hover_bg,
            .hover_border = state_mod.Color.border_subtle,
            .text_color = state_mod.Color.text_white,
            .text_scale = 0.85,
            .text_offset = .{ 6.0, 3.0 },
        });

        // Divider line
        self.drawRoundedRect(
            state_mod.Rect{ .x = drect.x + 14.0, .y = 62.0, .w = drect.w - 28.0, .h = 1.0 },
            0.0,
            state_mod.Color.border_subtle,
            0.0,
            widgets.transparent,
        );

        // History entries
        if (state.history_items.items.len == 0) {
            self.drawText("No browsing history recorded yet.", drect.x + 16.0, 80.0, state_mod.Color.text_muted, 0.8);
            return;
        }

        for (state.history_items.items, 0..) |item, i| {
            if (i >= state.layout.history_item_count) break;
            const irect = state.layout.history_item_rects[i];
            const hovered = item.hovered;

            self.drawRoundedRect(
                irect,
                6.0,
                if (hovered) state_mod.Color.hover_bg else state_mod.Color.pill_bg,
                1.0,
                if (hovered) state_mod.Color.border_pill else state_mod.Color.border_subtle,
            );

            widgets.drawButton(self, state.layout.history_drawer_item_delete_rects[i], "x", false, .{
                .radius = 4.0,
                .bg = state_mod.Color.bg_dark,
                .text_scale = 0.75,
                .text_offset = .{ 6.0, 3.0 },
            });

            self.drawText(
                widgets.clampText(item.title, 34),
                irect.x + 10.0,
                irect.y + 6.0,
                if (hovered) state_mod.Color.text_gold else state_mod.Color.text_white,
                0.8,
            );
            self.drawText(widgets.clampText(item.url, 38), irect.x + 10.0, irect.y + 24.0, state_mod.Color.accent_amber, 0.7);
        }
    }

    fn submitFrame(self: *UIRenderer, state: *const state_mod.ShellState) void {
        const active_tex = self.wpe_texture orelse zgraphics.ZG_GetWpeTexture();
        const wpe_vertex_count: u32 = 0;

        const ui_vertex_count_usize: usize = @min(self.vertices.items.len, @as(usize, 16384));
        const remaining_verts: usize = 16384 - ui_vertex_count_usize;
        const fav_vertex_count_usize: usize = @min(self.favicon_vertices.items.len, remaining_verts);
        var appended_fav: usize = fav_vertex_count_usize;
        if (fav_vertex_count_usize > 0) {
            self.vertices.appendSlice(self.allocator, self.favicon_vertices.items[0..fav_vertex_count_usize]) catch {
                appended_fav = 0;
            };
        }
        const total_vertices: usize = @min(self.vertices.items.len, @as(usize, 16384));
        if (total_vertices == 0) return;

        const upload_bytes: usize = total_vertices * @sizeOf(font.UIVertex);
        _ = zgraphics.ZG_UploadBuffer(
            self.surface,
            self.vertex_buffer,
            self.vertices.items.ptr,
            upload_bytes,
        );

        const cmd = zgraphics.ZG_BeginCommandBuffer(self.surface) orelse return;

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

        if (wpe_vertex_count > 0 and active_tex != null) {
            zgraphics.ZG_BindTexture(cmd, active_tex.?, 0);
            zgraphics.ZG_CmdDraw(cmd, wpe_vertex_count, 1, 0, 0);

            const ui_pass_count: u32 = ui_draw_count - wpe_vertex_count;
            if (ui_pass_count > 0) {
                zgraphics.ZG_BindTexture(cmd, self.font_texture, 0);
                zgraphics.ZG_CmdDraw(cmd, ui_pass_count, 1, wpe_vertex_count, 0);
            }
        } else if (ui_draw_count > 0) {
            zgraphics.ZG_BindTexture(cmd, self.font_texture, 0);
            zgraphics.ZG_CmdDraw(cmd, ui_draw_count, 1, 0, 0);
        }

        if (fav_draw_count > 0) {
            zgraphics.ZG_BindTexture(cmd, self.favicon_texture, 0);
            zgraphics.ZG_CmdDraw(cmd, fav_draw_count, 1, ui_draw_count, 0);
        }

        zgraphics.ZG_SubmitCommandBuffer(self.surface, cmd);
        zgraphics.ZG_SwapBuffers(self.surface);
    }
};
