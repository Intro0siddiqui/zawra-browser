//! CLI entry point and test suite for `zui-gen`, the zero-dependency Zig AOT
//! compiler for the ZUI (Zawra UI) language.
//!
//! Usage: zui-gen <input.zui> <output.zig>

const std = @import("std");
pub const lexer = @import("lexer.zig");
pub const ast = @import("ast.zig");
pub const parser = @import("parser.zig");
pub const codegen = @import("codegen.zig");

pub fn compile(allocator: std.mem.Allocator, source: []const u8, opts: codegen.Options) !struct {
    output: []const u8,
    diagnostic: ?parser.Diagnostic = null,
} {
    var p = try parser.Parser.init(allocator, source);
    const file = p.parseFile() catch |err| {
        if (err == error.SyntaxError) {
            return error.SyntaxError;
        }
        return err;
    };
    var gen = codegen.Codegen.init(allocator, opts);
    const output = try gen.generate(file);
    return .{ .output = output, .diagnostic = null };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 and args.len != 4) {
        std.debug.print("usage: zui-gen <input.zui> <output.zig> [types_import]\n", .{});
        std.process.exit(1);
    }

    const input_path = args[1];
    const output_path = args[2];
    const types_import: []const u8 = if (args.len == 4) args[3] else "types.zig";

    const source = std.Io.Dir.cwd().readFileAlloc(
        io,
        input_path,
        arena,
        .limited(4 * 1024 * 1024),
    ) catch |err| {
        std.debug.print("error: failed to read '{s}': {s}\n", .{ input_path, @errorName(err) });
        std.process.exit(1);
    };

    var p = try parser.Parser.init(arena, source);
    const file = p.parseFile() catch |err| {
        if (p.diagnostic) |d| {
            std.debug.print("{s}:{d}:{d}: error: {s}\n", .{ input_path, d.line, d.col, d.message });
            std.process.exit(1);
        }
        return err;
    };

    var gen = codegen.Codegen.init(arena, .{ .types_import = types_import });
    const zig_code = try gen.generate(file);

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = output_path,
        .data = zig_code,
    });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "lexer tokenizes keywords, literals, colors, events, and comments" {
    const src =
        \\// Zawra sidebar sample
        \\theme dark {
        \\  accent: #E5A04A,
        \\  border_subtle: #FFFFFF14,
        \\}
        \\component TabBar(active_tab: usize) {
        \\  row(gap: 6.5, pad: 8) {
        \\    @click: Action.selectTab(i)
        \\    @change: Action.submitOmnibar()
        \\    @submit: Action.focusOmnibar()
        \\    text("Hello")
        \\    if true != false {
        \\      spacer()
        \\    }
        \\  }
        \\}
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const tokens = try lexer.Lexer.tokenizeAll(arena_state.allocator(), src);

    // First real token skips line comment on line 1.
    try std.testing.expectEqual(lexer.Tag.kw_theme, tokens[0].tag);
    try std.testing.expectEqual(@as(u32, 2), tokens[0].line);
    try std.testing.expectEqual(@as(u32, 1), tokens[0].col);

    // Hex color parsing (#RRGGBB -> 0xRRGGBBFF, #RRGGBBAA -> 0xRRGGBBAA).
    try std.testing.expectEqual(@as(u32, 0xE5A04AFF), try lexer.parseHexColor("#E5A04A"));
    try std.testing.expectEqual(@as(u32, 0xFFFFFF14), try lexer.parseHexColor("#FFFFFF14"));

    // Verify expected tags appear in stream.
    var saw_float = false;
    var saw_click = false;
    var saw_change = false;
    var saw_submit = false;
    var saw_string = false;
    var saw_color6 = false;
    var saw_color8 = false;
    for (tokens) |tok| {
        switch (tok.tag) {
            .float_lit => {
                try std.testing.expectEqualStrings("6.5", tok.lexeme);
                saw_float = true;
            },
            .ev_click => saw_click = true,
            .ev_change => saw_change = true,
            .ev_submit => saw_submit = true,
            .string => {
                try std.testing.expectEqualStrings("Hello", tok.lexeme);
                saw_string = true;
            },
            .color => {
                if (std.mem.eql(u8, tok.lexeme, "#E5A04A")) saw_color6 = true;
                if (std.mem.eql(u8, tok.lexeme, "#FFFFFF14")) saw_color8 = true;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_float and saw_click and saw_change and saw_submit and saw_string and saw_color6 and saw_color8);
}

test "parser handles themes, components, control flow, and reports syntax errors" {
    const src =
        \\theme dark {
        \\  bg_sidebar: #14161B,
        \\  accent: #E5A04AFF,
        \\}
        \\component Mini(items: anytype, active: usize) {
        \\  col(gap: 4) {
        \\    for item, i in items {
        \\      if i == active {
        \\        text(item.title) { color: theme.accent, ellipsis: true }
        \\      } else {
        \\        text(item.title) { color: theme.text_muted }
        \\      }
        \\    }
        \\  }
        \\}
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var p = try parser.Parser.init(alloc, src);
    const file = try p.parseFile();
    try std.testing.expectEqual(@as(usize, 1), file.themes.len);
    try std.testing.expectEqual(@as(usize, 2), file.themes[0].entries.len);
    try std.testing.expectEqual(@as(usize, 1), file.components.len);
    try std.testing.expectEqual(@as(usize, 2), file.components[0].params.len);
    try std.testing.expectEqual(@as(usize, 1), file.components[0].body.len);

    // Verify clear diagnostic on invalid syntax.
    const bad = "component Broken {\n  row(gap: ) {}\n}";
    var bp = try parser.Parser.init(alloc, bad);
    const err = bp.parseFile();
    try std.testing.expectError(error.SyntaxError, err);
    try std.testing.expect(bp.diagnostic != null);
    try std.testing.expectEqual(@as(u32, 2), bp.diagnostic.?.line);
}

test "codegen emits valid Zig for realistic Zawra tab-list and omnibar" {
    const src =
        \\theme dark {
        \\  bg_sidebar: #14161B,
        \\  bg_surface: #1B1E25,
        \\  surface_active: #2E3340,
        \\  border_subtle: #FFFFFF14,
        \\  accent: #E5A04A,
        \\  text_primary: #ECEEF2,
        \\  text_muted: #9096A2,
        \\}
        \\theme light {
        \\  bg_sidebar: #F3F4F6,
        \\  bg_surface: #FFFFFF,
        \\  surface_active: #DCE0E8,
        \\  border_subtle: #00000014,
        \\  accent: #C67A1B,
        \\  text_primary: #181A1F,
        \\  text_muted: #5C6270,
        \\}
        \\component ZawraShell(tabs: anytype, active_tab: usize, show_omnibar: bool) {
        \\  row(w: fill, h: fill, bg: theme.bg_sidebar) {
        \\    col(w: 240, h: fill, pad: 8, gap: 6) {
        \\      row(w: fill, h: 32, px: 8, py: 4, gap: 6) {
        \\        text("Zawra") { color: theme.text_primary, size: 14, weight: semibold }
        \\        spacer(w: fill)
        \\        icon { icon: plus, w: 16, h: 16, color: theme.text_muted, @click: Action.newTab() }
        \\      }
        \\      scroll(w: fill, h: fill, gap: 2) {
        \\        for tab, i in tabs {
        \\          row(w: fill, h: 30, px: 8, py: 4, r: 6, gap: 6,
        \\              bg: i == active_tab ? theme.surface_active : theme.bg_sidebar,
        \\              @click: Action.selectTab(i)) {
        \\            image { src: 0, w: 16, h: 16, r: 4 }
        \\            text(tab.title) { w: fill, color: theme.text_primary, size: 13, ellipsis: true }
        \\            icon { icon: close, w: 14, h: 14, color: theme.text_muted, @click: Action.closeTab(i) }
        \\          }
        \\        }
        \\      }
        \\    }
        \\    if show_omnibar {
        \\      col(layer: overlay, w: 560, h: hug, pad: 12, r: 10, bg: theme.bg_surface, border: theme.border_subtle, border_w: 1) {
        \\        input { w: fill, h: 36, slot: 0, color: theme.text_primary, size: 15, @submit: Action.submitOmnibar() }
        \\      }
        \\    }
        \\  }
        \\}
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var p = try parser.Parser.init(alloc, src);
    const file = try p.parseFile();
    var gen = codegen.Codegen.init(alloc, .{ .types_import = "../types.zig" });
    const zig_out = try gen.generate(file);

    // Check key AOT codegen invariants.
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "pub const PALETTE: [2]types.Theme") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "const theme = PALETTE[theme_idx];") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "0x14161BFF") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "0xF3F4F6FF") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.F_FILL_W") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.F_ELLIPSIS") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.F_CLIP") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.F_INTERACTIVE") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.F_HUG_H") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, ".layer = .overlay") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "@intCast(i)") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.Action{ .kind = .select_tab, .payload = @intCast(i) }") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.Action{ .kind = .submit_omnibar, .payload = 0 }") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, ".input_slot = 0") != null);

    // Ensure emitted Zig is syntactically valid per Zig 0.17.1 parser.
    const zig_z = try alloc.allocSentinel(u8, zig_out.len, 0);
    @memcpy(zig_z[0..zig_out.len], zig_out);
    var parsed = try std.zig.Ast.parse(alloc, zig_z, .{ .mode = .zig });
    defer parsed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), parsed.errors.len);
}
