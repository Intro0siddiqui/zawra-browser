//! Zero-heap-allocation SoA flat arena for ZUI layout and rendering.

const types = @import("../types.zig");

pub const MAX_NODES = types.MAX_NODES;
pub const TEXT_SCRATCH_CAP = types.TEXT_SCRATCH_CAP;
pub const NO_NODE = types.NO_NODE;
pub const Rect = types.Rect;
pub const LayoutInput = types.LayoutInput;
pub const VisualStyle = types.VisualStyle;
pub const ZuiError = types.ZuiError;

pub const TextSlice = struct {
    offset: u32,
    len: u32,
};

pub const Arena = struct {
    layouts: [MAX_NODES]LayoutInput = undefined,
    styles: [MAX_NODES]VisualStyle = undefined,
    rects: [MAX_NODES]Rect = undefined,
    clips: [MAX_NODES]Rect = undefined,
    measured_w: [MAX_NODES]f32 = undefined,
    measured_h: [MAX_NODES]f32 = undefined,
    text_scratch: [TEXT_SCRATCH_CAP]u8 = undefined,

    node_len: u16 = 0,
    text_len: u32 = 0,

    pub fn init() Arena {
        return .{
            .node_len = 0,
            .text_len = 0,
        };
    }

    /// O(1) per-frame reset.
    pub inline fn reset(self: *Arena) void {
        self.node_len = 0;
        self.text_len = 0;
    }

    /// Push a standalone (root) node into the SoA arena.
    /// Fails loudly with `error.ArenaFull` when capacity is reached.
    pub fn push(self: *Arena, layout: LayoutInput, style: VisualStyle) ZuiError!u16 {
        if (self.node_len >= MAX_NODES) return error.ArenaFull;
        const idx = self.node_len;
        self.node_len += 1;

        var clean_layout = layout;
        clean_layout.parent = NO_NODE;
        clean_layout.first_child = NO_NODE;
        clean_layout.last_child = NO_NODE;
        clean_layout.next_sibling = NO_NODE;

        self.layouts[idx] = clean_layout;
        self.styles[idx] = style;
        self.rects[idx] = .{};
        self.clips[idx] = .{};
        self.measured_w[idx] = 0;
        self.measured_h[idx] = 0;
        return idx;
    }

    /// Push a node and append it to `parent`'s singly-linked child list.
    /// Maintains `first_child`, `last_child`, and `next_sibling`.
    pub fn pushChild(self: *Arena, parent: u16, layout: LayoutInput, style: VisualStyle) ZuiError!u16 {
        const idx = try self.push(layout, style);
        if (parent == NO_NODE or parent >= idx) return idx;

        self.layouts[idx].parent = parent;
        if (self.layouts[idx].layer == .base and self.layouts[parent].layer != .base) {
            self.layouts[idx].layer = self.layouts[parent].layer;
        }
        if (self.layouts[parent].first_child == NO_NODE) {
            self.layouts[parent].first_child = idx;
            self.layouts[parent].last_child = idx;
        } else {
            const prev_last = self.layouts[parent].last_child;
            self.layouts[prev_last].next_sibling = idx;
            self.layouts[parent].last_child = idx;
        }
        return idx;
    }

    /// Append UTF-8 text bytes into the frame scratch buffer.
    /// Fails loudly with `error.TextScratchFull` on overflow.
    pub fn pushText(self: *Arena, text: []const u8) ZuiError!TextSlice {
        if (text.len > TEXT_SCRATCH_CAP) return error.TextScratchFull;
        const add_len: u32 = @intCast(text.len);
        if (self.text_len > @as(u32, @intCast(TEXT_SCRATCH_CAP)) - add_len) {
            return error.TextScratchFull;
        }
        const offset = self.text_len;
        if (add_len > 0) {
            @memcpy(self.text_scratch[offset .. offset + add_len], text);
            self.text_len += add_len;
        }
        return .{ .offset = offset, .len = add_len };
    }

    /// Append UTF-8 text into scratch and bind it directly to node `idx`.
    pub fn setText(self: *Arena, idx: u16, text: []const u8) ZuiError!void {
        if (idx >= self.node_len) return error.ArenaFull;
        const ts = try self.pushText(text);
        self.styles[idx].static_text = "";
        self.styles[idx].text_offset = ts.offset;
        self.styles[idx].text_len = ts.len;
    }

    /// Bind a static string literal directly to node `idx` without copying into scratch.
    pub fn setStaticText(self: *Arena, idx: u16, text: []const u8) void {
        if (idx >= self.node_len) return;
        self.styles[idx].static_text = text;
        self.styles[idx].text_offset = 0;
        self.styles[idx].text_len = 0;
    }

    /// Retrieve the text slice attached to node `idx`.
    pub fn getText(self: *const Arena, idx: u16) []const u8 {
        if (idx >= self.node_len) return "";
        const style = self.styles[idx];
        if (style.static_text.len > 0) return style.static_text;
        if (style.text_len == 0) return "";
        if (style.text_offset > self.text_len) return "";
        if (style.text_len > self.text_len - style.text_offset) return "";
        return self.text_scratch[style.text_offset .. style.text_offset + style.text_len];
    }
};
