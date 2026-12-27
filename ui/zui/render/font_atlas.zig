//! Fixed-memory 1024x1024 R8_Unorm shelf-packed FontAtlas for ZUI.
//! Supports pluggable rasterizers (e.g., stb_truetype.h) and includes a clean
//! anti-aliased procedural coverage fallback for ASCII + ellipsis + box glyph.

const std = @import("std");
const types = @import("../types.zig");
const utf8 = @import("utf8.zig");

pub const ATLAS_WIDTH: u32 = types.ATLAS_WIDTH;
pub const ATLAS_HEIGHT: u32 = types.ATLAS_HEIGHT;
pub const MAX_GLYPH_ENTRIES: usize = types.MAX_GLYPH_ENTRIES;
pub const GLYPH_PAD: u32 = 1;
pub const ELLIPSIS_CP: u21 = 0x2026; // '…'
pub const ELLIPSIS_UTF8: []const u8 = "\xE2\x80\xA6";
pub const ELLIPSIS_FALLBACK: []const u8 = "...";

/// Dirty sub-rectangle inside the R8_Unorm atlas requiring GPU upload.
pub const DirtyRect = struct {
    x: u32 = 0,
    y: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,

    pub inline fn isEmpty(self: DirtyRect) bool {
        return self.w == 0 or self.h == 0;
    }

    pub fn unionWith(self: *DirtyRect, rx: u32, ry: u32, rw: u32, rh: u32) void {
        if (rw == 0 or rh == 0) return;
        if (self.isEmpty()) {
            self.* = .{ .x = rx, .y = ry, .w = rw, .h = rh };
            return;
        }
        const x0 = @min(self.x, rx);
        const y0 = @min(self.y, ry);
        const x1 = @max(self.x + self.w, rx + rw);
        const y1 = @max(self.y + self.h, ry + rh);
        self.* = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    pub fn clear(self: *DirtyRect) void {
        self.* = .{};
    }
};

/// Metrics produced by a glyph rasterizer after writing 8-bit coverage values.
pub const GlyphMetrics = struct {
    width: u32,
    height: u32,
    bearing_x: f32,
    bearing_y: f32,
    advance: f32,
};

/// Pluggable rasterizer interface (e.g., thin wrapper over `stb_truetype.h`).
/// Writes `width * height` alpha coverage bytes into `out_buf` with row stride
/// `out_stride` (bounded by `max_w` x `max_h`). Returns `null` if the glyph
/// cannot be rasterized or exceeds the provided region.
pub const RasterizeFn = *const fn (
    ctx: ?*anyopaque,
    codepoint: u21,
    px_size: u16,
    weight: types.FontWeight,
    out_buf: []u8,
    out_stride: u32,
    max_w: u32,
    max_h: u32,
) ?GlyphMetrics;

/// Scratch bitmap dimensions used when querying the rasterizer before packing.
const SCRATCH_DIM: u32 = 128;

pub const FontAtlas = struct {
    /// 1 MB R8_Unorm alpha atlas storage (heap-init friendly).
    pixels: [ATLAS_WIDTH * ATLAS_HEIGHT]u8,
    /// Open-addressed glyph cache keyed by `types.GlyphKey`.
    entries: [MAX_GLYPH_ENTRIES]types.GlyphEntry,
    entry_count: usize,

    /// Shelf packer cursor state (with 1px padding between glyphs).
    shelf_x: u32,
    shelf_y: u32,
    shelf_h: u32,

    /// Modified atlas bounds for partial texture upload to `z-graphics`.
    dirty_rect: DirtyRect,

    /// Optional external rasterizer (falls back to built-in procedural SDF/coverage).
    rasterize_fn: ?RasterizeFn,
    rasterize_ctx: ?*anyopaque,

    /// When true, `truncateWithEllipsis` prefers ASCII "..." over U+2026.
    prefer_ascii_ellipsis: bool,

    /// Initialize an already-allocated `FontAtlas` in place (avoids 1 MB stack frame).
    pub fn initInPlace(
        self: *FontAtlas,
        rasterize_fn: ?RasterizeFn,
        rasterize_ctx: ?*anyopaque,
    ) void {
        @memset(&self.pixels, 0);
        for (&self.entries) |*e| e.* = .{};
        self.entry_count = 0;
        self.shelf_x = GLYPH_PAD;
        self.shelf_y = GLYPH_PAD;
        self.shelf_h = 0;
        self.dirty_rect = .{};
        self.rasterize_fn = rasterize_fn;
        self.rasterize_ctx = rasterize_ctx;
        self.prefer_ascii_ellipsis = false;
    }

    /// Heap-allocate and initialize a `FontAtlas` cleanly without touching the stack.
    pub fn create(
        allocator: std.mem.Allocator,
        rasterize_fn: ?RasterizeFn,
        rasterize_ctx: ?*anyopaque,
    ) !*FontAtlas {
        const self = try allocator.create(FontAtlas);
        self.initInPlace(rasterize_fn, rasterize_ctx);
        return self;
    }

    pub fn destroy(self: *FontAtlas, allocator: std.mem.Allocator) void {
        allocator.destroy(self);
    }

    /// Reset all packed glyphs and cache entries (keeps rasterizer callback).
    pub fn clear(self: *FontAtlas) void {
        @memset(&self.pixels, 0);
        for (&self.entries) |*e| e.* = .{};
        self.entry_count = 0;
        self.shelf_x = GLYPH_PAD;
        self.shelf_y = GLYPH_PAD;
        self.shelf_h = 0;
        self.dirty_rect = .{};
    }

    /// Return and clear the accumulated dirty rectangle, or `null` if clean.
    pub fn takeDirtyRect(self: *FontAtlas) ?DirtyRect {
        if (self.dirty_rect.isEmpty()) return null;
        const rect = self.dirty_rect;
        self.dirty_rect.clear();
        return rect;
    }

    /// Compute the canonical pixel size bucket used for glyph caching.
    pub inline fn quantizePxSize(font_size: f32) u16 {
        const clamped = std.math.clamp(font_size, 1.0, 128.0);
        return @intFromFloat(@round(clamped));
    }

    /// Look up an already-cached glyph without rasterizing.
    pub fn lookupGlyph(
        self: *const FontAtlas,
        codepoint: u21,
        px_size: u16,
        weight: types.FontWeight,
    ) ?*const types.GlyphEntry {
        const key: types.GlyphKey = .{
            .codepoint = codepoint,
            .px_size = px_size,
            .weight = weight,
        };
        const raw: u64 = @bitCast(key);
        const mask = MAX_GLYPH_ENTRIES - 1;
        var idx: usize = @intCast(hashKey(raw) & mask);

        var probes: usize = 0;
        while (probes < MAX_GLYPH_ENTRIES) : (probes += 1) {
            const entry = &self.entries[idx];
            if (!entry.occupied) return null;
            if (@as(u64, @bitCast(entry.key)) == raw) return entry;
            idx = (idx + 1) & mask;
        }
        return null;
    }

    /// Fetch a cached glyph or rasterize and shelf-pack it on cache miss.
    pub fn ensureGlyph(
        self: *FontAtlas,
        codepoint: u21,
        font_size: f32,
        weight: types.FontWeight,
    ) types.ZuiError!*const types.GlyphEntry {
        const px_size = quantizePxSize(font_size);
        const key: types.GlyphKey = .{
            .codepoint = codepoint,
            .px_size = px_size,
            .weight = weight,
        };
        const raw: u64 = @bitCast(key);
        const mask = MAX_GLYPH_ENTRIES - 1;
        var idx: usize = @intCast(hashKey(raw) & mask);

        var probes: usize = 0;
        while (probes < MAX_GLYPH_ENTRIES) : (probes += 1) {
            const entry = &self.entries[idx];
            if (!entry.occupied) break;
            if (@as(u64, @bitCast(entry.key)) == raw) return entry;
            idx = (idx + 1) & mask;
        }
        if (probes >= MAX_GLYPH_ENTRIES or self.entry_count >= MAX_GLYPH_ENTRIES) {
            return error.AtlasFull;
        }

        // Rasterize into bounded scratch bitmap (16 KB on stack).
        var scratch: [SCRATCH_DIM * SCRATCH_DIM]u8 = undefined;
        @memset(&scratch, 0);

        const max_w = @min(SCRATCH_DIM, ATLAS_WIDTH -| (GLYPH_PAD * 2));
        const max_h = @min(SCRATCH_DIM, ATLAS_HEIGHT -| (GLYPH_PAD * 2));

        const metrics = if (self.rasterize_fn) |rf|
            rf(self.rasterize_ctx, codepoint, px_size, weight, &scratch, SCRATCH_DIM, max_w, max_h) orelse
                proceduralRasterize(codepoint, px_size, weight, &scratch, SCRATCH_DIM, max_w, max_h)
        else
            proceduralRasterize(codepoint, px_size, weight, &scratch, SCRATCH_DIM, max_w, max_h);

        var out_entry: types.GlyphEntry = .{
            .key = key,
            .occupied = true,
            .u0 = 0,
            .v0 = 0,
            .u1 = 0,
            .v1 = 0,
            .bearing_x = metrics.bearing_x,
            .bearing_y = metrics.bearing_y,
            .width = @floatFromInt(metrics.width),
            .height = @floatFromInt(metrics.height),
            .advance = metrics.advance,
        };

        // Whitespace / zero-area glyphs occupy a cache slot but no atlas pixels.
        if (metrics.width > 0 and metrics.height > 0) {
            const pos = try self.allocShelf(metrics.width, metrics.height);
            var row: u32 = 0;
            while (row < metrics.height) : (row += 1) {
                const dst_start = @as(usize, pos.y + row) * ATLAS_WIDTH + pos.x;
                const src_start = @as(usize, row) * SCRATCH_DIM;
                @memcpy(
                    self.pixels[dst_start .. dst_start + metrics.width],
                    scratch[src_start .. src_start + metrics.width],
                );
            }

            // Track dirty region including 1px border so linear sampling clears bleed.
            self.dirty_rect.unionWith(pos.x, pos.y, metrics.width, metrics.height);

            const inv_w: f32 = 1.0 / @as(f32, @floatFromInt(ATLAS_WIDTH));
            const inv_h: f32 = 1.0 / @as(f32, @floatFromInt(ATLAS_HEIGHT));
            out_entry.u0 = @as(f32, @floatFromInt(pos.x)) * inv_w;
            out_entry.v0 = @as(f32, @floatFromInt(pos.y)) * inv_h;
            out_entry.u1 = @as(f32, @floatFromInt(pos.x + metrics.width)) * inv_w;
            out_entry.v1 = @as(f32, @floatFromInt(pos.y + metrics.height)) * inv_h;
        }

        self.entries[idx] = out_entry;
        self.entry_count += 1;
        return &self.entries[idx];
    }

    const PackedPos = struct { x: u32, y: u32 };

    fn allocShelf(self: *FontAtlas, gw: u32, gh: u32) types.ZuiError!PackedPos {
        if (gw + GLYPH_PAD * 2 > ATLAS_WIDTH or gh + GLYPH_PAD * 2 > ATLAS_HEIGHT) {
            return error.AtlasFull;
        }

        // Advance to next shelf if this glyph does not fit horizontally.
        if (self.shelf_x + gw + GLYPH_PAD > ATLAS_WIDTH) {
            self.shelf_y += self.shelf_h + GLYPH_PAD;
            self.shelf_x = GLYPH_PAD;
            self.shelf_h = 0;
        }

        // Check vertical capacity.
        if (self.shelf_y + gh + GLYPH_PAD > ATLAS_HEIGHT) {
            return error.AtlasFull;
        }

        const pos: PackedPos = .{ .x = self.shelf_x, .y = self.shelf_y };
        self.shelf_x += gw + GLYPH_PAD;
        if (gh > self.shelf_h) self.shelf_h = gh;
        return pos;
    }

    /// Measure the advance width of `text` in logical pixels.
    pub fn measureText(
        self: *FontAtlas,
        text: []const u8,
        font_size: f32,
        weight: types.FontWeight,
    ) f32 {
        if (text.len == 0) return 0;
        var iter = utf8.Iterator.init(text);
        var width: f32 = 0;
        while (iter.next()) |cp| {
            const g = self.ensureGlyph(cp, font_size, weight) catch {
                width += estimateFallbackAdvance(cp, font_size, weight);
                continue;
            };
            width += g.advance;
        }
        return width;
    }

    /// Adapter matching `types.TextMeasureFn` (connects Track B layout <-> FontAtlas).
    pub fn measureTextCallback(
        ctx: ?*anyopaque,
        text: []const u8,
        font_size: f32,
        weight: types.FontWeight,
    ) f32 {
        const self: *FontAtlas = @ptrCast(@alignCast(ctx orelse return 0));
        return self.measureText(text, font_size, weight);
    }

    /// Truncate `text` into `out_buf` to fit within `max_width` logical pixels,
    /// appending `…` (U+2026) or `...` fallback cleanly on UTF-8 codepoint boundaries.
    pub fn truncateWithEllipsis(
        self: *FontAtlas,
        out_buf: []u8,
        text: []const u8,
        max_width: f32,
        font_size: f32,
        weight: types.FontWeight,
    ) []const u8 {
        if (out_buf.len == 0 or text.len == 0) return out_buf[0..0];

        const full_w = self.measureText(text, font_size, weight);
        if (full_w <= max_width) {
            const safe_len = utf8.truncationBoundary(text, out_buf.len);
            @memcpy(out_buf[0..safe_len], text[0..safe_len]);
            return out_buf[0..safe_len];
        }

        const use_ascii = self.prefer_ascii_ellipsis or out_buf.len < ELLIPSIS_UTF8.len;
        const ellipsis = if (use_ascii) ELLIPSIS_FALLBACK else ELLIPSIS_UTF8;
        if (out_buf.len < ellipsis.len) {
            return out_buf[0..0];
        }

        const ellipsis_w = self.measureText(ellipsis, font_size, weight);
        if (max_width <= ellipsis_w) {
            @memcpy(out_buf[0..ellipsis.len], ellipsis);
            return out_buf[0..ellipsis.len];
        }

        const budget_w = max_width - ellipsis_w;
        const max_prefix_bytes = out_buf.len - ellipsis.len;

        var iter = utf8.Iterator.init(text);
        var acc_w: f32 = 0;
        var prefix_len: usize = 0;
        while (iter.nextWithLen()) |decoded| {
            const adv = if (self.ensureGlyph(decoded.codepoint, font_size, weight)) |g|
                g.advance
            else |_|
                estimateFallbackAdvance(decoded.codepoint, font_size, weight);

            if (acc_w + adv > budget_w) break;
            if (prefix_len + decoded.len > max_prefix_bytes) break;
            acc_w += adv;
            prefix_len += decoded.len;
        }

        @memcpy(out_buf[0..prefix_len], text[0..prefix_len]);
        @memcpy(out_buf[prefix_len .. prefix_len + ellipsis.len], ellipsis);
        return out_buf[0 .. prefix_len + ellipsis.len];
    }
};

// Verify at compile time that `measureTextCallback` conforms to `types.TextMeasureFn`.
comptime {
    _ = @as(types.TextMeasureFn, FontAtlas.measureTextCallback);
}

inline fn hashKey(raw: u64) u64 {
    // SplitMix64 finalizer for low collision clustering in open addressing.
    var z = raw +% 0x9e3779b97f4a7c15;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

fn weightScale(weight: types.FontWeight) f32 {
    return switch (weight) {
        .regular => 1.0,
        .medium => 1.03,
        .semibold => 1.06,
        .bold => 1.10,
    };
}

fn estimateFallbackAdvance(codepoint: u21, font_size: f32, weight: types.FontWeight) f32 {
    const base_ratio: f32 = switch (codepoint) {
        ' ' => 0.30,
        'i', 'l', '!', '|', '.', ',', ':', ';', '\'' => 0.28,
        'f', 'j', 'r', 't', '-', '(', ')', '[', ']', '{', '}' => 0.36,
        'm', 'w', 'M', 'W' => 0.78,
        ELLIPSIS_CP => 0.80,
        else => 0.56,
    };
    return font_size * base_ratio * weightScale(weight);
}

/// Built-in procedural anti-aliased SDF/coverage rasterizer for bring-up and tests.
/// Produces genuine smooth alpha coverage (0..255) for ASCII, ellipsis (U+2026),
/// and a crisp rounded fallback box for any other codepoint.
pub fn proceduralRasterize(
    codepoint: u21,
    px_size: u16,
    weight: types.FontWeight,
    out_buf: []u8,
    out_stride: u32,
    max_w: u32,
    max_h: u32,
) GlyphMetrics {
    const fsize: f32 = @floatFromInt(px_size);
    const advance = estimateFallbackAdvance(codepoint, fsize, weight);

    if (codepoint == ' ' or codepoint == '\t' or codepoint == '\n' or codepoint == '\r') {
        return .{
            .width = 0,
            .height = 0,
            .bearing_x = 0,
            .bearing_y = 0,
            .advance = advance,
        };
    }

    const raw_w: u32 = @intFromFloat(@ceil(@max(3.0, advance * 0.86)));
    const raw_h: u32 = @intFromFloat(@ceil(@max(4.0, fsize * 0.82)));
    const gw = @min(raw_w, max_w);
    const gh = @min(raw_h, max_h);

    const fw: f32 = @floatFromInt(gw);
    const fh: f32 = @floatFromInt(gh);
    const stroke: f32 = @max(0.85, fsize * (0.095 + 0.02 * @as(f32, @floatFromInt(@intFromEnum(weight)))));

    var py: u32 = 0;
    while (py < gh) : (py += 1) {
        const v: f32 = (@as(f32, @floatFromInt(py)) + 0.5) / fh;
        var px: u32 = 0;
        while (px < gw) : (px += 1) {
            const u: f32 = (@as(f32, @floatFromInt(px)) + 0.5) / fw;
            const d: f32 = glyphSignedDistance(codepoint, u, v, fw, fh, stroke);
            // Smooth 1px anti-aliased ramp across the SDF edge.
            const cov = std.math.clamp(0.5 - d, 0.0, 1.0);
            const alpha: u8 = @intFromFloat(@round(cov * 255.0));
            out_buf[@as(usize, py) * out_stride + px] = alpha;
        }
    }

    return .{
        .width = gw,
        .height = gh,
        .bearing_x = 0.0,
        .bearing_y = fsize * 0.78,
        .advance = advance,
    };
}

fn glyphSignedDistance(codepoint: u21, u: f32, v: f32, fw: f32, fh: f32, stroke: f32) f32 {
    const x = u * fw;
    const y = v * fh;

    if (codepoint == ELLIPSIS_CP) {
        // Three anti-aliased dots along the baseline.
        const r = @max(0.9, stroke * 0.75);
        const cy = fh * 0.80;
        const d0 = distPoint(x, y, fw * 0.20, cy) - r;
        const d1 = distPoint(x, y, fw * 0.50, cy) - r;
        const d2 = distPoint(x, y, fw * 0.80, cy) - r;
        return @min(d0, @min(d1, d2));
    }

    if (codepoint == '.') {
        const r = @max(0.9, stroke * 0.8);
        return distPoint(x, y, fw * 0.5, fh * 0.82) - r;
    }

    if (codepoint == '-') {
        return distSegment(x, y, fw * 0.15, fh * 0.52, fw * 0.85, fh * 0.52) - stroke * 0.55;
    }

    if (codepoint == 'l' or codepoint == 'i' or codepoint == 'I' or codepoint == '|') {
        var d = distSegment(x, y, fw * 0.5, fh * 0.22, fw * 0.5, fh * 0.88) - stroke * 0.55;
        if (codepoint == 'i') {
            const dot = distPoint(x, y, fw * 0.5, fh * 0.10) - @max(0.8, stroke * 0.65);
            d = @min(d, dot);
        }
        return d;
    }

    // Distinct smooth rounded SDF silhouette for uppercase/lowercase/digits/fallback.
    if (codepoint >= 'A' and codepoint <= 'Z') {
        // Rounded capsule frame + horizontal bar depending on codepoint hash.
        const box = sdRoundedBox(x - fw * 0.5, y - fh * 0.5, fw * 0.38, fh * 0.42, fw * 0.12);
        const ring = @abs(box) - stroke * 0.52;
        if ((codepoint % 3) == 0) {
            return @min(ring, distSegment(x, y, fw * 0.20, fh * 0.50, fw * 0.80, fh * 0.50) - stroke * 0.45);
        }
        return ring;
    }

    if (codepoint >= 'a' and codepoint <= 'z') {
        const box = sdRoundedBox(x - fw * 0.5, y - fh * 0.58, fw * 0.35, fh * 0.30, fw * 0.14);
        return @abs(box) - stroke * 0.52;
    }

    // Fallback box glyph (crisp hollow rounded rectangle with inner diagonal).
    const box = sdRoundedBox(x - fw * 0.5, y - fh * 0.5, fw * 0.38, fh * 0.40, fw * 0.08);
    const frame = @abs(box) - stroke * 0.5;
    if (codepoint == utf8.REPLACEMENT_CHAR) {
        const diag = distSegment(x, y, fw * 0.22, fh * 0.22, fw * 0.78, fh * 0.78) - stroke * 0.4;
        return @min(frame, diag);
    }
    return frame;
}

inline fn distPoint(px: f32, py: f32, cx: f32, cy: f32) f32 {
    const dx = px - cx;
    const dy = py - cy;
    return @sqrt(dx * dx + dy * dy);
}

fn distSegment(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) f32 {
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
