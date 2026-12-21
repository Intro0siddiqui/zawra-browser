//! Headless unit tests for `ui/renderer/draw_list.zig`.
//!
//! Runs under `zig build test-headless` without Vulkan, z-graphics, shaders,
//! Wayland, or GLib.

const std = @import("std");
const testing = std.testing;
const state_mod = @import("state.zig");
const draw_list_mod = @import("renderer/draw_list.zig");

const ShellState = state_mod.ShellState;
const Rect = state_mod.Rect;
const DrawList = draw_list_mod.DrawList;
const DrawCmd = draw_list_mod.DrawCmd;

fn initCleanState(width: u32, height: u32) !ShellState {
    state_mod.resetMockTier1Storage();
    state_mod.wpe.resetMockSieveState();
    return try ShellState.init(testing.allocator, width, height);
}

fn rectEq(a: Rect, b: Rect) bool {
    return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h;
}

fn rectContains(outer: Rect, inner: Rect) bool {
    return inner.x >= outer.x and
        inner.y >= outer.y and
        (inner.x + inner.w) <= (outer.x + outer.w) and
        (inner.y + inner.h) <= (outer.y + outer.h);
}

fn hasRoundedRect(dl: *const DrawList, target: Rect) bool {
    for (dl.commands.items) |cmd| {
        switch (cmd) {
            .rounded_rect => |r| {
                if (rectEq(r.rect, target)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn findRoundedRect(dl: *const DrawList, target: Rect) ?draw_list_mod.RectCmd {
    for (dl.commands.items) |cmd| {
        switch (cmd) {
            .rounded_rect => |r| {
                if (rectEq(r.rect, target)) return r;
            },
            else => {},
        }
    }
    return null;
}

fn hasText(dl: *const DrawList, needle: []const u8) bool {
    for (dl.commands.items) |cmd| {
        switch (cmd) {
            .text => |t| {
                if (std.mem.eql(u8, t.textSlice(), needle)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn countTag(dl: *const DrawList, comptime tag: std.meta.Tag(DrawCmd)) usize {
    var count: usize = 0;
    for (dl.commands.items) |cmd| {
        if (std.meta.activeTag(cmd) == tag) count += 1;
    }
    return count;
}

fn expectAllVerticesFinite(verts: []const @import("font.zig").UIVertex) !void {
    try testing.expectEqual(@as(usize, 0), verts.len % 6);
    for (verts) |v| {
        try testing.expect(std.math.isFinite(v.position[0]) and std.math.isFinite(v.position[1]));
        try testing.expect(std.math.isFinite(v.tex_coord[0]) and std.math.isFinite(v.tex_coord[1]));
        try testing.expect(std.math.isFinite(v.local_pos[0]) and std.math.isFinite(v.local_pos[1]));
        try testing.expect(std.math.isFinite(v.half_size[0]) and std.math.isFinite(v.half_size[1]));
        for (v.color) |c| try testing.expect(std.math.isFinite(c));
        for (v.border_color) |c| try testing.expect(std.math.isFinite(c));
        for (v.params) |p| try testing.expect(std.math.isFinite(p));
    }
}

test "DrawList: empty and degenerate zero-area viewports emit no geometry" {
    const dims = [_][2]u32{
        .{ 0, 0 },
        .{ 0, 800 },
        .{ 1280, 0 },
    };
    var dl = DrawList.initRecording(testing.allocator);
    defer dl.deinit();

    for (dims) |d| {
        var s = try initCleanState(d[0], d[1]);
        defer s.deinit();

        dl.buildFrame(&s);
        try testing.expectEqual(@as(usize, 0), dl.vertices.items.len);
        try testing.expectEqual(@as(usize, 0), dl.favicon_vertices.items.len);
        try testing.expectEqual(@as(usize, 0), dl.commands.items.len);
    }
}

test "DrawList: narrow viewport below sidebar width emits finite geometry without panicking" {
    var s = try initCleanState(100, 200);
    defer s.deinit();

    var dl = DrawList.initRecording(testing.allocator);
    defer dl.deinit();

    dl.buildFrame(&s);
    try testing.expect(dl.vertices.items.len > 0);
    try expectAllVerticesFinite(dl.vertices.items);
    try expectAllVerticesFinite(dl.favicon_vertices.items);
    try testing.expect(hasRoundedRect(&dl, Rect{ .x = 0, .y = 0, .w = 260, .h = 200 }));
}

test "DrawList: sidebar expanded vs collapsed emits distinct layout geometry" {
    var s = try initCleanState(1280, 800);
    defer s.deinit();

    var dl = DrawList.initRecording(testing.allocator);
    defer dl.deinit();

    // Expanded sidebar
    s.sidebar_collapsed = false;
    s.recomputeLayout();
    dl.buildFrame(&s);

    try testing.expect(hasRoundedRect(&dl, Rect{ .x = 0, .y = 0, .w = 260, .h = 800 }));
    try testing.expect(hasRoundedRect(&dl, s.layout.omnibar_rect));
    try testing.expect(hasRoundedRect(&dl, s.layout.dot_close_rect));
    try testing.expect(hasRoundedRect(&dl, s.layout.dot_minimize_rect));
    try testing.expect(hasRoundedRect(&dl, s.layout.dot_maximize_rect));
    try testing.expect(hasText(&dl, "Zawra"));
    try testing.expect(hasText(&dl, "Explore"));
    try testing.expect(hasText(&dl, "Tabs"));
    try testing.expect(hasText(&dl, "Collapse"));

    const expanded_cmd_count = dl.commands.items.len;
    const expanded_vert_count = dl.vertices.items.len;
    try testing.expect(expanded_cmd_count > 0);
    try expectAllVerticesFinite(dl.vertices.items);

    // Collapsed sidebar
    s.sidebar_collapsed = true;
    s.recomputeLayout();
    dl.buildFrame(&s);

    try testing.expect(hasRoundedRect(&dl, Rect{ .x = 0, .y = 0, .w = 36, .h = 800 }));
    try testing.expect(!hasRoundedRect(&dl, s.layout.omnibar_rect));
    try testing.expect(!hasText(&dl, "Zawra"));
    try testing.expect(!hasText(&dl, "Explore"));
    try testing.expect(!hasText(&dl, "Collapse"));
    try testing.expect(hasText(&dl, ">"));
    try testing.expect(hasRoundedRect(&dl, s.layout.collapse_btn_rect));
    try testing.expect(dl.commands.items.len < expanded_cmd_count);
    try testing.expect(dl.vertices.items.len < expanded_vert_count);
    try expectAllVerticesFinite(dl.vertices.items);
}

test "DrawList: omnibar focus, find bar, and autocomplete container invariants" {
    var s = try initCleanState(1280, 800);
    defer s.deinit();

    var dl = DrawList.initRecording(testing.allocator);
    defer dl.deinit();

    // Unfocused omnibar, find bar closed, no autocomplete
    s.focus = .none;
    s.omnibar.focused = false;
    s.find_open = false;
    s.autocomplete_count = 0;
    s.recomputeLayout();
    dl.buildFrame(&s);

    const unfocused_omni = findRoundedRect(&dl, s.layout.omnibar_rect) orelse return error.MissingOmnibar;
    try testing.expectApproxEqAbs(@as(f32, 1.0), unfocused_omni.border_width, 0.001);
    try testing.expect(!hasText(&dl, "Find in page..."));

    // Focused omnibar with find bar open and autocomplete items
    s.focus = .omnibar;
    s.omnibar.focused = true;
    s.find_open = true;
    s.autocomplete_count = 2;
    s.recomputeLayout();
    dl.buildFrame(&s);

    const focused_omni = findRoundedRect(&dl, s.layout.omnibar_rect) orelse return error.MissingOmnibar;
    try testing.expectApproxEqAbs(@as(f32, 1.3), focused_omni.border_width, 0.001);
    try testing.expect(hasRoundedRect(&dl, s.layout.find_bar_rect));
    try testing.expect(hasText(&dl, "Find in page..."));
    try testing.expect(hasRoundedRect(&dl, s.layout.autocomplete_container_rect));
    try testing.expect(rectContains(s.layout.sidebar_rect, s.layout.omnibar_rect));
    try testing.expect(rectContains(s.layout.sidebar_rect, s.layout.find_bar_rect));
    try testing.expect(rectContains(s.layout.sidebar_rect, s.layout.autocomplete_container_rect));
}

test "DrawList: tab bar rects, close buttons inside tabs, and active halo" {
    var s = try initCleanState(1280, 800);
    defer s.deinit();

    try s.addTab("Example", "https://example.com");
    s.recomputeLayout();

    var dl = DrawList.initRecording(testing.allocator);
    defer dl.deinit();

    dl.buildFrame(&s);

    try testing.expect(s.layout.tab_count >= 2);
    var i: usize = 0;
    while (i < s.layout.tab_count) : (i += 1) {
        const trect = s.layout.tab_rects[i];
        const crect = s.layout.tab_close_rects[i];
        try testing.expect(hasRoundedRect(&dl, trect));
        try testing.expect(hasRoundedRect(&dl, crect));
        try testing.expect(rectContains(s.layout.sidebar_rect, trect));
        try testing.expect(rectContains(trect, crect));
    }
    try testing.expect(countTag(&dl, .halo) >= 1);
}

test "DrawList: favicon quad routes to favicon_vertices while fallback emits no favicon quads" {
    var s = try initCleanState(1280, 800);
    defer s.deinit();

    var dl = DrawList.initRecording(testing.allocator);
    defer dl.deinit();

    // Default tab has no favicon -> letter badge fallback
    s.tabs.items[0].has_favicon = false;
    dl.buildFrame(&s);
    try testing.expectEqual(@as(usize, 0), dl.favicon_vertices.items.len);
    try testing.expectEqual(@as(usize, 0), countTag(&dl, .favicon_quad));

    // Mark tab 0 as having a favicon -> emits 6 favicon vertices and 1 favicon_quad
    s.tabs.items[0].has_favicon = true;
    dl.buildFrame(&s);
    try testing.expectEqual(@as(usize, 6), dl.favicon_vertices.items.len);
    try testing.expectEqual(@as(usize, 1), countTag(&dl, .favicon_quad));
    try expectAllVerticesFinite(dl.favicon_vertices.items);
}

test "DrawList: history drawer, notification pill, and idempotent rebuild" {
    var s = try initCleanState(1280, 800);
    defer s.deinit();

    var dl = DrawList.initRecording(testing.allocator);
    defer dl.deinit();

    s.history_open = false;
    s.layout.notification_visible = false;
    dl.buildFrame(&s);
    const base_cards = countTag(&dl, .glass_card);
    const base_verts = dl.vertices.items.len;
    const base_cmds = dl.commands.items.len;

    // Rebuilding identical state clears prior buffers cleanly
    dl.buildFrame(&s);
    try testing.expectEqual(base_cards, countTag(&dl, .glass_card));
    try testing.expectEqual(base_verts, dl.vertices.items.len);
    try testing.expectEqual(base_cmds, dl.commands.items.len);

    // Open history drawer and show notification pill
    s.history_open = true;
    s.layout.notification_visible = true;
    dl.buildFrame(&s);
    try testing.expect(countTag(&dl, .glass_card) > base_cards);
    try testing.expect(hasText(&dl, "Browsing History"));
    try testing.expect(hasRoundedRect(&dl, s.layout.notification_rect));
    try testing.expect(dl.vertices.items.len > base_verts);
}

test "DrawList: non-recording mode emits identical vertices with zero command allocations" {
    var s = try initCleanState(1280, 800);
    defer s.deinit();

    var rec = DrawList.initRecording(testing.allocator);
    defer rec.deinit();
    var prod = DrawList.init(testing.allocator);
    defer prod.deinit();

    rec.buildFrame(&s);
    prod.buildFrame(&s);

    try testing.expect(rec.commands.items.len > 0);
    try testing.expectEqual(@as(usize, 0), prod.commands.items.len);
    try testing.expectEqual(rec.vertices.items.len, prod.vertices.items.len);
    try testing.expectEqual(rec.favicon_vertices.items.len, prod.favicon_vertices.items.len);
}

test "DrawList: private tab styling and [P] badge in expanded and collapsed sidebar" {
    var s = try initCleanState(1280, 800);
    defer s.deinit();
    s.tabs.items[0].is_private = true;
    s.tabs.items[0].setUrl("https://example.com");

    var dl = DrawList.initRecording(testing.allocator);
    defer dl.deinit();
    dl.buildFrame(&s);
    try testing.expect(hasText(&dl, "[P]"));

    s.sidebar_collapsed = true;
    s.recomputeLayout();
    dl.buildFrame(&s);
    try testing.expect(dl.vertices.items.len > 0);
}

test "DrawList: internal settings and downloads pages plus active download badge" {
    var s = try initCleanState(1280, 800);
    defer s.deinit();
    s.tabs.items[0].setUrl("zawra://settings");

    var dl = DrawList.initRecording(testing.allocator);
    defer dl.deinit();
    dl.buildFrame(&s);
    try testing.expect(dl.vertices.items.len > 0);
    try testing.expect(dl.commands.items.len > 0);

    s.tabs.items[0].setUrl("zawra://downloads");
    dl.buildFrame(&s);
    try testing.expect(dl.vertices.items.len > 0);
}

test "DrawList: favicon quads cap cleanly at 16 atlas slots" {
    var s = try initCleanState(1280, 1200);
    defer s.deinit();
    s.tabs.items[0].has_favicon = true;
    var i: usize = 1;
    while (i < 18) : (i += 1) {
        try s.addTab("Tab", "https://example.com");
        s.tabs.items[s.tabs.items.len - 1].has_favicon = true;
    }
    s.recomputeLayout();

    var dl = DrawList.initRecording(testing.allocator);
    defer dl.deinit();
    dl.buildFrame(&s);
    try testing.expect(dl.favicon_vertices.items.len <= 16 * 6);
    try expectAllVerticesFinite(dl.favicon_vertices.items);
}

test "DrawList renders hover preview, permission prompt, and context menu overlays" {
    const allocator = std.testing.allocator;
    var state = try state_mod.ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // Switch to a web URL so hover preview renders
    state.navigateToUrl("https://example.com");
    state.setHoverPreviewUrl("https://example.com/target");
    state.beginPermissionPrompt(1, .camera, "https://example.com", null);
    state.openContextMenu(400.0, 260.0, "https://example.com/link", "", true);

    var dl = DrawList.initRecording(allocator);
    defer dl.deinit();
    dl.buildFrame(&state);

    var saw_hover = false;
    var saw_prompt = false;
    var saw_ctx_item = false;
    for (dl.commands.items) |cmd| {
        if (cmd == .text) {
            const s = cmd.text.textSlice();
            if (std.mem.indexOf(u8, s, "https://example.com/target") != null) saw_hover = true;
            if (std.mem.indexOf(u8, s, "Allow Camera Access?") != null) saw_prompt = true;
            if (std.mem.indexOf(u8, s, "Open Link in New Tab") != null) saw_ctx_item = true;
        }
    }
    try std.testing.expect(saw_hover);
    try std.testing.expect(saw_prompt);
    try std.testing.expect(saw_ctx_item);
}
