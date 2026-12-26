//! Unit tests for ZUI Track C (`utf8.zig`, `font_atlas.zig`, `batcher.zig`).

const std = @import("std");
const testing = std.testing;
const types = @import("../types.zig");
const utf8 = @import("utf8.zig");
const font_atlas = @import("font_atlas.zig");
const batcher = @import("batcher.zig");

const FontAtlas = font_atlas.FontAtlas;
const Batcher = batcher.Batcher;

/// Minimal mock SoA arena matching the Track B contract used by `Batcher.emitArena`.
const MockArena = struct {
    node_len: u16 = 0,
    layouts: [64]types.LayoutInput = @splat(.{}),
    styles: [64]types.VisualStyle = @splat(.{}),
    rects: [64]types.Rect = @splat(.{}),
    text_scratch: [1024]u8 = undefined,
    text_len: usize = 0,
    text_inputs: [types.MAX_TEXT_INPUTS]types.TextInputState = @splat(.{}),

    fn addText(self: *MockArena, s: []const u8) struct { off: u32, len: u32 } {
        const off = self.text_len;
        @memcpy(self.text_scratch[off .. off + s.len], s);
        self.text_len += s.len;
        return .{ .off = @intCast(off), .len = @intCast(s.len) };
    }

    fn addNode(
        self: *MockArena,
        li: types.LayoutInput,
        st: types.VisualStyle,
        r: types.Rect,
    ) u16 {
        const idx: u16 = @intCast(self.node_len);
        self.layouts[idx] = li;
        self.styles[idx] = st;
        self.rects[idx] = r;
        self.node_len += 1;
        return idx;
    }
};

// ---------------------------------------------------------------------------
// UTF-8 tests
// ---------------------------------------------------------------------------

test "utf8: ASCII, 2-byte, 3-byte, 4-byte decoding" {
    const sample = "A\xC3\xA9\xE2\x80\xA6\xF0\x9F\x9A\x80"; // "Aé…🚀"
    var iter = utf8.Iterator.init(sample);

    try testing.expectEqual(@as(?u21, 'A'), iter.next());
    try testing.expectEqual(@as(?u21, 0x00E9), iter.next()); // é
    try testing.expectEqual(@as(?u21, 0x2026), iter.next()); // …
    try testing.expectEqual(@as(?u21, 0x1F680), iter.next()); // 🚀
    try testing.expectEqual(@as(?u21, null), iter.next());
}

test "utf8: invalid bytes replaced with U+FFFD without panicking" {
    // Stray continuation, overlong 2-byte, surrogate, truncated 3-byte, valid 'Z'
    const bad = [_]u8{
        0x80, // stray continuation
        0xC0, 0xAF, // overlong '/'
        0xED, 0xA0, 0x80, // UTF-16 surrogate U+D800
        0xE2, 0x82, // truncated 3-byte sequence at end before invalid lead
        0xFF, // impossible lead byte
        'Z',
    };
    var iter = utf8.Iterator.init(&bad);
    var saw_z = false;
    var fffd_count: usize = 0;
    while (iter.next()) |cp| {
        if (cp == utf8.REPLACEMENT_CHAR) fffd_count += 1;
        if (cp == 'Z') saw_z = true;
    }
    try testing.expect(saw_z);
    try testing.expect(fffd_count >= 5);
}

test "utf8: truncationBoundary never splits codepoints" {
    const sample = "Hi\xE2\x80\xA6!"; // 2 + 3 + 1 = 6 bytes
    try testing.expectEqual(@as(usize, 0), utf8.truncationBoundary(sample, 0));
    try testing.expectEqual(@as(usize, 1), utf8.truncationBoundary(sample, 1));
    try testing.expectEqual(@as(usize, 2), utf8.truncationBoundary(sample, 2));
    try testing.expectEqual(@as(usize, 2), utf8.truncationBoundary(sample, 3)); // inside '…'
    try testing.expectEqual(@as(usize, 2), utf8.truncationBoundary(sample, 4)); // inside '…'
    try testing.expectEqual(@as(usize, 5), utf8.truncationBoundary(sample, 5)); // full '…'
    try testing.expectEqual(@as(usize, 6), utf8.truncationBoundary(sample, 6));
    try testing.expectEqual(@as(usize, 6), utf8.truncationBoundary(sample, 99));
}

// ---------------------------------------------------------------------------
// FontAtlas tests
// ---------------------------------------------------------------------------

test "font_atlas: cache hit/miss, shelf packing padding, and dirty_rect tracking" {
    const atlas = try FontAtlas.create(testing.allocator, null, null);
    defer atlas.destroy(testing.allocator);

    try testing.expect(atlas.takeDirtyRect() == null);

    const g1 = try atlas.ensureGlyph('A', 16.0, .regular);
    try testing.expect(g1.occupied);
    try testing.expect(g1.u1 > g1.u0);
    try testing.expect(g1.v1 > g1.v0);
    try testing.expectEqual(@as(usize, 1), atlas.entry_count);

    // Cache hit returns same entry without incrementing entry_count.
    const g1_hit = try atlas.ensureGlyph('A', 16.0, .regular);
    try testing.expectEqual(g1, g1_hit);
    try testing.expectEqual(@as(usize, 1), atlas.entry_count);

    // Dirty rect tracks modified region and resets cleanly.
    const d1 = atlas.takeDirtyRect() orelse return error.TestExpectedDirtyRect;
    try testing.expect(d1.w > 0 and d1.h > 0);
    try testing.expect(atlas.takeDirtyRect() == null);

    // Second glyph packs with 1px padding (no UV overlap).
    const g2 = try atlas.ensureGlyph('B', 16.0, .regular);
    try testing.expectEqual(@as(usize, 2), atlas.entry_count);
    const inv_w: f32 = 1.0 / @as(f32, @floatFromInt(types.ATLAS_WIDTH));
    try testing.expect(g2.u0 >= g1.u1 + inv_w * 0.99);

    // Dirty rect tracks only the newly packed glyph.
    const d2 = atlas.takeDirtyRect() orelse return error.TestExpectedDirtyRect;
    try testing.expect(d2.x > d1.x);

    // Procedural rasterizer produces genuine smooth anti-aliased values (0 < a < 255).
    var saw_partial_alpha = false;
    for (atlas.pixels) |p| {
        if (p > 0 and p < 255) {
            saw_partial_alpha = true;
            break;
        }
    }
    try testing.expect(saw_partial_alpha);
}

test "font_atlas: measureText matches TextMeasureFn and scales with font size" {
    const atlas = try FontAtlas.create(testing.allocator, null, null);
    defer atlas.destroy(testing.allocator);

    const cb: types.TextMeasureFn = FontAtlas.measureTextCallback;
    const w_empty = cb(atlas, "", 14.0, .regular);
    const w_small = cb(atlas, "Zawra", 12.0, .regular);
    const w_large = cb(atlas, "Zawra", 24.0, .regular);
    const w_bold = cb(atlas, "Zawra", 12.0, .bold);

    try testing.expectEqual(@as(f32, 0.0), w_empty);
    try testing.expect(w_small > 0.0);
    try testing.expect(w_large > w_small * 1.8);
    try testing.expect(w_bold > w_small);
}

test "font_atlas: truncateWithEllipsis preserves UTF-8 codepoint boundaries" {
    const atlas = try FontAtlas.create(testing.allocator, null, null);
    defer atlas.destroy(testing.allocator);

    const text = "Caf\xC3\xA9 \xE2\x80\x94 Zawra Browser \xF0\x9F\x9A\x80";
    var out: [128]u8 = undefined;

    // Wide budget keeps original text intact.
    const untrunc = atlas.truncateWithEllipsis(&out, text, 1000.0, 14.0, .regular);
    try testing.expectEqualStrings(text, untrunc);

    // Tight budget truncates cleanly with U+2026 ellipsis and valid UTF-8.
    const target_w = atlas.measureText("Caf\xC3\xA9 \xE2\x80\x94", 14.0, .regular);
    const trunc = atlas.truncateWithEllipsis(&out, text, target_w, 14.0, .regular);
    try testing.expect(std.mem.endsWith(u8, trunc, font_atlas.ELLIPSIS_UTF8));
    try testing.expect(std.unicode.utf8ValidateSlice(trunc));
    try testing.expect(atlas.measureText(trunc, 14.0, .regular) <= target_w + 0.01);

    // ASCII fallback mode uses "...".
    atlas.prefer_ascii_ellipsis = true;
    const trunc_ascii = atlas.truncateWithEllipsis(&out, text, target_w, 14.0, .regular);
    try testing.expect(std.mem.endsWith(u8, trunc_ascii, font_atlas.ELLIPSIS_FALLBACK));
    try testing.expect(std.unicode.utf8ValidateSlice(trunc_ascii));
}

// ---------------------------------------------------------------------------
// Batcher tests
// ---------------------------------------------------------------------------

test "batcher: push primitives, reset O(1), and scissor culling" {
    var b = Batcher.init();
    const clip: types.Rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 };

    try b.pushRect(.{ .x = 10, .y = 10, .w = 40, .h = 40 }, clip, 0xFFFFFFFF, 4.0);
    try b.pushBorder(.{ .x = 5, .y = 5, .w = 20, .h = 20 }, clip, 0, 0xE5A04AFF, 1.0, 2.0);
    try b.pushGlyph(.{ .x = 20, .y = 20, .w = 8, .h = 12 }, clip, .{ .x = 0, .y = 0, .w = 0.1, .h = 0.1 }, 0xECEEF2FF, 0);
    try b.pushImage(.{ .x = 30, .y = 30, .w = 16, .h = 16 }, clip, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, 0xFFFFFFFF, 7, 3.0);
    try b.pushIcon(.{ .x = 50, .y = 50, .w = 16, .h = 16 }, clip, .search, 0x9096A2FF);
    try testing.expectEqual(@as(usize, 5), b.slice().len);

    // Completely outside clip -> silently culled.
    try b.pushRect(.{ .x = 200, .y = 200, .w = 20, .h = 20 }, clip, 0xFFFFFFFF, 0);
    try testing.expectEqual(@as(usize, 5), b.slice().len);

    // Zero-area rect -> silently culled.
    try b.pushRect(.{ .x = 10, .y = 10, .w = 0, .h = 20 }, clip, 0xFFFFFFFF, 0);
    try testing.expectEqual(@as(usize, 5), b.slice().len);

    // Partially intersecting -> emitted.
    try b.pushRect(.{ .x = 90, .y = 90, .w = 40, .h = 40 }, clip, 0xFFFFFFFF, 0);
    try testing.expectEqual(@as(usize, 6), b.slice().len);

    b.reset();
    try testing.expectEqual(@as(usize, 0), b.slice().len);
}

test "batcher: emitArena enforces strict layer order (base -> overlay -> modal) and HiDPI scaling" {
    const atlas = try FontAtlas.create(testing.allocator, null, null);
    defer atlas.destroy(testing.allocator);

    var arena: MockArena = .{};
    // Intentionally insert modal first, overlay second, base last.
    _ = arena.addNode(
        .{ .kind = .rect, .layer = .modal, .id = 3 },
        .{ .bg = 0x333333FF },
        .{ .x = 10, .y = 10, .w = 100, .h = 100 },
    );
    _ = arena.addNode(
        .{ .kind = .rect, .layer = .overlay, .id = 2 },
        .{ .bg = 0x222222FF },
        .{ .x = 10, .y = 10, .w = 100, .h = 100 },
    );
    const label = arena.addText("Hi");
    const base_idx = arena.addNode(
        .{ .kind = .rect, .layer = .base, .id = 1, .first_child = 3 },
        .{ .bg = 0x111111FF },
        .{ .x = 0, .y = 0, .w = 200, .h = 100 },
    );
    _ = arena.addNode(
        .{ .kind = .text, .layer = .base, .parent = base_idx, .id = 4 },
        .{ .text_color = 0xECEEF2FF, .font_size = 14.0, .text_offset = label.off, .text_len = label.len },
        .{ .x = 8, .y = 8, .w = 80, .h = 24 },
    );

    var b = Batcher.init();
    try b.emitArena(&arena, atlas, 2.0, 0, 0, .web_view);

    const qs = b.slice();
    try testing.expect(qs.len >= 5); // base rect + 'H' + 'i' + overlay rect + modal rect

    // Base rect emitted first with 2x HiDPI scale.
    try testing.expectEqual(@as(types.Color, 0x111111FF), qs[0].color);
    try testing.expectEqual(@as(f32, 400.0), qs[0].rect.w);
    try testing.expectEqual(@as(f32, 200.0), qs[0].rect.h);

    // Last two quads must be overlay followed by modal.
    try testing.expectEqual(@as(types.Color, 0x222222FF), qs[qs.len - 2].color);
    try testing.expectEqual(@as(types.Color, 0x333333FF), qs[qs.len - 1].color);
}

test "batcher: fails loudly with error.QuadBufferFull when MAX_QUADS is reached" {
    var b = Batcher.init();
    const r: types.Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    const clip: types.Rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 };

    var i: usize = 0;
    while (i < types.MAX_QUADS) : (i += 1) {
        try b.pushRect(r, clip, 0xFFFFFFFF, 0);
    }
    try testing.expectEqual(types.MAX_QUADS, b.slice().len);
    try testing.expectError(error.QuadBufferFull, b.pushRect(r, clip, 0xFFFFFFFF, 0));
}

test "batcher: emitArena emits glyph_r8 for .icon nodes" {
    const atlas = try FontAtlas.create(testing.allocator, null, null);
    defer atlas.destroy(testing.allocator);

    var arena: MockArena = .{};
    _ = arena.addNode(
        .{ .kind = .icon, .layer = .base, .id = 10 },
        .{ .icon_id = .search, .text_color = 0xECEEF2FF },
        .{ .x = 20, .y = 30, .w = 24, .h = 24 },
    );

    var b = Batcher.init();
    b.atlas_texture_id = 3;
    try b.emitArena(&arena, atlas, 2.0, 0, 0, .web_view);

    const qs = b.slice();
    try testing.expectEqual(@as(usize, 1), qs.len);
    try testing.expectEqual(@intFromEnum(types.QuadKind.glyph_r8), qs[0].kind);
    try testing.expectEqual(@as(u32, 3), qs[0].texture_id);
    try testing.expectEqual(@as(types.Color, 0xECEEF2FF), qs[0].color);
    try testing.expect(qs[0].uv.w > 0.0 and qs[0].uv.h > 0.0);
}

test "batcher: focused .input emits caret quad at measured cursor position" {
    const atlas = try FontAtlas.create(testing.allocator, null, null);
    defer atlas.destroy(testing.allocator);

    var arena: MockArena = .{};
    const sample = "hello";
    @memcpy(arena.text_inputs[0].buf[0..sample.len], sample);
    arena.text_inputs[0].len = sample.len;
    arena.text_inputs[0].cursor = 3; // after "hel"
    arena.text_inputs[0].used = true;

    _ = arena.addNode(
        .{ .kind = .input, .layer = .base, .id = 42, .pad_l = 10, .pad_r = 10, .pad_t = 4, .pad_b = 4 },
        .{ .input_slot = 0, .text_color = 0xECEEF2FF, .font_size = 14.0, .font_weight = .regular },
        .{ .x = 20, .y = 10, .w = 200, .h = 34 },
    );

    var b = Batcher.init();
    const scale: f32 = 2.0;
    try b.emitArena(&arena, atlas, scale, 0, 0, .{ .input = 42 });

    const expected_dx = atlas.measureText(sample[0..3], 14.0, .regular);
    const expected_x = (20.0 + 10.0 + expected_dx) * scale;
    const expected_w = 1.5 * scale;
    const accent = types.DEFAULT_PALETTE[0].accent;

    var found_caret = false;
    for (b.slice()) |q| {
        if (q.kind == @intFromEnum(types.QuadKind.rect_sdf) and
            q.border_width == 0 and
            q.color == accent and
            @abs(q.rect.w - expected_w) < 0.01)
        {
            try testing.expectApproxEqAbs(expected_x, q.rect.x, 0.01);
            found_caret = true;
            break;
        }
    }
    try testing.expect(found_caret);
}

test "batcher: empty .input emits dimmed placeholder glyphs" {
    const atlas = try FontAtlas.create(testing.allocator, null, null);
    defer atlas.destroy(testing.allocator);

    var arena: MockArena = .{};
    _ = arena.addNode(
        .{ .kind = .input, .layer = .base, .id = 77, .pad_l = 8, .pad_r = 8, .pad_t = 4, .pad_b = 4 },
        .{ .input_slot = 0, .text_color = 0xECEEF2FF, .font_size = 14.0, .font_weight = .regular },
        .{ .x = 0, .y = 0, .w = 240, .h = 32 },
    );

    var b = Batcher.init();
    try b.emitArena(&arena, atlas, 1.0, 0, 0, .web_view);

    var glyph_count: usize = 0;
    for (b.slice()) |q| {
        if (q.kind == @intFromEnum(types.QuadKind.glyph_r8)) {
            try testing.expectEqual(@as(types.Color, 0xECEEF280), q.color);
            glyph_count += 1;
        }
    }
    try testing.expect(glyph_count > 0);
}
