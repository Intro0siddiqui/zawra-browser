//! Zawra Browser — Frame Sink Bridge (`on_frame_ready` -> `z-graphics` Texture)
//!
//! Bridges `ZawraPageAPI` `on_frame_ready` callbacks (DMA-BUF or SHM pixel
//! buffers) into `z-graphics` GPU textures via a pluggable `Backend` vtable so
//! the state machine can be unit-tested deterministically without a GPU.

const std = @import("std");
const builtin = @import("builtin");
const page = @import("page.zig");

var cached_frame_debug_logs: i8 = -1;

fn frameDebugLogsEnabled() bool {
    if (builtin.is_test) return false;
    if (cached_frame_debug_logs >= 0) return cached_frame_debug_logs == 1;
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
                if (std.mem.eql(u8, t, "frame") or std.mem.eql(u8, t, "shell") or std.mem.eql(u8, t, "all") or std.mem.eql(u8, t, "1")) {
                    enabled = true;
                    break;
                }
            }
        }
    }
    cached_frame_debug_logs = if (enabled) 1 else 0;
    return enabled;
}

fn logErr(comptime fmt: []const u8, args: anytype) void {
    if (!builtin.is_test) {
        std.log.err(fmt, args);
    }
}

// ============================================================================
// DRM FourCC Format Constants & z-graphics Texture Mapping
// ============================================================================

fn fourccCode(a: u8, b: u8, c: u8, d: u8) u32 {
    return @as(u32, a) |
        (@as(u32, b) << 8) |
        (@as(u32, c) << 16) |
        (@as(u32, d) << 24);
}

pub const DRM_FORMAT_XRGB8888: u32 = fourccCode('X', 'R', '2', '4'); // 0x34325258
pub const DRM_FORMAT_ARGB8888: u32 = fourccCode('A', 'R', '2', '4'); // 0x34325241
pub const DRM_FORMAT_XBGR8888: u32 = fourccCode('X', 'B', '2', '4'); // 0x34324258
pub const DRM_FORMAT_ABGR8888: u32 = fourccCode('A', 'B', '2', '4'); // 0x34324241
pub const DRM_FORMAT_NV12: u32 = fourccCode('N', 'V', '1', '2'); // 0x3231564E
pub const DRM_FORMAT_P010: u32 = fourccCode('P', '0', '1', '0'); // 0x30313050

/// Mirror of `zgraphics.ZawraGraphicsTextureFormat`.
pub const TextureFormat = enum(u32) {
    R8G8B8A8_Unorm = 0,
    YUV420_3Plane = 1,
    NV12_2Plane = 2,
    P010_10bit = 3,
    R8_Unorm = 4,
    B8G8R8A8_Unorm = 5,
};

/// Mirror of `zgraphics.ZawraGraphicsTextureDesc`.
pub const TextureDesc = extern struct {
    format: TextureFormat,
    width: u32,
    height: u32,
    external_handle: ?*anyopaque = null,
};

/// Platform-agnostic external GPU surface handle union (non-breaking wrapper
/// around Linux DMA-BUF, macOS IOSurface, and Windows DXGI shared handles).
pub const ExternalSurface = union(enum) {
    dma_buf: DmaBufInfo,
    dma_buf_multi_plane: DmaBufMultiPlaneInfo,
    iosurface_id: u32,
    dxgi_shared_handle: ?*anyopaque,
    shm_pixels: []const u8,
};

/// Mirror of `zgraphics.ZawraGraphicsDMABufInfo`.
pub const DmaBufInfo = extern struct {
    fd: i32,
    width: u32,
    height: u32,
    stride: u32,
    offset: u32,
    drm_format: u32,
    drm_modifier: u64,
};

/// Mirror of `zgraphics.DMABufPlane` (16 B).
pub const DmaBufPlane = extern struct {
    fd: i32,
    offset: u32,
    stride: u32,
    _pad: u32 = 0,
};

/// Mirror of `zgraphics.ZawraGraphicsDMABufMultiPlaneInfo` (96 B, align 8).
pub const DmaBufMultiPlaneInfo = extern struct {
    width: u32,
    height: u32,
    drm_format: u32,
    plane_count: u32,
    drm_modifier: u64,
    color_model: u32,
    color_range: u32,
    planes: [4]DmaBufPlane,
};

comptime {
    if (@sizeOf(DmaBufPlane) != 16) @compileError("DmaBufPlane ABI size mismatch");
    if (@sizeOf(DmaBufMultiPlaneInfo) != 96) @compileError("DmaBufMultiPlaneInfo ABI size mismatch");
    if (@alignOf(DmaBufMultiPlaneInfo) != 8) @compileError("DmaBufMultiPlaneInfo ABI alignment mismatch");
}

/// Errors produced while validating or ingesting a frame.
/// Viewport-relative DOM bounding rect (in physical pixels) for the active `<video>` overlay.
pub const VideoDestRect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
};

pub const FrameError = error{
    InvalidDimensions,
    InvalidDestRect,
    InvalidStride,
    InvalidPlaneCount,
    UnsupportedFormat,
    MultiPlaneUnsupported,
    EmptyFrame,
    ImportFailed,
    CreateFailed,
    UploadFailed,
};

/// Maps a DRM fourcc format code to the corresponding `z-graphics` `TextureFormat`.
/// Format `0` (unspecified, as used by `ZG_BindWpeDMABuf`) maps to `.R8G8B8A8_Unorm`.
pub fn drmFormatToTextureFormat(drm_format: u32) FrameError!TextureFormat {
    return switch (drm_format) {
        DRM_FORMAT_XRGB8888,
        DRM_FORMAT_ARGB8888,
        => .B8G8R8A8_Unorm,
        0,
        DRM_FORMAT_XBGR8888,
        DRM_FORMAT_ABGR8888,
        => .R8G8B8A8_Unorm,
        DRM_FORMAT_NV12 => .NV12_2Plane,
        DRM_FORMAT_P010 => .P010_10bit,
        else => FrameError.UnsupportedFormat,
    };
}

// ============================================================================
// Pluggable Graphics Backend VTable
// ============================================================================

/// Abstract texture backend decoupling `FrameSink` from a live Vulkan/Metal/D3D12 device.
pub const Backend = struct {
    ctx: ?*anyopaque = null,
    importDmaBuf: *const fn (ctx: ?*anyopaque, info: *const DmaBufInfo) ?*anyopaque,
    importDmaBufMultiPlane: ?*const fn (ctx: ?*anyopaque, info: *const DmaBufMultiPlaneInfo) ?*anyopaque = null,
    createTexture: *const fn (ctx: ?*anyopaque, desc: *const TextureDesc) ?*anyopaque,
    uploadTexture: *const fn (ctx: ?*anyopaque, texture: *anyopaque, data: [*]const u8, data_len: usize) bool,
    destroyTexture: *const fn (ctx: ?*anyopaque, texture: *anyopaque) void,
};

/// Constructs a `Backend` backed by the live `z-graphics` (`@import("lib")`) module.
/// Available when compiled as part of the browser build where `"lib"` is wired.
pub fn zGraphicsBackend(surface: *anyopaque) Backend {
    if (builtin.is_test) {
        @compileError("zGraphicsBackend requires the 'lib' (z-graphics) module; use MockBackend in unit tests");
    }
    const zgraphics = @import("lib");
    const Adapter = struct {
        fn importDmaBuf(ctx: ?*anyopaque, info: *const DmaBufInfo) ?*anyopaque {
            const surf = ctx orelse {
                logErr("[ZAWRA-FRAME] zGraphicsBackend.importDmaBuf called with null surface ctx", .{});
                return null;
            };
            const zg_info = zgraphics.ZawraGraphicsDMABufInfo{
                .fd = info.fd,
                .width = info.width,
                .height = info.height,
                .stride = info.stride,
                .offset = info.offset,
                .drm_format = info.drm_format,
                .drm_modifier = info.drm_modifier,
            };
            return zgraphics.ZG_ImportTextureDMABuf(surf, &zg_info);
        }

        fn importDmaBufMultiPlane(ctx: ?*anyopaque, info: *const DmaBufMultiPlaneInfo) ?*anyopaque {
            const surf = ctx orelse {
                logErr("[ZAWRA-FRAME] zGraphicsBackend.importDmaBufMultiPlane called with null surface ctx", .{});
                return null;
            };
            var zg_planes: [4]zgraphics.DMABufPlane = undefined;
            for (info.planes, 0..) |pl, i| {
                zg_planes[i] = .{
                    .fd = pl.fd,
                    .offset = pl.offset,
                    .stride = pl.stride,
                    ._pad = pl._pad,
                };
            }
            const zg_info = zgraphics.ZawraGraphicsDMABufMultiPlaneInfo{
                .width = info.width,
                .height = info.height,
                .drm_format = info.drm_format,
                .plane_count = info.plane_count,
                .drm_modifier = info.drm_modifier,
                .color_model = info.color_model,
                .color_range = info.color_range,
                .planes = zg_planes,
            };
            return zgraphics.ZG_ImportTextureDMABufMultiPlane(surf, &zg_info);
        }

        fn createTexture(ctx: ?*anyopaque, desc: *const TextureDesc) ?*anyopaque {
            const surf = ctx orelse {
                logErr("[ZAWRA-FRAME] zGraphicsBackend.createTexture called with null surface ctx", .{});
                return null;
            };
            const zg_desc = zgraphics.ZawraGraphicsTextureDesc{
                .format = @fromBackingInt(@backingInt(desc.format)),
                .width = desc.width,
                .height = desc.height,
                .external_handle = desc.external_handle,
            };
            return zgraphics.ZG_CreateTexture(surf, &zg_desc);
        }

        fn uploadTexture(ctx: ?*anyopaque, texture: *anyopaque, data: [*]const u8, data_len: usize) bool {
            const surf = ctx orelse {
                logErr("[ZAWRA-FRAME] zGraphicsBackend.uploadTexture called with null surface ctx", .{});
                return false;
            };
            return zgraphics.ZG_UploadTexture(surf, texture, @ptrCast(data), data_len);
        }

        fn destroyTexture(ctx: ?*anyopaque, texture: *anyopaque) void {
            const surf = ctx orelse {
                logErr("[ZAWRA-FRAME] zGraphicsBackend.destroyTexture called with null surface ctx", .{});
                return;
            };
            zgraphics.ZG_DestroyTexture(surf, texture);
        }
    };
    return .{
        .ctx = surface,
        .importDmaBuf = Adapter.importDmaBuf,
        .importDmaBufMultiPlane = Adapter.importDmaBufMultiPlane,
        .createTexture = Adapter.createTexture,
        .uploadTexture = Adapter.uploadTexture,
        .destroyTexture = Adapter.destroyTexture,
    };
}

// ============================================================================
// FrameSink
// ============================================================================

/// Tracks whether the latest frame mutation affected the video overlay or the main page surface.
pub const DirtyFlags = struct {
    video: bool = false,
    page: bool = false,

    pub fn any(self: DirtyFlags) bool {
        return self.video or self.page;
    }
};

/// Owns the active `z-graphics` texture representing the latest rendered web page frame.
pub const FrameSink = struct {
    backend: Backend,
    texture: ?*anyopaque = null,
    width: u32 = 0,
    height: u32 = 0,
    format: u32 = 0,
    is_dmabuf: bool = false,
    /// Dedicated zero-copy hardware video overlay texture (NV12/P010) composited
    /// above the main web page surface so inline videos never clobber `texture`.
    video_texture: ?*anyopaque = null,
    video_width: u32 = 0,
    video_height: u32 = 0,
    video_format: u32 = 0,
    video_dest_rect: VideoDestRect = .{},
    video_frame_count: u64 = 0,
    /// Bounded deferred-retire ring so replaced zero-copy video DMA-BUF textures
    /// stay alive across in-flight GPU frames instead of calling vkDestroyImage
    /// synchronously on every incoming video frame.
    retired_video_textures: [VIDEO_RETIRE_RING_LEN]?*anyopaque = .{ null, null, null },
    retired_video_head: usize = 0,
    video_dirty: bool = false,
    page_dirty: bool = false,
    frame_count: u64 = 0,
    dropped_frames: u64 = 0,

    pub const VIDEO_RETIRE_RING_LEN: usize = 3;

    pub fn init(backend: Backend) FrameSink {
        return .{ .backend = backend };
    }

    /// Reads and clears both `video_dirty` and `page_dirty` flags.
    pub fn consumeDirtyFlags(self: *FrameSink) DirtyFlags {
        const flags = DirtyFlags{
            .video = self.video_dirty,
            .page = self.page_dirty,
        };
        self.video_dirty = false;
        self.page_dirty = false;
        return flags;
    }

    /// Returns true once per newly ingested frame (video or page) and resets both dirty flags.
    pub fn consumeDirty(self: *FrameSink) bool {
        return self.consumeDirtyFlags().any();
    }

    /// Returns true once per newly ingested frame and resets the dirty flags.
    pub fn consumeFrameDirty(self: *FrameSink) bool {
        return self.consumeDirtyFlags().any();
    }

    fn retireVideoTexture(self: *FrameSink, old_vtex: *anyopaque) void {
        if (self.retired_video_textures[self.retired_video_head]) |evicted| {
            self.backend.destroyTexture(self.backend.ctx, evicted);
        }
        self.retired_video_textures[self.retired_video_head] = old_vtex;
        self.retired_video_head = (self.retired_video_head + 1) % VIDEO_RETIRE_RING_LEN;
    }

    fn drainRetiredVideoTextures(self: *FrameSink) void {
        for (&self.retired_video_textures) |*slot| {
            if (slot.*) |tex| {
                self.backend.destroyTexture(self.backend.ctx, tex);
                slot.* = null;
            }
        }
        self.retired_video_head = 0;
    }

    pub fn clearVideoOverlay(self: *FrameSink) void {
        if (self.video_texture) |vtex| {
            self.backend.destroyTexture(self.backend.ctx, vtex);
            self.video_texture = null;
            self.video_dirty = true;
        }
        self.drainRetiredVideoTextures();
        self.video_width = 0;
        self.video_height = 0;
        self.video_format = 0;
        self.video_dest_rect = .{};
    }

    fn resetActiveFrame(self: *FrameSink) void {
        if (self.texture) |tex| {
            self.backend.destroyTexture(self.backend.ctx, tex);
            self.texture = null;
        }
        if (self.video_texture) |vtex| {
            self.backend.destroyTexture(self.backend.ctx, vtex);
            self.video_texture = null;
        }
        self.drainRetiredVideoTextures();
        self.width = 0;
        self.height = 0;
        self.format = 0;
        self.is_dmabuf = false;
        self.video_width = 0;
        self.video_height = 0;
        self.video_format = 0;
        self.video_dest_rect = .{};
    }

    /// Clears the active texture/frame state for reuse (e.g. tab switch) and marks page dirty.
    pub fn clear(self: *FrameSink) void {
        self.resetActiveFrame();
        self.page_dirty = true;
    }

    /// Destroys the active texture (if any) and resets all frame state. Safe to call repeatedly.
    pub fn deinit(self: *FrameSink) void {
        self.resetActiveFrame();
        self.video_dirty = false;
        self.page_dirty = false;
    }

    /// Validates and ingests a `FrameReadyInfo` from `ZawraPageAPI` into a texture.
    /// On any error, `dropped_frames` is incremented and any previously active texture is preserved.
    pub fn ingestFrame(self: *FrameSink, info: *const page.FrameReadyInfo) FrameError!void {
        if (info.width == 0 or info.height == 0) {
            self.dropped_frames += 1;
            logErr(
                "[ZAWRA-FRAME] invalid frame dimensions: {d}x{d}",
                .{ info.width, info.height },
            );
            return FrameError.InvalidDimensions;
        }

        const min_stride = std.math.mul(u32, info.width, 4) catch {
            self.dropped_frames += 1;
            logErr(
                "[ZAWRA-FRAME] frame width overflow computing minimum stride: width={d}",
                .{info.width},
            );
            return FrameError.InvalidDimensions;
        };
        if (info.stride < min_stride) {
            self.dropped_frames += 1;
            logErr(
                "[ZAWRA-FRAME] invalid stride: stride={d} < min={d} (size={d}x{d})",
                .{ info.stride, min_stride, info.width, info.height },
            );
            return FrameError.InvalidStride;
        }

        const tex_format = drmFormatToTextureFormat(info.format) catch {
            self.dropped_frames += 1;
            logErr(
                "[ZAWRA-FRAME] unsupported DRM format: 0x{x} (size={d}x{d})",
                .{ info.format, info.width, info.height },
            );
            return FrameError.UnsupportedFormat;
        };

        // Path 1: Zero-copy DMA-BUF import.
        if (info.dmabuf_fd >= 0) {
            const dmabuf = DmaBufInfo{
                .fd = info.dmabuf_fd,
                .width = info.width,
                .height = info.height,
                .stride = info.stride,
                .offset = 0,
                .drm_format = info.format,
                .drm_modifier = info.modifier,
            };
            const new_tex = self.backend.importDmaBuf(self.backend.ctx, &dmabuf) orelse {
                self.dropped_frames += 1;
                logErr(
                    "[ZAWRA-FRAME] DMA-BUF import failed: fd={d} size={d}x{d} stride={d} fmt=0x{x} mod=0x{x}",
                    .{ info.dmabuf_fd, info.width, info.height, info.stride, info.format, info.modifier },
                );
                return FrameError.ImportFailed;
            };

            if (self.texture) |old_tex| {
                self.backend.destroyTexture(self.backend.ctx, old_tex);
            }
            self.texture = new_tex;
            self.width = info.width;
            self.height = info.height;
            self.format = info.format;
            self.is_dmabuf = true;
            self.page_dirty = true;
            self.frame_count += 1;
            return;
        }

        // Path 2: SHM pixel upload.
        const required_bytes = std.math.mul(usize, @as(usize, info.stride), @as(usize, info.height)) catch {
            self.dropped_frames += 1;
            logErr(
                "[ZAWRA-FRAME] SHM buffer size overflow: stride={d} height={d}",
                .{ info.stride, info.height },
            );
            return FrameError.EmptyFrame;
        };
        const pixels = info.shm_pixels orelse {
            self.dropped_frames += 1;
            logErr(
                "[ZAWRA-FRAME] empty frame: dmabuf_fd={d} and shm_pixels=null (size={d}x{d})",
                .{ info.dmabuf_fd, info.width, info.height },
            );
            return FrameError.EmptyFrame;
        };
        if (info.shm_len < required_bytes) {
            self.dropped_frames += 1;
            logErr(
                "[ZAWRA-FRAME] empty/short SHM frame: shm_len={d} < required={d} (stride={d} height={d})",
                .{ info.shm_len, required_bytes, info.stride, info.height },
            );
            return FrameError.EmptyFrame;
        }

        const can_reuse = self.texture != null and
            !self.is_dmabuf and
            self.width == info.width and
            self.height == info.height and
            self.format == info.format;

        if (can_reuse) {
            const existing = self.texture.?;
            if (!self.backend.uploadTexture(self.backend.ctx, existing, pixels, required_bytes)) {
                self.dropped_frames += 1;
                logErr(
                    "[ZAWRA-FRAME] SHM upload failed (reuse): size={d}x{d} bytes={d}",
                    .{ info.width, info.height, required_bytes },
                );
                return FrameError.UploadFailed;
            }
            self.page_dirty = true;
            self.frame_count += 1;
            return;
        }

        const desc = TextureDesc{
            .format = tex_format,
            .width = info.width,
            .height = info.height,
            .external_handle = null,
        };
        const new_tex = self.backend.createTexture(self.backend.ctx, &desc) orelse {
            self.dropped_frames += 1;
            logErr(
                "[ZAWRA-FRAME] SHM texture creation failed: size={d}x{d} fmt=0x{x}",
                .{ info.width, info.height, info.format },
            );
            return FrameError.CreateFailed;
        };

        if (!self.backend.uploadTexture(self.backend.ctx, new_tex, pixels, required_bytes)) {
            self.backend.destroyTexture(self.backend.ctx, new_tex);
            self.dropped_frames += 1;
            logErr(
                "[ZAWRA-FRAME] SHM upload failed (new texture): size={d}x{d} bytes={d}",
                .{ info.width, info.height, required_bytes },
            );
            return FrameError.UploadFailed;
        }

        if (self.texture) |old_tex| {
            self.backend.destroyTexture(self.backend.ctx, old_tex);
        }
        self.texture = new_tex;
        self.width = info.width;
        self.height = info.height;
        self.format = info.format;
        self.is_dmabuf = false;
        self.page_dirty = true;
        self.frame_count += 1;
    }

    /// Ingests a multi-plane Linux DMA-BUF frame (e.g. NV12 or P010 hardware video) with default empty dest rect.
    pub fn ingestDmaBufMultiPlane(self: *FrameSink, info: *const DmaBufMultiPlaneInfo) FrameError!void {
        return self.ingestDmaBufMultiPlaneWithRect(info, .{});
    }

    /// Ingests a multi-plane Linux DMA-BUF frame alongside its viewport-relative DOM rect.
    pub fn ingestDmaBufMultiPlaneWithRect(self: *FrameSink, info: *const DmaBufMultiPlaneInfo, dest_rect: VideoDestRect) FrameError!void {
        if (!std.math.isFinite(dest_rect.x) or !std.math.isFinite(dest_rect.y) or !std.math.isFinite(dest_rect.w) or !std.math.isFinite(dest_rect.h) or dest_rect.w < 0 or dest_rect.h < 0) {
            self.dropped_frames += 1;
            logErr("[ZAWRA-FRAME] multi-plane invalid dest_rect ({d},{d} {d}x{d})", .{ dest_rect.x, dest_rect.y, dest_rect.w, dest_rect.h });
            return FrameError.InvalidDestRect;
        }
        if (info.width == 0 or info.height == 0) {
            self.dropped_frames += 1;
            logErr("[ZAWRA-FRAME] multi-plane invalid dimensions: {d}x{d}", .{ info.width, info.height });
            return FrameError.InvalidDimensions;
        }
        if (info.plane_count == 0 or info.plane_count > 4) {
            self.dropped_frames += 1;
            logErr("[ZAWRA-FRAME] multi-plane invalid plane_count={d}", .{info.plane_count});
            return FrameError.InvalidPlaneCount;
        }
        const tex_format = drmFormatToTextureFormat(info.drm_format) catch |err| {
            self.dropped_frames += 1;
            logErr("[ZAWRA-FRAME] multi-plane unsupported drm_format=0x{x}", .{info.drm_format});
            return err;
        };
        if ((tex_format == .NV12_2Plane or tex_format == .P010_10bit) and info.plane_count != 2) {
            self.dropped_frames += 1;
            logErr("[ZAWRA-FRAME] multi-plane YUV format 0x{x} requires 2 planes, got {d}", .{ info.drm_format, info.plane_count });
            return FrameError.InvalidPlaneCount;
        }
        for (info.planes[0..info.plane_count], 0..) |pl, idx| {
            if (pl.fd < 0) {
                self.dropped_frames += 1;
                logErr("[ZAWRA-FRAME] multi-plane plane[{d}] has negative fd={d}", .{ idx, pl.fd });
                return FrameError.EmptyFrame;
            }
            if (pl.stride == 0) {
                self.dropped_frames += 1;
                logErr("[ZAWRA-FRAME] multi-plane plane[{d}] has zero stride", .{idx});
                return FrameError.InvalidStride;
            }
        }
        const import_fn = self.backend.importDmaBufMultiPlane orelse {
            self.dropped_frames += 1;
            logErr("[ZAWRA-FRAME] multi-plane backend does not support importDmaBufMultiPlane", .{});
            return FrameError.MultiPlaneUnsupported;
        };

        const new_tex = import_fn(self.backend.ctx, info) orelse {
            self.dropped_frames += 1;
            logErr(
                "[ZAWRA-FRAME] multi-plane DMA-BUF import failed: size={d}x{d} fmt=0x{x} planes={d} mod=0x{x}",
                .{ info.width, info.height, info.drm_format, info.plane_count, info.drm_modifier },
            );
            return FrameError.ImportFailed;
        };

        const is_video_overlay = (tex_format == .NV12_2Plane or tex_format == .P010_10bit);
        if (is_video_overlay) {
            if (self.video_texture) |old_vtex| {
                self.retireVideoTexture(old_vtex);
            }
            self.video_texture = new_tex;
            self.video_width = info.width;
            self.video_height = info.height;
            self.video_format = info.drm_format;
            self.video_dest_rect = dest_rect;
            self.video_frame_count += 1;
            self.video_dirty = true;
            if (self.video_frame_count == 1) {
                if (frameDebugLogsEnabled()) std.debug.print("[ZAWRA-FRAME] FIRST video_texture imported: {d}x{d} fmt=0x{x} mod=0x{x} tex={*} rect=({d:.1},{d:.1} {d:.1}x{d:.1})\n", .{ info.width, info.height, info.drm_format, info.drm_modifier, new_tex, dest_rect.x, dest_rect.y, dest_rect.w, dest_rect.h });
            }
        } else {
            if (self.texture) |old_tex| {
                self.backend.destroyTexture(self.backend.ctx, old_tex);
            }
            self.texture = new_tex;
            self.width = info.width;
            self.height = info.height;
            self.format = info.drm_format;
            self.is_dmabuf = true;
            self.page_dirty = true;
        }
        self.frame_count += 1;
    }

    /// C-ABI callback adapter matching `page.PageCallbacks.on_frame_ready`.
    /// `user_data` must point to an initialized `*FrameSink`.
    pub fn onFrameReadyCallback(
        page_handle: ?*page.ZawraPageHandle,
        frame: ?*const page.FrameReadyInfo,
        user_data: ?*anyopaque,
    ) callconv(.c) void {
        _ = page_handle;
        const sink_ptr = user_data orelse {
            logErr("[ZAWRA-FRAME] onFrameReadyCallback invoked with null user_data", .{});
            return;
        };
        const sink: *FrameSink = @ptrCast(@alignCast(sink_ptr));
        const info = frame orelse {
            sink.dropped_frames += 1;
            logErr("[ZAWRA-FRAME] onFrameReadyCallback invoked with null frame", .{});
            return;
        };
        sink.ingestFrame(info) catch |err| {
            logErr("[ZAWRA-FRAME] onFrameReadyCallback dropped frame: {s}", .{@errorName(err)});
        };
    }

    /// C-ABI callback adapter matching `page.PageCallbacks.on_multiplane_frame_ready`.
    /// `user_data` must point to an initialized `*FrameSink`.
    pub fn onMultiPlaneFrameReadyCallback(
        page_handle: ?*page.ZawraPageHandle,
        frame: ?*const page.DmaBufMultiPlaneInfo,
        user_data: ?*anyopaque,
    ) callconv(.c) void {
        _ = page_handle;
        const sink_ptr = user_data orelse {
            logErr("[ZAWRA-FRAME] onMultiPlaneFrameReadyCallback invoked with null user_data", .{});
            return;
        };
        const sink: *FrameSink = @ptrCast(@alignCast(sink_ptr));
        const info = frame orelse {
            sink.dropped_frames += 1;
            logErr("[ZAWRA-FRAME] onMultiPlaneFrameReadyCallback invoked with null frame", .{});
            return;
        };
        const mp = DmaBufMultiPlaneInfo{
            .width = info.width,
            .height = info.height,
            .drm_format = info.drm_format,
            .plane_count = info.plane_count,
            .drm_modifier = info.drm_modifier,
            .color_model = info.color_model,
            .color_range = info.color_range,
            .planes = .{
                .{ .fd = info.planes[0].fd, .offset = info.planes[0].offset, .stride = info.planes[0].stride, ._pad = info.planes[0]._pad },
                .{ .fd = info.planes[1].fd, .offset = info.planes[1].offset, .stride = info.planes[1].stride, ._pad = info.planes[1]._pad },
                .{ .fd = info.planes[2].fd, .offset = info.planes[2].offset, .stride = info.planes[2].stride, ._pad = info.planes[2]._pad },
                .{ .fd = info.planes[3].fd, .offset = info.planes[3].offset, .stride = info.planes[3].stride, ._pad = info.planes[3]._pad },
            },
        };
        const dest_rect = VideoDestRect{
            .x = info.dest_x,
            .y = info.dest_y,
            .w = info.dest_w,
            .h = info.dest_h,
        };
        sink.ingestDmaBufMultiPlaneWithRect(&mp, dest_rect) catch |err| {
            logErr("[ZAWRA-FRAME] onMultiPlaneFrameReadyCallback dropped frame: {s}", .{@errorName(err)});
        };
    }
};

// ============================================================================
// Unit Tests (Deterministic In-Memory MockBackend, Zero GPU Dependency)
// ============================================================================

const MockBackend = struct {
    next_handle_id: usize = 1,
    active_handles: usize = 0,
    import_calls: usize = 0,
    create_calls: usize = 0,
    upload_calls: usize = 0,
    destroy_calls: usize = 0,
    last_upload_len: usize = 0,
    last_dmabuf_fd: i32 = -1,
    last_dmabuf_modifier: u64 = 0,
    last_destroyed: ?*anyopaque = null,
    fail_import: bool = false,
    fail_create: bool = false,
    fail_upload: bool = false,

    fn asBackend(self: *MockBackend) Backend {
        return .{
            .ctx = self,
            .importDmaBuf = importDmaBufFn,
            .createTexture = createTextureFn,
            .uploadTexture = uploadTextureFn,
            .destroyTexture = destroyTextureFn,
        };
    }

    fn allocHandle(self: *MockBackend) *anyopaque {
        const id = self.next_handle_id;
        self.next_handle_id += 1;
        self.active_handles += 1;
        return @ptrFromInt(id * 0x100);
    }

    fn importDmaBufFn(ctx: ?*anyopaque, info: *const DmaBufInfo) ?*anyopaque {
        const self: *MockBackend = @ptrCast(@alignCast(ctx.?));
        self.import_calls += 1;
        self.last_dmabuf_fd = info.fd;
        self.last_dmabuf_modifier = info.drm_modifier;
        if (self.fail_import) return null;
        return self.allocHandle();
    }

    fn createTextureFn(ctx: ?*anyopaque, desc: *const TextureDesc) ?*anyopaque {
        _ = desc;
        const self: *MockBackend = @ptrCast(@alignCast(ctx.?));
        self.create_calls += 1;
        if (self.fail_create) return null;
        return self.allocHandle();
    }

    fn uploadTextureFn(ctx: ?*anyopaque, texture: *anyopaque, data: [*]const u8, data_len: usize) bool {
        _ = texture;
        _ = data;
        const self: *MockBackend = @ptrCast(@alignCast(ctx.?));
        self.upload_calls += 1;
        self.last_upload_len = data_len;
        if (self.fail_upload) return false;
        return true;
    }

    fn destroyTextureFn(ctx: ?*anyopaque, texture: *anyopaque) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx.?));
        self.destroy_calls += 1;
        self.last_destroyed = texture;
        std.debug.assert(self.active_handles > 0);
        self.active_handles -= 1;
    }
};

test "DRM format constants and mapping" {
    try std.testing.expectEqual(@as(u32, 0x34325258), DRM_FORMAT_XRGB8888);
    try std.testing.expectEqual(@as(u32, 0x34325241), DRM_FORMAT_ARGB8888);
    try std.testing.expectEqual(@as(u32, 0x34324258), DRM_FORMAT_XBGR8888);
    try std.testing.expectEqual(@as(u32, 0x34324241), DRM_FORMAT_ABGR8888);

    try std.testing.expectEqual(TextureFormat.R8G8B8A8_Unorm, try drmFormatToTextureFormat(0));
    try std.testing.expectEqual(TextureFormat.B8G8R8A8_Unorm, try drmFormatToTextureFormat(DRM_FORMAT_XRGB8888));
    try std.testing.expectEqual(TextureFormat.B8G8R8A8_Unorm, try drmFormatToTextureFormat(DRM_FORMAT_ARGB8888));
    try std.testing.expectEqual(TextureFormat.R8G8B8A8_Unorm, try drmFormatToTextureFormat(DRM_FORMAT_XBGR8888));
    try std.testing.expectEqual(TextureFormat.R8G8B8A8_Unorm, try drmFormatToTextureFormat(DRM_FORMAT_ABGR8888));
    try std.testing.expectError(FrameError.UnsupportedFormat, drmFormatToTextureFormat(0xdeadbeef));
}

test "DMA-BUF import happy path and replacement teardown" {
    var mock = MockBackend{};
    var sink = FrameSink.init(mock.asBackend());
    defer sink.deinit();

    const frame1 = page.FrameReadyInfo{
        .width = 640,
        .height = 480,
        .stride = 640 * 4,
        .format = DRM_FORMAT_ARGB8888,
        .dmabuf_fd = 12,
        .modifier = 0x0100000000000001,
    };
    try sink.ingestFrame(&frame1);
    const tex1 = sink.texture.?;
    try std.testing.expectEqual(@as(u64, 1), sink.frame_count);
    try std.testing.expectEqual(@as(u64, 0), sink.dropped_frames);
    try std.testing.expect(sink.is_dmabuf);
    try std.testing.expectEqual(@as(u32, 640), sink.width);
    try std.testing.expectEqual(@as(u32, 480), sink.height);
    try std.testing.expectEqual(DRM_FORMAT_ARGB8888, sink.format);
    try std.testing.expectEqual(@as(usize, 1), mock.import_calls);
    try std.testing.expectEqual(@as(usize, 0), mock.destroy_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.active_handles);
    try std.testing.expectEqual(@as(i32, 12), mock.last_dmabuf_fd);
    try std.testing.expectEqual(@as(u64, 0x0100000000000001), mock.last_dmabuf_modifier);

    const frame2 = page.FrameReadyInfo{
        .width = 800,
        .height = 600,
        .stride = 800 * 4,
        .format = DRM_FORMAT_XRGB8888,
        .dmabuf_fd = 15,
        .modifier = 0,
    };
    try sink.ingestFrame(&frame2);
    try std.testing.expect(sink.texture.? != tex1);
    try std.testing.expectEqual(tex1, mock.last_destroyed.?);
    try std.testing.expectEqual(@as(u64, 2), sink.frame_count);
    try std.testing.expectEqual(@as(usize, 2), mock.import_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.destroy_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.active_handles);

    sink.deinit();
    try std.testing.expectEqual(@as(usize, 0), mock.active_handles);
    try std.testing.expectEqual(@as(usize, 2), mock.destroy_calls);
}

test "SHM upload happy path, same-size reuse, and resize recreation" {
    var mock = MockBackend{};
    var sink = FrameSink.init(mock.asBackend());
    defer sink.deinit();

    var pixels_small: [16 * 8 * 4]u8 = @splat(0xaa);
    const frame1 = page.FrameReadyInfo{
        .width = 16,
        .height = 8,
        .stride = 16 * 4,
        .format = DRM_FORMAT_ABGR8888,
        .dmabuf_fd = -1,
        .shm_pixels = &pixels_small,
        .shm_len = pixels_small.len,
    };
    try sink.ingestFrame(&frame1);
    const tex1 = sink.texture.?;
    try std.testing.expect(!sink.is_dmabuf);
    try std.testing.expectEqual(@as(u64, 1), sink.frame_count);
    try std.testing.expectEqual(@as(usize, 1), mock.create_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.upload_calls);
    try std.testing.expectEqual(@as(usize, 0), mock.destroy_calls);
    try std.testing.expectEqual(pixels_small.len, mock.last_upload_len);

    // Same dimensions + format + SHM mode -> must reuse texture without create/destroy.
    try sink.ingestFrame(&frame1);
    try std.testing.expectEqual(tex1, sink.texture.?);
    try std.testing.expectEqual(@as(u64, 2), sink.frame_count);
    try std.testing.expectEqual(@as(usize, 1), mock.create_calls);
    try std.testing.expectEqual(@as(usize, 2), mock.upload_calls);
    try std.testing.expectEqual(@as(usize, 0), mock.destroy_calls);

    // Resize -> must create new texture, upload, and destroy old texture.
    var pixels_large: [32 * 16 * 4]u8 = @splat(0xbb);
    const frame2 = page.FrameReadyInfo{
        .width = 32,
        .height = 16,
        .stride = 32 * 4,
        .format = DRM_FORMAT_ABGR8888,
        .dmabuf_fd = -1,
        .shm_pixels = &pixels_large,
        .shm_len = pixels_large.len,
    };
    try sink.ingestFrame(&frame2);
    try std.testing.expect(sink.texture.? != tex1);
    try std.testing.expectEqual(tex1, mock.last_destroyed.?);
    try std.testing.expectEqual(@as(u64, 3), sink.frame_count);
    try std.testing.expectEqual(@as(usize, 2), mock.create_calls);
    try std.testing.expectEqual(@as(usize, 3), mock.upload_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.destroy_calls);
    try std.testing.expectEqual(@as(usize, 1), mock.active_handles);
    try std.testing.expectEqual(pixels_large.len, mock.last_upload_len);
}

test "Invalid frames rejected, dropped_frames incremented, and existing texture preserved" {
    var mock = MockBackend{};
    var sink = FrameSink.init(mock.asBackend());
    defer sink.deinit();

    var pixels: [8 * 4 * 4]u8 = @splat(0x55);
    const valid = page.FrameReadyInfo{
        .width = 8,
        .height = 4,
        .stride = 8 * 4,
        .format = DRM_FORMAT_XBGR8888,
        .dmabuf_fd = -1,
        .shm_pixels = &pixels,
        .shm_len = pixels.len,
    };
    try sink.ingestFrame(&valid);
    const preserved = sink.texture.?;

    // Zero width / height.
    try std.testing.expectError(FrameError.InvalidDimensions, sink.ingestFrame(&.{
        .width = 0,
        .height = 4,
        .stride = 32,
        .format = DRM_FORMAT_XBGR8888,
        .dmabuf_fd = -1,
    }));
    try std.testing.expectError(FrameError.InvalidDimensions, sink.ingestFrame(&.{
        .width = 8,
        .height = 0,
        .stride = 32,
        .format = DRM_FORMAT_XBGR8888,
        .dmabuf_fd = -1,
    }));

    // Short stride.
    try std.testing.expectError(FrameError.InvalidStride, sink.ingestFrame(&.{
        .width = 8,
        .height = 4,
        .stride = 8 * 4 - 1,
        .format = DRM_FORMAT_XBGR8888,
        .dmabuf_fd = -1,
    }));

    // Short shm_len.
    try std.testing.expectError(FrameError.EmptyFrame, sink.ingestFrame(&.{
        .width = 8,
        .height = 4,
        .stride = 8 * 4,
        .format = DRM_FORMAT_XBGR8888,
        .dmabuf_fd = -1,
        .shm_pixels = &pixels,
        .shm_len = pixels.len - 4,
    }));

    // Null shm_pixels and negative dmabuf_fd.
    try std.testing.expectError(FrameError.EmptyFrame, sink.ingestFrame(&.{
        .width = 8,
        .height = 4,
        .stride = 8 * 4,
        .format = DRM_FORMAT_XBGR8888,
        .dmabuf_fd = -1,
        .shm_pixels = null,
        .shm_len = 0,
    }));

    // Unsupported DRM format.
    try std.testing.expectError(FrameError.UnsupportedFormat, sink.ingestFrame(&.{
        .width = 8,
        .height = 4,
        .stride = 8 * 4,
        .format = 0x12345678,
        .dmabuf_fd = 3,
    }));

    // Backend import failure preserves existing texture.
    mock.fail_import = true;
    try std.testing.expectError(FrameError.ImportFailed, sink.ingestFrame(&.{
        .width = 8,
        .height = 4,
        .stride = 8 * 4,
        .format = DRM_FORMAT_ARGB8888,
        .dmabuf_fd = 7,
    }));
    mock.fail_import = false;

    // Backend upload failure on new texture cleans up the newly created handle.
    mock.fail_upload = true;
    var big_pixels: [16 * 8 * 4]u8 = @splat(0x77);
    try std.testing.expectError(FrameError.UploadFailed, sink.ingestFrame(&.{
        .width = 16,
        .height = 8,
        .stride = 16 * 4,
        .format = DRM_FORMAT_XBGR8888,
        .dmabuf_fd = -1,
        .shm_pixels = &big_pixels,
        .shm_len = big_pixels.len,
    }));
    mock.fail_upload = false;

    // Null frame via C-ABI callback increments dropped_frames.
    FrameSink.onFrameReadyCallback(null, null, &sink);

    try std.testing.expectEqual(preserved, sink.texture.?);
    try std.testing.expectEqual(@as(u64, 1), sink.frame_count);
    try std.testing.expectEqual(@as(u64, 9), sink.dropped_frames);
    try std.testing.expectEqual(@as(usize, 1), mock.active_handles);
}

test "C-ABI onFrameReadyCallback dispatches into FrameSink" {
    var mock = MockBackend{};
    var sink = FrameSink.init(mock.asBackend());
    defer sink.deinit();

    const cb: page.PageCallbacks = .{
        .user_data = &sink,
        .on_frame_ready = &FrameSink.onFrameReadyCallback,
    };

    const dmabuf_frame = page.FrameReadyInfo{
        .width = 320,
        .height = 240,
        .stride = 320 * 4,
        .format = DRM_FORMAT_XRGB8888,
        .dmabuf_fd = 9,
    };
    cb.on_frame_ready.?(null, &dmabuf_frame, cb.user_data);

    try std.testing.expect(sink.texture != null);
    try std.testing.expectEqual(@as(u64, 1), sink.frame_count);
    try std.testing.expectEqual(@as(u64, 0), sink.dropped_frames);
    try std.testing.expect(sink.is_dmabuf);
    try std.testing.expectEqual(@as(u32, 320), sink.width);
    try std.testing.expectEqual(@as(u32, 240), sink.height);
}

test "deinit is idempotent and leaves zero leaked handles" {
    var mock = MockBackend{};
    var sink = FrameSink.init(mock.asBackend());

    const frame = page.FrameReadyInfo{
        .width = 64,
        .height = 64,
        .stride = 64 * 4,
        .format = DRM_FORMAT_ARGB8888,
        .dmabuf_fd = 4,
    };
    try sink.ingestFrame(&frame);
    try std.testing.expectEqual(@as(usize, 1), mock.active_handles);

    sink.deinit();
    sink.deinit();

    try std.testing.expect(sink.texture == null);
    try std.testing.expectEqual(@as(u32, 0), sink.width);
    try std.testing.expectEqual(@as(u32, 0), sink.height);
    try std.testing.expectEqual(@as(u32, 0), sink.format);
    try std.testing.expect(!sink.is_dmabuf);
    try std.testing.expectEqual(@as(usize, 0), mock.active_handles);
    try std.testing.expectEqual(@as(usize, 1), mock.destroy_calls);
}

// ============================================================================
// Multi-Plane DMA-BUF Unit Tests (NV12 / P010)
// ============================================================================

const MultiPlaneMock = struct {
    next_id: usize = 100,
    import_calls: usize = 0,
    destroy_calls: usize = 0,
    fail_import: bool = false,
    last_format: u32 = 0,
    last_plane_count: u32 = 0,

    fn importSingle(_: ?*anyopaque, _: *const DmaBufInfo) ?*anyopaque {
        return null;
    }

    fn importMulti(ctx: ?*anyopaque, info: *const DmaBufMultiPlaneInfo) ?*anyopaque {
        const self: *MultiPlaneMock = @ptrCast(@alignCast(ctx.?));
        self.import_calls += 1;
        self.last_format = info.drm_format;
        self.last_plane_count = info.plane_count;
        if (self.fail_import) return null;
        self.next_id += 1;
        return @ptrFromInt(self.next_id);
    }

    fn createTex(_: ?*anyopaque, _: *const TextureDesc) ?*anyopaque {
        return null;
    }

    fn uploadTex(_: ?*anyopaque, _: *anyopaque, _: [*]const u8, _: usize) bool {
        return false;
    }

    fn destroyTex(ctx: ?*anyopaque, _: *anyopaque) void {
        const self: *MultiPlaneMock = @ptrCast(@alignCast(ctx.?));
        self.destroy_calls += 1;
    }

    fn backend(self: *MultiPlaneMock) Backend {
        return .{
            .ctx = self,
            .importDmaBuf = importSingle,
            .importDmaBufMultiPlane = importMulti,
            .createTexture = createTex,
            .uploadTexture = uploadTex,
            .destroyTexture = destroyTex,
        };
    }
};

fn sampleNv12Info() DmaBufMultiPlaneInfo {
    return .{
        .width = 1280,
        .height = 720,
        .drm_format = DRM_FORMAT_NV12,
        .plane_count = 2,
        .drm_modifier = 0,
        .color_model = 2,
        .color_range = 0,
        .planes = .{
            .{ .fd = 10, .offset = 0, .stride = 1280 },
            .{ .fd = 10, .offset = 1280 * 720, .stride = 1280 },
            .{ .fd = -1, .offset = 0, .stride = 0 },
            .{ .fd = -1, .offset = 0, .stride = 0 },
        },
    };
}

test "multi-plane ABI layout and FourCC mapping" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(DmaBufPlane));
    try std.testing.expectEqual(@as(usize, 96), @sizeOf(DmaBufMultiPlaneInfo));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(DmaBufMultiPlaneInfo));
    try std.testing.expectEqual(@as(u32, 0x3231564E), DRM_FORMAT_NV12);
    try std.testing.expectEqual(@as(u32, 0x30313050), DRM_FORMAT_P010);
    try std.testing.expectEqual(TextureFormat.NV12_2Plane, try drmFormatToTextureFormat(DRM_FORMAT_NV12));
    try std.testing.expectEqual(TextureFormat.P010_10bit, try drmFormatToTextureFormat(DRM_FORMAT_P010));
}

test "ingestDmaBufMultiPlane NV12 and P010 populate video overlay without clobbering page texture" {
    var mock = MultiPlaneMock{};
    var sink = FrameSink.init(mock.backend());
    defer sink.deinit();

    // Verify NV12 populates video_texture while leaving main page texture untouched
    const nv12 = sampleNv12Info();
    try sink.ingestDmaBufMultiPlane(&nv12);
    try std.testing.expect(sink.texture == null);
    try std.testing.expect(sink.video_texture != null);
    try std.testing.expect(sink.video_dirty);
    try std.testing.expect(!sink.page_dirty);
    try std.testing.expectEqual(@as(u64, 1), sink.frame_count);
    try std.testing.expectEqual(@as(u64, 1), sink.video_frame_count);
    try std.testing.expectEqual(@as(u32, DRM_FORMAT_NV12), sink.video_format);
    try std.testing.expectEqual(@as(usize, 0), mock.destroy_calls);

    var p010 = sampleNv12Info();
    p010.drm_format = DRM_FORMAT_P010;
    p010.planes[0].stride = 2560;
    p010.planes[1].fd = 11;
    p010.planes[1].stride = 2560;
    try sink.ingestDmaBufMultiPlane(&p010);
    try std.testing.expectEqual(@as(u64, 2), sink.frame_count);
    try std.testing.expectEqual(@as(u64, 2), sink.video_frame_count);
    try std.testing.expectEqual(@as(u32, DRM_FORMAT_P010), sink.video_format);
    // Deferred-retire ring holds replaced textures for VIDEO_RETIRE_RING_LEN frames.
    try std.testing.expectEqual(@as(usize, 0), mock.destroy_calls);

    // Push 3 more frames so the oldest retired texture is evicted from the ring.
    try sink.ingestDmaBufMultiPlane(&nv12);
    try sink.ingestDmaBufMultiPlane(&nv12);
    try std.testing.expectEqual(@as(usize, 0), mock.destroy_calls);
    try sink.ingestDmaBufMultiPlane(&nv12);
    try std.testing.expectEqual(@as(usize, 1), mock.destroy_calls);

    sink.clearVideoOverlay();
    try std.testing.expect(sink.video_texture == null);
    try std.testing.expectEqual(@as(u32, 0), sink.video_width);
    try std.testing.expectEqual(@as(usize, 5), mock.destroy_calls);
}

test "ingestDmaBufMultiPlane validation and failure paths" {
    var mock = MultiPlaneMock{};
    var sink = FrameSink.init(mock.backend());
    defer sink.deinit();

    // Zero dimensions
    var bad_w = sampleNv12Info();
    bad_w.width = 0;
    try std.testing.expectError(FrameError.InvalidDimensions, sink.ingestDmaBufMultiPlane(&bad_w));

    var bad_h = sampleNv12Info();
    bad_h.height = 0;
    try std.testing.expectError(FrameError.InvalidDimensions, sink.ingestDmaBufMultiPlane(&bad_h));

    // Invalid plane_count (0, 5, NV12 with 1 plane, P010 with 3 planes)
    var pc0 = sampleNv12Info();
    pc0.plane_count = 0;
    try std.testing.expectError(FrameError.InvalidPlaneCount, sink.ingestDmaBufMultiPlane(&pc0));

    var pc5 = sampleNv12Info();
    pc5.plane_count = 5;
    try std.testing.expectError(FrameError.InvalidPlaneCount, sink.ingestDmaBufMultiPlane(&pc5));

    var nv12_1 = sampleNv12Info();
    nv12_1.plane_count = 1;
    try std.testing.expectError(FrameError.InvalidPlaneCount, sink.ingestDmaBufMultiPlane(&nv12_1));

    var p010_3 = sampleNv12Info();
    p010_3.drm_format = DRM_FORMAT_P010;
    p010_3.plane_count = 3;
    try std.testing.expectError(FrameError.InvalidPlaneCount, sink.ingestDmaBufMultiPlane(&p010_3));

    // Unsupported FourCC
    var bad_fmt = sampleNv12Info();
    bad_fmt.drm_format = 0xDEADBEEF;
    try std.testing.expectError(FrameError.UnsupportedFormat, sink.ingestDmaBufMultiPlane(&bad_fmt));

    // Negative FD and zero stride
    var bad_fd = sampleNv12Info();
    bad_fd.planes[1].fd = -1;
    try std.testing.expectError(FrameError.EmptyFrame, sink.ingestDmaBufMultiPlane(&bad_fd));

    var bad_stride = sampleNv12Info();
    bad_stride.planes[0].stride = 0;
    try std.testing.expectError(FrameError.InvalidStride, sink.ingestDmaBufMultiPlane(&bad_stride));

    // Backend returns null (ImportFailed)
    mock.fail_import = true;
    const valid = sampleNv12Info();
    try std.testing.expectError(FrameError.ImportFailed, sink.ingestDmaBufMultiPlane(&valid));
    try std.testing.expectEqual(@as(u64, 10), sink.dropped_frames);

    // Backend without multi-plane hook (MultiPlaneUnsupported)
    var no_mp_backend = mock.backend();
    no_mp_backend.importDmaBufMultiPlane = null;
    var sink2 = FrameSink.init(no_mp_backend);
    defer sink2.deinit();
    try std.testing.expectError(FrameError.MultiPlaneUnsupported, sink2.ingestDmaBufMultiPlane(&valid));
}

test "ingestDmaBufMultiPlaneWithRect stores DOM rect, rejects invalid rects, and clears on clearVideoOverlay" {
    var mock = MultiPlaneMock{};
    var sink = FrameSink.init(mock.backend());
    defer sink.deinit();

    const nv12 = sampleNv12Info();
    const rect = VideoDestRect{ .x = 24.5, .y = 96.0, .w = 854.0, .h = 480.0 };
    try sink.ingestDmaBufMultiPlaneWithRect(&nv12, rect);
    try std.testing.expectEqual(@as(f32, 24.5), sink.video_dest_rect.x);
    try std.testing.expectEqual(@as(f32, 96.0), sink.video_dest_rect.y);
    try std.testing.expectEqual(@as(f32, 854.0), sink.video_dest_rect.w);
    try std.testing.expectEqual(@as(f32, 480.0), sink.video_dest_rect.h);

    try std.testing.expectError(
        FrameError.InvalidDestRect,
        sink.ingestDmaBufMultiPlaneWithRect(&nv12, .{ .x = 0, .y = 0, .w = -10.0, .h = 100.0 }),
    );
    try std.testing.expectError(
        FrameError.InvalidDestRect,
        sink.ingestDmaBufMultiPlaneWithRect(&nv12, .{ .x = std.math.nan(f32), .y = 0, .w = 100.0, .h = 100.0 }),
    );
    // Previous valid rect remains intact on failed ingest
    try std.testing.expectEqual(@as(f32, 854.0), sink.video_dest_rect.w);

    sink.clearVideoOverlay();
    try std.testing.expectEqual(@as(f32, 0.0), sink.video_dest_rect.w);
    try std.testing.expectEqual(@as(f32, 0.0), sink.video_dest_rect.h);
}

test "DirtyFlags: video-only, page-only, both, and consume-clears-both" {
    var mp_mock = MultiPlaneMock{};
    var sink = FrameSink.init(.{
        .ctx = &mp_mock,
        .importDmaBuf = struct {
            fn f(ctx: ?*anyopaque, _: *const DmaBufInfo) ?*anyopaque {
                const self: *MultiPlaneMock = @ptrCast(@alignCast(ctx.?));
                self.next_id += 1;
                return @ptrFromInt(self.next_id);
            }
        }.f,
        .importDmaBufMultiPlane = MultiPlaneMock.importMulti,
        .createTexture = MultiPlaneMock.createTex,
        .uploadTexture = MultiPlaneMock.uploadTex,
        .destroyTexture = MultiPlaneMock.destroyTex,
    });
    defer sink.deinit();

    // Initially clean.
    const empty = sink.consumeDirtyFlags();
    try std.testing.expect(!empty.video);
    try std.testing.expect(!empty.page);
    try std.testing.expect(!empty.any());

    // Video-only (NV12 multi-plane).
    const nv12 = sampleNv12Info();
    try sink.ingestDmaBufMultiPlane(&nv12);
    const v_only = sink.consumeDirtyFlags();
    try std.testing.expect(v_only.video);
    try std.testing.expect(!v_only.page);
    try std.testing.expect(v_only.any());
    // Consuming again is clean.
    try std.testing.expect(!sink.consumeDirtyFlags().any());

    // clearVideoOverlay marks video-only.
    sink.clearVideoOverlay();
    const v_clear = sink.consumeDirtyFlags();
    try std.testing.expect(v_clear.video);
    try std.testing.expect(!v_clear.page);
    // Calling clearVideoOverlay when already null does not mark dirty.
    sink.clearVideoOverlay();
    try std.testing.expect(!sink.consumeDirtyFlags().any());

    // Page-only (single-plane DMA-BUF via ingestFrame).
    const page_frame = page.FrameReadyInfo{
        .width = 64,
        .height = 64,
        .stride = 64 * 4,
        .format = DRM_FORMAT_ARGB8888,
        .dmabuf_fd = 5,
    };
    try sink.ingestFrame(&page_frame);
    const p_only = sink.consumeDirtyFlags();
    try std.testing.expect(!p_only.video);
    try std.testing.expect(p_only.page);
    try std.testing.expect(p_only.any());
    try std.testing.expect(!sink.consumeDirty());

    // Multi-plane non-video format (ARGB8888) marks page-only.
    var argb_mp = sampleNv12Info();
    argb_mp.drm_format = DRM_FORMAT_ARGB8888;
    argb_mp.plane_count = 1;
    try sink.ingestDmaBufMultiPlane(&argb_mp);
    const mp_page = sink.consumeDirtyFlags();
    try std.testing.expect(!mp_page.video);
    try std.testing.expect(mp_page.page);

    // Both video and page dirty -> consumeDirtyFlags returns both and clears both.
    try sink.ingestDmaBufMultiPlane(&nv12);
    try sink.ingestFrame(&page_frame);
    const both = sink.consumeDirtyFlags();
    try std.testing.expect(both.video);
    try std.testing.expect(both.page);
    try std.testing.expect(both.any());
    try std.testing.expect(!sink.video_dirty);
    try std.testing.expect(!sink.page_dirty);
    try std.testing.expect(!sink.consumeFrameDirty());

    // clear() marks page dirty.
    sink.clear();
    const cleared = sink.consumeDirtyFlags();
    try std.testing.expect(!cleared.video);
    try std.testing.expect(cleared.page);

    // deinit() clears both flags.
    try sink.ingestDmaBufMultiPlane(&nv12);
    try sink.ingestFrame(&page_frame);
    sink.deinit();
    try std.testing.expect(!sink.video_dirty);
    try std.testing.expect(!sink.page_dirty);
}

