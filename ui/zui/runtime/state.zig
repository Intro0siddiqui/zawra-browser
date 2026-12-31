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

pub const InputKeyResult = enum {
    unhandled,
    edited,
    moved,
    copy_requested,
    submit,
    escape,
};

pub const RuntimeState = struct {
    scroll_slots: [MAX_SCROLL_SLOTS]ScrollSlot = @splat(.{}),
    anim_slots: [MAX_ANIM_SLOTS]AnimSlot = @splat(.{}),
    text_inputs: [MAX_TEXT_INPUTS]TextInputState = @splat(.{}),
    focus: FocusTarget = .web_view,
    focused_input_slot: ?u8 = null,
    selected_text_buf: [TEXT_INPUT_BUF_CAP]u8 = @splat(0),
    selected_text_len: usize = 0,
    selected_text_node_id: u32 = 0,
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
        if (target != .input) {
            self.focused_input_slot = null;
        }
    }

    pub fn focusInput(self: *RuntimeState, widget_id: u32, slot_idx: u8) void {
        self.focus = .{ .input = widget_id };
        self.focused_input_slot = if (slot_idx < MAX_TEXT_INPUTS) slot_idx else null;
        self.clearSelectedText();
    }

    pub fn focusWebView(self: *RuntimeState) void {
        self.focus = .web_view;
        self.focused_input_slot = null;
    }

    pub fn setSelectedText(self: *RuntimeState, node_id: u32, text: []const u8) void {
        const n = @min(text.len, self.selected_text_buf.len);
        if (n > 0) {
            @memcpy(self.selected_text_buf[0..n], text[0..n]);
        }
        self.selected_text_len = n;
        self.selected_text_node_id = if (n > 0) node_id else 0;
    }

    pub fn clearSelectedText(self: *RuntimeState) void {
        self.selected_text_len = 0;
        self.selected_text_node_id = 0;
    }

    /// Returns the currently copyable text slice:
    /// 1) Active text selection inside the focused ZUI input slot, if any.
    /// 2) Selected read-only `.text` node text captured on click, if any.
    pub fn getSelectedText(self: *const RuntimeState) []const u8 {
        if (self.focused_input_slot) |slot| {
            if (slot < MAX_TEXT_INPUTS) {
                const inp = &self.text_inputs[slot];
                if (hasSelection(inp)) {
                    const r = selectionRange(inp);
                    return inp.buf[r.start..r.end];
                }
            }
        }
        return self.selected_text_buf[0..self.selected_text_len];
    }

    /// Handle a Linux evdev key-down event for ZUI-owned text inputs or
    /// selected text-node copy (`Ctrl+C`).
    pub fn handleInputKey(self: *RuntimeState, evdev_key: u32, shift: bool, ctrl: bool) InputKeyResult {
        // Ctrl+C copies either focused input selection or selected `.text` node.
        if (ctrl and evdev_key == 46) {
            if (self.getSelectedText().len > 0) return .copy_requested;
            return .unhandled;
        }

        const slot = self.focused_input_slot orelse return .unhandled;
        const inp = self.getTextInput(slot) orelse return .unhandled;

        // Escape unfocuses the ZUI input.
        if (evdev_key == 1 or evdev_key == 27) {
            self.focusWebView();
            return .escape;
        }
        // Enter submits.
        if (evdev_key == 28) {
            return .submit;
        }
        // Ctrl+A selects all text in the focused input.
        if (ctrl and evdev_key == 30) {
            selectAll(inp);
            return .moved;
        }
        // Backspace / Delete
        if (evdev_key == 14) {
            backspace(inp);
            return .edited;
        }
        if (evdev_key == 111) {
            deleteForward(inp);
            return .edited;
        }
        // Left / Right / Home / End (with Shift selection extension)
        if (evdev_key == 105) {
            moveLeft(inp, shift);
            return .moved;
        }
        if (evdev_key == 106) {
            moveRight(inp, shift);
            return .moved;
        }
        if (evdev_key == 102) {
            inp.cursor = 0;
            if (!shift) inp.sel_anchor = 0;
            return .moved;
        }
        if (evdev_key == 107) {
            inp.cursor = inp.len;
            if (!shift) inp.sel_anchor = inp.len;
            return .moved;
        }
        // Printable ASCII insertion when Ctrl is not held.
        if (!ctrl) {
            if (evdevToAscii(evdev_key, shift)) |ch| {
                insertBytes(inp, &.{ch}) catch return .unhandled;
                return .edited;
            }
        }
        return .unhandled;
    }

    pub fn pasteIntoFocusedInput(self: *RuntimeState, text: []const u8) bool {
        if (text.len == 0) return false;
        const slot = self.focused_input_slot orelse return false;
        const inp = self.getTextInput(slot) orelse return false;
        insertBytes(inp, text) catch return false;
        return true;
    }

    pub fn handleEscape(self: *RuntimeState) Action {
        self.focus = .web_view;
        self.focused_input_slot = null;
        self.clearSelectedText();
        if (self.overlay_open) {
            self.overlay_open = false;
            return .{ .kind = .dismiss_overlay, .payload = 0 };
        }
        return Action.none;
    }

    pub fn handleClickOutside(self: *RuntimeState) Action {
        self.focus = .web_view;
        self.focused_input_slot = null;
        self.clearSelectedText();
        if (self.overlay_open) {
            self.overlay_open = false;
            return .{ .kind = .dismiss_overlay, .payload = 0 };
        }
        return Action.none;
    }
};

pub fn evdevToAscii(key: u32, shift: bool) ?u8 {
    return switch (key) {
        2 => if (shift) '!' else '1',
        3 => if (shift) '@' else '2',
        4 => if (shift) '#' else '3',
        5 => if (shift) '$' else '4',
        6 => if (shift) '%' else '5',
        7 => if (shift) '^' else '6',
        8 => if (shift) '&' else '7',
        9 => if (shift) '*' else '8',
        10 => if (shift) '(' else '9',
        11 => if (shift) ')' else '0',
        12 => if (shift) '_' else '-',
        13 => if (shift) '+' else '=',
        16 => if (shift) 'Q' else 'q',
        17 => if (shift) 'W' else 'w',
        18 => if (shift) 'E' else 'e',
        19 => if (shift) 'R' else 'r',
        20 => if (shift) 'T' else 't',
        21 => if (shift) 'Y' else 'y',
        22 => if (shift) 'U' else 'u',
        23 => if (shift) 'I' else 'i',
        24 => if (shift) 'O' else 'o',
        25 => if (shift) 'P' else 'p',
        26 => if (shift) '{' else '[',
        27 => if (shift) '}' else ']',
        30 => if (shift) 'A' else 'a',
        31 => if (shift) 'S' else 's',
        32 => if (shift) 'D' else 'd',
        33 => if (shift) 'F' else 'f',
        34 => if (shift) 'G' else 'g',
        35 => if (shift) 'H' else 'h',
        36 => if (shift) 'J' else 'j',
        37 => if (shift) 'K' else 'k',
        38 => if (shift) 'L' else 'l',
        39 => if (shift) ':' else ';',
        40 => if (shift) '\"' else '\'',
        41 => if (shift) '~' else '`',
        43 => if (shift) '|' else '\\',
        44 => if (shift) 'Z' else 'z',
        45 => if (shift) 'X' else 'x',
        46 => if (shift) 'C' else 'c',
        47 => if (shift) 'V' else 'v',
        48 => if (shift) 'B' else 'b',
        49 => if (shift) 'N' else 'n',
        50 => if (shift) 'M' else 'm',
        51 => if (shift) '<' else ',',
        52 => if (shift) '>' else '.',
        53 => if (shift) '?' else '/',
        57 => ' ',
        else => null,
    };
}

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
