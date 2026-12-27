//! Zawra Browser — Frame Sink Bridge (`on_frame_ready` -> `z-graphics` Texture)
//!
//! Bridges `ZawraPageAPI` `on_frame_ready` callbacks (DMA-BUF or SHM pixel
//! buffers) into `z-graphics` GPU textures via a pluggable `Backend` vtable so
//! the state machine can be unit-tested deterministically without a GPU.

const std = @import("std");
const builtin = @import("builtin");
const page = @import("page.zig");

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

/// Mirror of `zgraphics.ZawraGraphicsTextureFormat`.
pub const TextureFormat = enum(u32) {
    R8G8B8A8_Unorm = 0,
    YUV420_3Plane = 1,
    NV12_2Plane = 2,
    P010_10bit = 3,
};

/// Mirror of `zgraphics.ZawraGraphicsTextureDesc`.
pub const TextureDesc = extern struct {
    format: TextureFormat,
    width: u32,
    height: u32,
    external_handle: ?*anyopaque = null,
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

/// Errors produced while validating or ingesting a frame.
pub const FrameError = error{
    InvalidDimensions,
    InvalidStride,
    UnsupportedFormat,
    EmptyFrame,
    ImportFailed,
    CreateFailed,
    UploadFailed,
};

/// Maps a DRM fourcc format code to the corresponding `z-graphics` `TextureFormat`.
/// Format `0` (unspecified, as used by `ZG_BindWpeDMABuf`) maps to `.R8G8B8A8_Unorm`.
pub fn drmFormatToTextureFormat(drm_format: u32) FrameError!TextureFormat {
    return switch (drm_format) {
        0,
        DRM_FORMAT_XRGB8888,
        DRM_FORMAT_ARGB8888,
        DRM_FORMAT_XBGR8888,
        DRM_FORMAT_ABGR8888,
        => .R8G8B8A8_Unorm,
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
        .createTexture = Adapter.createTexture,
        .uploadTexture = Adapter.uploadTexture,
        .destroyTexture = Adapter.destroyTexture,
    };
}

// ============================================================================
// FrameSink
// ============================================================================

/// Owns the active `z-graphics` texture representing the latest rendered web page frame.
pub const FrameSink = struct {
    backend: Backend,
    texture: ?*anyopaque = null,
    width: u32 = 0,
    height: u32 = 0,
    format: u32 = 0,
    is_dmabuf: bool = false,
    dirty: bool = false,
    frame_count: u64 = 0,
    dropped_frames: u64 = 0,
    shm_rgba_buf: ?[]u8 = null,

    pub fn init(backend: Backend) FrameSink {
        return .{ .backend = backend };
    }

    /// Returns true once per newly ingested frame and resets the dirty flag.
    pub fn consumeFrameDirty(self: *FrameSink) bool {
        if (!self.dirty) return false;
        self.dirty = false;
        return true;
    }

    fn resetActiveFrame(self: *FrameSink) void {
        if (self.texture) |tex| {
            self.backend.destroyTexture(self.backend.ctx, tex);
            self.texture = null;
        }
        self.width = 0;
        self.height = 0;
        self.format = 0;
        self.is_dmabuf = false;
    }

    /// Clears the active texture/frame state for reuse (e.g. tab switch) and marks dirty.
    pub fn clear(self: *FrameSink) void {
        self.resetActiveFrame();
        self.dirty = true;
    }

    /// Destroys the active texture (if any) and resets all frame state. Safe to call repeatedly.
    pub fn deinit(self: *FrameSink) void {
        self.resetActiveFrame();
        if (self.shm_rgba_buf) |buf| {
            std.heap.c_allocator.free(buf);
            self.shm_rgba_buf = null;
        }
        self.dirty = false;
    }

    fn prepareShmPixels(self: *FrameSink, format: u32, pixels: [*]const u8, len: usize) [*]const u8 {
        const is_bgra = (format == DRM_FORMAT_ARGB8888);
        const is_bgrx = (format == DRM_FORMAT_XRGB8888);
        if (!is_bgra and !is_bgrx) return pixels;

        if (self.shm_rgba_buf == null or self.shm_rgba_buf.?.len < len) {
            if (self.shm_rgba_buf) |old| std.heap.c_allocator.free(old);
            self.shm_rgba_buf = std.heap.c_allocator.alloc(u8, len) catch |err| {
                logErr("[ZAWRA-FRAME] shm_rgba_buf alloc failed ({d} bytes): {}", .{ len, err });
                return pixels;
            };
        }
        const dst = self.shm_rgba_buf.?[0..len];
        const src = pixels[0..len];
        var i: usize = 0;
        while (i + 3 < len) : (i += 4) {
            dst[i + 0] = src[i + 2]; // R <- B
            dst[i + 1] = src[i + 1]; // G <- G
            dst[i + 2] = src[i + 0]; // B <- R
            dst[i + 3] = if (is_bgrx) 0xFF else src[i + 3];
        }
        return dst.ptr;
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
            self.dirty = true;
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

        const upload_pixels = self.prepareShmPixels(info.format, pixels, required_bytes);

        if (can_reuse) {
            const existing = self.texture.?;
            if (!self.backend.uploadTexture(self.backend.ctx, existing, upload_pixels, required_bytes)) {
                self.dropped_frames += 1;
                logErr(
                    "[ZAWRA-FRAME] SHM upload failed (reuse): size={d}x{d} bytes={d}",
                    .{ info.width, info.height, required_bytes },
                );
                return FrameError.UploadFailed;
            }
            self.dirty = true;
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

        if (!self.backend.uploadTexture(self.backend.ctx, new_tex, upload_pixels, required_bytes)) {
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
        self.dirty = true;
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
    try std.testing.expectEqual(TextureFormat.R8G8B8A8_Unorm, try drmFormatToTextureFormat(DRM_FORMAT_XRGB8888));
    try std.testing.expectEqual(TextureFormat.R8G8B8A8_Unorm, try drmFormatToTextureFormat(DRM_FORMAT_ARGB8888));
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
