//! Persistent runtime state for ZUI: scroll slots, animation slots,
//! UTF-8-aware text input buffers, and input/overlay focus handoff.

const std = @import("std");
const types = @import("../types.zig");

pub const MAX_SCROLL_SLOTS = types.MAX_SCROLL_SLOTS;
pub const MAX_ANIM_SLOTS = types.MAX_ANIM_SLOTS;
pub const MAX_TEXT_INPUTS = types.MAX_TEXT_INPUTS;
pub const TEXT_INPUT_BUF_CAP = types.TEXT_INPUT_BUF_CAP;

pub const ScrollSlot = types.ScrollSlot;
pub const AnimSlot = types.AnimSlot;
pub const TextInputState = types.TextInputState;
pub const FocusTarget = types.FocusTarget;
pub const Action = types.Action;
pub const ZuiError = types.ZuiError;

const ANIM_EPSILON: f32 = 0.01;

pub const RuntimeState = struct {
    scroll_slots: [MAX_SCROLL_SLOTS]ScrollSlot = @splat(.{}),
    anim_slots: [MAX_ANIM_SLOTS]AnimSlot = @splat(.{}),
    text_inputs: [MAX_TEXT_INPUTS]TextInputState = @splat(.{}),
    focus: FocusTarget = .web_view,
    overlay_open: bool = false,
    is_animating: bool = false,

    pub fn init() RuntimeState {
        return .{};
    }

    // -----------------------------------------------------------------------
    // Scroll Slots
    // -----------------------------------------------------------------------

    pub fn findScroll(self: *const RuntimeState, id: u32) ?*const ScrollSlot {
        if (id == 0) return null;
        for (&self.scroll_slots) |*slot| {
            if (slot.used and slot.id == id) return slot;
        }
        return null;
    }

    pub fn findScrollMut(self: *RuntimeState, id: u32) ?*ScrollSlot {
        if (id == 0) return null;
        for (&self.scroll_slots) |*slot| {
            if (slot.used and slot.id == id) return slot;
        }
        return null;
    }

    pub fn getOrCreateScroll(self: *RuntimeState, id: u32) ZuiError!*ScrollSlot {
        if (self.findScrollMut(id)) |slot| return slot;
        for (&self.scroll_slots) |*slot| {
            if (!slot.used) {
                slot.* = .{ .id = id, .offset_y = 0, .max_y = 0, .used = true };
                return slot;
            }
        }
        return error.SlotTableFull;
    }

    pub fn getScrollOffset(self: *const RuntimeState, id: u32) f32 {
        if (self.findScroll(id)) |slot| return slot.offset_y;
        return 0;
    }

    pub fn setScrollMax(self: *RuntimeState, id: u32, max_y: f32) ZuiError!void {
        if (id == 0) return;
        const slot = try self.getOrCreateScroll(id);
        slot.max_y = @max(0.0, max_y);
        slot.offset_y = std.math.clamp(slot.offset_y, 0.0, slot.max_y);
    }

    /// Adjust scroll offset by `dy`, clamping strictly to `[0, max_y]`.
    pub fn scrollBy(self: *RuntimeState, id: u32, dy: f32) ZuiError!f32 {
        const slot = try self.getOrCreateScroll(id);
        const clamped_max = @max(0.0, slot.max_y);
        slot.offset_y = std.math.clamp(slot.offset_y + dy, 0.0, clamped_max);
        return slot.offset_y;
    }

    // -----------------------------------------------------------------------
    // Animation Slots
    // -----------------------------------------------------------------------

    /// Exponentially smooth `id` toward `target` using frame delta `dt` (seconds).
    /// Updates `self.is_animating` so idle frames can stay at 0% CPU.
    pub fn animate(self: *RuntimeState, id: u32, target: f32, speed: f32, dt: f32) ZuiError!f32 {
        var found: ?*AnimSlot = null;
        for (&self.anim_slots) |*slot| {
            if (slot.used and slot.id == id) {
                found = slot;
                break;
            }
        }
        const slot = found orelse blk: {
            for (&self.anim_slots) |*s| {
                if (!s.used) {
                    s.* = .{
                        .id = id,
                        .current = 0,
                        .target = target,
                        .speed = speed,
                        .used = true,
                    };
                    break :blk s;
                }
            }
            return error.SlotTableFull;
        };

        slot.target = target;
        slot.speed = speed;

        const safe_speed = @max(0.0, speed);
        const safe_dt = @max(0.0, dt);
        const diff = target - slot.current;
        if (@abs(diff) <= ANIM_EPSILON) {
            slot.current = target;
        } else if (safe_speed == 0 or safe_dt == 0) {
            // Keep current value untouched; still animating.
        } else {
            const alpha = 1.0 - @exp(-safe_speed * safe_dt);
            slot.current += diff * alpha;
            if (@abs(target - slot.current) <= ANIM_EPSILON) {
                slot.current = target;
            }
        }

        self.refreshAnimatingFlag();
        return slot.current;
    }

    pub fn setAnimValue(self: *RuntimeState, id: u32, value: f32) ZuiError!void {
        for (&self.anim_slots) |*slot| {
            if (slot.used and slot.id == id) {
                slot.current = value;
                slot.target = value;
                self.refreshAnimatingFlag();
                return;
            }
        }
        for (&self.anim_slots) |*slot| {
            if (!slot.used) {
                slot.* = .{ .id = id, .current = value, .target = value, .used = true };
                self.refreshAnimatingFlag();
                return;
            }
        }
        return error.SlotTableFull;
    }

    pub fn refreshAnimatingFlag(self: *RuntimeState) void {
        for (&self.anim_slots) |*slot| {
            if (slot.used and @abs(slot.target - slot.current) > ANIM_EPSILON) {
                self.is_animating = true;
                return;
            }
        }
        self.is_animating = false;
    }

    // -----------------------------------------------------------------------
    // Text Input Slots
    // -----------------------------------------------------------------------

    pub fn getTextInput(self: *RuntimeState, slot_idx: u8) ?*TextInputState {
        if (slot_idx >= MAX_TEXT_INPUTS) return null;
        return &self.text_inputs[slot_idx];
    }

    // -----------------------------------------------------------------------
    // Focus & Overlay Handoff
    // -----------------------------------------------------------------------

    pub fn setFocus(self: *RuntimeState, target: FocusTarget) void {
        self.focus = target;
    }

    pub fn focusWebView(self: *RuntimeState) void {
        self.focus = .web_view;
    }

    pub fn handleEscape(self: *RuntimeState) Action {
        self.focus = .web_view;
        if (self.overlay_open) {
            self.overlay_open = false;
            return .{ .kind = .dismiss_overlay, .payload = 0 };
        }
        return Action.none;
    }

    pub fn handleClickOutside(self: *RuntimeState) Action {
        self.focus = .web_view;
        if (self.overlay_open) {
            self.overlay_open = false;
            return .{ .kind = .dismiss_overlay, .payload = 0 };
        }
        return Action.none;
    }
};

// ---------------------------------------------------------------------------
// UTF-8-Aware TextInputState Editing Helpers
// ---------------------------------------------------------------------------

pub fn hasSelection(input: *const TextInputState) bool {
    return input.cursor != input.sel_anchor;
}

pub fn selectionRange(input: *const TextInputState) struct { start: usize, end: usize } {
    if (input.cursor <= input.sel_anchor) {
        return .{ .start = input.cursor, .end = input.sel_anchor };
    }
    return .{ .start = input.sel_anchor, .end = input.cursor };
}

fn isUtf8Continuation(b: u8) bool {
    return (b & 0xC0) == 0x80;
}

pub fn prevUtf8Boundary(buf: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    var i = @min(pos, buf.len);
    i -= 1;
    while (i > 0 and isUtf8Continuation(buf[i])) {
        i -= 1;
    }
    return i;
}

pub fn nextUtf8Boundary(buf: []const u8, pos: usize) usize {
    if (pos >= buf.len) return buf.len;
    const seq_len = std.unicode.utf8ByteSequenceLength(buf[pos]) catch 1;
    return @min(pos + seq_len, buf.len);
}

fn removeRange(input: *TextInputState, start: usize, end: usize) void {
    if (end <= start or end > input.len) return;
    const tail_len = input.len - end;
    if (tail_len > 0) {
        std.mem.copyForwards(u8, input.buf[start .. start + tail_len], input.buf[end..input.len]);
    }
    input.len -= (end - start);
    input.cursor = start;
    input.sel_anchor = start;
}

pub fn deleteSelection(input: *TextInputState) void {
    if (!hasSelection(input)) return;
    const range = selectionRange(input);
    removeRange(input, range.start, range.end);
}

pub fn insertBytes(input: *TextInputState, bytes: []const u8) ZuiError!void {
    if (bytes.len == 0) return;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;

    const sel = selectionRange(input);
    const sel_len = sel.end - sel.start;
    const new_len = input.len - sel_len + bytes.len;
    if (new_len > TEXT_INPUT_BUF_CAP) return error.TextScratchFull;

    input.used = true;
    if (sel_len > 0) {
        removeRange(input, sel.start, sel.end);
    }

    const tail_len = input.len - input.cursor;
    if (tail_len > 0) {
        std.mem.copyBackwards(
            u8,
            input.buf[input.cursor + bytes.len .. input.cursor + bytes.len + tail_len],
            input.buf[input.cursor..input.len],
        );
    }
    @memcpy(input.buf[input.cursor .. input.cursor + bytes.len], bytes);
    input.len += bytes.len;
    input.cursor += bytes.len;
    input.sel_anchor = input.cursor;
}

pub fn backspace(input: *TextInputState) void {
    if (hasSelection(input)) {
        deleteSelection(input);
        return;
    }
    if (input.cursor == 0) return;
    const prev = prevUtf8Boundary(input.buf[0..input.len], input.cursor);
    removeRange(input, prev, input.cursor);
}

pub fn deleteForward(input: *TextInputState) void {
    if (hasSelection(input)) {
        deleteSelection(input);
        return;
    }
    if (input.cursor >= input.len) return;
    const next = nextUtf8Boundary(input.buf[0..input.len], input.cursor);
    removeRange(input, input.cursor, next);
}

pub fn moveLeft(input: *TextInputState, extend_sel: bool) void {
    if (!extend_sel and hasSelection(input)) {
        const range = selectionRange(input);
        input.cursor = range.start;
        input.sel_anchor = range.start;
        return;
    }
    input.cursor = prevUtf8Boundary(input.buf[0..input.len], input.cursor);
    if (!extend_sel) input.sel_anchor = input.cursor;
}

pub fn moveRight(input: *TextInputState, extend_sel: bool) void {
    if (!extend_sel and hasSelection(input)) {
        const range = selectionRange(input);
        input.cursor = range.end;
        input.sel_anchor = range.end;
        return;
    }
    input.cursor = nextUtf8Boundary(input.buf[0..input.len], input.cursor);
    if (!extend_sel) input.sel_anchor = input.cursor;
}

pub fn selectAll(input: *TextInputState) void {
    input.sel_anchor = 0;
    input.cursor = input.len;
}

pub fn clear(input: *TextInputState) void {
    input.len = 0;
    input.cursor = 0;
    input.sel_anchor = 0;
}
