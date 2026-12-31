//! Reverse z-order hit-testing across layers (modal -> overlay -> base)
//! with scissor clip enforcement, hidden/disabled skipping, and click/wheel dispatch.

const types = @import("../types.zig");
const arena_mod = @import("arena.zig");
const state_mod = @import("state.zig");

pub const Arena = arena_mod.Arena;
pub const RuntimeState = state_mod.RuntimeState;

pub const NO_NODE = types.NO_NODE;
pub const Layer = types.Layer;
pub const Action = types.Action;

pub const HitResult = struct {
    hovered_id: u16 = NO_NODE,
    hovered_widget_id: u32 = 0,
    action: Action = Action.none,
    is_input: bool = false,
    is_text: bool = false,
    input_slot: u8 = 0,
    scroll_id: u32 = 0,
    layer: Layer = .base,
    has_hit: bool = false,
};

fn isAncestorHiddenOrDisabled(arena: *const Arena, idx: u16) bool {
    var cur = idx;
    while (cur != NO_NODE and cur < arena.node_len) {
        const flags = arena.layouts[cur].flags;
        if ((flags & (types.F_HIDDEN | types.F_DISABLED)) != 0) return true;
        cur = arena.layouts[cur].parent;
    }
    return false;
}

fn findScrollAncestor(arena: *const Arena, idx: u16) u32 {
    var cur = idx;
    while (cur != NO_NODE and cur < arena.node_len) {
        const l = arena.layouts[cur];
        if (l.kind == .scroll and l.id != 0) return l.id;
        cur = l.parent;
    }
    return 0;
}

fn findWidgetIdAncestor(arena: *const Arena, idx: u16) u32 {
    var cur = idx;
    const target_layer = arena.layouts[idx].layer;
    while (cur != NO_NODE and cur < arena.node_len) {
        if (arena.layouts[cur].layer != target_layer) break;
        const wid = arena.layouts[cur].id;
        if (wid != 0) return wid;
        cur = arena.layouts[cur].parent;
    }
    return 0;
}

fn findActionAncestor(arena: *const Arena, idx: u16) Action {
    var cur = idx;
    const target_layer = arena.layouts[idx].layer;
    while (cur != NO_NODE and cur < arena.node_len) {
        if (arena.layouts[cur].layer != target_layer) break;
        const action = arena.styles[cur].action;
        if (action.kind != .none) return action;
        cur = arena.layouts[cur].parent;
    }
    return Action.none;
}

/// Hit-test point `(px, py)` in reverse z-order: modal -> overlay -> base.
/// Respects `clips[i]` scissor rects and skips hidden/disabled subtrees.
pub fn hitTest(arena: *const Arena, px: f32, py: f32) HitResult {
    const layers = [_]Layer{ .modal, .overlay, .base };
    for (layers) |layer| {
        var idx_rev: usize = arena.node_len;
        while (idx_rev > 0) {
            idx_rev -= 1;
            const i: u16 = @intCast(idx_rev);
            const l = arena.layouts[i];
            if (l.layer != layer) continue;
            if (isAncestorHiddenOrDisabled(arena, i)) continue;
            if (!arena.clips[i].contains(px, py)) continue;
            if (!arena.rects[i].contains(px, py)) continue;

            return .{
                .hovered_id = i,
                .hovered_widget_id = findWidgetIdAncestor(arena, i),
                .action = findActionAncestor(arena, i),
                .is_input = (l.kind == .input),
                .is_text = (l.kind == .text),
                .input_slot = arena.styles[i].input_slot,
                .scroll_id = findScrollAncestor(arena, i),
                .layer = layer,
                .has_hit = true,
            };
        }
    }
    return .{};
}

/// Dispatch a primary click at `(px, py)`, updating focus/overlay state and returning the action.
pub fn dispatchClick(arena: *const Arena, state: *RuntimeState, px: f32, py: f32) Action {
    const hit = hitTest(arena, px, py);
    if (!hit.has_hit) {
        return state.handleClickOutside();
    }

    if (hit.is_input) {
        state.focusInput(arena.layouts[hit.hovered_id].id, hit.input_slot);
        return Action.none;
    }

    if (hit.action.kind == .dismiss_overlay) {
        state.overlay_open = false;
        state.clearSelectedText();
        state.focusWebView();
        return hit.action;
    }

    // Clicking base layer while an overlay is open dismisses the overlay and returns focus to web view.
    if (state.overlay_open and hit.layer == .base and hit.action.kind == .none) {
        return state.handleClickOutside();
    }

    if (hit.action.kind != .none) {
        return hit.action;
    }

    if (hit.is_text) {
        const txt = arena.getText(hit.hovered_id);
        state.setSelectedText(hit.hovered_widget_id, txt);
        state.focusWebView();
        return Action.none;
    }

    state.clearSelectedText();
    state.focusWebView();
    return Action.none;
}

/// Dispatch a scroll wheel delta `dy` at `(px, py)`.
/// Returns true if a `.scroll` container handled the event.
pub fn dispatchWheel(arena: *const Arena, state: *RuntimeState, px: f32, py: f32, dy: f32) bool {
    const hit = hitTest(arena, px, py);
    if (hit.scroll_id == 0) return false;
    _ = state.scrollBy(hit.scroll_id, dy) catch return false;
    return true;
}
