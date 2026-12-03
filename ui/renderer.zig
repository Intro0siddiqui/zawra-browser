const std = @import("std");
const zgraphics = @import("lib");
const shaders = @import("shaders");
const font = @import("font.zig");
const state_mod = @import("state.zig");
const wpe = @import("wpe.zig");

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

        // 2. Vertex layout bindings & attributes
        // Stride: 80 bytes (7 attributes)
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
        self.vertices.append(self.allocator, font.UIVertex{
            .position = .{ x0, y0 },
            .tex_coord = dummy_uv,
            .local_pos = .{ -half_w, -half_h },
            .half_size = .{ half_w, half_h },
            .color = fill_color,
            .border_color = border_color,
            .params = params,
        }) catch return;
        self.vertices.append(self.allocator, font.UIVertex{
            .position = .{ x1, y0 },
            .tex_coord = dummy_uv,
            .local_pos = .{ half_w, -half_h },
            .half_size = .{ half_w, half_h },
            .color = fill_color,
            .border_color = border_color,
            .params = params,
        }) catch return;
        self.vertices.append(self.allocator, font.UIVertex{
            .position = .{ x1, y1 },
            .tex_coord = dummy_uv,
            .local_pos = .{ half_w, half_h },
            .half_size = .{ half_w, half_h },
            .color = fill_color,
            .border_color = border_color,
            .params = params,
        }) catch return;

        self.vertices.append(self.allocator, font.UIVertex{
            .position = .{ x0, y0 },
            .tex_coord = dummy_uv,
            .local_pos = .{ -half_w, -half_h },
            .half_size = .{ half_w, half_h },
            .color = fill_color,
            .border_color = border_color,
            .params = params,
        }) catch return;
        self.vertices.append(self.allocator, font.UIVertex{
            .position = .{ x1, y1 },
            .tex_coord = dummy_uv,
            .local_pos = .{ half_w, half_h },
            .half_size = .{ half_w, half_h },
            .color = fill_color,
            .border_color = border_color,
            .params = params,
        }) catch return;
        self.vertices.append(self.allocator, font.UIVertex{
            .position = .{ x0, y1 },
            .tex_coord = dummy_uv,
            .local_pos = .{ -half_w, half_h },
            .half_size = .{ half_w, half_h },
            .color = fill_color,
            .border_color = border_color,
            .params = params,
        }) catch return;
    }

    pub fn drawRoundedRect(
        self: *UIRenderer,
        rect: state_mod.Rect,
        radius: f32,
        fill_color: [4]f32,
        border_width: f32,
        border_color: [4]f32,
    ) void {
        const half_w = rect.w * 0.5;
        const half_h = rect.h * 0.5;
        const x0 = rect.x;
        const y0 = rect.y;
        const x1 = rect.x + rect.w;
        const y1 = rect.y + rect.h;
        const params = [4]f32{ radius, border_width, 0.0, 0.0 }; // mode = 0 (SDF shape)
        const dummy_uv = [2]f32{ 0.0, 0.0 };

        self.appendQuad(x0, y0, x1, y1, half_w, half_h, dummy_uv, fill_color, border_color, params);
    }

    pub fn drawGlassCard(
        self: *UIRenderer,
        rect: state_mod.Rect,
        radius: f32,
        fill_color: [4]f32,
        border_width: f32,
        border_color: [4]f32,
    ) void {
        const half_w = rect.w * 0.5;
        const half_h = rect.h * 0.5;
        const x0 = rect.x;
        const y0 = rect.y;
        const x1 = rect.x + rect.w;
        const y1 = rect.y + rect.h;
        const params = [4]f32{ radius, border_width, 4.0, 0.0 }; // mode = 4 (Neumorphic Glass)
        const dummy_uv = [2]f32{ 0.0, 0.0 };

        self.appendQuad(x0, y0, x1, y1, half_w, half_h, dummy_uv, fill_color, border_color, params);
    }

    pub fn drawHalo(
        self: *UIRenderer,
        rect: state_mod.Rect,
        radius: f32,
        glow_color: [4]f32,
        spread: f32,
    ) void {
        const half_w = rect.w * 0.5 + spread;
        const half_h = rect.h * 0.5 + spread;
        const x0 = rect.x - spread;
        const y0 = rect.y - spread;
        const x1 = rect.x + rect.w + spread;
        const y1 = rect.y + rect.h + spread;
        const params = [4]f32{ radius, 0.0, 3.0, spread }; // mode = 3 (Halo glow)
        const dummy_uv = [2]f32{ 0.0, 0.0 };
        const fill_col = [4]f32{ glow_color[0], glow_color[1], glow_color[2], 0.0 };

        self.appendQuad(x0, y0, x1, y1, half_w, half_h, dummy_uv, fill_col, glow_color, params);
    }

    pub fn drawRadialGlow(
        self: *UIRenderer,
        rect: state_mod.Rect,
        radius: f32,
        glow_color: [4]f32,
        spread: f32,
    ) void {
        const half_w = rect.w * 0.5 + spread;
        const half_h = rect.h * 0.5 + spread;
        const x0 = rect.x - spread;
        const y0 = rect.y - spread;
        const x1 = rect.x + rect.w + spread;
        const y1 = rect.y + rect.h + spread;
        const params = [4]f32{ radius, 0.0, 3.0, spread }; // mode = 3 (Halo glow)
        const dummy_uv = [2]f32{ 0.0, 0.0 };
        const fill_col = [4]f32{ glow_color[0], glow_color[1], glow_color[2], glow_color[3] * 0.6 };

        self.appendQuad(x0, y0, x1, y1, half_w, half_h, dummy_uv, fill_col, glow_color, params);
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
        const shadow_color = [4]f32{ 0.0, 0.0, 0.0, opacity };
        self.drawHalo(shadow_rect, radius, shadow_color, spread);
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
        const bcol = [4]f32{ 0, 0, 0, 0 };

        // Triangle 1: (x0, y0), (x1, y0), (x1, y1)
        self.vertices.append(self.allocator, font.UIVertex{
            .position = .{ x0, y0 },
            .tex_coord = .{ uv.u0, uv.v0 },
            .local_pos = .{ -half_w, -half_h },
            .half_size = .{ half_w, half_h },
            .color = tint,
            .border_color = bcol,
            .params = params,
        }) catch return;
        self.vertices.append(self.allocator, font.UIVertex{
            .position = .{ x1, y0 },
            .tex_coord = .{ uv.u1, uv.v0 },
            .local_pos = .{ half_w, -half_h },
            .half_size = .{ half_w, half_h },
            .color = tint,
            .border_color = bcol,
            .params = params,
        }) catch return;
        self.vertices.append(self.allocator, font.UIVertex{
            .position = .{ x1, y1 },
            .tex_coord = .{ uv.u1, uv.v1 },
            .local_pos = .{ half_w, half_h },
            .half_size = .{ half_w, half_h },
            .color = tint,
            .border_color = bcol,
            .params = params,
        }) catch return;

        // Triangle 2: (x0, y0), (x1, y1), (x0, y1)
        self.vertices.append(self.allocator, font.UIVertex{
            .position = .{ x0, y0 },
            .tex_coord = .{ uv.u0, uv.v0 },
            .local_pos = .{ -half_w, -half_h },
            .half_size = .{ half_w, half_h },
            .color = tint,
            .border_color = bcol,
            .params = params,
        }) catch return;
        self.vertices.append(self.allocator, font.UIVertex{
            .position = .{ x1, y1 },
            .tex_coord = .{ uv.u1, uv.v1 },
            .local_pos = .{ half_w, half_h },
            .half_size = .{ half_w, half_h },
            .color = tint,
            .border_color = bcol,
            .params = params,
        }) catch return;
        self.vertices.append(self.allocator, font.UIVertex{
            .position = .{ x0, y1 },
            .tex_coord = .{ uv.u0, uv.v1 },
            .local_pos = .{ -half_w, half_h },
            .half_size = .{ half_w, half_h },
            .color = tint,
            .border_color = bcol,
            .params = params,
        }) catch return;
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
        const tint = [4]f32{ 1.0, 1.0, 1.0, 1.0 };
        const bcol = [4]f32{ 0, 0, 0, 0 };

        const verts = [_]font.UIVertex{
            .{ .position = .{ x0, y0 }, .tex_coord = .{ uv_u0, v0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x1, y0 }, .tex_coord = .{ uv_u1, v0 }, .local_pos = .{ half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x1, y1 }, .tex_coord = .{ uv_u1, v1 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x0, y0 }, .tex_coord = .{ uv_u0, v0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x1, y1 }, .tex_coord = .{ uv_u1, v1 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            .{ .position = .{ x0, y1 }, .tex_coord = .{ uv_u0, v1 }, .local_pos = .{ -half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
        };
        self.favicon_vertices.appendSlice(self.allocator, &verts) catch {
            return;
        };
    }

    fn drawTabLetterBadge(self: *UIRenderer, rect: state_mod.Rect, tab: *const state_mod.TabItem) void {
        const bg_col = if (tab.active) state_mod.Color.active_bg else state_mod.Color.pill_bg;
        const border_col = if (tab.active) state_mod.Color.accent_amber else state_mod.Color.border_subtle;
        self.drawRoundedRect(rect, 4.0, bg_col, 1.0, border_col);

        const title = tab.getTitle();
        const ch: u8 = if (title.len > 0 and title[0] >= 32 and title[0] < 127) std.ascii.toUpper(title[0]) else 'Z';
        const badge_text = [1]u8{ch};
        const scale: f32 = if (rect.w >= 20.0) 0.72 else 0.62;
        const tw = font.getTextWidth(&badge_text, scale);
        const tx = rect.x + (rect.w - tw) * 0.5;
        const ty = rect.y + (rect.h - 16.0 * scale) * 0.5;
        const text_col = if (tab.active) state_mod.Color.text_gold else state_mod.Color.text_muted;
        self.drawText(&badge_text, tx, ty, text_col, scale);
    }

    pub fn drawZawraLogo(self: *UIRenderer, rect: state_mod.Rect) void {
        const logo_col: [4]f32 = .{ 0.796, 0.835, 0.882, 1.0 };
        const thick: f32 = 2.0;

        // Top bar
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x + 4, .y = rect.y + 4, .w = 16, .h = thick },
            1.0,
            logo_col,
            0.0,
            .{ 0, 0, 0, 0 },
        );
        // Bottom bar
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x + 4, .y = rect.y + 20, .w = 16, .h = thick },
            1.0,
            logo_col,
            0.0,
            .{ 0, 0, 0, 0 },
        );
        // Left diagonal
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x + 8, .y = rect.y + 6, .w = thick, .h = 12 },
            1.0,
            logo_col,
            0.0,
            .{ 0, 0, 0, 0 },
        );
        // Right diagonal
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x + 14, .y = rect.y + 6, .w = thick, .h = 12 },
            1.0,
            logo_col,
            0.0,
            .{ 0, 0, 0, 0 },
        );
    }

    pub fn drawLargeZawraLogo(self: *UIRenderer, rect: state_mod.Rect) void {
        const logo_col = state_mod.Color.text_gold;
        const thick: f32 = 4.0;
        const pad_x = rect.w * 0.15;
        const w = rect.w - 2.0 * pad_x;

        // Top horizontal bar
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x + pad_x, .y = rect.y + 12.0, .w = w, .h = thick },
            2.0,
            logo_col,
            0.0,
            .{ 0, 0, 0, 0 },
        );
        // Bottom horizontal bar
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x + pad_x, .y = rect.y + rect.h - 16.0, .w = w, .h = thick },
            2.0,
            logo_col,
            0.0,
            .{ 0, 0, 0, 0 },
        );
        // Left diagonal band
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x + rect.w * 0.32, .y = rect.y + 18.0, .w = thick, .h = rect.h - 36.0 },
            2.0,
            logo_col,
            0.0,
            .{ 0, 0, 0, 0 },
        );
        // Right diagonal band
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x + rect.w * 0.62, .y = rect.y + 18.0, .w = thick, .h = rect.h - 36.0 },
            2.0,
            logo_col,
            0.0,
            .{ 0, 0, 0, 0 },
        );
    }

    pub fn drawSearchIcon(self: *UIRenderer, rect: state_mod.Rect) void {
        const icon_col = state_mod.Color.text_muted;
        // Lens circle (10px diameter, 1.5px border)
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x, .y = rect.y, .w = 10, .h = 10 },
            5.0,
            .{ 0, 0, 0, 0 },
            1.5,
            icon_col,
        );
        // Lens handle stem
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x + 8, .y = rect.y + 8, .w = 5, .h = 1.5 },
            0.75,
            icon_col,
            0.0,
            .{ 0, 0, 0, 0 },
        );
    }

    pub fn drawClockIcon(self: *UIRenderer, rect: state_mod.Rect) void {
        const icon_col = state_mod.Color.text_muted;
        // Clock outer circle (14px diameter)
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x, .y = rect.y, .w = 14.0, .h = 14.0 },
            7.0,
            .{ 0, 0, 0, 0 },
            1.5,
            icon_col,
        );
        // Hour hand: vertical line from center (7, 7) up to (7, 3.5)
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x + 6.25, .y = rect.y + 3.5, .w = 1.5, .h = 4.0 },
            0.75,
            icon_col,
            0.0,
            .{ 0, 0, 0, 0 },
        );
        // Minute hand: horizontal line from center (7, 7) right to (11, 7)
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x + 6.25, .y = rect.y + 6.25, .w = 4.5, .h = 1.5 },
            0.75,
            icon_col,
            0.0,
            .{ 0, 0, 0, 0 },
        );
    }

    pub fn drawStarIcon(self: *UIRenderer, rect: state_mod.Rect, filled: bool, color: [4]f32) void {
        const bg = if (filled) [4]f32{ color[0], color[1], color[2], 0.22 } else [4]f32{ 0, 0, 0, 0 };
        const border_col = if (filled) color else [4]f32{ color[0], color[1], color[2], 0.45 };
        self.drawRoundedRect(rect, 4.0, bg, 1.0, border_col);
        const scale: f32 = if (rect.w >= 24.0) 1.1 else 0.9;
        const tw = font.getTextWidth("*", scale);
        const tx = rect.x + (rect.w - tw) * 0.5;
        const ty = rect.y + (rect.h - 14.0 * scale) * 0.5 + 1.0;
        self.drawText("*", tx, ty, color, scale);
    }

    pub fn drawDownloadIcon(self: *UIRenderer, rect: state_mod.Rect, color: [4]f32) void {
        const cx = rect.x + rect.w * 0.5;
        // Vertical arrow shaft
        self.drawRoundedRect(
            state_mod.Rect{ .x = cx - 1.25, .y = rect.y + 2.0, .w = 2.5, .h = rect.h * 0.52 },
            1.0,
            color,
            0.0,
            .{ 0, 0, 0, 0 },
        );
        // Arrow head crossbar
        self.drawRoundedRect(
            state_mod.Rect{ .x = cx - 4.0, .y = rect.y + rect.h * 0.48, .w = 8.0, .h = 2.0 },
            1.0,
            color,
            0.0,
            .{ 0, 0, 0, 0 },
        );
        // Tray bar at bottom
        self.drawRoundedRect(
            state_mod.Rect{ .x = rect.x + 2.0, .y = rect.y + rect.h - 3.5, .w = rect.w - 4.0, .h = 2.0 },
            1.0,
            color,
            0.0,
            .{ 0, 0, 0, 0 },
        );
    }

    pub fn drawSettingsIcon(self: *UIRenderer, rect: state_mod.Rect, color: [4]f32) void {
        const cx = rect.x + rect.w * 0.5;
        const cy = rect.y + rect.h * 0.5;
        // Outer gear ring
        self.drawRoundedRect(rect, rect.w * 0.5, .{ 0, 0, 0, 0 }, 2.0, color);
        // Inner core ring
        const inner = rect.w * 0.36;
        self.drawRoundedRect(
            state_mod.Rect{ .x = cx - inner * 0.5, .y = cy - inner * 0.5, .w = inner, .h = inner },
            inner * 0.5,
            .{ 0, 0, 0, 0 },
            1.8,
            color,
        );
        // 4 cardinal gear teeth
        const tooth_w: f32 = 3.0;
        const tooth_h: f32 = 4.0;
        self.drawRoundedRect(state_mod.Rect{ .x = cx - tooth_w * 0.5, .y = rect.y - 2.0, .w = tooth_w, .h = tooth_h }, 1.0, color, 0.0, .{ 0, 0, 0, 0 });
        self.drawRoundedRect(state_mod.Rect{ .x = cx - tooth_w * 0.5, .y = rect.y + rect.h - 2.0, .w = tooth_w, .h = tooth_h }, 1.0, color, 0.0, .{ 0, 0, 0, 0 });
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x - 2.0, .y = cy - tooth_w * 0.5, .w = tooth_h, .h = tooth_w }, 1.0, color, 0.0, .{ 0, 0, 0, 0 });
        self.drawRoundedRect(state_mod.Rect{ .x = rect.x + rect.w - 2.0, .y = cy - tooth_w * 0.5, .w = tooth_h, .h = tooth_w }, 1.0, color, 0.0, .{ 0, 0, 0, 0 });
    }

    fn formatByteSize(buf: *[32]u8, bytes: u64) []const u8 {
        if (bytes >= 1024 * 1024 * 1024) {
            const gb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0 * 1024.0);
            return std.fmt.bufPrint(buf, "{d:.2} GB", .{gb}) catch "0 B";
        } else if (bytes >= 1024 * 1024) {
            const mb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
            return std.fmt.bufPrint(buf, "{d:.1} MB", .{mb}) catch "0 B";
        } else if (bytes >= 1024) {
            const kb = @as(f64, @floatFromInt(bytes)) / 1024.0;
            return std.fmt.bufPrint(buf, "{d:.1} KB", .{kb}) catch "0 B";
        } else {
            return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "0 B";
        }
    }

    pub fn render(self: *UIRenderer, state: *const state_mod.ShellState) void {
        self.vertices.clearRetainingCapacity();
        self.favicon_vertices.clearRetainingCapacity();

        // Sync dirty per-tab favicons to the 128x128 (4x4) GPU atlas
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

        const active_tab = state.getActiveTabConst();
        const active_url = if (active_tab) |tab| tab.getUrl() else "";
        const is_history = state_mod.isHistoryPage(active_url);
        const is_bookmarks = state_mod.isBookmarksPage(active_url);
        const is_downloads = state_mod.isDownloadsPage(active_url);
        const is_settings = state_mod.isSettingsPage(active_url);
        const is_internal = state_mod.isInternalPage(active_url);
        const active_tex = self.wpe_texture orelse zgraphics.ZG_GetWpeTexture();
        const wpe_vertex_count: u32 = 0;

        // ── 1. Viewport: Native WebKit Subsurface (wl_subsurface) vs Internal Pages ───
        const vp = state.layout.viewport_rect;
        if (!is_internal) {
            // Clean dark background behind the desync Wayland subsurface
            self.drawRoundedRect(vp, 0.0, state_mod.Color.bg_dark, 0.0, .{ 0, 0, 0, 0 });
        } else if (is_history) {
            // ── History Viewport Canvas (zawra://history) ────────────────────────
            self.drawTexturedQuad(vp, font.AtlasUV.circuit_bg, .{ 1.0, 1.0, 1.0, 1.0 }, 0.0);

            // Title and Clock Emblem
            const title_x = state.layout.history_page_title_pos[0];
            const title_y = state.layout.history_page_title_pos[1];
            self.drawClockIcon(state_mod.Rect{ .x = title_x, .y = title_y - 4.0, .w = 26.0, .h = 26.0 });
            self.drawText("Browsing History", title_x + 36.0, title_y, state_mod.Color.text_gold, 1.6);

            // Subtitle
            const sub_x = state.layout.history_page_subtitle_pos[0];
            const sub_y = state.layout.history_page_subtitle_pos[1];
            self.drawText("Encrypted timeline stored locally in BrowserDB", sub_x + 36.0, sub_y, state_mod.Color.text_muted, 0.85);

            // Search/Filter Bar
            const hsearch = state.layout.history_page_search_rect;
            if (state.focus == .history_search) {
                self.drawHalo(hsearch, 8.0, state_mod.Color.accent_amber, 6.0);
                self.drawRoundedRect(hsearch, 8.0, .{ 0.04, 0.06, 0.10, 0.96 }, 1.5, state_mod.Color.accent_amber);
            } else {
                self.drawDropShadow(hsearch, 8.0, 4.0, 10.0, 0.45);
                self.drawRoundedRect(hsearch, 8.0, .{ 0.04, 0.06, 0.10, 0.94 }, 1.0, .{ 1.0, 1.0, 1.0, 0.10 });
            }
            self.drawSearchIcon(state.layout.history_page_search_icon_rect);

            const filter_text = state.history_search_input.getText();
            const tx = state.layout.history_page_search_text_pos[0];
            const ty = state.layout.history_page_search_text_pos[1];
            if (filter_text.len > 0) {
                self.drawText(filter_text, tx, ty, state_mod.Color.text_white, 0.85);
                if (state.focus == .history_search) {
                    const tw = font.getTextWidth(filter_text, 0.85);
                    self.drawText("|", tx + tw + 2.0, ty, state_mod.Color.accent_amber, 0.85);
                }
            } else {
                if (state.focus == .history_search) {
                    self.drawText("|", tx, ty, state_mod.Color.accent_amber, 0.85);
                    self.drawText(state.history_search_input.placeholder, tx + 8.0, ty, state_mod.Color.text_muted, 0.85);
                } else {
                    self.drawText(state.history_search_input.placeholder, tx, ty, state_mod.Color.text_muted, 0.85);
                }
            }

            // Clear 1h Button
            const clr1h = state.layout.history_page_clear_1h_btn_rect;
            self.drawRoundedRect(
                clr1h,
                6.0,
                state_mod.Color.pill_bg,
                1.0,
                state_mod.Color.border_subtle,
            );
            self.drawText("Clear 1h", state.layout.history_page_clear_1h_text_pos[0], state.layout.history_page_clear_1h_text_pos[1], state_mod.Color.text_muted, 0.8);

            // Clear All History Button
            const clr = state.layout.history_page_clear_btn_rect;
            const clr_hover = state.history_clear_hovered;
            self.drawRoundedRect(
                clr,
                6.0,
                if (clr_hover) state_mod.Color.tab_close_hover_bg else state_mod.Color.pill_bg,
                1.0,
                if (clr_hover) state_mod.Color.accent_amber else state_mod.Color.border_subtle,
            );
            self.drawText("Clear All", state.layout.history_page_clear_text_pos[0], state.layout.history_page_clear_text_pos[1], if (clr_hover) state_mod.Color.text_white else state_mod.Color.text_muted, 0.8);

            // History entries
            if (state.history_items.items.len == 0) {
                const empty_rect = state_mod.Rect{ .x = title_x, .y = 176.0, .w = hsearch.w + 114.0, .h = 80.0 };
                self.drawDropShadow(empty_rect, 10.0, 4.0, 10.0, 0.35);
                self.drawGlassCard(empty_rect, 10.0, state_mod.Color.sidebar_bg, 1.0, state_mod.Color.border_subtle);
                self.drawText("No browsing history recorded yet.", empty_rect.x + 20.0, empty_rect.y + 22.0, state_mod.Color.text_white, 0.95);
                self.drawText("Pages you visit will automatically be recorded into BrowserDB.", empty_rect.x + 20.0, empty_rect.y + 46.0, state_mod.Color.text_muted, 0.8);
            } else {
                for (state.history_items.items, 0..) |item, i| {
                    if (i < state.layout.history_page_item_count) {
                        const irect = state.layout.history_page_item_rects[i];
                        const hovered = item.hovered;

                        self.drawDropShadow(irect, 8.0, 3.0, 8.0, 0.35);
                        self.drawGlassCard(
                            irect,
                            8.0,
                            if (hovered) state_mod.Color.hover_bg else state_mod.Color.pill_bg,
                            1.0,
                            if (hovered) state_mod.Color.accent_amber else state_mod.Color.border_subtle,
                        );

                        self.drawClockIcon(state_mod.Rect{ .x = irect.x + 14.0, .y = irect.y + 17.0, .w = 16.0, .h = 16.0 });

                        const title_slice = if (item.title.len > 55) item.title[0..55] else item.title;
                        self.drawText(
                            title_slice,
                            irect.x + 40.0,
                            irect.y + 8.0,
                            if (hovered) state_mod.Color.text_gold else state_mod.Color.text_white,
                            0.9,
                        );

                        const url_slice = if (item.url.len > 70) item.url[0..70] else item.url;
                        self.drawText(url_slice, irect.x + 40.0, irect.y + 28.0, state_mod.Color.accent_amber, 0.75);

                        self.drawText("Recent", irect.x + irect.w - 92.0, irect.y + 18.0, state_mod.Color.text_muted, 0.75);

                        // Selective delete [x] button
                        const del_rect = state.layout.history_page_item_delete_rects[i];
                        self.drawRoundedRect(del_rect, 4.0, state_mod.Color.pill_bg, 1.0, state_mod.Color.border_subtle);
                        self.drawText("x", del_rect.x + 8.0, del_rect.y + 4.0, state_mod.Color.text_muted, 0.8);
                    }
                }
            }
        } else if (is_bookmarks) {
            // ── Bookmarks Viewport Canvas (zawra://bookmarks) ────────────────────
            self.drawTexturedQuad(vp, font.AtlasUV.circuit_bg, .{ 1.0, 1.0, 1.0, 1.0 }, 0.0);

            const title_x = state.layout.bookmarks_page_title_pos[0];
            const title_y = state.layout.bookmarks_page_title_pos[1];
            self.drawStarIcon(state_mod.Rect{ .x = title_x, .y = title_y - 2.0, .w = 26.0, .h = 26.0 }, true, state_mod.Color.accent_amber);
            self.drawText("Bookmarks", title_x + 36.0, title_y, state_mod.Color.text_gold, 1.6);

            const sub_x = state.layout.bookmarks_page_subtitle_pos[0];
            const sub_y = state.layout.bookmarks_page_subtitle_pos[1];
            self.drawText("Saved pages persisted locally in BrowserDB (Ctrl+D to toggle)", sub_x + 36.0, sub_y, state_mod.Color.text_muted, 0.85);

            // Search/Filter Bar
            const bsearch = state.layout.bookmarks_page_search_rect;
            if (state.focus == .bookmarks_search) {
                self.drawHalo(bsearch, 8.0, state_mod.Color.accent_amber, 6.0);
                self.drawRoundedRect(bsearch, 8.0, .{ 0.04, 0.06, 0.10, 0.96 }, 1.5, state_mod.Color.accent_amber);
            } else {
                self.drawDropShadow(bsearch, 8.0, 4.0, 10.0, 0.45);
                self.drawRoundedRect(bsearch, 8.0, .{ 0.04, 0.06, 0.10, 0.94 }, 1.0, .{ 1.0, 1.0, 1.0, 0.10 });
            }
            self.drawSearchIcon(state.layout.bookmarks_page_search_icon_rect);

            const bfilter = state.bookmarks_search_input.getText();
            const btx = state.layout.bookmarks_page_search_text_pos[0];
            const bty = state.layout.bookmarks_page_search_text_pos[1];
            if (bfilter.len > 0) {
                self.drawText(bfilter, btx, bty, state_mod.Color.text_white, 0.85);
                if (state.focus == .bookmarks_search) {
                    const tw = font.getTextWidth(bfilter, 0.85);
                    self.drawText("|", btx + tw + 2.0, bty, state_mod.Color.accent_amber, 0.85);
                }
            } else {
                if (state.focus == .bookmarks_search) {
                    self.drawText("|", btx, bty, state_mod.Color.accent_amber, 0.85);
                    self.drawText(state.bookmarks_search_input.placeholder, btx + 8.0, bty, state_mod.Color.text_muted, 0.85);
                } else {
                    self.drawText(state.bookmarks_search_input.placeholder, btx, bty, state_mod.Color.text_muted, 0.85);
                }
            }

            if (state.layout.bookmarks_page_item_count == 0) {
                const empty_rect = state_mod.Rect{ .x = title_x, .y = 176.0, .w = bsearch.w, .h = 80.0 };
                self.drawDropShadow(empty_rect, 10.0, 4.0, 10.0, 0.35);
                self.drawGlassCard(empty_rect, 10.0, state_mod.Color.sidebar_bg, 1.0, state_mod.Color.border_subtle);
                if (state.bookmarks.items.len == 0) {
                    self.drawText("No bookmarks saved yet.", empty_rect.x + 20.0, empty_rect.y + 22.0, state_mod.Color.text_white, 0.95);
                    self.drawText("Press Ctrl+D or click the star in the omnibar to bookmark any page.", empty_rect.x + 20.0, empty_rect.y + 46.0, state_mod.Color.text_muted, 0.8);
                } else {
                    self.drawText("No bookmarks match your filter.", empty_rect.x + 20.0, empty_rect.y + 22.0, state_mod.Color.text_white, 0.95);
                    self.drawText("Clear or adjust your search query to view all saved bookmarks.", empty_rect.x + 20.0, empty_rect.y + 46.0, state_mod.Color.text_muted, 0.8);
                }
            } else {
                for (0..state.layout.bookmarks_page_item_count) |slot| {
                    const idx = state.layout.bookmarks_page_item_indices[slot];
                    if (idx >= state.bookmarks.items.len) continue;
                    const item = state.bookmarks.items[idx];
                    const irect = state.layout.bookmarks_page_item_rects[slot];
                    const hovered = item.hovered;

                    self.drawDropShadow(irect, 8.0, 3.0, 8.0, 0.35);
                    self.drawGlassCard(
                        irect,
                        8.0,
                        if (hovered) state_mod.Color.hover_bg else state_mod.Color.pill_bg,
                        1.0,
                        if (hovered) state_mod.Color.accent_amber else state_mod.Color.border_subtle,
                    );

                    self.drawStarIcon(state_mod.Rect{ .x = irect.x + 12.0, .y = irect.y + 16.0, .w = 20.0, .h = 20.0 }, true, state_mod.Color.accent_amber);

                    const title_slice = if (item.title.len > 55) item.title[0..55] else item.title;
                    self.drawText(
                        title_slice,
                        irect.x + 42.0,
                        irect.y + 8.0,
                        if (hovered) state_mod.Color.text_gold else state_mod.Color.text_white,
                        0.9,
                    );

                    const url_slice = if (item.url.len > 70) item.url[0..70] else item.url;
                    self.drawText(url_slice, irect.x + 42.0, irect.y + 28.0, state_mod.Color.accent_amber, 0.75);

                    const del_rect = state.layout.bookmarks_page_item_delete_rects[slot];
                    self.drawRoundedRect(
                        del_rect,
                        4.0,
                        if (item.delete_hovered) state_mod.Color.tab_close_hover_bg else state_mod.Color.pill_bg,
                        1.0,
                        if (item.delete_hovered) state_mod.Color.dot_close else state_mod.Color.border_subtle,
                    );
                    self.drawText("x", del_rect.x + 8.0, del_rect.y + 4.0, if (item.delete_hovered) state_mod.Color.text_white else state_mod.Color.text_muted, 0.8);
                }
            }
        } else if (is_downloads) {
            // ── Downloads Viewport Canvas (zawra://downloads) ────────────────────
            self.drawTexturedQuad(vp, font.AtlasUV.circuit_bg, .{ 1.0, 1.0, 1.0, 1.0 }, 0.0);

            const title_x = state.layout.downloads_page_title_pos[0];
            const title_y = state.layout.downloads_page_title_pos[1];
            self.drawDownloadIcon(state_mod.Rect{ .x = title_x, .y = title_y - 2.0, .w = 24.0, .h = 24.0 }, state_mod.Color.accent_amber);
            self.drawText("Downloads", title_x + 34.0, title_y, state_mod.Color.text_gold, 1.6);

            const sub_x = state.layout.downloads_page_subtitle_pos[0];
            const sub_y = state.layout.downloads_page_subtitle_pos[1];
            self.drawText("Files saved directly to ~/Downloads", sub_x + 34.0, sub_y, state_mod.Color.text_muted, 0.85);

            // Clear Completed Button
            const dclr = state.layout.downloads_page_clear_btn_rect;
            const dclr_hov = state.downloads_clear_hovered;
            self.drawRoundedRect(
                dclr,
                6.0,
                if (dclr_hov) state_mod.Color.hover_bg else state_mod.Color.pill_bg,
                1.0,
                if (dclr_hov) state_mod.Color.accent_amber else state_mod.Color.border_subtle,
            );
            self.drawText(
                "Clear Completed",
                state.layout.downloads_page_clear_text_pos[0],
                state.layout.downloads_page_clear_text_pos[1],
                if (dclr_hov) state_mod.Color.text_gold else state_mod.Color.text_muted,
                0.78,
            );

            if (state.downloads.items.len == 0) {
                const empty_w = @min(vp.w - 100.0, 760.0);
                const empty_rect = state_mod.Rect{ .x = title_x, .y = 124.0, .w = empty_w, .h = 80.0 };
                self.drawDropShadow(empty_rect, 10.0, 4.0, 10.0, 0.35);
                self.drawGlassCard(empty_rect, 10.0, state_mod.Color.sidebar_bg, 1.0, state_mod.Color.border_subtle);
                self.drawText("No downloads in this session.", empty_rect.x + 20.0, empty_rect.y + 22.0, state_mod.Color.text_white, 0.95);
                self.drawText("Downloaded files are saved automatically to ~/Downloads.", empty_rect.x + 20.0, empty_rect.y + 46.0, state_mod.Color.text_muted, 0.8);
            } else {
                for (state.downloads.items, 0..) |*item, i| {
                    if (i >= state.layout.downloads_page_item_count) break;
                    const irect = state.layout.downloads_page_item_rects[i];
                    const hovered = item.hovered;

                    self.drawDropShadow(irect, 8.0, 3.0, 8.0, 0.35);
                    self.drawGlassCard(
                        irect,
                        8.0,
                        if (hovered) state_mod.Color.hover_bg else state_mod.Color.pill_bg,
                        1.0,
                        if (hovered) state_mod.Color.accent_amber else state_mod.Color.border_subtle,
                    );

                    self.drawDownloadIcon(state_mod.Rect{ .x = irect.x + 14.0, .y = irect.y + 22.0, .w = 18.0, .h = 18.0 }, state_mod.Color.accent_amber);

                    const fname = item.getFilename();
                    const fname_slice = if (fname.len > 48) fname[0..48] else fname;
                    self.drawText(
                        fname_slice,
                        irect.x + 42.0,
                        irect.y + 8.0,
                        if (hovered) state_mod.Color.text_gold else state_mod.Color.text_white,
                        0.9,
                    );

                    const subtitle = if (item.getDestPath().len > 0) item.getDestPath() else item.getUrl();
                    const sub_slice = if (subtitle.len > 64) subtitle[0..64] else subtitle;
                    self.drawText(sub_slice, irect.x + 42.0, irect.y + 26.0, state_mod.Color.accent_amber, 0.72);

                    // Progress bar track + copper-amber fill
                    const bar_x = irect.x + 42.0;
                    const bar_y = irect.y + 48.0;
                    const bar_w = @max(120.0, irect.w - 220.0);
                    const bar_h: f32 = 6.0;
                    self.drawRoundedRect(
                        state_mod.Rect{ .x = bar_x, .y = bar_y, .w = bar_w, .h = bar_h },
                        3.0,
                        state_mod.Color.bg_dark,
                        1.0,
                        state_mod.Color.border_subtle,
                    );
                    const clamped_prog: f32 = @floatCast(@max(0.0, @min(1.0, item.progress)));
                    if (clamped_prog > 0.0) {
                        const fill_col = switch (item.status) {
                            .completed => state_mod.Color.dot_maximize,
                            .failed => state_mod.Color.dot_close,
                            .in_progress => state_mod.Color.accent_amber,
                        };
                        self.drawRoundedRect(
                            state_mod.Rect{ .x = bar_x, .y = bar_y, .w = @max(6.0, bar_w * clamped_prog), .h = bar_h },
                            3.0,
                            fill_col,
                            0.0,
                            .{ 0, 0, 0, 0 },
                        );
                    }

                    // Bytes downloaded label
                    var size_buf: [32]u8 = undefined;
                    const size_str = formatByteSize(&size_buf, item.received_bytes);
                    self.drawText(size_str, bar_x + bar_w + 12.0, irect.y + 43.0, state_mod.Color.text_muted, 0.72);

                    // Status badge on right
                    const badge_text: []const u8 = switch (item.status) {
                        .in_progress => "Downloading",
                        .completed => "Completed",
                        .failed => "Failed",
                    };
                    const badge_col: [4]f32 = switch (item.status) {
                        .in_progress => state_mod.Color.accent_amber,
                        .completed => state_mod.Color.dot_maximize,
                        .failed => state_mod.Color.dot_close,
                    };
                    const badge_rect = state_mod.Rect{
                        .x = irect.x + irect.w - 102.0,
                        .y = irect.y + 10.0,
                        .w = 88.0,
                        .h = 22.0,
                    };
                    self.drawRoundedRect(
                        badge_rect,
                        4.0,
                        .{ badge_col[0], badge_col[1], badge_col[2], 0.16 },
                        1.0,
                        badge_col,
                    );
                    self.drawText(badge_text, badge_rect.x + 8.0, badge_rect.y + 4.0, badge_col, 0.72);
                }
            }
        } else if (is_settings) {
            // ── Settings Viewport Canvas (zawra://settings) ──────────────────────
            self.drawTexturedQuad(vp, font.AtlasUV.circuit_bg, .{ 1.0, 1.0, 1.0, 1.0 }, 0.0);

            const title_x = state.layout.settings_page_title_pos[0];
            const title_y = state.layout.settings_page_title_pos[1];
            self.drawSettingsIcon(state_mod.Rect{ .x = title_x, .y = title_y - 2.0, .w = 24.0, .h = 24.0 }, state_mod.Color.accent_amber);
            self.drawText("Settings", title_x + 34.0, title_y, state_mod.Color.text_gold, 1.6);

            const sub_x = state.layout.settings_page_subtitle_pos[0];
            const sub_y = state.layout.settings_page_subtitle_pos[1];
            self.drawText("Privacy, appearance, and search preferences", sub_x + 34.0, sub_y, state_mod.Color.text_muted, 0.85);

            // Section 1: Zawra Sieve (Ad & Tracker Filter)
            const sieve_card = state.layout.settings_sieve_card_rect;
            self.drawDropShadow(sieve_card, 10.0, 4.0, 10.0, 0.35);
            self.drawGlassCard(sieve_card, 10.0, state_mod.Color.sidebar_bg, 1.0, state_mod.Color.border_subtle);
            self.drawText("Zawra Sieve - Ad & Tracker Filter", sieve_card.x + 20.0, sieve_card.y + 14.0, state_mod.Color.text_gold, 1.0);
            self.drawText("Live network & cosmetic filter engine", sieve_card.x + 20.0, sieve_card.y + 34.0, state_mod.Color.text_muted, 0.76);

            const blocked_count = wpe.sieveGetBlockedCount();
            const total_count = wpe.sieveGetTotalRequests();
            var blocked_buf: [64]u8 = undefined;
            const blocked_str: []const u8 = std.fmt.bufPrint(&blocked_buf, "Blocked: {d}", .{blocked_count}) catch "Blocked: 0";
            var total_buf: [64]u8 = undefined;
            const total_str: []const u8 = std.fmt.bufPrint(&total_buf, "Total Requests: {d}", .{total_count}) catch "Total Requests: 0";

            const stat_w: f32 = @min(220.0, (sieve_card.w - 56.0) * 0.5);
            const blocked_pill = state_mod.Rect{ .x = sieve_card.x + 20.0, .y = sieve_card.y + 56.0, .w = stat_w, .h = 30.0 };
            const total_pill = state_mod.Rect{ .x = blocked_pill.x + stat_w + 12.0, .y = sieve_card.y + 56.0, .w = stat_w, .h = 30.0 };
            self.drawRoundedRect(blocked_pill, 6.0, state_mod.Color.pill_bg, 1.0, state_mod.Color.accent_amber);
            self.drawText(blocked_str, blocked_pill.x + 12.0, blocked_pill.y + 7.0, state_mod.Color.text_gold, 0.80);
            self.drawRoundedRect(total_pill, 6.0, state_mod.Color.pill_bg, 1.0, state_mod.Color.border_subtle);
            self.drawText(total_str, total_pill.x + 12.0, total_pill.y + 7.0, state_mod.Color.text_white, 0.80);

            const recent_domain = state.getLastWebDomain();
            var domain_buf: [128]u8 = undefined;
            const domain_label: []const u8 = if (recent_domain.len > 0)
                (std.fmt.bufPrint(&domain_buf, "Recent site: {s}", .{recent_domain[0..@min(recent_domain.len, 64)]}) catch "Recent site")
            else
                "Recent site: No web domain visited yet";
            self.drawText(domain_label, sieve_card.x + 20.0, sieve_card.y + 106.0, state_mod.Color.text_white, 0.82);

            const stog = state.layout.settings_sieve_toggle_rect;
            const stog_hov = state.settings_sieve_toggle_hovered;
            const has_domain = recent_domain.len > 0;
            const sieve_on = has_domain and state.sieve_domain_enabled;
            const stog_border = if (!has_domain)
                state_mod.Color.border_subtle
            else if (sieve_on)
                state_mod.Color.dot_maximize
            else
                state_mod.Color.dot_close;
            const stog_bg = if (stog_hov and has_domain) state_mod.Color.hover_bg else state_mod.Color.pill_bg;
            self.drawRoundedRect(stog, 6.0, stog_bg, 1.2, stog_border);
            const stog_text: []const u8 = if (!has_domain) "No Site" else if (sieve_on) "Shield: ON" else "Shield: OFF";
            const stog_text_col = if (!has_domain)
                state_mod.Color.text_muted
            else if (sieve_on)
                state_mod.Color.dot_maximize
            else
                state_mod.Color.dot_close;
            self.drawText(stog_text, stog.x + 16.0, stog.y + 9.0, stog_text_col, 0.82);

            // Section 2: Appearance (Web Dark Mode)
            const app_card = state.layout.settings_appearance_card_rect;
            self.drawDropShadow(app_card, 10.0, 4.0, 10.0, 0.35);
            self.drawGlassCard(app_card, 10.0, state_mod.Color.sidebar_bg, 1.0, state_mod.Color.border_subtle);
            self.drawText("Appearance", app_card.x + 20.0, app_card.y + 18.0, state_mod.Color.text_gold, 1.0);
            self.drawText("Web Dark Mode (prefers-color-scheme: dark)", app_card.x + 20.0, app_card.y + 44.0, state_mod.Color.text_muted, 0.80);

            const dtog = state.layout.settings_dark_mode_toggle_rect;
            const dtog_hov = state.settings_dark_mode_hovered;
            const dtog_border = if (state.web_dark_mode or dtog_hov) state_mod.Color.accent_amber else state_mod.Color.border_subtle;
            const dtog_bg = if (dtog_hov) state_mod.Color.hover_bg else state_mod.Color.pill_bg;
            self.drawRoundedRect(dtog, 6.0, dtog_bg, 1.2, dtog_border);
            self.drawText(
                if (state.web_dark_mode) @as([]const u8, "Dark: ON") else @as([]const u8, "Dark: OFF"),
                dtog.x + 24.0,
                dtog.y + 9.0,
                if (state.web_dark_mode) state_mod.Color.text_gold else state_mod.Color.text_muted,
                0.82,
            );

            // Section 3: Search Engine
            const eng_card = state.layout.settings_search_card_rect;
            self.drawDropShadow(eng_card, 10.0, 4.0, 10.0, 0.35);
            self.drawGlassCard(eng_card, 10.0, state_mod.Color.sidebar_bg, 1.0, state_mod.Color.border_subtle);
            self.drawText("Search Engine", eng_card.x + 20.0, eng_card.y + 16.0, state_mod.Color.text_gold, 1.0);
            self.drawText("Default engine for omnibar and Start Page queries", eng_card.x + 20.0, eng_card.y + 36.0, state_mod.Color.text_muted, 0.76);

            const engine_defs = [_]struct { eng: state_mod.SearchEngine, label: []const u8 }{
                .{ .eng = .google, .label = "Google" },
                .{ .eng = .duckduckgo, .label = "DuckDuckGo" },
                .{ .eng = .brave, .label = "Brave Search" },
            };
            for (engine_defs, 0..) |item, i| {
                const erect = state.layout.settings_engine_rects[i];
                const selected = (state.search_engine == item.eng);
                const hov = state.settings_engine_hovered[i];
                self.drawRoundedRect(
                    erect,
                    6.0,
                    if (selected or hov) state_mod.Color.hover_bg else state_mod.Color.pill_bg,
                    if (selected) 1.5 else 1.0,
                    if (selected) state_mod.Color.accent_amber else if (hov) state_mod.Color.border_pill else state_mod.Color.border_subtle,
                );
                self.drawText(
                    item.label,
                    erect.x + 16.0,
                    erect.y + 9.0,
                    if (selected) state_mod.Color.text_gold else state_mod.Color.text_white,
                    0.82,
                );
            }

            // Section 4: Browser Data & Cookie Import
            const cookies_card = state.layout.settings_cookies_card_rect;
            self.drawDropShadow(cookies_card, 10.0, 4.0, 10.0, 0.35);
            self.drawGlassCard(cookies_card, 10.0, state_mod.Color.sidebar_bg, 1.0, state_mod.Color.border_subtle);
            self.drawText("Browser Data & Cookies", cookies_card.x + 20.0, cookies_card.y + 16.0, state_mod.Color.text_gold, 1.0);
            self.drawText("Import session cookies from installed browsers", cookies_card.x + 20.0, cookies_card.y + 36.0, state_mod.Color.text_muted, 0.76);

            const brave_imp = state.layout.settings_import_brave_rect;
            const brave_hov = state.settings_import_brave_hovered;
            self.drawRoundedRect(
                brave_imp,
                6.0,
                if (brave_hov) state_mod.Color.hover_bg else state_mod.Color.pill_bg,
                1.0,
                if (brave_hov) state_mod.Color.accent_amber else state_mod.Color.border_pill,
            );
            self.drawText("Import Cookies from Brave", brave_imp.x + 12.0, brave_imp.y + 9.0, state_mod.Color.text_white, 0.78);

            const ff_imp = state.layout.settings_import_firefox_rect;
            const ff_hov = state.settings_import_firefox_hovered;
            self.drawRoundedRect(
                ff_imp,
                6.0,
                if (ff_hov) state_mod.Color.hover_bg else state_mod.Color.pill_bg,
                1.0,
                if (ff_hov) state_mod.Color.accent_amber else state_mod.Color.border_pill,
            );
            self.drawText("Import Cookies from Firefox", ff_imp.x + 12.0, ff_imp.y + 9.0, state_mod.Color.text_white, 0.78);

            const import_status = state.getCookieImportStatus();
            if (import_status.len > 0) {
                const status_col = if (state.cookie_import_status_is_error)
                    state_mod.Color.dot_close
                else
                    state_mod.Color.dot_maximize;
                self.drawText(import_status, cookies_card.x + 20.0, cookies_card.y + 100.0, status_col, 0.78);
            }
        } else {
            // ── 1. Start Page Viewport Canvas (zawra://start) ────────────────────────
            // Draw glowing dark cybernetic circuit board texture across viewport
            self.drawTexturedQuad(vp, font.AtlasUV.circuit_bg, .{ 1.0, 1.0, 1.0, 1.0 }, 0.0);

            // Ambient warm radial amber glow behind 3D hero emblem
            self.drawRadialGlow(state.layout.start_logo_rect, 48.0, state_mod.Color.accent_amber, 55.0);

            // 3D Hero Emblem (~96x96)
            self.drawTexturedQuad(state.layout.start_logo_rect, font.AtlasUV.hero_emblem, .{ 1.0, 1.0, 1.0, 1.0 }, 0.0);

            // Centered Bold Typography: "Z A W R A"
            self.drawText("Z A W R A", state.layout.start_title_pos[0], state.layout.start_title_pos[1], state_mod.Color.text_white, 2.0);

            // Recessed Search HUD Container (interactive with active focus halo & border)
            const hud = state.layout.start_search_rect;
            if (state.focus == .search_hud) {
                self.drawHalo(hud, 8.0, state_mod.Color.accent_amber, 6.0);
                self.drawRoundedRect(hud, 8.0, .{ 0.04, 0.06, 0.10, 0.96 }, 1.5, state_mod.Color.accent_amber);
            } else {
                self.drawDropShadow(hud, 8.0, 4.0, 10.0, 0.45);
                self.drawRoundedRect(hud, 8.0, .{ 0.04, 0.06, 0.10, 0.94 }, 1.0, .{ 1.0, 1.0, 1.0, 0.10 });
            }
            self.drawSearchIcon(state.layout.start_search_icon_rect);

            // Render typed search query or placeholder + cursor
            const search_text = state.search_hud_input.getText();
            const tx = state.layout.start_search_text_pos[0];
            const ty = state.layout.start_search_text_pos[1];
            if (search_text.len > 0) {
                self.drawText(search_text, tx, ty, state_mod.Color.text_white, 0.85);
                if (state.focus == .search_hud) {
                    const tw = font.getTextWidth(search_text, 0.85);
                    self.drawText("|", tx + tw + 2.0, ty, state_mod.Color.accent_amber, 0.85);
                }
            } else {
                if (state.focus == .search_hud) {
                    self.drawText("|", tx, ty, state_mod.Color.accent_amber, 0.85);
                    self.drawText(state.search_hud_input.placeholder, tx + 8.0, ty, state_mod.Color.text_muted, 0.85);
                } else {
                    self.drawText(state.search_hud_input.placeholder, tx, ty, state_mod.Color.text_muted, 0.85);
                }
            }

            // Embedded Pill Toggles inside Search HUD:
            // Google Pill
            const gp = state.layout.pill_google_rect;
            if (state.search_engine == .google) {
                self.drawHalo(gp, 14.0, state_mod.Color.accent_amber, 6.0);
                self.drawRoundedRect(gp, 14.0, .{ 0.90, 0.60, 0.22, 0.16 }, 1.5, state_mod.Color.accent_amber);
                self.drawText("Google", gp.x + 15.0, gp.y + 7.0, state_mod.Color.text_white, 0.8);
            } else {
                self.drawRoundedRect(gp, 14.0, .{ 1.0, 1.0, 1.0, 0.04 }, 1.0, state_mod.Color.border_subtle);
                self.drawText("Google", gp.x + 15.0, gp.y + 7.0, state_mod.Color.text_muted, 0.8);
            }

            // DuckDuckGo Pill
            const dp = state.layout.pill_duck_rect;
            if (state.search_engine == .duckduckgo) {
                self.drawHalo(dp, 14.0, state_mod.Color.accent_amber, 6.0);
                self.drawRoundedRect(dp, 14.0, .{ 0.90, 0.60, 0.22, 0.16 }, 1.5, state_mod.Color.accent_amber);
                self.drawText("DuckDuckGo", dp.x + 10.0, dp.y + 7.0, state_mod.Color.text_white, 0.8);
            } else {
                self.drawRoundedRect(dp, 14.0, .{ 1.0, 1.0, 1.0, 0.04 }, 1.0, state_mod.Color.border_subtle);
                self.drawText("DuckDuckGo", dp.x + 10.0, dp.y + 7.0, state_mod.Color.text_muted, 0.8);
            }

            // 4 Neumorphic Glass Quick-Dial Cards
            const card_data = [_]struct { title: []const u8, uv: font.AtlasUV }{
                .{ .title = "GitHub", .uv = font.AtlasUV.icon_github },
                .{ .title = "Rust Docs", .uv = font.AtlasUV.icon_rust },
                .{ .title = "Wayland Specs", .uv = font.AtlasUV.icon_wayland },
                .{ .title = "Hajr Dev", .uv = font.AtlasUV.icon_hajr },
            };

            for (card_data, 0..) |cinfo, i| {
                const srect = state.layout.shortcut_rects[i];
                const shover = state.shortcuts[i].hovered;

                // Soft drop shadow
                self.drawDropShadow(srect, 12.0, 6.0, 12.0, 0.4);

                // Neumorphic glass card (frosted translucent glass fill + beveled top-left rim highlight)
                self.drawGlassCard(
                    srect,
                    12.0,
                    if (shover) .{ 1.0, 1.0, 1.0, 0.09 } else .{ 1.0, 1.0, 1.0, 0.05 },
                    1.0,
                    if (shover) state_mod.Color.accent_amber else .{ 1.0, 1.0, 1.0, 0.15 },
                );

                // Centered icon (36x36)
                const icon_x = srect.x + (srect.w - 36.0) * 0.5;
                const icon_y = srect.y + 16.0;
                self.drawTexturedQuad(state_mod.Rect{ .x = icon_x, .y = icon_y, .w = 36.0, .h = 36.0 }, cinfo.uv, .{ 1.0, 1.0, 1.0, 1.0 }, 0.0);

                // Centered title below icon
                const tw = font.getTextWidth(cinfo.title, 0.82);
                const tx_c = srect.x + (srect.w - tw) * 0.5;
                self.drawText(cinfo.title, tx_c, srect.y + 68.0, if (shover) state_mod.Color.text_gold else state_mod.Color.text_white, 0.82);
            }

            // Bottom Right Icons: ✨ Sparkle & Toggle
            self.drawTexturedQuad(state.layout.sparkle_icon_rect, font.AtlasUV.icon_sparkle, .{ 1.0, 1.0, 1.0, 0.85 }, 0.0);
            self.drawTexturedQuad(state.layout.toggle_icon_rect, font.AtlasUV.icon_toggle, .{ 1.0, 1.0, 1.0, 0.85 }, 0.0);
        }

        // ── 2. Sidebar Background & Border ───────────────────────────────────────────
        self.drawRoundedRect(
            state.layout.sidebar_rect,
            0.0,
            state_mod.Color.sidebar_bg,
            1.0,
            state_mod.Color.border_subtle,
        );

        if (state.sidebar_collapsed) {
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
            const crect = state.layout.collapse_btn_rect;
            const c_bg = if (state.collapse_btn_hovered) state_mod.Color.hover_bg else state_mod.Color.bg_dark;
            const c_border = if (state.collapse_btn_hovered) state_mod.Color.border_pill else state_mod.Color.border_subtle;
            self.drawRoundedRect(crect, 4.0, c_bg, 1.0, c_border);
            self.drawText(">", crect.x + 9.0, crect.y + 6.0, if (state.collapse_btn_hovered) state_mod.Color.text_gold else state_mod.Color.text_muted, 0.85);
        } else {
        // ── 3. Window Control Dots (12px diameter) ──────────────────────────────────
        const dot_r = 6.0;
        self.drawRoundedRect(state.layout.dot_close_rect, dot_r, state_mod.Color.dot_close, 0.0, .{ 0, 0, 0, 0 });
        self.drawRoundedRect(state.layout.dot_minimize_rect, dot_r, state_mod.Color.dot_minimize, 0.0, .{ 0, 0, 0, 0 });
        self.drawRoundedRect(state.layout.dot_maximize_rect, dot_r, state_mod.Color.dot_maximize, 0.0, .{ 0, 0, 0, 0 });

        // ── 4. Header Area (Zawra emblem ~26x26 + bold white "Zawra") ────────────────
        self.drawTexturedQuad(state.layout.header_logo_rect, font.AtlasUV.logo_sidebar, .{ 1.0, 1.0, 1.0, 1.0 }, 0.0);
        self.drawText("Zawra", state.layout.header_title_pos[0], state.layout.header_title_pos[1], state_mod.Color.text_white, 1.25);

        // ── 5. Nav Cluster: Back ←, Forward →, Reload ↻ ─────────────────────────────
        const back_bg = if (state.nav_back_hovered) state_mod.Color.hover_bg else state_mod.Color.bg_dark;
        const back_border = if (state.nav_back_hovered) state_mod.Color.accent_amber else state_mod.Color.border_subtle;
        const back_text = if (state.nav_back_hovered) state_mod.Color.text_gold else (if (state.can_go_back) state_mod.Color.text_main else state_mod.Color.text_muted);
        self.drawRoundedRect(state.layout.nav_back_rect, 4.0, back_bg, 1.0, back_border);
        self.drawText("<", state.layout.nav_back_rect.x + 8.0, state.layout.nav_back_rect.y + 4.0, back_text, 0.85);

        const fwd_bg = if (state.nav_fwd_hovered) state_mod.Color.hover_bg else state_mod.Color.bg_dark;
        const fwd_border = if (state.nav_fwd_hovered) state_mod.Color.accent_amber else state_mod.Color.border_subtle;
        const fwd_text = if (state.nav_fwd_hovered) state_mod.Color.text_gold else (if (state.can_go_forward) state_mod.Color.text_main else state_mod.Color.text_muted);
        self.drawRoundedRect(state.layout.nav_fwd_rect, 4.0, fwd_bg, 1.0, fwd_border);
        self.drawText(">", state.layout.nav_fwd_rect.x + 8.0, state.layout.nav_fwd_rect.y + 4.0, fwd_text, 0.85);

        const reload_bg = if (state.nav_reload_hovered) state_mod.Color.hover_bg else state_mod.Color.bg_dark;
        const reload_border = if (state.nav_reload_hovered) state_mod.Color.accent_amber else state_mod.Color.border_subtle;
        const reload_text = if (state.nav_reload_hovered) state_mod.Color.text_gold else state_mod.Color.text_main;
        self.drawRoundedRect(state.layout.nav_reload_rect, 4.0, reload_bg, 1.0, reload_border);
        self.drawText("r", state.layout.nav_reload_rect.x + 8.0, state.layout.nav_reload_rect.y + 4.0, reload_text, 0.85);

        // ── 6. Omnibar / Address Container ──────────────────────────────────────────
        const active_is_private = if (active_tab) |t| t.is_private else false;
        const omnibar_fill = if (active_is_private) [4]f32{ 0.085, 0.055, 0.145, 1.0 } else state_mod.Color.bg_dark;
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
            const pbadge = state_mod.Rect{
                .x = state.layout.omnibar_rect.x + 7.0,
                .y = state.layout.omnibar_rect.y + 8.0,
                .w = 22.0,
                .h = 18.0,
            };
            self.drawRoundedRect(pbadge, 5.0, state_mod.Color.private_bg, 1.0, state_mod.Color.private_violet);
            self.drawText("P", pbadge.x + 7.0, pbadge.y + 2.0, state_mod.Color.private_text, 0.72);
        } else {
            self.drawSearchIcon(state.layout.search_icon_rect);
        }

        const omnibar_text = state.omnibar.getText();
        if (omnibar_text.len > 0) {
            const max_text_w = state.layout.omnibar_star_rect.x - state.layout.address_text_pos[0] - 6.0;
            const full_w = font.getTextWidth(omnibar_text, 0.82);

            if (state.focus == .omnibar) {
                var start_idx: usize = 0;
                while (start_idx < omnibar_text.len and font.getTextWidth(omnibar_text[start_idx..], 0.82) > max_text_w - 12.0) : (start_idx += 1) {}
                const visible_text = omnibar_text[start_idx..];
                self.drawText(visible_text, state.layout.address_text_pos[0], state.layout.address_text_pos[1], state_mod.Color.text_white, 0.82);
                const otw = font.getTextWidth(visible_text, 0.82);
                self.drawText("|", state.layout.address_text_pos[0] + otw + 2.0, state.layout.address_text_pos[1], state_mod.Color.accent_amber, 0.82);
            } else {
                if (full_w <= max_text_w) {
                    self.drawText(omnibar_text, state.layout.address_text_pos[0], state.layout.address_text_pos[1], state_mod.Color.text_white, 0.82);
                } else {
                    const ellipsis_w = font.getTextWidth("...", 0.82);
                    var end_idx: usize = omnibar_text.len;
                    while (end_idx > 0 and font.getTextWidth(omnibar_text[0..end_idx], 0.82) + ellipsis_w > max_text_w) : (end_idx -= 1) {}
                    var trunc_buf: [256]u8 = undefined;
                    const fit_len = @min(end_idx, 250);
                    @memcpy(trunc_buf[0..fit_len], omnibar_text[0..fit_len]);
                    @memcpy(trunc_buf[fit_len .. fit_len + 3], "...");
                    self.drawText(trunc_buf[0 .. fit_len + 3], state.layout.address_text_pos[0], state.layout.address_text_pos[1], state_mod.Color.text_white, 0.82);
                }
            }
        } else {
            if (state.focus == .omnibar) {
                self.drawText("|", state.layout.address_text_pos[0], state.layout.address_text_pos[1], state_mod.Color.accent_amber, 0.82);
                self.drawText(state.omnibar.placeholder, state.layout.address_text_pos[0] + 8.0, state.layout.address_text_pos[1], state_mod.Color.text_muted, 0.82);
            } else {
                self.drawText(state.omnibar.placeholder, state.layout.address_text_pos[0], state.layout.address_text_pos[1], state_mod.Color.text_muted, 0.82);
            }
        }

        // Omnibar Bookmark Star Toggle Indicator (copper-amber #e59a38 when bookmarked)
        const star_color = if (state.is_current_bookmarked)
            state_mod.Color.accent_amber
        else if (state.omnibar_star_hovered)
            state_mod.Color.text_gold
        else
            state_mod.Color.text_muted;
        self.drawStarIcon(state.layout.omnibar_star_rect, state.is_current_bookmarked, star_color);

        // ── 6b. Find in Page Bar (inside sidebar, x < 260) ─────────────────────────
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
                var start_idx: usize = 0;
                while (start_idx < find_text.len and font.getTextWidth(find_text[start_idx..], 0.78) > max_find_w - 8.0) : (start_idx += 1) {}
                const vis = find_text[start_idx..];
                self.drawText(vis, ftx, fty, state_mod.Color.text_white, 0.78);
                if (f_focused) {
                    const fw = font.getTextWidth(vis, 0.78);
                    self.drawText("|", ftx + fw + 1.0, fty, state_mod.Color.accent_amber, 0.78);
                }
            } else {
                if (f_focused) {
                    self.drawText("|", ftx, fty, state_mod.Color.accent_amber, 0.78);
                    self.drawText("Find in page...", ftx + 7.0, fty, state_mod.Color.text_muted, 0.75);
                } else {
                    self.drawText("Find in page...", ftx, fty, state_mod.Color.text_muted, 0.75);
                }
            }
            const prev_r = state.layout.find_prev_rect;
            self.drawRoundedRect(prev_r, 4.0, state_mod.Color.pill_bg, 1.0, state_mod.Color.border_subtle);
            self.drawText("<", prev_r.x + 5.0, prev_r.y + 2.0, state_mod.Color.text_gold, 0.75);
            const next_r = state.layout.find_next_rect;
            self.drawRoundedRect(next_r, 4.0, state_mod.Color.pill_bg, 1.0, state_mod.Color.border_subtle);
            self.drawText(">", next_r.x + 5.0, next_r.y + 2.0, state_mod.Color.text_gold, 0.75);
            const close_r = state.layout.find_close_rect;
            self.drawRoundedRect(close_r, 4.0, state_mod.Color.pill_bg, 1.0, state_mod.Color.border_subtle);
            self.drawText("x", close_r.x + 5.0, close_r.y + 2.0, state_mod.Color.text_muted, 0.75);
        }

        // ── 7. Navigation Explore Section ───────────────────────────────────────────
        self.drawText("Explore", state.layout.explore_heading_pos[0], state.layout.explore_heading_pos[1], state_mod.Color.text_muted, 0.75);

        for (state.explore_items, 0..) |item, i| {
            if (i < 4) {
                const irect = state.layout.explore_item_rects[i];
                if (item.active) {
                    self.drawRoundedRect(irect, 6.0, state_mod.Color.active_bg, 0.0, .{ 0, 0, 0, 0 });
                } else if (item.hovered) {
                    self.drawRoundedRect(irect, 6.0, state_mod.Color.hover_bg, 0.0, .{ 0, 0, 0, 0 });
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
                        const tw = font.getTextWidth(cnt_str, 0.72);
                        self.drawText(cnt_str, badge_rect.x + (badge_rect.w - tw) * 0.5, badge_rect.y + 2.0, state_mod.Color.accent_amber, 0.72);
                    }
                }
            }
        }

        // ── 8. Tabs Section ─────────────────────────────────────────────────────────
        self.drawText("Tabs", state.layout.tabs_heading_pos[0], state.layout.tabs_heading_pos[1], state_mod.Color.text_muted, 0.75);

        // Interactive [+] button next to Tabs heading
        const plus_rect = state.layout.tab_new_btn_rect;
        const plus_bg = if (state.tab_new_btn_hovered) state_mod.Color.hover_bg else state_mod.Color.pill_bg;
        const plus_border = if (state.tab_new_btn_hovered) state_mod.Color.accent_amber else state_mod.Color.border_subtle;
        self.drawRoundedRect(plus_rect, 4.0, plus_bg, 1.0, plus_border);
        self.drawText("+", plus_rect.x + 8.0, plus_rect.y + 2.0, if (state.tab_new_btn_hovered) state_mod.Color.text_gold else state_mod.Color.text_white, 0.85);

        for (state.tabs.items, 0..) |tab, i| {
            if (i < state.layout.tab_count) {
                const trect = state.layout.tab_rects[i];
                const crect = state.layout.tab_close_rects[i];

                if (tab.active) {
                    if (tab.is_private) {
                        // Active Private Tab Capsule with violet halo outline (#a855f7)
                        self.drawHalo(trect, 8.0, state_mod.Color.private_violet, 6.0);
                        self.drawRoundedRect(trect, 8.0, state_mod.Color.private_bg, 1.5, state_mod.Color.private_violet);
                    } else {
                        // Active Tab Capsule with glowing copper/amber halo outline (#e59a38)
                        self.drawHalo(trect, 8.0, state_mod.Color.accent_amber, 6.0);
                        self.drawRoundedRect(trect, 8.0, .{ 0.90, 0.60, 0.22, 0.15 }, 1.5, state_mod.Color.accent_amber);
                    }
                } else {
                    // Inactive tabs: subtle rounded rectangle pills with dark or violet borders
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
                    self.drawRoundedRect(p_rect, 4.0, state_mod.Color.private_bg, 1.0, state_mod.Color.private_violet);
                    self.drawText("[P]", p_rect.x + 3.0, p_rect.y + 2.0, state_mod.Color.private_text, 0.68);
                    title_x = p_rect.x + p_rect.w + 5.0;
                }

                // Tab Title (pixel-measured and truncated to fit before close button)
                const col = if (tab.active) state_mod.Color.text_white else (if (tab.hovered) state_mod.Color.text_white else state_mod.Color.text_muted);
                const title = tab.getTitle();
                const max_title_w = crect.x - title_x - 6.0;
                if (font.getTextWidth(title, 0.8) <= max_title_w) {
                    self.drawText(title, title_x, trect.y + 8.0, col, 0.8);
                } else {
                    const ellipsis_w = font.getTextWidth("...", 0.8);
                    var end_idx: usize = title.len;
                    while (end_idx > 0 and font.getTextWidth(title[0..end_idx], 0.8) + ellipsis_w > max_title_w) : (end_idx -= 1) {}
                    var t_buf: [128]u8 = undefined;
                    const fit_len = @min(end_idx, 120);
                    @memcpy(t_buf[0..fit_len], title[0..fit_len]);
                    @memcpy(t_buf[fit_len .. fit_len + 3], "...");
                    self.drawText(t_buf[0 .. fit_len + 3], title_x, trect.y + 8.0, col, 0.8);
                }

                // Tab [x] Close button
                const close_bg = if (tab.close_hovered) state_mod.Color.tab_close_hover_bg else .{ 0, 0, 0, 0 };
                const close_border = if (tab.close_hovered) state_mod.Color.dot_close else .{ 0, 0, 0, 0 };
                self.drawRoundedRect(crect, 3.0, close_bg, if (tab.close_hovered) 1.0 else 0.0, close_border);
                self.drawText("x", crect.x + 4.5, crect.y + 1.0, if (tab.close_hovered) state_mod.Color.text_white else state_mod.Color.text_muted, 0.75);
            }
        }

        // ── 9. Sidebar Footer: History, Settings, Collapse ─────────────────────────
        // History button
        const hrect = state.layout.history_btn_rect;
        const h_active = state.history_open or state.history_btn_hovered;
        self.drawRoundedRect(hrect, 4.0, if (h_active) state_mod.Color.hover_bg else state_mod.Color.bg_dark, 1.0, if (h_active) state_mod.Color.border_pill else state_mod.Color.border_subtle);
        self.drawClockIcon(state_mod.Rect{ .x = hrect.x + 6.0, .y = hrect.y + 7.0, .w = 12.0, .h = 12.0 });
        self.drawText("History", hrect.x + 22.0, hrect.y + 6.0, if (h_active) state_mod.Color.text_gold else state_mod.Color.text_muted, 0.75);

        // Settings button
        const srect = state.layout.settings_btn_rect;
        const s_active = is_settings or state.settings_btn_hovered;
        self.drawRoundedRect(
            srect,
            4.0,
            if (s_active) state_mod.Color.hover_bg else state_mod.Color.bg_dark,
            1.0,
            if (s_active) state_mod.Color.border_pill else state_mod.Color.border_subtle,
        );
        self.drawText("Settings", srect.x + 10.0, srect.y + 6.0, if (s_active) state_mod.Color.text_gold else state_mod.Color.text_muted, 0.75);

        // Collapse button (Ctrl+B)
        const crect = state.layout.collapse_btn_rect;
        const c_bg = if (state.collapse_btn_hovered) state_mod.Color.hover_bg else state_mod.Color.bg_dark;
        const c_border = if (state.collapse_btn_hovered) state_mod.Color.border_pill else state_mod.Color.border_subtle;
        self.drawRoundedRect(crect, 4.0, c_bg, 1.0, c_border);
        self.drawText("Collapse", crect.x + 8.0, crect.y + 6.0, if (state.collapse_btn_hovered) state_mod.Color.text_gold else state_mod.Color.text_muted, 0.75);

        // ── 9b. Omnibar Autocomplete Suggestion List (inside sidebar, x < 260) ─────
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
                    self.drawRoundedRect(irect, 6.0, state_mod.Color.pill_bg, 0.0, .{ 0, 0, 0, 0 });
                }
                const src_tag: []const u8 = if (item.source == .bookmark) "*" else "H";
                const src_col = if (item.source == .bookmark) state_mod.Color.accent_amber else state_mod.Color.text_muted;
                self.drawText(src_tag, irect.x + 6.0, irect.y + 4.0, src_col, 0.74);
                const t_full = item.getTitle();
                const t_slice = if (t_full.len > 24) t_full[0..24] else t_full;
                self.drawText(t_slice, irect.x + 18.0, irect.y + 3.0, if (is_sel or is_hov) state_mod.Color.text_gold else state_mod.Color.text_white, 0.74);
                const u_full = item.getUrl();
                const u_slice = if (u_full.len > 28) u_full[0..28] else u_full;
                self.drawText(u_slice, irect.x + 18.0, irect.y + 18.0, state_mod.Color.text_muted, 0.64);
            }
        }
        }

        // ── 10. Slide-out Glassmorphic History Drawer ───────────────────────────────
        if (state.history_open) {
            const drect = state.layout.history_drawer_rect;

            // Frosted glass background
            self.drawGlassCard(drect, 0.0, state_mod.Color.sidebar_bg, 1.0, state_mod.Color.border_pill);

            // Drawer Header
            self.drawClockIcon(state_mod.Rect{ .x = drect.x + 16.0, .y = 18.0, .w = 14.0, .h = 14.0 });
            self.drawText("Browsing History", drect.x + 36.0, 18.0, state_mod.Color.text_white, 1.0);
            self.drawText("Recent visits from BrowserDB", drect.x + 16.0, 42.0, state_mod.Color.text_muted, 0.72);

            // Clear 1h & Clear All buttons in drawer header
            const d1h = state.layout.history_drawer_clear_1h_rect;
            self.drawRoundedRect(d1h, 4.0, state_mod.Color.pill_bg, 1.0, state_mod.Color.border_subtle);
            self.drawText("1h", d1h.x + 7.0, d1h.y + 4.0, state_mod.Color.text_muted, 0.75);

            const dall = state.layout.history_drawer_clear_all_rect;
            self.drawRoundedRect(dall, 4.0, state_mod.Color.pill_bg, 1.0, state_mod.Color.border_subtle);
            self.drawText("Clear", dall.x + 8.0, dall.y + 4.0, state_mod.Color.text_muted, 0.75);

            // Close button
            const close_rect = state.layout.history_close_btn_rect;
            self.drawRoundedRect(
                close_rect,
                4.0,
                if (state.history_close_hovered) state_mod.Color.tab_close_hover_bg else state_mod.Color.pill_bg,
                1.0,
                state_mod.Color.border_subtle,
            );
            self.drawText("x", close_rect.x + 6.0, close_rect.y + 3.0, state_mod.Color.text_white, 0.85);

            // Divider line
            self.drawRoundedRect(
                state_mod.Rect{ .x = drect.x + 14.0, .y = 62.0, .w = drect.w - 28.0, .h = 1.0 },
                0.0,
                state_mod.Color.border_subtle,
                0.0,
                .{ 0, 0, 0, 0 },
            );

            // History entries
            if (state.history_items.items.len == 0) {
                self.drawText("No browsing history recorded yet.", drect.x + 16.0, 80.0, state_mod.Color.text_muted, 0.8);
            } else {
                for (state.history_items.items, 0..) |item, i| {
                    if (i < state.layout.history_item_count) {
                        const irect = state.layout.history_item_rects[i];
                        const hovered = item.hovered;

                        self.drawRoundedRect(
                            irect,
                            6.0,
                            if (hovered) state_mod.Color.hover_bg else state_mod.Color.pill_bg,
                            1.0,
                            if (hovered) state_mod.Color.border_pill else state_mod.Color.border_subtle,
                        );

                        // Selective delete [x] button on drawer row
                        const d_del = state.layout.history_drawer_item_delete_rects[i];
                        self.drawRoundedRect(d_del, 4.0, state_mod.Color.bg_dark, 1.0, state_mod.Color.border_subtle);
                        self.drawText("x", d_del.x + 6.0, d_del.y + 3.0, state_mod.Color.text_muted, 0.75);

                        // Truncate title if long
                        const title_slice = if (item.title.len > 34) item.title[0..34] else item.title;
                        self.drawText(
                            title_slice,
                            irect.x + 10.0,
                            irect.y + 6.0,
                            if (hovered) state_mod.Color.text_gold else state_mod.Color.text_white,
                            0.8,
                        );

                        // Truncate URL if long
                        const url_slice = if (item.url.len > 38) item.url[0..38] else item.url;
                        self.drawText(url_slice, irect.x + 10.0, irect.y + 24.0, state_mod.Color.accent_amber, 0.7);
                    }
                }
            }
        }

        // ── 11. Floating Notification Pill (bottom right in viewport) ───────────────
        if (state.layout.notification_visible) {
            const nrect = state.layout.notification_rect;
            self.drawRoundedRect(nrect, 19.0, state_mod.Color.sidebar_bg, 1.0, state_mod.Color.border_pill);
            self.drawText(state.notification_text, nrect.x + 16.0, nrect.y + 11.0, state_mod.Color.text_main, 0.85);
        }

        // ── 12. Upload Vertices and Submit Draw Passes ────────────────────────────────
        const ui_vertex_count_usize: usize = @min(self.vertices.items.len, @as(usize, 16384));
        const remaining_verts: usize = 16384 - ui_vertex_count_usize;
        const fav_vertex_count_usize: usize = @min(self.favicon_vertices.items.len, remaining_verts);
        if (fav_vertex_count_usize > 0) {
            self.vertices.appendSlice(self.allocator, self.favicon_vertices.items[0..fav_vertex_count_usize]) catch {};
        }
        const total_vertices: usize = @min(self.vertices.items.len, @as(usize, 16384));
        if (total_vertices > 0) {
            const upload_bytes: usize = total_vertices * @sizeOf(font.UIVertex);
            _ = zgraphics.ZG_UploadBuffer(
                self.surface,
                self.vertex_buffer,
                self.vertices.items.ptr,
                upload_bytes,
            );

            const cmd = zgraphics.ZG_BeginCommandBuffer(self.surface) orelse return;

            // Clear color to main dark background
            zgraphics.ZG_CmdClearColor(
                cmd,
                state_mod.Color.bg_dark[0],
                state_mod.Color.bg_dark[1],
                state_mod.Color.bg_dark[2],
                1.0,
            );

            zgraphics.ZG_CmdBindPipeline(cmd, self.pipeline);

            // Pass screen dimensions via push constants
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
            const fav_draw_count: u32 = @intCast(total_vertices - ui_vertex_count_usize);

            if (wpe_vertex_count > 0 and active_tex != null) {
                // Pass 1: Bind WPE DMA-BUF texture to slot 0 and draw viewport quad
                zgraphics.ZG_BindTexture(cmd, active_tex.?, 0);
                zgraphics.ZG_CmdDraw(cmd, wpe_vertex_count, 1, 0, 0);

                // Pass 2: Bind Font Atlas texture to slot 0 and draw UI elements
                const ui_pass_count: u32 = ui_draw_count - wpe_vertex_count;
                if (ui_pass_count > 0) {
                    zgraphics.ZG_BindTexture(cmd, self.font_texture, 0);
                    zgraphics.ZG_CmdDraw(cmd, ui_pass_count, 1, wpe_vertex_count, 0);
                }
            } else if (ui_draw_count > 0) {
                // Pass 2: Bind Font Atlas texture to slot 0 and draw all UI quads
                zgraphics.ZG_BindTexture(cmd, self.font_texture, 0);
                zgraphics.ZG_CmdDraw(cmd, ui_draw_count, 1, 0, 0);
            }

            // Pass 3: Bind Favicon Atlas texture to slot 0 and draw tab favicons
            if (fav_draw_count > 0) {
                zgraphics.ZG_BindTexture(cmd, self.favicon_texture, 0);
                zgraphics.ZG_CmdDraw(cmd, fav_draw_count, 1, ui_draw_count, 0);
            }

            zgraphics.ZG_SubmitCommandBuffer(self.surface, cmd);
            zgraphics.ZG_SwapBuffers(self.surface);
        }
    }
};
