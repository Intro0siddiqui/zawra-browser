//! Unified ZUI (Zawra UI) root module and end-to-end test suite.

const std = @import("std");

pub const types = @import("types.zig");
pub const compiler = struct {
    pub const lexer = @import("compiler/lexer.zig");
    pub const ast = @import("compiler/ast.zig");
    pub const parser = @import("compiler/parser.zig");
    pub const codegen = @import("compiler/codegen.zig");
    pub const main = @import("compiler/main.zig");
};
pub const runtime = struct {
    pub const arena = @import("runtime/arena.zig");
    pub const state = @import("runtime/state.zig");
    pub const layout = @import("runtime/layout.zig");
    pub const hit_test = @import("runtime/hit_test.zig");
    pub const tests = @import("runtime/tests.zig");
};
pub const render = struct {
    pub const utf8 = @import("render/utf8.zig");
    pub const font_atlas = @import("render/font_atlas.zig");
    pub const batcher = @import("render/batcher.zig");
    pub const tests = @import("render/tests.zig");
};

test {
    _ = compiler.main;
    _ = runtime.tests;
    _ = render.tests;
}

test "e2e: arena -> layout (FontAtlas measure) -> hit_test -> SDF batcher" {
    const alloc = std.testing.allocator;

    const atlas = try render.font_atlas.FontAtlas.create(alloc, null, null);
    defer atlas.destroy(alloc);

    const arena = try alloc.create(runtime.arena.Arena);
    defer alloc.destroy(arena);
    arena.* = runtime.arena.Arena.init();

    var rt_state = runtime.state.RuntimeState.init();

    const batcher = try alloc.create(render.batcher.Batcher);
    defer alloc.destroy(batcher);
    batcher.* = render.batcher.Batcher.init();
    batcher.atlas_texture_id = 1;

    // Build a realistic compact sidebar with one tab row + text + close icon
    const sidebar = try arena.push(.{
        .kind = .col,
        .id = 1,
        .w = 240,
        .h = 600,
        .pad_l = 8,
        .pad_r = 8,
        .pad_t = 8,
        .pad_b = 8,
        .gap = 4,
    }, .{
        .bg = types.DEFAULT_PALETTE[0].bg_sidebar,
    });

    const tab_row = try arena.pushChild(sidebar, .{
        .kind = .row,
        .id = 100,
        .flags = types.F_FILL_W | types.F_INTERACTIVE,
        .h = 32,
        .pad_l = 10,
        .pad_r = 10,
        .gap = 8,
        .align_cross = .center,
    }, .{
        .bg = types.DEFAULT_PALETTE[0].surface_active,
        .radius = 6,
        .action = .{ .kind = .select_tab, .payload = 0 },
    });

    const title_node = try arena.pushChild(tab_row, .{
        .kind = .text,
        .flags = types.F_FILL_W | types.F_ELLIPSIS,
        .h = 18,
    }, .{
        .text_color = types.DEFAULT_PALETTE[0].text_primary,
        .font_size = 13.0,
        .font_weight = .medium,
    });
    try arena.setText(title_node, "Zawra Browser — 日本語テスト with a very long title");

    _ = try arena.pushChild(tab_row, .{
        .kind = .icon,
        .id = 200,
        .flags = types.F_INTERACTIVE,
        .w = 14,
        .h = 14,
    }, .{
        .icon_id = .close,
        .text_color = types.DEFAULT_PALETTE[0].text_muted,
        .action = .{ .kind = .close_tab, .payload = 0 },
    });

    // Two-sweep O(N) layout using real FontAtlas measurement
    runtime.layout.computeLayout(arena, &rt_state, .{
        .viewport_w = 1280,
        .viewport_h = 720,
        .dpi_scale = 1.0,
        .measure_text = render.font_atlas.FontAtlas.measureTextCallback,
        .measure_ctx = atlas,
    });

    // Hit-test inside the tab row -> selects tab 0
    const hit = runtime.hit_test.hitTest(arena, 40, 20);
    try std.testing.expectEqual(@as(u32, 100), hit.hovered_widget_id);
    try std.testing.expectEqual(types.ActionKind.select_tab, hit.action.kind);

    // Emit GPU-ready SDF quads at 2x HiDPI scale
    try batcher.emitArena(arena, atlas, 2.0, hit.hovered_widget_id, 0, .web_view);
    const quads = batcher.slice();
    try std.testing.expect(quads.len >= 4); // sidebar bg + tab bg + glyphs + close icon
    try std.testing.expectEqual(@as(f32, 480.0), quads[0].rect.w); // 240 * 2.0 HiDPI
    try std.testing.expectEqual(@as(f32, 1200.0), quads[0].rect.h); // 600 * 2.0 HiDPI
    // Verify atlas recorded dirty rows for uploaded R8_Unorm glyphs
    try std.testing.expect(atlas.takeDirtyRect() != null);
}
