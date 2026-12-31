//! Unit tests for ZUI Track B runtime: arena, layout, hit-testing, scroll/anim, input/focus.

const std = @import("std");
const testing = std.testing;

const types = @import("../types.zig");
const arena_mod = @import("arena.zig");
const layout_mod = @import("layout.zig");
const state_mod = @import("state.zig");
const hit_mod = @import("hit_test.zig");

const Arena = arena_mod.Arena;
const RuntimeState = state_mod.RuntimeState;

fn approxEq(a: f32, b: f32) bool {
    return @abs(a - b) <= 0.01;
}

// ---------------------------------------------------------------------------
// Arena Tests
// ---------------------------------------------------------------------------

test "arena push, pushChild linkage, text scratch, and reset" {
    var arena = Arena.init();

    const root = try arena.push(.{ .kind = .row, .id = 1 }, .{});
    const c0 = try arena.pushChild(root, .{ .kind = .rect, .id = 2 }, .{});
    const c1 = try arena.pushChild(root, .{ .kind = .text, .id = 3 }, .{});
    const c2 = try arena.pushChild(root, .{ .kind = .icon, .id = 4 }, .{});

    try testing.expectEqual(@as(u16, 4), arena.node_len);
    try testing.expectEqual(c0, arena.layouts[root].first_child);
    try testing.expectEqual(c2, arena.layouts[root].last_child);
    try testing.expectEqual(c1, arena.layouts[c0].next_sibling);
    try testing.expectEqual(c2, arena.layouts[c1].next_sibling);
    try testing.expectEqual(types.NO_NODE, arena.layouts[c2].next_sibling);
    try testing.expectEqual(root, arena.layouts[c0].parent);

    const ts = try arena.pushText("Zawra 日本語");
    arena.styles[c1].text_offset = ts.offset;
    arena.styles[c1].text_len = ts.len;
    try testing.expectEqualStrings("Zawra 日本語", arena.getText(c1));
    try testing.expectEqualStrings("", arena.getText(c0));

    arena.reset();
    try testing.expectEqual(@as(u16, 0), arena.node_len);
    try testing.expectEqual(@as(u32, 0), arena.text_len);
    try testing.expectEqualStrings("", arena.getText(c1));
}

test "arena fails loudly on ArenaFull and TextScratchFull" {
    var arena = Arena.init();

    var i: usize = 0;
    while (i < types.MAX_NODES) : (i += 1) {
        _ = try arena.push(.{ .kind = .spacer }, .{});
    }
    try testing.expectError(error.ArenaFull, arena.push(.{ .kind = .spacer }, .{}));

    var big_chunk: [types.TEXT_SCRATCH_CAP]u8 = @splat('a');
    _ = try arena.pushText(&big_chunk);
    try testing.expectError(error.TextScratchFull, arena.pushText("x"));
}

test "setStaticText returns exact string, uses zero text_scratch bytes, and lays out properly" {
    const customMeasure = struct {
        fn call(_: ?*anyopaque, text: []const u8, font_size: f32, _: types.FontWeight) f32 {
            return @as(f32, @floatFromInt(text.len)) * (font_size * 0.5);
        }
    }.call;

    var arena = Arena.init();
    const t = try arena.push(.{ .kind = .text }, .{ .font_size = 10 });
    arena.setStaticText(t, "Static Label");

    try testing.expectEqualStrings("Static Label", arena.getText(t));
    try testing.expectEqual(@as(u32, 0), arena.text_len);

    layout_mod.computeLayout(&arena, null, .{
        .viewport_w = 800,
        .viewport_h = 600,
        .measure_text = customMeasure,
    });

    // "Static Label" = 12 bytes * (10 * 0.5) = 60
    try testing.expect(approxEq(arena.rects[t].w, 60));
    try testing.expect(approxEq(arena.rects[t].h, 14));

    // Overwriting dynamically with setText clears static_text
    try arena.setText(t, "Dyn");
    try testing.expectEqualStrings("Dyn", arena.getText(t));
    try testing.expectEqual(@as(u32, 3), arena.text_len);
    try testing.expectEqualStrings("", arena.styles[t].static_text);
}

// ---------------------------------------------------------------------------
// Layout Engine Tests
// ---------------------------------------------------------------------------

test "row layout with padding, gap, and F_FILL_W distribution" {
    var arena = Arena.init();
    const root = try arena.push(.{
        .kind = .row,
        .flags = types.F_FILL_W,
        .h = 40,
        .pad_l = 10,
        .pad_r = 10,
        .pad_t = 5,
        .pad_b = 5,
        .gap = 10,
        .align_cross = .center,
    }, .{});

    const left = try arena.pushChild(root, .{ .kind = .rect, .w = 60, .h = 20 }, .{});
    const mid = try arena.pushChild(root, .{ .kind = .rect, .flags = types.F_FILL_W, .h = 30 }, .{});
    const right = try arena.pushChild(root, .{ .kind = .rect, .w = 40, .h = 20 }, .{});

    // Viewport 400 -> inner_w = 400 - 20 = 380.
    // Fixed = 60 + 40 = 100, gaps = 2 * 10 = 20 -> remaining = 260 for `mid`.
    layout_mod.computeLayout(&arena, null, .{
        .viewport_w = 400,
        .viewport_h = 200,
    });

    try testing.expect(approxEq(arena.rects[left].x, 10));
    try testing.expect(approxEq(arena.rects[left].w, 60));
    try testing.expect(approxEq(arena.rects[left].y, 10)); // 5 + (30-20)/2

    try testing.expect(approxEq(arena.rects[mid].x, 80)); // 10 + 60 + 10
    try testing.expect(approxEq(arena.rects[mid].w, 260));
    try testing.expect(approxEq(arena.rects[mid].y, 5));

    try testing.expect(approxEq(arena.rects[right].x, 350)); // 80 + 260 + 10
    try testing.expect(approxEq(arena.rects[right].w, 40));
}

test "col layout hug sizing, min/max clamp, and custom text measure" {
    const customMeasure = struct {
        fn call(_: ?*anyopaque, text: []const u8, font_size: f32, _: types.FontWeight) f32 {
            return @as(f32, @floatFromInt(text.len)) * (font_size * 0.5);
        }
    }.call;

    var arena = Arena.init();
    const root = try arena.push(.{
        .kind = .col,
        .flags = types.F_HUG_W | types.F_HUG_H,
        .pad_l = 8,
        .pad_r = 8,
        .pad_t = 4,
        .pad_b = 4,
        .gap = 6,
        .align_cross = .start,
    }, .{});

    const ts = try arena.pushText("hello world"); // 11 chars * 10 * 0.5 = 55
    const t = try arena.pushChild(root, .{ .kind = .text }, .{
        .text_offset = ts.offset,
        .text_len = ts.len,
        .font_size = 10,
    });
    const b = try arena.pushChild(root, .{
        .kind = .rect,
        .w = 200,
        .max_w = 120,
        .h = 10,
        .min_h = 24,
    }, .{});

    layout_mod.computeLayout(&arena, null, .{
        .viewport_w = 800,
        .viewport_h = 600,
        .measure_text = customMeasure,
    });

    try testing.expect(approxEq(arena.rects[t].w, 55));
    try testing.expect(approxEq(arena.rects[t].h, 14));
    try testing.expect(approxEq(arena.rects[b].w, 120)); // clamped by max_w
    try testing.expect(approxEq(arena.rects[b].h, 24)); // clamped by min_h
    try testing.expect(approxEq(arena.rects[root].w, 136)); // 120 + 16
    try testing.expect(approxEq(arena.rects[root].h, 52)); // 14 + 6 + 24 + 8
}

test "stack layout overlays children and modal layer centers on viewport" {
    var arena = Arena.init();
    const stk = try arena.push(.{
        .kind = .stack,
        .w = 200,
        .h = 100,
        .align_main = .center,
        .align_cross = .center,
    }, .{});
    const bg = try arena.pushChild(stk, .{ .kind = .rect, .flags = types.F_FILL_W | types.F_FILL_H }, .{});
    const badge = try arena.pushChild(stk, .{ .kind = .rect, .w = 40, .h = 20 }, .{});

    const modal = try arena.push(.{
        .kind = .rect,
        .layer = .modal,
        .w = 300,
        .h = 150,
    }, .{});

    layout_mod.computeLayout(&arena, null, .{
        .viewport_w = 800,
        .viewport_h = 600,
    });

    try testing.expect(approxEq(arena.rects[bg].w, 200));
    try testing.expect(approxEq(arena.rects[bg].h, 100));
    try testing.expect(approxEq(arena.rects[badge].x, 80));
    try testing.expect(approxEq(arena.rects[badge].y, 40));

    // Modal centered in 800x600 viewport -> (250, 225)
    try testing.expect(approxEq(arena.rects[modal].x, 250));
    try testing.expect(approxEq(arena.rects[modal].y, 225));
}

test "scroll layout computes content_size, clips children, and applies persistent ScrollSlot offset" {
    var arena = Arena.init();
    var state = RuntimeState.init();

    const scroll_id: u32 = 42;
    const sc = try arena.push(.{
        .kind = .scroll,
        .id = scroll_id,
        .w = 200,
        .h = 100,
        .gap = 0,
    }, .{});

    const item0 = try arena.pushChild(sc, .{ .kind = .rect, .w = 200, .h = 80 }, .{});
    const item1 = try arena.pushChild(sc, .{ .kind = .rect, .w = 200, .h = 80 }, .{});
    const item2 = try arena.pushChild(sc, .{ .kind = .rect, .w = 200, .h = 80 }, .{});

    // First layout pass computes max_y = 240 - 100 = 140
    layout_mod.computeLayout(&arena, &state, .{ .viewport_w = 400, .viewport_h = 300 });
    try testing.expect(approxEq(arena.styles[sc].content_size, 240));
    try testing.expect(approxEq(arena.clips[sc].h, 100));
    try testing.expect(approxEq(arena.rects[item0].y, 0));
    try testing.expect(approxEq(arena.rects[item1].y, 80));
    try testing.expect(approxEq(arena.rects[item2].y, 160));

    // Scroll beyond bottom -> clamps to 140
    const off = try state.scrollBy(scroll_id, 500);
    try testing.expect(approxEq(off, 140));

    // Re-layout reflects offset_y = 140
    layout_mod.computeLayout(&arena, &state, .{ .viewport_w = 400, .viewport_h = 300 });
    try testing.expect(approxEq(arena.rects[item0].y, -140));
    try testing.expect(approxEq(arena.rects[item1].y, -60));
    try testing.expect(approxEq(arena.rects[item2].y, 20));

    // Scroll above top -> clamps to 0
    const off_top = try state.scrollBy(scroll_id, -999);
    try testing.expect(approxEq(off_top, 0));
}

// ---------------------------------------------------------------------------
// Hit-Testing & Layer Z-Order Tests
// ---------------------------------------------------------------------------

test "reverse z-order hit-testing: modal shadows overlay shadows base, skips hidden/disabled & respects clip" {
    var arena = Arena.init();

    const base_btn = try arena.push(.{ .kind = .rect, .layer = .base, .w = 200, .h = 200 }, .{
        .action = .{ .kind = .nav_back },
    });
    const hidden_btn = try arena.push(.{ .kind = .rect, .layer = .overlay, .flags = types.F_HIDDEN, .w = 200, .h = 200 }, .{
        .action = .{ .kind = .open_settings },
    });
    const disabled_btn = try arena.push(.{ .kind = .rect, .layer = .overlay, .flags = types.F_DISABLED, .w = 200, .h = 200 }, .{
        .action = .{ .kind = .open_history },
    });
    const overlay_btn = try arena.push(.{ .kind = .rect, .layer = .overlay, .w = 100, .h = 100 }, .{
        .action = .{ .kind = .new_tab },
    });
    const modal_btn = try arena.push(.{ .kind = .rect, .layer = .modal, .w = 50, .h = 50 }, .{
        .action = .{ .kind = .toggle_theme },
    });

    layout_mod.computeLayout(&arena, null, .{ .viewport_w = 200, .viewport_h = 200 });
    _ = hidden_btn;
    _ = disabled_btn;

    // Modal is centered at (75, 75) .. (125, 125). Point (90, 90) hits modal.
    const h_modal = hit_mod.hitTest(&arena, 90, 90);
    try testing.expect(h_modal.has_hit);
    try testing.expectEqual(modal_btn, h_modal.hovered_id);
    try testing.expectEqual(types.ActionKind.toggle_theme, h_modal.action.kind);

    // Overlay (100x100) is horizontally centered at (50, 84) .. (150, 184).
    // Point (60, 100) is outside modal, inside overlay -> hits overlay (skipping hidden/disabled).
    const h_overlay = hit_mod.hitTest(&arena, 60, 100);
    try testing.expect(h_overlay.has_hit);
    try testing.expectEqual(overlay_btn, h_overlay.hovered_id);
    try testing.expectEqual(types.ActionKind.new_tab, h_overlay.action.kind);

    // Point (180, 180) is outside modal and overlay -> hits base.
    const h_base = hit_mod.hitTest(&arena, 180, 180);
    try testing.expect(h_base.has_hit);
    try testing.expectEqual(base_btn, h_base.hovered_id);
    try testing.expectEqual(types.ActionKind.nav_back, h_base.action.kind);

    // Point outside viewport clips -> no hit.
    const h_miss = hit_mod.hitTest(&arena, 250, 250);
    try testing.expect(!h_miss.has_hit);
}

test "hit-test respects scroll scissor clip and dispatchWheel scrolls container" {
    var arena = Arena.init();
    var state = RuntimeState.init();

    const sc = try arena.push(.{ .kind = .scroll, .id = 7, .w = 100, .h = 50 }, .{});
    const visible_item = try arena.pushChild(sc, .{ .kind = .rect, .w = 100, .h = 40 }, .{
        .action = .{ .kind = .select_tab, .payload = 1 },
    });
    const clipped_item = try arena.pushChild(sc, .{ .kind = .rect, .w = 100, .h = 40 }, .{
        .action = .{ .kind = .select_tab, .payload = 2 },
    });

    layout_mod.computeLayout(&arena, &state, .{ .viewport_w = 200, .viewport_h = 200 });

    const hit_in = hit_mod.hitTest(&arena, 10, 20);
    try testing.expectEqual(visible_item, hit_in.hovered_id);
    try testing.expectEqual(@as(u32, 7), hit_in.scroll_id);

    // Below scroll viewport (y=60), clipped_item exists in rects but is clipped out.
    const hit_out = hit_mod.hitTest(&arena, 10, 60);
    try testing.expect(!hit_out.has_hit);
    _ = clipped_item;

    // Wheel scrolls the container
    try testing.expect(hit_mod.dispatchWheel(&arena, &state, 10, 20, 25));
    try testing.expect(approxEq(state.getScrollOffset(7), 25));
}

// ---------------------------------------------------------------------------
// TextInputState UTF-8 Editing Tests
// ---------------------------------------------------------------------------

test "UTF-8-aware TextInputState editing" {
    var state = RuntimeState.init();
    const input = state.getTextInput(0).?;

    // Insert ASCII + multi-byte UTF-8 ("aé😀z")
    try state_mod.insertBytes(input, "aé😀z");
    try testing.expectEqualStrings("aé😀z", input.slice());

    // Move left over 'z' and delete forward -> removes 'z'
    state_mod.moveLeft(input, false);
    state_mod.deleteForward(input);
    try testing.expectEqualStrings("aé😀", input.slice());

    // Backspace removes full 4-byte emoji codepoint
    state_mod.backspace(input);
    try testing.expectEqualStrings("aé", input.slice());

    // Backspace removes full 2-byte 'é' codepoint
    state_mod.backspace(input);
    try testing.expectEqualStrings("a", input.slice());

    // Select all and replace
    state_mod.selectAll(input);
    try state_mod.insertBytes(input, "ok");
    try testing.expectEqualStrings("ok", input.slice());

    // Invalid UTF-8 rejected cleanly
    try testing.expectError(error.InvalidUtf8, state_mod.insertBytes(input, &[_]u8{ 0xFF, 0xFE }));

    // Clear resets everything
    state_mod.clear(input);
    try testing.expectEqual(@as(usize, 0), input.len);
    try testing.expectEqual(@as(usize, 0), input.cursor);
}

// ---------------------------------------------------------------------------
// AnimSlot & Focus Handoff Tests
// ---------------------------------------------------------------------------

test "AnimSlot exponentially settles to target and clears is_animating" {
    var state = RuntimeState.init();

    const first = try state.animate(10, 100.0, 12.0, 0.016);
    try testing.expect(first > 0.0 and first < 100.0);
    try testing.expect(state.is_animating);

    var val = first;
    var step: usize = 0;
    while (step < 120) : (step += 1) {
        val = try state.animate(10, 100.0, 12.0, 0.016);
    }
    try testing.expectEqual(@as(f32, 100.0), val);
    try testing.expect(!state.is_animating);
}

test "focus handoff between web_view and input with overlay dismissal" {
    var arena = Arena.init();
    var state = RuntimeState.init();

    const omnibar_id: u32 = 99;
    _ = try arena.push(.{ .kind = .input, .id = omnibar_id, .w = 200, .h = 32 }, .{
        .input_slot = 0,
        .action = .{ .kind = .submit_omnibar },
    });
    layout_mod.computeLayout(&arena, &state, .{ .viewport_w = 400, .viewport_h = 300 });

    try testing.expectEqual(types.FocusTarget.web_view, state.focus);

    // Clicking input focuses `.input(omnibar_id)` without firing its @submit action
    const input_click_action = hit_mod.dispatchClick(&arena, &state, 50, 10);
    try testing.expectEqual(types.FocusTarget{ .input = omnibar_id }, state.focus);
    try testing.expectEqual(types.ActionKind.none, input_click_action.kind);

    // Escape returns `.web_view` and dismisses overlay when open
    state.overlay_open = true;
    const esc_action = state.handleEscape();
    try testing.expectEqual(types.FocusTarget.web_view, state.focus);
    try testing.expect(!state.overlay_open);
    try testing.expectEqual(types.ActionKind.dismiss_overlay, esc_action.kind);

    // Click outside returns `.web_view` and dismisses overlay
    _ = hit_mod.dispatchClick(&arena, &state, 50, 10);
    state.overlay_open = true;
    const out_action = hit_mod.dispatchClick(&arena, &state, 350, 250);
    try testing.expectEqual(types.FocusTarget.web_view, state.focus);
    try testing.expect(!state.overlay_open);
    try testing.expectEqual(types.ActionKind.dismiss_overlay, out_action.kind);
}

test "ZUI upgrade: MAX_TEXT_INPUTS >= 16 and ZUI-owned focus + keyboard editing" {
    try std.testing.expect(types.MAX_TEXT_INPUTS >= 16);

    var arena = Arena.init();
    var st = RuntimeState.init();

    const root = try arena.push(.{ .kind = .col, .id = 1, .w = 400, .h = 100 }, .{});
    _ = try arena.pushChild(root, .{ .kind = .input, .id = 0xDC010D00, .flags = types.F_INTERACTIVE, .w = 300, .h = 28 }, .{ .input_slot = 12 });
    const text_idx = try arena.pushChild(root, .{ .kind = .text, .id = 0xDC011100, .w = 300, .h = 24 }, .{});
    try arena.setText(text_idx, "TypeError: x is undefined");
    layout_mod.computeLayout(&arena, &st, .{ .viewport_w = 400, .viewport_h = 100 });

    // Click input at slot 12 -> ZUI owns focus & slot tracking.
    _ = hit_mod.dispatchClick(&arena, &st, 100, 10);
    try std.testing.expectEqual(@as(?u8, 12), st.focused_input_slot);
    try std.testing.expectEqual(types.FocusTarget{ .input = 0xDC010D00 }, st.focus);

    // Type "err", Shift+Left x3, Ctrl+C -> copies "err"
    try std.testing.expectEqual(state_mod.InputKeyResult.edited, st.handleInputKey(18, false, false)); // e
    try std.testing.expectEqual(state_mod.InputKeyResult.edited, st.handleInputKey(19, false, false)); // r
    try std.testing.expectEqual(state_mod.InputKeyResult.edited, st.handleInputKey(19, false, false)); // r
    try std.testing.expectEqualStrings("err", st.text_inputs[12].slice());

    try std.testing.expectEqual(state_mod.InputKeyResult.moved, st.handleInputKey(30, false, true)); // Ctrl+A
    try std.testing.expectEqual(state_mod.InputKeyResult.copy_requested, st.handleInputKey(46, false, true)); // Ctrl+C
    try std.testing.expectEqualStrings("err", st.getSelectedText());

    // Backspace deletes selection, Escape unfocuses.
    try std.testing.expectEqual(state_mod.InputKeyResult.edited, st.handleInputKey(14, false, false));
    try std.testing.expectEqualStrings("", st.text_inputs[12].slice());
    try std.testing.expectEqual(state_mod.InputKeyResult.escape, st.handleInputKey(1, false, false));
    try std.testing.expectEqual(@as(?u8, null), st.focused_input_slot);

    // Click read-only .text node -> captures text for Ctrl+C copy.
    _ = hit_mod.dispatchClick(&arena, &st, 100, 40);
    try std.testing.expectEqualStrings("TypeError: x is undefined", st.getSelectedText());
    try std.testing.expectEqual(state_mod.InputKeyResult.copy_requested, st.handleInputKey(46, false, true));
}
