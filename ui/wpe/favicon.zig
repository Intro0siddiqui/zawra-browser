//! Zawra Browser — Favicon Pixel Downsampling
//!
//! Converts WebKit premultiplied BGRA8 page icon buffers to straight RGBA8
//! 32x32 bitmaps for UI chrome rendering.

const std = @import("std");

pub fn downsampleBgraPremulToRgba32(
    src: []const u8,
    src_w: usize,
    src_h: usize,
    stride: usize,
    out_rgba: *[32 * 32 * 4]u8,
) void {
    if (src_w == 0 or src_h == 0 or stride < src_w * 4) return;
    var dy: usize = 0;
    while (dy < 32) : (dy += 1) {
        const y0 = (dy * src_h) / 32;
        const y1 = @min(src_h, @max(y0 + 1, ((dy + 1) * src_h) / 32));
        var dx: usize = 0;
        while (dx < 32) : (dx += 1) {
            const x0 = (dx * src_w) / 32;
            const x1 = @min(src_w, @max(x0 + 1, ((dx + 1) * src_w) / 32));

            var sum_b: u32 = 0;
            var sum_g: u32 = 0;
            var sum_r: u32 = 0;
            var sum_a: u32 = 0;
            var count: u32 = 0;

            var y = y0;
            while (y < y1) : (y += 1) {
                const row_off = y * stride;
                var x = x0;
                while (x < x1) : (x += 1) {
                    const off = row_off + x * 4;
                    if (off + 3 < src.len) {
                        sum_b += src[off + 0];
                        sum_g += src[off + 1];
                        sum_r += src[off + 2];
                        sum_a += src[off + 3];
                        count += 1;
                    }
                }
            }

            const dst_off = (dy * 32 + dx) * 4;
            if (count == 0) {
                out_rgba[dst_off + 0] = 0;
                out_rgba[dst_off + 1] = 0;
                out_rgba[dst_off + 2] = 0;
                out_rgba[dst_off + 3] = 0;
                continue;
            }

            const a = sum_a / count;
            if (a == 0) {
                out_rgba[dst_off + 0] = 0;
                out_rgba[dst_off + 1] = 0;
                out_rgba[dst_off + 2] = 0;
                out_rgba[dst_off + 3] = 0;
            } else {
                const avg_r = sum_r / count;
                const avg_g = sum_g / count;
                const avg_b = sum_b / count;
                const r = @min(@as(u32, 255), (avg_r * 255 + a / 2) / a);
                const g = @min(@as(u32, 255), (avg_g * 255 + a / 2) / a);
                const b = @min(@as(u32, 255), (avg_b * 255 + a / 2) / a);
                out_rgba[dst_off + 0] = @intCast(r);
                out_rgba[dst_off + 1] = @intCast(g);
                out_rgba[dst_off + 2] = @intCast(b);
                out_rgba[dst_off + 3] = @intCast(@min(@as(u32, 255), a));
            }
        }
    }
}

test "downsampleBgraPremulToRgba32 converts premultiplied BGRA8 to straight RGBA8" {
    var src: [4 * 4 * 4]u8 = undefined;
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        // Premultiplied BGRA for half-transparent red (R=255, G=0, B=0, A=128 -> R_pm=128)
        src[i * 4 + 0] = 0;
        src[i * 4 + 1] = 0;
        src[i * 4 + 2] = 128;
        src[i * 4 + 3] = 128;
    }
    var out: [32 * 32 * 4]u8 = [_]u8{0} ** (32 * 32 * 4);
    downsampleBgraPremulToRgba32(&src, 4, 4, 16, &out);
    try std.testing.expectEqual(@as(u8, 255), out[0]);
    try std.testing.expectEqual(@as(u8, 0), out[1]);
    try std.testing.expectEqual(@as(u8, 0), out[2]);
    try std.testing.expectEqual(@as(u8, 128), out[3]);
}
