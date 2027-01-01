//! Fixed-capacity SDF quad and scissor-clip batcher matching `z-graphics` `ui_sdf`.
//! Zero per-frame heap allocations; fails loudly with `error.QuadBufferFull`.

const std = @import("std");
const types = @import("../types.zig");
const utf8 = @import("utf8.zig");
const font_atlas = @import("font_atlas.zig");

pub const MAX_QUADS: usize = types.MAX_QUADS;
pub const LAYER_ORDER = [_]types.Layer{ .base, .overlay, .modal };

/// Maximum scratch text length used when formatting a single ellipsized node.
const TEXT_NODE_SCRATCH_CAP: usize = 512;

/// Default unclipped scissor bounds (large positive extent).
pub const UNCLIPPED: types.Rect = .{ .x = -1.0e9, .y = -1.0e9, .w = 2.0e9, .h = 2.0e9 };

pub const Batcher = struct {
    quads: [MAX_QUADS]types.SdfQuad,
    count: usize,
    atlas_texture_id: u32,

    pub fn init() Batcher {
        return .{
            .quads = undefined,
            .count = 0,
            .atlas_texture_id = 0,
        };
    }

    pub fn initInPlace(self: *Batcher) void {
        self.count = 0;
        self.atlas_texture_id = 0;
    }

    /// O(1) frame reset.
    pub inline fn reset(self: *Batcher) void {
        self.count = 0;
    }

    /// Return the active slice of emitted GPU-ready `SdfQuad`s.
    pub inline fn slice(self: *const Batcher) []const types.SdfQuad {
        return self.quads[0..self.count];
    }

    inline fn pushRaw(self: *Batcher, quad: types.SdfQuad) types.ZuiError!void {
        // Automatic scissor culling: drop zero-area rects or quads outside clip.
        if (quad.rect.w <= 0 or quad.rect.h <= 0) return;
        const visible = quad.rect.intersect(quad.clip);
        if (visible.w <= 0 or visible.h <= 0) return;

        if (self.count >= MAX_QUADS) return error.QuadBufferFull;
        self.quads[self.count] = quad;
        self.count += 1;
    }

    /// Push a solid rounded rectangle SDF quad.
    pub fn pushRect(
        self: *Batcher,
        rect: types.Rect,
        clip: types.Rect,
        color: types.Color,
        radius: f32,
    ) types.ZuiError!void {
        try self.pushRaw(.{
            .rect = rect,
            .clip = clip,
            .uv = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
            .color = color,
            .border_color = 0,
            .radius = radius,
            .border_width = 0,
            .kind = @intFromEnum(types.QuadKind.rect_sdf),
            .texture_id = 0,
        });
    }

    /// Push a rounded rectangle SDF quad with optional fill and border stroke.
    pub fn pushBorder(
        self: *Batcher,
        rect: types.Rect,
        clip: types.Rect,
        fill_color: types.Color,
        border_color: types.Color,
        border_width: f32,
        radius: f32,
    ) types.ZuiError!void {
        try self.pushRaw(.{
            .rect = rect,
            .clip = clip,
            .uv = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
            .color = fill_color,
            .border_color = border_color,
            .radius = radius,
            .border_width = border_width,
            .kind = @intFromEnum(types.QuadKind.rect_sdf),
            .texture_id = 0,
        });
    }

    /// Push a single R8_Unorm glyph quad from the font atlas.
    pub fn pushGlyph(
        self: *Batcher,
        rect: types.Rect,
        clip: types.Rect,
        uv: types.Rect,
        color: types.Color,
        texture_id: u32,
    ) types.ZuiError!void {
        try self.pushRaw(.{
            .rect = rect,
            .clip = clip,
            .uv = uv,
            .color = color,
            .border_color = 0,
            .radius = 0,
            .border_width = 0,
            .kind = @intFromEnum(types.QuadKind.glyph_r8),
            .texture_id = texture_id,
        });
    }

    /// Push an RGBA image quad (e.g., dynamic tab favicon texture).
    pub fn pushImage(
        self: *Batcher,
        rect: types.Rect,
        clip: types.Rect,
        uv: types.Rect,
        tint: types.Color,
        texture_id: u32,
        radius: f32,
    ) types.ZuiError!void {
        try self.pushRaw(.{
            .rect = rect,
            .clip = clip,
            .uv = uv,
            .color = tint,
            .border_color = 0,
            .radius = radius,
            .border_width = 0,
            .kind = @intFromEnum(types.QuadKind.image_rgba),
            .texture_id = texture_id,
        });
    }

    /// Push a built-in monochrome SDF icon quad.
    pub fn pushIcon(
        self: *Batcher,
        rect: types.Rect,
        clip: types.Rect,
        icon_id: types.IconId,
        color: types.Color,
    ) types.ZuiError!void {
        if (icon_id == .none) return;
        try self.pushRaw(.{
            .rect = rect,
            .clip = clip,
            .uv = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
            .color = color,
            .border_color = 0,
            .radius = 0,
            .border_width = 0,
            .kind = @intFromEnum(types.QuadKind.icon_sdf),
            .texture_id = @intFromEnum(icon_id),
        });
    }

    /// Walk all visible nodes in `arena` strictly by layer (`base` -> `overlay` -> `modal`)
    /// and emit HiDPI-scaled `SdfQuad` instances into this batcher.
    ///
    /// Expected `arena` structural fields (Track B SoA arena contract):
    /// - `node_len: u16`
    /// - `layouts: [MAX_NODES]types.LayoutInput`
    /// - `styles: [MAX_NODES]types.VisualStyle`
    /// - `rects: [MAX_NODES]types.Rect`
    /// - `text_scratch: []const u8` (or array)
    /// Optional:
    /// - `text_inputs: [MAX_TEXT_INPUTS]types.TextInputState`
    pub fn emitArena(
        self: *Batcher,
        arena: anytype,
        atlas: *font_atlas.FontAtlas,
        scale: f32,
        hovered_id: u32,
        active_id: u32,
        focus_target: types.FocusTarget,
    ) types.ZuiError!void {
        const s = if (scale > 0) scale else 1.0;

        for (LAYER_ORDER) |target_layer| {
            var i: usize = 0;
            while (i < arena.node_len) : (i += 1) {
                const li = arena.layouts[i];
                if (li.layer != target_layer) continue;

                // Only start traversal at layer roots (either true roots or nodes
                // whose parent belongs to a different layer).
                const is_layer_root = (li.parent == types.NO_NODE) or
                    (li.parent < arena.node_len and arena.layouts[li.parent].layer != target_layer);
                if (!is_layer_root) continue;

                // Skip subtrees whose ancestor chain is hidden.
                if (isAncestorHidden(arena, li.parent)) continue;

                const inherited_clip = computeInheritedClip(arena, li.parent);
                try self.emitSubtree(
                    arena,
                    @intCast(i),
                    target_layer,
                    inherited_clip,
                    atlas,
                    s,
                    hovered_id,
                    active_id,
                    focus_target,
                );
            }
        }
    }

    fn emitSubtree(
        self: *Batcher,
        arena: anytype,
        node_idx: u16,
        target_layer: types.Layer,
        parent_clip: types.Rect,
        atlas: *font_atlas.FontAtlas,
        scale: f32,
        hovered_id: u32,
        active_id: u32,
        focus_target: types.FocusTarget,
    ) types.ZuiError!void {
        if (node_idx == types.NO_NODE or node_idx >= arena.node_len) return;
        const li = arena.layouts[node_idx];
        if (li.layer != target_layer) return;
        if ((li.flags & types.F_HIDDEN) != 0) return;

        const st = arena.styles[node_idx];
        const nr = arena.rects[node_idx];

        const active_clip = if ((li.flags & types.F_CLIP) != 0)
            parent_clip.intersect(nr)
        else
            parent_clip;

        // Emit this node's visual quads.
        try self.emitNodeVisuals(
            arena,
            li,
            st,
            nr,
            active_clip,
            atlas,
            scale,
            hovered_id,
            active_id,
            focus_target,
        );

        // Recursively emit children belonging to the same layer.
        var child = li.first_child;
        while (child != types.NO_NODE and child < arena.node_len) {
            const cli = arena.layouts[child];
            if (cli.layer == target_layer) {
                try self.emitSubtree(
                    arena,
                    child,
                    target_layer,
                    active_clip,
                    atlas,
                    scale,
                    hovered_id,
                    active_id,
                    focus_target,
                );
            }
            child = cli.next_sibling;
        }
    }

    fn emitNodeVisuals(
        self: *Batcher,
        arena: anytype,
        li: types.LayoutInput,
        st: types.VisualStyle,
        nr: types.Rect,
        clip: types.Rect,
        atlas: *font_atlas.FontAtlas,
        scale: f32,
        hovered_id: u32,
        active_id: u32,
        focus_target: types.FocusTarget,
    ) types.ZuiError!void {
        const srect = scaleRect(nr, scale);
        const sclip = scaleRect(clip, scale);
        const sradius = st.radius * scale;
        const sborder = st.border_width * scale;

        const is_interactive = (li.flags & types.F_INTERACTIVE) != 0 and li.id != 0;
        const is_hovered = is_interactive and li.id == hovered_id;
        const is_active = is_interactive and li.id == active_id;
        const is_focused = switch (focus_target) {
            .web_view => false,
            .input => |fid| li.kind == .input and li.id != 0 and li.id == fid,
        };

        var bg = st.bg;
        if (is_active and bg != 0) {
            bg = adjustBrightness(bg, 1.18);
        } else if (is_hovered and bg != 0) {
            bg = adjustBrightness(bg, 1.09);
        }

        // Background / border emission for containers, rects, and inputs.
        if (st.border_width > 0 and st.border_color != 0) {
            try self.pushBorder(srect, sclip, bg, st.border_color, sborder, sradius);
        } else if (bg != 0) {
            try self.pushRect(srect, sclip, bg, sradius);
        }

        // Focus ring overlay for active `.input` nodes.
        if (is_focused) {
            const accent = types.DEFAULT_PALETTE[0].accent;
            try self.pushBorder(srect, sclip, 0, accent, 1.5 * scale, sradius);
        }

        switch (li.kind) {
            .text => {
                const raw_text = if (st.static_text.len > 0) st.static_text else sliceArenaText(arena, st.text_offset, st.text_len);
                if (raw_text.len > 0) {
                    const max_w = @max(0.0, nr.w - li.pad_l - li.pad_r);
                    try self.emitText(
                        raw_text,
                        nr.x + li.pad_l,
                        nr.y + li.pad_t,
                        max_w,
                        nr.h - li.pad_t - li.pad_b,
                        clip,
                        st.text_color,
                        st.font_size,
                        st.font_weight,
                        (li.flags & types.F_ELLIPSIS) != 0,
                        atlas,
                        scale,
                    );
                }
            },
            .input => {
                const input_text = getInputText(arena, st);
                const max_w = @max(0.0, nr.w - li.pad_l - li.pad_r);
                const inner_h = nr.h - li.pad_t - li.pad_b;
                const input_clip = clip.intersect(.{
                    .x = nr.x + li.pad_l,
                    .y = nr.y,
                    .w = max_w,
                    .h = nr.h,
                });
                const s_input_clip = types.Rect{
                    .x = input_clip.x * scale,
                    .y = input_clip.y * scale,
                    .w = input_clip.w * scale,
                    .h = input_clip.h * scale,
                };
                if (input_text.len > 0) {
                    try self.emitText(
                        input_text,
                        nr.x + li.pad_l,
                        nr.y + li.pad_t,
                        max_w,
                        inner_h,
                        input_clip,
                        st.text_color,
                        st.font_size,
                        st.font_weight,
                        true,
                        atlas,
                        scale,
                    );
                } else {
                    const placeholder: []const u8 = switch (st.input_slot) {
                        0 => "Search or enter URL...",
                        1 => "Find in page...",
                        3 => "Filter console...",
                        else => "",
                    };
                    if (placeholder.len > 0) {
                        const placeholder_color = (st.text_color & 0xFFFFFF00) | 0x80;
                        try self.emitText(
                            placeholder,
                            nr.x + li.pad_l,
                            nr.y + li.pad_t,
                            max_w,
                            inner_h,
                            clip,
                            placeholder_color,
                            st.font_size,
                            st.font_weight,
                            true,
                            atlas,
                            scale,
                        );
                    }
                }
                if (is_focused) {
                    const raw_cursor = getInputCursor(arena, st, input_text.len);
                    const cursor = @min(raw_cursor, input_text.len);
                    const raw_anchor = getInputSelAnchor(arena, st, cursor);
                    const anchor = @min(raw_anchor, input_text.len);
                    if (anchor != cursor and max_w > 0.0) {
                        const sel_start = @min(anchor, cursor);
                        const sel_end = @max(anchor, cursor);
                        const sel_x0 = @min(atlas.measureText(input_text[0..sel_start], st.font_size, st.font_weight), max_w);
                        const sel_x1 = @min(atlas.measureText(input_text[0..sel_end], st.font_size, st.font_weight), max_w);
                        if (sel_x1 > sel_x0) {
                            const sel_h = @max(1.0, @min(inner_h, st.font_size * 1.25));
                            const sel_y = nr.y + (nr.h - sel_h) * 0.5;
                            const sel_rect: types.Rect = .{
                                .x = (nr.x + li.pad_l + sel_x0) * scale,
                                .y = sel_y * scale,
                                .w = (sel_x1 - sel_x0) * scale,
                                .h = sel_h * scale,
                            };
                            const sel_color = (types.DEFAULT_PALETTE[0].accent & 0xFFFFFF00) | 0x55;
                            try self.pushRect(sel_rect, s_input_clip, sel_color, 2.0 * scale);
                        }
                    }
                    const caret_dx = @min(atlas.measureText(input_text[0..cursor], st.font_size, st.font_weight), max_w);
                    const caret_h = @max(1.0, @min(inner_h, st.font_size * 1.25));
                    const caret_y = nr.y + (nr.h - caret_h) * 0.5;
                    const caret_rect: types.Rect = .{
                        .x = (nr.x + li.pad_l + caret_dx) * scale,
                        .y = caret_y * scale,
                        .w = 1.5 * scale,
                        .h = caret_h * scale,
                    };
                    try self.pushRect(caret_rect, s_input_clip, types.DEFAULT_PALETTE[0].accent, 0);
                }
            },
            .icon => {
                if (st.icon_id != .none) {
                    const icon_rect: types.Rect = .{
                        .x = nr.x + li.pad_l,
                        .y = nr.y + li.pad_t,
                        .w = @max(0.0, nr.w - li.pad_l - li.pad_r),
                        .h = @max(0.0, nr.h - li.pad_t - li.pad_b),
                    };
                    const icon_px_size = @max(1.0, @min(icon_rect.w, icon_rect.h));
                    const cp: u21 = 0xE000 + @as(u21, @intFromEnum(st.icon_id));
                    if (atlas.ensureGlyph(cp, icon_px_size, .regular)) |g| {
                        if (g.width > 0 and g.height > 0) {
                            const cx = icon_rect.x + (icon_rect.w - g.width) * 0.5;
                            const cy = icon_rect.y + (icon_rect.h - g.height) * 0.5;
                            const grect: types.Rect = .{
                                .x = cx * scale,
                                .y = cy * scale,
                                .w = g.width * scale,
                                .h = g.height * scale,
                            };
                            const guv: types.Rect = .{
                                .x = g.u0,
                                .y = g.v0,
                                .w = g.u1 - g.u0,
                                .h = g.v1 - g.v0,
                            };
                            try self.pushGlyph(grect, sclip, guv, st.text_color, self.atlas_texture_id);
                        }
                    } else |_| {}
                }
            },
            .image => {
                const img_rect: types.Rect = .{
                    .x = nr.x + li.pad_l,
                    .y = nr.y + li.pad_t,
                    .w = @max(0.0, nr.w - li.pad_l - li.pad_r),
                    .h = @max(0.0, nr.h - li.pad_t - li.pad_b),
                };
                const tint: types.Color = if (st.text_color != 0) st.text_color else 0xFFFFFFFF;
                try self.pushImage(scaleRect(img_rect, scale), sclip, st.uv, tint, st.texture_id, sradius);
            },
            else => {},
        }
    }

    fn emitText(
        self: *Batcher,
        text: []const u8,
        x: f32,
        y: f32,
        max_w: f32,
        line_h: f32,
        clip: types.Rect,
        color: types.Color,
        font_size: f32,
        weight: types.FontWeight,
        ellipsis: bool,
        atlas: *font_atlas.FontAtlas,
        scale: f32,
    ) types.ZuiError!void {
        var trunc_buf: [TEXT_NODE_SCRATCH_CAP]u8 = undefined;
        const draw_text = if (ellipsis and max_w > 0)
            atlas.truncateWithEllipsis(&trunc_buf, text, max_w, font_size, weight)
        else
            text;

        const baseline_y = y + @max(font_size * 0.78, (line_h + font_size * 0.56) * 0.5);
        const sclip = scaleRect(clip, scale);

        var pen_x: f32 = x;
        var iter = utf8.Iterator.init(draw_text);
        while (iter.next()) |cp| {
            const g = atlas.ensureGlyph(cp, font_size, weight) catch continue;
            if (g.width > 0 and g.height > 0) {
                const grect: types.Rect = .{
                    .x = (pen_x + g.bearing_x) * scale,
                    .y = (baseline_y - g.bearing_y) * scale,
                    .w = g.width * scale,
                    .h = g.height * scale,
                };
                const guv: types.Rect = .{
                    .x = g.u0,
                    .y = g.v0,
                    .w = g.u1 - g.u0,
                    .h = g.v1 - g.v0,
                };
                try self.pushGlyph(grect, sclip, guv, color, self.atlas_texture_id);
            }
            pen_x += g.advance;
        }
    }
};

inline fn scaleRect(r: types.Rect, scale: f32) types.Rect {
    return .{
        .x = r.x * scale,
        .y = r.y * scale,
        .w = r.w * scale,
        .h = r.h * scale,
    };
}

fn isAncestorHidden(arena: anytype, start_parent: u16) bool {
    var p = start_parent;
    var guard: usize = 0;
    while (p != types.NO_NODE and p < arena.node_len and guard < types.MAX_NODES) : (guard += 1) {
        const pli = arena.layouts[p];
        if ((pli.flags & types.F_HIDDEN) != 0) return true;
        p = pli.parent;
    }
    return false;
}

fn computeInheritedClip(arena: anytype, start_parent: u16) types.Rect {
    var clip = UNCLIPPED;
    var p = start_parent;
    var guard: usize = 0;
    while (p != types.NO_NODE and p < arena.node_len and guard < types.MAX_NODES) : (guard += 1) {
        const pli = arena.layouts[p];
        if ((pli.flags & types.F_CLIP) != 0) {
            clip = clip.intersect(arena.rects[p]);
        }
        p = pli.parent;
    }
    return clip;
}

fn sliceArenaText(arena: anytype, offset: u32, len: u32) []const u8 {
    if (len == 0) return "";
    const buf = arena.text_scratch[0..];
    const start: usize = @intCast(offset);
    if (start >= buf.len) return "";
    const end = @min(start + @as(usize, @intCast(len)), buf.len);
    return buf[start..end];
}

fn getInputText(arena: anytype, st: types.VisualStyle) []const u8 {
    const ArenaT = @TypeOf(arena.*);
    if (@hasField(ArenaT, "text_inputs")) {
        if (st.input_slot < arena.text_inputs.len) {
            const inp = &arena.text_inputs[st.input_slot];
            if (inp.used) return inp.slice();
        }
    }
    if (st.static_text.len > 0) return st.static_text;
    return sliceArenaText(arena, st.text_offset, st.text_len);
}

fn getInputCursor(arena: anytype, st: types.VisualStyle, fallback_len: usize) usize {
    const ArenaT = @TypeOf(arena.*);
    if (@hasField(ArenaT, "text_inputs")) {
        if (st.input_slot < arena.text_inputs.len) {
            const inp = &arena.text_inputs[st.input_slot];
            if (inp.used) return inp.cursor;
        }
    }
    return fallback_len;
}

fn getInputSelAnchor(arena: anytype, st: types.VisualStyle, fallback: usize) usize {
    const ArenaT = @TypeOf(arena.*);
    if (@hasField(ArenaT, "text_inputs")) {
        if (st.input_slot < arena.text_inputs.len) {
            const inp = &arena.text_inputs[st.input_slot];
            if (inp.used) return inp.sel_anchor;
        }
    }
    return fallback;
}

fn adjustBrightness(c: types.Color, factor: f32) types.Color {
    const r: u32 = @intFromFloat(std.math.clamp(@as(f32, @floatFromInt((c >> 24) & 0xFF)) * factor, 0.0, 255.0));
    const g: u32 = @intFromFloat(std.math.clamp(@as(f32, @floatFromInt((c >> 16) & 0xFF)) * factor, 0.0, 255.0));
    const b: u32 = @intFromFloat(std.math.clamp(@as(f32, @floatFromInt((c >> 8) & 0xFF)) * factor, 0.0, 255.0));
    const a: u32 = c & 0xFF;
    return (r << 24) | (g << 16) | (b << 8) | a;
}
