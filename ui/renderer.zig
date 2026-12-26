const std = @import("std");
const zgraphics = @import("lib");
const shaders = @import("shaders");
const font = @import("font.zig");
const state_mod = @import("state.zig");
const draw_list_mod = @import("renderer/draw_list.zig");
const zui_bridge_mod = @import("zui_bridge.zig");

pub const DrawList = draw_list_mod.DrawList;
pub const DrawCmd = draw_list_mod.DrawCmd;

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
    uploaded_favicon_gen: [16]u32 = @splat(0),

    draw_list: DrawList,
    zui_bridge: ?*zui_bridge_mod.ZuiBridge = null,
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

        var zero_fav_atlas: [128 * 128 * 4]u8 = @splat(0);
        _ = zgraphics.ZG_UploadTexture(surface, favicon_texture, &zero_fav_atlas, zero_fav_atlas.len);
        _ = zgraphics.ZG_SetTextureParams(surface, favicon_texture, 1, 1, 1, 1); // LINEAR, CLAMP_TO_EDGE

        // 5. Create vertex buffer (supports up to 16384 vertices = ~2730 quads)
        const vb_size: usize = draw_list_mod.MAX_VERTICES * @sizeOf(font.UIVertex);
        const vertex_buffer = zgraphics.ZG_CreateBuffer(surface, vb_size, .Vertex) orelse return error.BufferCreationFailed;

        // Register texture setter callback with zgraphics
        zgraphics.ZG_RegisterWpeTextureSetter(&wpeTextureCallback);

        var zui_bridge: ?*zui_bridge_mod.ZuiBridge = null;
        if (zui_bridge_mod.isEnabled()) {
            zui_bridge = zui_bridge_mod.ZuiBridge.init(allocator) catch |err| blk: {
                std.debug.print("[ZAWRA-ZUI] ZuiBridge.init failed: {}; falling back to legacy ui/\n", .{err});
                break :blk null;
            };
            if (zui_bridge != null) {
                std.debug.print("[ZAWRA-ZUI] enabled (ZAWRA_ZUI=1)\n", .{});
            }
        }

        return UIRenderer{
            .surface = surface,
            .pipeline = pipeline,
            .vert_module = vert_module,
            .frag_module = frag_module,
            .font_texture = font_texture,
            .favicon_texture = favicon_texture,
            .vertex_buffer = vertex_buffer,
            .draw_list = DrawList.init(allocator),
            .zui_bridge = zui_bridge,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *UIRenderer) void {
        zgraphics.ZG_RegisterWpeTextureSetter(null);
        if (global_ui_renderer == self) {
            global_ui_renderer = null;
        }
        if (self.zui_bridge) |zb| zb.deinit();
        self.draw_list.deinit();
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

    pub fn render(self: *UIRenderer, state: *const state_mod.ShellState) void {
        self.syncFavicons(state);
        if (self.zui_bridge) |zb| {
            self.renderZui(zb, state);
            return;
        }
        self.draw_list.buildFrame(state);
        self.submitFrame(state);
    }

    fn renderZui(self: *UIRenderer, zb: *zui_bridge_mod.ZuiBridge, state: *const state_mod.ShellState) void {
        self.draw_list.vertices.clearRetainingCapacity();
        self.draw_list.favicon_vertices.clearRetainingCapacity();

        // Reserve 6 vertices at index 0 for the WPE viewport textured quad.
        const zero_vert = std.mem.zeroes(font.UIVertex);
        self.draw_list.vertices.appendNTimes(self.allocator, zero_vert, 6) catch |err| {
            std.debug.print("[ZAWRA-ZUI] failed reserving WPE quad verts: {}\n", .{err});
            return;
        };

        const quads = zb.buildAndEmit(state, 1.0) catch |err| {
            std.debug.print("[ZAWRA-ZUI] buildAndEmit failed: {}; falling back to legacy ui/\n", .{err});
            self.draw_list.buildFrame(state);
            self.submitFrame(state);
            return;
        };

        if (zb.takeAtlasRGBA() catch null) |rgba| {
            _ = zgraphics.ZG_UploadTexture(self.surface, self.font_texture, rgba.ptr, rgba.len);
            _ = zgraphics.ZG_SetTextureParams(self.surface, self.font_texture, 1, 1, 1, 1); // LINEAR, CLAMP_TO_EDGE
        }

        zui_bridge_mod.ZuiBridge.appendQuadsAsVertices(quads, &self.draw_list.vertices, self.allocator) catch |err| {
            std.debug.print("[ZAWRA-ZUI] appendQuadsAsVertices failed: {}\n", .{err});
            return;
        };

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
        const active_tex = self.wpe_texture orelse zgraphics.ZG_GetWpeTexture();
        const active_tab = state.getActiveTabConst();
        const active_url = if (active_tab) |tab| tab.getUrl() else "";
        const is_internal = state_mod.isInternalPage(active_url);
        const show_wpe_quad = (active_tex != null and !is_internal and !state.history_open);
        var wpe_vertex_count: u32 = 0;

        if (show_wpe_quad and self.draw_list.vertices.items.len >= 6) {
            const vp = state.layout.viewport_rect;
            const half_w = vp.w * 0.5;
            const half_h = vp.h * 0.5;
            const x0 = vp.x;
            const y0 = vp.y;
            const x1 = vp.x + vp.w;
            const y1 = vp.y + vp.h;
            const params = [4]f32{ 0.0, 0.0, 2.0, 0.0 }; // mode = 2 (textured quad)
            const tint = [4]f32{ 1.0, 1.0, 1.0, 1.0 };
            const bcol = [4]f32{ 0.0, 0.0, 0.0, 0.0 };
            const wpe_verts = [_]font.UIVertex{
                .{ .position = .{ x0, y0 }, .tex_coord = .{ 0.0, 0.0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
                .{ .position = .{ x1, y0 }, .tex_coord = .{ 1.0, 0.0 }, .local_pos = .{ half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
                .{ .position = .{ x1, y1 }, .tex_coord = .{ 1.0, 1.0 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
                .{ .position = .{ x0, y0 }, .tex_coord = .{ 0.0, 0.0 }, .local_pos = .{ -half_w, -half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
                .{ .position = .{ x1, y1 }, .tex_coord = .{ 1.0, 1.0 }, .local_pos = .{ half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
                .{ .position = .{ x0, y1 }, .tex_coord = .{ 0.0, 1.0 }, .local_pos = .{ -half_w, half_h }, .half_size = .{ half_w, half_h }, .color = tint, .border_color = bcol, .params = params },
            };
            @memcpy(self.draw_list.vertices.items[0..6], &wpe_verts);
            wpe_vertex_count = 6;
        }

        const max_verts = draw_list_mod.MAX_VERTICES;
        const ui_vertex_count_usize: usize = @min(self.draw_list.vertices.items.len, max_verts);
        const remaining_verts: usize = max_verts - ui_vertex_count_usize;
        const fav_vertex_count_usize: usize = @min(self.draw_list.favicon_vertices.items.len, remaining_verts);
        var appended_fav: usize = fav_vertex_count_usize;
        if (fav_vertex_count_usize > 0) {
            self.draw_list.vertices.appendSlice(self.allocator, self.draw_list.favicon_vertices.items[0..fav_vertex_count_usize]) catch |err| {
                std.debug.print("[ZAWRA-RENDERER] favicon vertex append failed ({d} verts): {}\n", .{ fav_vertex_count_usize, err });
                appended_fav = 0;
            };
        }
        const total_vertices: usize = @min(self.draw_list.vertices.items.len, max_verts);
        if (total_vertices == 0) return;

        const upload_bytes: usize = total_vertices * @sizeOf(font.UIVertex);
        if (!zgraphics.ZG_UploadBuffer(
            self.surface,
            self.vertex_buffer,
            self.draw_list.vertices.items.ptr,
            upload_bytes,
        )) {
            std.debug.print("[ZAWRA-RENDERER] ZG_UploadBuffer failed ({d} bytes, {d} verts); skipping frame\n", .{ upload_bytes, total_vertices });
            return;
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
