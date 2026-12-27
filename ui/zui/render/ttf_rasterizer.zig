//! Real anti-aliased TTF typography (embedded Roboto Regular/Medium via stb_truetype)
//! and crisp monochrome SDF vector icons mapped into the Private Use Area (0xE000..0xE01F).

const std = @import("std");
const types = @import("../types.zig");
const font_atlas = @import("font_atlas.zig");

pub const ICON_PUA_BASE: u21 = 0xE000;

const ROBOTO_REGULAR_TTF = @embedFile("assets/Roboto-Regular.ttf");
const ROBOTO_MEDIUM_TTF = @embedFile("assets/Roboto-Medium.ttf");

const STB_INFO_BUF_SIZE: usize = 256;

const ZuiStbGlyphMetrics = extern struct {
    width: u32,
    height: u32,
    bearing_x: f32,
    bearing_y: f32,
    advance: f32,
};

extern fn zui_stb_font_info_size() c_int;
extern fn zui_stb_init_font(
    font_buf: *anyopaque,
    font_buf_size: usize,
    ttf_data: [*]const u8,
    ttf_len: c_int,
) c_int;
extern fn zui_stb_rasterize_glyph(
    font_buf: *const anyopaque,
    codepoint: u32,
    px_size: u16,
    out_buf: [*]u8,
    out_stride: u32,
    max_w: u32,
    max_h: u32,
    out_metrics: *ZuiStbGlyphMetrics,
) c_int;

pub const TtfRasterizer = struct {
    regular_info: [STB_INFO_BUF_SIZE]u8 align(16) = undefined,
    medium_info: [STB_INFO_BUF_SIZE]u8 align(16) = undefined,

    pub fn init() !TtfRasterizer {
        if (zui_stb_font_info_size() > STB_INFO_BUF_SIZE) {
            return error.FontInfoBufferTooSmall;
        }

        var self: TtfRasterizer = .{};
        @memset(&self.regular_info, 0);
        @memset(&self.medium_info, 0);

        if (zui_stb_init_font(
            &self.regular_info,
            self.regular_info.len,
            ROBOTO_REGULAR_TTF.ptr,
            @intCast(ROBOTO_REGULAR_TTF.len),
        ) == 0) {
            return error.FontInitFailed;
        }

        if (zui_stb_init_font(
            &self.medium_info,
            self.medium_info.len,
            ROBOTO_MEDIUM_TTF.ptr,
            @intCast(ROBOTO_MEDIUM_TTF.len),
        ) == 0) {
            return error.FontInitFailed;
        }

        return self;
    }

    pub fn rasterizeCallback(
        ctx: ?*anyopaque,
        codepoint: u21,
        px_size: u16,
        weight: types.FontWeight,
        out_buf: []u8,
        out_stride: u32,
        max_w: u32,
        max_h: u32,
    ) ?font_atlas.GlyphMetrics {
        if (px_size == 0 or max_w == 0 or max_h == 0) return null;

        // Private Use Area vector SDF icons (0xE000 .. 0xE01F).
        if (codepoint >= ICON_PUA_BASE and codepoint < ICON_PUA_BASE + 32) {
            const raw_id: u16 = @intCast(codepoint - ICON_PUA_BASE);
            const icon_id = std.enums.fromInt(types.IconId, raw_id) orelse return null;
            if (icon_id == .none) return null;
            return rasterizeIcon(icon_id, px_size, out_buf, out_stride, max_w, max_h);
        }

        const self: *const TtfRasterizer = @ptrCast(@alignCast(ctx orelse return null));
        const info_ptr: *const anyopaque = switch (weight) {
            .regular => &self.regular_info,
            .medium, .semibold, .bold => &self.medium_info,
        };

        var m: ZuiStbGlyphMetrics = undefined;
        const ok = zui_stb_rasterize_glyph(
            info_ptr,
            @intCast(codepoint),
            px_size,
            out_buf.ptr,
            out_stride,
            max_w,
            max_h,
            &m,
        );
        if (ok == 0) return null;

        return .{
            .width = m.width,
            .height = m.height,
            .bearing_x = m.bearing_x,
            .bearing_y = m.bearing_y,
            .advance = m.advance,
        };
    }
};

// Verify at compile time that `rasterizeCallback` conforms to `font_atlas.RasterizeFn`.
comptime {
    _ = @as(font_atlas.RasterizeFn, TtfRasterizer.rasterizeCallback);
}

// ---------------------------------------------------------------------------
// Crisp Monochrome SDF Vector Icon Rasterizer (24x24 normalized viewbox)
// ---------------------------------------------------------------------------

fn rasterizeIcon(
    icon_id: types.IconId,
    px_size: u16,
    out_buf: []u8,
    out_stride: u32,
    max_w: u32,
    max_h: u32,
) font_atlas.GlyphMetrics {
    const dim: u32 = @min(@as(u32, px_size), @min(max_w, max_h));
    const fdim: f32 = @floatFromInt(dim);
    const scale_px: f32 = fdim / 24.0;
    const stroke_vb: f32 = 1.6 / @max(scale_px, 0.001);
    const half_stroke: f32 = stroke_vb * 0.5;

    var py: u32 = 0;
    while (py < dim) : (py += 1) {
        const y: f32 = ((@as(f32, @floatFromInt(py)) + 0.5) / fdim) * 24.0;
        var px: u32 = 0;
        while (px < dim) : (px += 1) {
            const x: f32 = ((@as(f32, @floatFromInt(px)) + 0.5) / fdim) * 24.0;
            const d_vb: f32 = iconSignedDistance(icon_id, x, y, half_stroke);
            const d_px: f32 = d_vb * scale_px;
            const cov = smoothstep(0.65, -0.65, d_px);
            const alpha: u8 = @intFromFloat(@round(cov * 255.0));
            out_buf[@as(usize, py) * out_stride + px] = alpha;
        }
    }

    return .{
        .width = dim,
        .height = dim,
        .bearing_x = 0.0,
        .bearing_y = fdim * 0.85,
        .advance = fdim,
    };
}

fn iconSignedDistance(icon_id: types.IconId, x: f32, y: f32, hs: f32) f32 {
    return switch (icon_id) {
        .none => 100.0,
        .back => blk: {
            const shaft = sdSegment(x, y, 5.0, 12.0, 19.0, 12.0) - hs;
            const top = sdSegment(x, y, 5.0, 12.0, 11.5, 5.5) - hs;
            const bot = sdSegment(x, y, 5.0, 12.0, 11.5, 18.5) - hs;
            break :blk @min(shaft, @min(top, bot));
        },
        .forward => blk: {
            const shaft = sdSegment(x, y, 5.0, 12.0, 19.0, 12.0) - hs;
            const top = sdSegment(x, y, 19.0, 12.0, 12.5, 5.5) - hs;
            const bot = sdSegment(x, y, 19.0, 12.0, 12.5, 18.5) - hs;
            break :blk @min(shaft, @min(top, bot));
        },
        .reload => blk: {
            // Circular arc open at upper-right (~40 deg gap) + arrowhead.
            const cx: f32 = 12.0;
            const cy: f32 = 12.0;
            const r: f32 = 7.0;
            const dx = x - cx;
            const dy = y - cy;
            const ang = std.math.atan2(dy, dx); // [-pi, pi]
            // Leave gap between -1.05 rad and -0.15 rad.
            const ring_d = @abs(@sqrt(dx * dx + dy * dy) - r) - hs;
            const arc_d = if (ang > -1.05 and ang < -0.15)
                @min(
                    sdPoint(x, y, cx + r * @cos(-1.05), cy + r * @sin(-1.05)) - hs,
                    sdPoint(x, y, cx + r * @cos(-0.15), cy + r * @sin(-0.15)) - hs,
                )
            else
                ring_d;
            // Arrowhead near top-right end of arc.
            const ax = cx + r * @cos(-1.05);
            const ay = cy + r * @sin(-1.05);
            const a1 = sdSegment(x, y, ax, ay, ax - 3.6, ay - 0.6) - hs;
            const a2 = sdSegment(x, y, ax, ay, ax + 0.6, ay + 3.6) - hs;
            break :blk @min(arc_d, @min(a1, a2));
        },
        .close => blk: {
            const d1 = sdSegment(x, y, 6.0, 6.0, 18.0, 18.0) - hs;
            const d2 = sdSegment(x, y, 18.0, 6.0, 6.0, 18.0) - hs;
            break :blk @min(d1, d2);
        },
        .plus => blk: {
            const h = sdSegment(x, y, 5.0, 12.0, 19.0, 12.0) - hs;
            const v = sdSegment(x, y, 12.0, 5.0, 12.0, 19.0) - hs;
            break :blk @min(h, v);
        },
        .search => blk: {
            const circle = @abs(sdPoint(x, y, 10.5, 10.5) - 6.0) - hs;
            const handle = sdSegment(x, y, 15.0, 15.0, 20.0, 20.0) - hs;
            break :blk @min(circle, handle);
        },
        .sidebar_toggle => blk: {
            const box = @abs(sdRoundedBox(x - 12.0, y - 12.0, 9.0, 8.0, 2.2)) - hs;
            const div = sdSegment(x, y, 9.0, 4.0, 9.0, 20.0) - hs;
            break :blk @min(box, div);
        },
        .history => blk: {
            const circle = @abs(sdPoint(x, y, 12.0, 12.0) - 8.2) - hs;
            const h_hand = sdSegment(x, y, 12.0, 12.0, 12.0, 7.2) - hs;
            const m_hand = sdSegment(x, y, 12.0, 12.0, 15.8, 14.2) - hs;
            break :blk @min(circle, @min(h_hand, m_hand));
        },
        .bookmarks => blk: {
            const l = sdSegment(x, y, 6.5, 4.5, 6.5, 20.0) - hs;
            const r = sdSegment(x, y, 17.5, 4.5, 17.5, 20.0) - hs;
            const t = sdSegment(x, y, 6.5, 4.5, 17.5, 4.5) - hs;
            const bl = sdSegment(x, y, 6.5, 20.0, 12.0, 15.2) - hs;
            const br = sdSegment(x, y, 17.5, 20.0, 12.0, 15.2) - hs;
            break :blk @min(@min(l, r), @min(t, @min(bl, br)));
        },
        .downloads => blk: {
            const shaft = sdSegment(x, y, 12.0, 4.5, 12.0, 15.0) - hs;
            const al = sdSegment(x, y, 7.5, 11.0, 12.0, 15.2) - hs;
            const ar = sdSegment(x, y, 16.5, 11.0, 12.0, 15.2) - hs;
            const tray_b = sdSegment(x, y, 5.0, 19.5, 19.0, 19.5) - hs;
            const tray_l = sdSegment(x, y, 5.0, 16.0, 5.0, 19.5) - hs;
            const tray_r = sdSegment(x, y, 19.0, 16.0, 19.0, 19.5) - hs;
            break :blk @min(@min(shaft, @min(al, ar)), @min(tray_b, @min(tray_l, tray_r)));
        },
        .settings => blk: {
            const outer = @abs(sdPoint(x, y, 12.0, 12.0) - 6.8) - hs;
            const inner = @abs(sdPoint(x, y, 12.0, 12.0) - 2.9) - hs;
            var teeth: f32 = 100.0;
            var i: usize = 0;
            while (i < 8) : (i += 1) {
                const a: f32 = @as(f32, @floatFromInt(i)) * (std.math.pi / 4.0);
                const ca = @cos(a);
                const sa = @sin(a);
                const t = sdSegment(x, y, 12.0 + ca * 6.8, 12.0 + sa * 6.8, 12.0 + ca * 9.5, 12.0 + sa * 9.5) - hs;
                teeth = @min(teeth, t);
            }
            break :blk @min(@min(outer, inner), teeth);
        },
        .sun => blk: {
            const core = @abs(sdPoint(x, y, 12.0, 12.0) - 4.2) - hs;
            var rays: f32 = 100.0;
            var i: usize = 0;
            while (i < 8) : (i += 1) {
                const a: f32 = @as(f32, @floatFromInt(i)) * (std.math.pi / 4.0);
                const ca = @cos(a);
                const sa = @sin(a);
                const r = sdSegment(x, y, 12.0 + ca * 6.8, 12.0 + sa * 6.8, 12.0 + ca * 9.6, 12.0 + sa * 9.6) - hs;
                rays = @min(rays, r);
            }
            break :blk @min(core, rays);
        },
        .moon => blk: {
            // Crescent formed by subtracting an offset circle from the main circle.
            const c_outer = sdPoint(x, y, 11.5, 12.0) - 7.8;
            const c_cut = sdPoint(x, y, 15.2, 8.8) - 6.6;
            const crescent = @max(c_outer, -c_cut);
            break :blk @abs(crescent) - hs;
        },
        .chevron_down => blk: {
            const l = sdSegment(x, y, 6.0, 9.0, 12.0, 15.0) - hs;
            const r = sdSegment(x, y, 18.0, 9.0, 12.0, 15.0) - hs;
            break :blk @min(l, r);
        },
        .chevron_right => blk: {
            const t = sdSegment(x, y, 9.0, 6.0, 15.0, 12.0) - hs;
            const b = sdSegment(x, y, 9.0, 18.0, 15.0, 12.0) - hs;
            break :blk @min(t, b);
        },
        .lock => blk: {
            const body = @abs(sdRoundedBox(x - 12.0, y - 15.2, 6.8, 4.8, 1.8)) - hs;
            const shackle_l = sdSegment(x, y, 8.4, 10.4, 8.4, 7.6) - hs;
            const shackle_r = sdSegment(x, y, 15.6, 10.4, 15.6, 7.6) - hs;
            const dy = y - 7.6;
            const arch_d = if (dy <= 0.0)
                @abs(sdPoint(x, y, 12.0, 7.6) - 3.6) - hs
            else
                100.0;
            break :blk @min(@min(body, arch_d), @min(shackle_l, shackle_r));
        },
        .globe => blk: {
            const outer = @abs(sdPoint(x, y, 12.0, 12.0) - 8.5) - hs;
            const equator = sdSegment(x, y, 3.5, 12.0, 20.5, 12.0) - hs;
            // Approximate vertical meridian ellipse using scaled distance.
            const ex = (x - 12.0) / 4.2;
            const ey = (y - 12.0) / 8.5;
            const meridian = @abs(@sqrt(ex * ex + ey * ey) - 1.0) * 5.6 - hs;
            break :blk @min(outer, @min(equator, meridian));
        },
    };
}

inline fn smoothstep(edge0: f32, edge1: f32, x: f32) f32 {
    const t = std.math.clamp((x - edge0) / (edge1 - edge0), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

inline fn sdPoint(px: f32, py: f32, cx: f32, cy: f32) f32 {
    const dx = px - cx;
    const dy = py - cy;
    return @sqrt(dx * dx + dy * dy);
}

fn sdSegment(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) f32 {
    const pax = px - ax;
    const pay = py - ay;
    const bax = bx - ax;
    const bay = by - ay;
    const denom = bax * bax + bay * bay;
    const h = if (denom > 0.0001) std.math.clamp((pax * bax + pay * bay) / denom, 0.0, 1.0) else 0.0;
    const dx = pax - bax * h;
    const dy = pay - bay * h;
    return @sqrt(dx * dx + dy * dy);
}

fn sdRoundedBox(px: f32, py: f32, bx: f32, by: f32, r: f32) f32 {
    const qx = @abs(px) - bx + r;
    const qy = @abs(py) - by + r;
    const ox = @max(qx, 0.0);
    const oy = @max(qy, 0.0);
    return @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy), 0.0) - r;
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "ttf_rasterizer: init succeeds on embedded Roboto Regular & Medium" {
    const rast = try TtfRasterizer.init();
    _ = rast;
}

test "ttf_rasterizer: rasterizes A, g, e with anti-aliased coverage and valid metrics" {
    const testing = std.testing;
    var rast = try TtfRasterizer.init();

    const samples = [_]u21{ 'A', 'g', 'e' };
    var scratch: [128 * 128]u8 = undefined;

    for (samples) |cp| {
        @memset(&scratch, 0);
        const m = TtfRasterizer.rasterizeCallback(&rast, cp, 20, .regular, &scratch, 128, 128, 128) orelse
            return error.TestExpectedGlyph;
        try testing.expect(m.width > 0);
        try testing.expect(m.height > 0);
        try testing.expect(m.advance > 0.0);

        var saw_partial = false;
        var saw_solid = false;
        var y: u32 = 0;
        while (y < m.height) : (y += 1) {
            var x: u32 = 0;
            while (x < m.width) : (x += 1) {
                const a = scratch[@as(usize, y) * 128 + x];
                if (a > 0 and a < 255) saw_partial = true;
                if (a == 255) saw_solid = true;
            }
        }
        try testing.expect(saw_partial);
        try testing.expect(saw_solid);

        // Medium weight also succeeds.
        @memset(&scratch, 0);
        const m_med = TtfRasterizer.rasterizeCallback(&rast, cp, 20, .medium, &scratch, 128, 128, 128) orelse
            return error.TestExpectedGlyph;
        try testing.expect(m_med.width > 0 and m_med.advance > 0.0);
    }
}

test "ttf_rasterizer: rasterizes all 17 IconIds via PUA with crisp anti-aliased coverage" {
    const testing = std.testing;
    var rast = try TtfRasterizer.init();

    const all_icons = [_]types.IconId{
        .back,
        .forward,
        .reload,
        .close,
        .plus,
        .search,
        .sidebar_toggle,
        .history,
        .bookmarks,
        .downloads,
        .settings,
        .sun,
        .moon,
        .chevron_down,
        .chevron_right,
        .lock,
        .globe,
    };

    var scratch: [128 * 128]u8 = undefined;
    for (all_icons) |id| {
        @memset(&scratch, 0);
        const cp: u21 = ICON_PUA_BASE + @as(u21, @intFromEnum(id));
        const m = TtfRasterizer.rasterizeCallback(&rast, cp, 16, .regular, &scratch, 128, 128, 128) orelse
            return error.TestExpectedIcon;
        try testing.expectEqual(@as(u32, 16), m.width);
        try testing.expectEqual(@as(u32, 16), m.height);

        var non_zero: usize = 0;
        var saw_partial = false;
        var y: u32 = 0;
        while (y < m.height) : (y += 1) {
            var x: u32 = 0;
            while (x < m.width) : (x += 1) {
                const a = scratch[@as(usize, y) * 128 + x];
                if (a > 0) non_zero += 1;
                if (a > 0 and a < 255) saw_partial = true;
            }
        }
        try testing.expect(non_zero > 10);
        try testing.expect(saw_partial);
    }
}
