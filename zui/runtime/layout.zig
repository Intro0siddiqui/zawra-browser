//! Two-sweep O(N) layout engine over the SoA flat Arena.
//! Sweep 1 (bottom-up): intrinsic sizing, text measurement, min/max clamping, pad, gap.
//! Sweep 2 (top-down):  fill distribution, row/col/stack placement, align, scroll clipping.

const std = @import("std");
const types = @import("../types.zig");
const arena_mod = @import("arena.zig");
const state_mod = @import("state.zig");

pub const Arena = arena_mod.Arena;
pub const RuntimeState = state_mod.RuntimeState;

pub const NO_NODE = types.NO_NODE;
pub const Rect = types.Rect;
pub const Layer = types.Layer;
pub const LayoutInput = types.LayoutInput;
pub const TextMeasureFn = types.TextMeasureFn;

pub const LayoutConfig = struct {
    viewport_w: f32,
    viewport_h: f32,
    dpi_scale: f32 = 1.0,
    measure_text: ?TextMeasureFn = null,
    measure_ctx: ?*anyopaque = null,
};

/// Monospace fallback used when no `TextMeasureFn` (FontAtlas) is provided.
/// Counts UTF-8 codepoints so multi-byte characters measure as 1 cell.
pub fn fallbackMeasureText(text: []const u8, font_size: f32) f32 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        count += 1;
        i += @min(seq_len, text.len - i);
    }
    return @as(f32, @floatFromInt(count)) * font_size * 0.6;
}

inline fn snapToPixel(val: f32, dpi_scale: f32) f32 {
    if (dpi_scale <= 0.0) return val;
    return @round(val * dpi_scale) / dpi_scale;
}

inline fn clampAxis(val: f32, min_v: f32, max_v: f32) f32 {
    var out = val;
    if (min_v > 0 and out < min_v) out = min_v;
    if (max_v > 0 and out > max_v) out = max_v;
    return out;
}

inline fn isHidden(l: LayoutInput) bool {
    return (l.flags & types.F_HIDDEN) != 0;
}

/// Run the two-sweep O(N) layout pass on `arena`.
pub fn computeLayout(arena: *Arena, state: ?*RuntimeState, config: LayoutConfig) void {
    const scale = if (config.dpi_scale > 0.0) config.dpi_scale else 1.0;

    // -----------------------------------------------------------------------
    // Sweep 1: Bottom-up intrinsic measurement
    // -----------------------------------------------------------------------
    var idx_rev: usize = arena.node_len;
    while (idx_rev > 0) {
        idx_rev -= 1;
        const idx: u16 = @intCast(idx_rev);
        const l = arena.layouts[idx];

        if (isHidden(l)) {
            arena.measured_w[idx] = 0;
            arena.measured_h[idx] = 0;
            continue;
        }

        const pad_x = l.pad_l + l.pad_r;
        const pad_y = l.pad_t + l.pad_b;
        var content_w: f32 = 0;
        var content_h: f32 = 0;

        switch (l.kind) {
            .row => {
                var visible_count: usize = 0;
                var child = l.first_child;
                while (child != NO_NODE) : (child = arena.layouts[child].next_sibling) {
                    if (isHidden(arena.layouts[child])) continue;
                    content_w += arena.measured_w[child];
                    content_h = @max(content_h, arena.measured_h[child]);
                    visible_count += 1;
                }
                if (visible_count > 1) {
                    content_w += l.gap * @as(f32, @floatFromInt(visible_count - 1));
                }
            },
            .col => {
                var visible_count: usize = 0;
                var child = l.first_child;
                while (child != NO_NODE) : (child = arena.layouts[child].next_sibling) {
                    if (isHidden(arena.layouts[child])) continue;
                    content_w = @max(content_w, arena.measured_w[child]);
                    content_h += arena.measured_h[child];
                    visible_count += 1;
                }
                if (visible_count > 1) {
                    content_h += l.gap * @as(f32, @floatFromInt(visible_count - 1));
                }
            },
            .scroll => {
                var visible_count: usize = 0;
                var child = l.first_child;
                while (child != NO_NODE) : (child = arena.layouts[child].next_sibling) {
                    if (isHidden(arena.layouts[child])) continue;
                    content_w = @max(content_w, arena.measured_w[child]);
                    content_h += arena.measured_h[child];
                    visible_count += 1;
                }
                if (visible_count > 1) {
                    content_h += l.gap * @as(f32, @floatFromInt(visible_count - 1));
                }
                arena.styles[idx].content_size = content_h + pad_y;
            },
            .stack => {
                var child = l.first_child;
                while (child != NO_NODE) : (child = arena.layouts[child].next_sibling) {
                    if (isHidden(arena.layouts[child])) continue;
                    content_w = @max(content_w, arena.measured_w[child]);
                    content_h = @max(content_h, arena.measured_h[child]);
                }
            },
            .text => {
                const style = arena.styles[idx];
                const text = arena.getText(idx);
                if (config.measure_text) |measure_fn| {
                    content_w = measure_fn(config.measure_ctx, text, style.font_size, style.font_weight);
                } else {
                    content_w = fallbackMeasureText(text, style.font_size);
                }
                content_h = style.font_size * 1.4;
            },
            .input => {
                const style = arena.styles[idx];
                const text = arena.getText(idx);
                if (config.measure_text) |measure_fn| {
                    content_w = measure_fn(config.measure_ctx, text, style.font_size, style.font_weight);
                } else {
                    content_w = fallbackMeasureText(text, style.font_size);
                }
                content_h = style.font_size * 1.6;
            },
            .none, .spacer, .rect, .icon, .image => {},
        }

        const raw_w = if (l.w > 0) l.w else content_w + pad_x;
        const raw_h = if (l.h > 0) l.h else content_h + pad_y;

        arena.measured_w[idx] = clampAxis(raw_w, l.min_w, l.max_w);
        arena.measured_h[idx] = clampAxis(raw_h, l.min_h, l.max_h);
    }

    // -----------------------------------------------------------------------
    // Sweep 2: Top-down placement by layer (base -> overlay -> modal)
    // -----------------------------------------------------------------------
    const viewport: Rect = .{
        .x = 0,
        .y = 0,
        .w = config.viewport_w,
        .h = config.viewport_h,
    };

    const layers = [_]Layer{ .base, .overlay, .modal };
    for (layers) |layer| {
        var i: u16 = 0;
        while (i < arena.node_len) : (i += 1) {
            const l = arena.layouts[i];
            if (l.parent != NO_NODE or l.layer != layer) continue;

            if (isHidden(l)) {
                arena.rects[i] = .{};
                arena.clips[i] = .{};
                continue;
            }

            const rw = if ((l.flags & types.F_FILL_W) != 0)
                clampAxis(viewport.w, l.min_w, l.max_w)
            else
                arena.measured_w[i];

            const rh = if ((l.flags & types.F_FILL_H) != 0)
                clampAxis(viewport.h, l.min_h, l.max_h)
            else
                arena.measured_h[i];

            var rx: f32 = viewport.x;
            var ry: f32 = viewport.y;
            if (layer == .modal) {
                rx = viewport.x + @max(0.0, (viewport.w - rw) * 0.5);
                ry = viewport.y + @max(0.0, (viewport.h - rh) * 0.5);
            } else if (layer == .overlay) {
                rx = viewport.x + @max(0.0, (viewport.w - rw) * 0.5);
                ry = viewport.y + 84.0;
            }

            const root_rect: Rect = .{
                .x = snapToPixel(rx, scale),
                .y = snapToPixel(ry, scale),
                .w = snapToPixel(rw, scale),
                .h = snapToPixel(rh, scale),
            };
            placeSubtree(arena, state, i, root_rect, viewport, scale);
        }
    }
}

fn alignOffset(origin: f32, container_size: f32, item_size: f32, alignment: types.Align) f32 {
    return switch (alignment) {
        .start, .stretch => origin,
        .center => origin + (container_size - item_size) * 0.5,
        .end => origin + (container_size - item_size),
    };
}

fn placeSubtree(
    arena: *Arena,
    state: ?*RuntimeState,
    idx: u16,
    rect: Rect,
    parent_clip: Rect,
    dpi_scale: f32,
) void {
    const l = arena.layouts[idx];
    arena.rects[idx] = rect;

    const my_clip = if (l.kind == .scroll or (l.flags & types.F_CLIP) != 0)
        parent_clip.intersect(rect)
    else
        parent_clip;
    arena.clips[idx] = my_clip;

    const inner_x = rect.x + l.pad_l;
    const inner_y = rect.y + l.pad_t;
    const inner_w = @max(0.0, rect.w - (l.pad_l + l.pad_r));
    const inner_h = @max(0.0, rect.h - (l.pad_t + l.pad_b));

    switch (l.kind) {
        .row => placeRow(arena, state, l, inner_x, inner_y, inner_w, inner_h, my_clip, dpi_scale),
        .col => placeCol(arena, state, l, inner_x, inner_y, inner_w, inner_h, my_clip, dpi_scale, 0.0),
        .scroll => {
            const content_total = arena.styles[idx].content_size;
            const inner_content_h = @max(0.0, content_total - (l.pad_t + l.pad_b));
            const max_scroll_y = @max(0.0, inner_content_h - inner_h);
            var offset_y: f32 = 0.0;
            if (state) |st| {
                st.setScrollMax(l.id, max_scroll_y) catch {};
                offset_y = st.getScrollOffset(l.id);
            }
            placeCol(arena, state, l, inner_x, inner_y, inner_w, inner_h, my_clip, dpi_scale, offset_y);
        },
        .stack => placeStack(arena, state, l, inner_x, inner_y, inner_w, inner_h, my_clip, dpi_scale),
        else => {},
    }
}

fn placeRow(
    arena: *Arena,
    state: ?*RuntimeState,
    l: LayoutInput,
    inner_x: f32,
    inner_y: f32,
    inner_w: f32,
    inner_h: f32,
    my_clip: Rect,
    dpi_scale: f32,
) void {
    var visible_count: usize = 0;
    var fill_count: usize = 0;
    var fixed_w: f32 = 0;

    var child = l.first_child;
    while (child != NO_NODE) : (child = arena.layouts[child].next_sibling) {
        const cl = arena.layouts[child];
        if (isHidden(cl)) {
            arena.rects[child] = .{};
            arena.clips[child] = .{};
            continue;
        }
        visible_count += 1;
        if ((cl.flags & types.F_FILL_W) != 0) {
            fill_count += 1;
        } else {
            fixed_w += arena.measured_w[child];
        }
    }

    if (visible_count == 0) return;

    const total_gap = if (visible_count > 1)
        l.gap * @as(f32, @floatFromInt(visible_count - 1))
    else
        0.0;
    const remaining_w = @max(0.0, inner_w - fixed_w - total_gap);
    const fill_w = if (fill_count > 0)
        remaining_w / @as(f32, @floatFromInt(fill_count))
    else
        0.0;

    const used_w = if (fill_count > 0) inner_w else fixed_w + total_gap;
    var cursor_x = alignOffset(inner_x, inner_w, used_w, l.align_main);

    child = l.first_child;
    while (child != NO_NODE) : (child = arena.layouts[child].next_sibling) {
        const cl = arena.layouts[child];
        if (isHidden(cl)) continue;

        const cw = if ((cl.flags & types.F_FILL_W) != 0)
            clampAxis(fill_w, cl.min_w, cl.max_w)
        else
            arena.measured_w[child];

        const ch = if ((cl.flags & types.F_FILL_H) != 0 or l.align_cross == .stretch)
            clampAxis(inner_h, cl.min_h, cl.max_h)
        else
            arena.measured_h[child];

        const cy = alignOffset(inner_y, inner_h, ch, l.align_cross);
        const child_rect: Rect = .{
            .x = snapToPixel(cursor_x, dpi_scale),
            .y = snapToPixel(cy, dpi_scale),
            .w = snapToPixel(cw, dpi_scale),
            .h = snapToPixel(ch, dpi_scale),
        };
        placeSubtree(arena, state, child, child_rect, my_clip, dpi_scale);
        cursor_x += cw + l.gap;
    }
}

fn placeCol(
    arena: *Arena,
    state: ?*RuntimeState,
    l: LayoutInput,
    inner_x: f32,
    inner_y: f32,
    inner_w: f32,
    inner_h: f32,
    my_clip: Rect,
    dpi_scale: f32,
    scroll_offset_y: f32,
) void {
    var visible_count: usize = 0;
    var fill_count: usize = 0;
    var fixed_h: f32 = 0;

    var child = l.first_child;
    while (child != NO_NODE) : (child = arena.layouts[child].next_sibling) {
        const cl = arena.layouts[child];
        if (isHidden(cl)) {
            arena.rects[child] = .{};
            arena.clips[child] = .{};
            continue;
        }
        visible_count += 1;
        if ((cl.flags & types.F_FILL_H) != 0) {
            fill_count += 1;
        } else {
            fixed_h += arena.measured_h[child];
        }
    }

    if (visible_count == 0) return;

    const total_gap = if (visible_count > 1)
        l.gap * @as(f32, @floatFromInt(visible_count - 1))
    else
        0.0;
    const remaining_h = @max(0.0, inner_h - fixed_h - total_gap);
    const fill_h = if (fill_count > 0)
        remaining_h / @as(f32, @floatFromInt(fill_count))
    else
        0.0;

    const used_h = if (fill_count > 0) inner_h else fixed_h + total_gap;
    var cursor_y = if (l.kind == .scroll)
        inner_y - scroll_offset_y
    else
        alignOffset(inner_y, inner_h, used_h, l.align_main) - scroll_offset_y;

    child = l.first_child;
    while (child != NO_NODE) : (child = arena.layouts[child].next_sibling) {
        const cl = arena.layouts[child];
        if (isHidden(cl)) continue;

        const ch = if ((cl.flags & types.F_FILL_H) != 0)
            clampAxis(fill_h, cl.min_h, cl.max_h)
        else
            arena.measured_h[child];

        const cw = if ((cl.flags & types.F_FILL_W) != 0 or l.align_cross == .stretch)
            clampAxis(inner_w, cl.min_w, cl.max_w)
        else
            arena.measured_w[child];

        const cx = alignOffset(inner_x, inner_w, cw, l.align_cross);
        const child_rect: Rect = .{
            .x = snapToPixel(cx, dpi_scale),
            .y = snapToPixel(cursor_y, dpi_scale),
            .w = snapToPixel(cw, dpi_scale),
            .h = snapToPixel(ch, dpi_scale),
        };
        placeSubtree(arena, state, child, child_rect, my_clip, dpi_scale);
        cursor_y += ch + l.gap;
    }
}

fn placeStack(
    arena: *Arena,
    state: ?*RuntimeState,
    l: LayoutInput,
    inner_x: f32,
    inner_y: f32,
    inner_w: f32,
    inner_h: f32,
    my_clip: Rect,
    dpi_scale: f32,
) void {
    var child = l.first_child;
    while (child != NO_NODE) : (child = arena.layouts[child].next_sibling) {
        const cl = arena.layouts[child];
        if (isHidden(cl)) {
            arena.rects[child] = .{};
            arena.clips[child] = .{};
            continue;
        }

        const cw = if ((cl.flags & types.F_FILL_W) != 0 or l.align_main == .stretch)
            clampAxis(inner_w, cl.min_w, cl.max_w)
        else
            arena.measured_w[child];

        const ch = if ((cl.flags & types.F_FILL_H) != 0 or l.align_cross == .stretch)
            clampAxis(inner_h, cl.min_h, cl.max_h)
        else
            arena.measured_h[child];

        const cx = alignOffset(inner_x, inner_w, cw, l.align_main);
        const cy = alignOffset(inner_y, inner_h, ch, l.align_cross);
        const child_rect: Rect = .{
            .x = snapToPixel(cx, dpi_scale),
            .y = snapToPixel(cy, dpi_scale),
            .w = snapToPixel(cw, dpi_scale),
            .h = snapToPixel(ch, dpi_scale),
        };
        placeSubtree(arena, state, child, child_rect, my_clip, dpi_scale);
    }
}
