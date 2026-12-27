//! CLI entry point and test suite for `zui-gen`, the zero-dependency Zig AOT
//! compiler for the ZUI (Zawra UI) language.
//!
//! Usage:
//!   zui-gen [options] <input.zui> <output.zig> [types_import]
//!   zui-gen [options] <in1.zui>:<out1.zig> [<in2.zui>:<out2.zig> ...]
//!   zui-gen --check [options] <file1.zui> [<file2.zui> ...]

const std = @import("std");
pub const lexer = @import("lexer.zig");
pub const ast = @import("ast.zig");
pub const diagnostics = @import("diagnostics.zig");
pub const parser = @import("parser.zig");
pub const codegen = @import("codegen.zig");

const PARALLEL_THRESHOLD: usize = 8;

pub const CompileResult = struct {
    output: ?[]const u8 = null,
    diagnostic: ?diagnostics.Diagnostic = null,
    diagnostics: []const diagnostics.Diagnostic = &.{},

    pub fn ok(self: CompileResult) bool {
        return self.output != null;
    }
};

/// Compiles ZUI source into Zig code, preserving all parser and semantic
/// diagnostics on failure (instead of discarding them behind an error tag).
pub fn compile(
    allocator: std.mem.Allocator,
    source: []const u8,
    opts: codegen.Options,
) std.mem.Allocator.Error!CompileResult {
    var p = parser.Parser.init(allocator, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => {
            return .{
                .output = null,
                .diagnostic = .{ .message = "lexer initialization failed" },
                .diagnostics = &.{},
            };
        },
    };
    const file = p.parseFile() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => {
            const first: ?diagnostics.Diagnostic = p.diagnostic orelse
                (if (p.diagnostics.items.len > 0) p.diagnostics.items[0] else null);
            return .{
                .output = null,
                .diagnostic = first,
                .diagnostics = p.diagnostics.items,
            };
        },
    };

    var local_diags: std.ArrayListUnmanaged(diagnostics.Diagnostic) = .empty;
    var effective_opts = opts;
    const sink = opts.diagnostics orelse &local_diags;
    effective_opts.diagnostics = sink;

    var gen = codegen.Codegen.init(allocator, effective_opts);
    const output = gen.generate(file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => {
            var first_err: ?diagnostics.Diagnostic = null;
            for (sink.items) |d| {
                if (d.severity == .err) {
                    first_err = d;
                    break;
                }
            }
            if (first_err == null and sink.items.len > 0) {
                first_err = sink.items[0];
            }
            return .{
                .output = null,
                .diagnostic = first_err,
                .diagnostics = sink.items,
            };
        },
    };

    return .{
        .output = output,
        .diagnostic = null,
        .diagnostics = sink.items,
    };
}

const CompileJob = struct {
    input_path: []const u8,
    output_path: ?[]const u8,
};

const JobResult = struct {
    failed: bool = false,
    messages: []const u8 = "",
};

fn printUsage() void {
    std.debug.print(
        \\Usage:
        \\  zui-gen [options] <input.zui> <output.zig> [types_import]
        \\  zui-gen [options] <in1.zui>:<out1.zig> [<in2.zui>:<out2.zig> ...]
        \\  zui-gen --check [options] <file1.zui> [<file2.zui> ...]
        \\
        \\Options:
        \\  --pair <in> <out> Add an input/output pair (repeatable; Zig build friendly)
        \\  --types <path>   Import path for types.zig (default: "types.zig")
        \\  --arena <path>   Optional import path for concrete *Arena typing
        \\  --check          Parse and validate without writing output files
        \\  -h, --help       Show this help message and exit
        \\
    , .{});
}

/// Splits `<in>:<out>` on the last colon that is not a Windows drive prefix (`C:\...`).
fn splitBatchPair(arg: []const u8) ?struct { in_path: []const u8, out_path: []const u8 } {
    const idx = std.mem.lastIndexOfScalar(u8, arg, ':') orelse return null;
    if (idx == 0 or idx + 1 >= arg.len) return null;
    // Avoid treating a single drive letter like `C:\foo.zui` as a batch separator.
    if (idx == 1 and (arg[2] == '\\' or arg[2] == '/')) return null;
    return .{
        .in_path = arg[0..idx],
        .out_path = arg[idx + 1 ..],
    };
}

fn runCompileJob(
    gpa: std.mem.Allocator,
    io: std.Io,
    job: CompileJob,
    types_import: []const u8,
    arena_import: ?[]const u8,
    check_only: bool,
    out_result: *JobResult,
) void {
    var job_arena = std.heap.ArenaAllocator.init(gpa);
    defer job_arena.deinit();
    const alloc = job_arena.allocator();

    const source = std.Io.Dir.cwd().readFileAlloc(
        io,
        job.input_path,
        alloc,
        .limited(4 * 1024 * 1024),
    ) catch |err| {
        const msg = std.fmt.allocPrint(
            gpa,
            "error: failed to read '{s}': {s}\n",
            .{ job.input_path, @errorName(err) },
        ) catch "";
        out_result.* = .{ .failed = true, .messages = msg };
        return;
    };

    const res = compile(alloc, source, .{
        .types_import = types_import,
        .source_path = std.fs.path.basename(job.input_path),
        .arena_import = arena_import,
    }) catch |err| {
        const msg = std.fmt.allocPrint(
            gpa,
            "error: internal compiler error on '{s}': {s}\n",
            .{ job.input_path, @errorName(err) },
        ) catch "";
        out_result.* = .{ .failed = true, .messages = msg };
        return;
    };

    // Format any diagnostics (errors or warnings) into a single buffer owned by `gpa`.
    var msg_buf: std.ArrayListUnmanaged(u8) = .empty;
    for (res.diagnostics) |d| {
        const formatted = diagnostics.formatDiagnostic(alloc, job.input_path, source, d) catch continue;
        msg_buf.appendSlice(gpa, formatted) catch {};
        msg_buf.append(gpa, '\n') catch {};
    }

    if (res.output == null) {
        if (msg_buf.items.len == 0) {
            if (res.diagnostic) |d| {
                if (diagnostics.formatDiagnostic(alloc, job.input_path, source, d)) |formatted| {
                    msg_buf.appendSlice(gpa, formatted) catch {};
                    msg_buf.append(gpa, '\n') catch {};
                } else |_| {}
            } else {
                const fallback = std.fmt.allocPrint(
                    alloc,
                    "{s}:1:1: error: compilation failed\n",
                    .{job.input_path},
                ) catch "";
                msg_buf.appendSlice(gpa, fallback) catch {};
            }
        }
        out_result.* = .{
            .failed = true,
            .messages = msg_buf.toOwnedSlice(gpa) catch "",
        };
        return;
    }

    const zig_code = res.output.?;

    if (!check_only) {
        const output_path = job.output_path orelse {
            const msg = std.fmt.allocPrint(
                gpa,
                "error: missing output path for '{s}'\n",
                .{job.input_path},
            ) catch "";
            msg_buf.deinit(gpa);
            out_result.* = .{ .failed = true, .messages = msg };
            return;
        };

        // Skip writing when the destination already has byte-identical contents
        // so downstream build steps avoid unnecessary mtime invalidations.
        var unchanged = false;
        if (std.Io.Dir.cwd().readFileAlloc(
            io,
            output_path,
            alloc,
            .limited(16 * 1024 * 1024),
        )) |existing| {
            if (std.mem.eql(u8, existing, zig_code)) {
                unchanged = true;
            }
        } else |_| {}

        if (!unchanged) {
            std.Io.Dir.cwd().writeFile(io, .{
                .sub_path = output_path,
                .data = zig_code,
            }) catch |err| {
                const err_line = std.fmt.allocPrint(
                    alloc,
                    "error: failed to write '{s}': {s}\n",
                    .{ output_path, @errorName(err) },
                ) catch "";
                msg_buf.appendSlice(gpa, err_line) catch {};
                out_result.* = .{
                    .failed = true,
                    .messages = msg_buf.toOwnedSlice(gpa) catch "",
                };
                return;
            };
        }
    }

    out_result.* = .{
        .failed = false,
        .messages = msg_buf.toOwnedSlice(gpa) catch "",
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);

    var types_import: []const u8 = "types.zig";
    var arena_import: ?[]const u8 = null;
    var check_only = false;
    var positionals: std.ArrayListUnmanaged([]const u8) = .empty;
    var jobs: std.ArrayListUnmanaged(CompileJob) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printUsage();
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "--check")) {
            check_only = true;
        } else if (std.mem.eql(u8, arg, "--types")) {
            if (i + 1 >= args.len) {
                std.debug.print("error: '--types' requires a path argument\n", .{});
                printUsage();
                std.process.exit(2);
            }
            i += 1;
            types_import = args[i];
        } else if (std.mem.eql(u8, arg, "--arena")) {
            if (i + 1 >= args.len) {
                std.debug.print("error: '--arena' requires a path argument\n", .{});
                printUsage();
                std.process.exit(2);
            }
            i += 1;
            arena_import = args[i];
        } else if (std.mem.eql(u8, arg, "--pair")) {
            if (i + 2 >= args.len) {
                std.debug.print("error: '--pair' requires <input.zui> <output.zig> arguments\n", .{});
                printUsage();
                std.process.exit(2);
            }
            try jobs.append(arena, .{
                .input_path = args[i + 1],
                .output_path = args[i + 2],
            });
            i += 2;
        } else if (arg.len > 0 and arg[0] == '-') {
            std.debug.print("error: unknown option '{s}'\n", .{arg});
            printUsage();
            std.process.exit(2);
        } else {
            try positionals.append(arena, arg);
        }
    }

    if (positionals.items.len == 0 and jobs.items.len == 0) {
        printUsage();
        std.process.exit(2);
    }
    var has_batch_pair = false;
    for (positionals.items) |pos| {
        if (splitBatchPair(pos) != null) {
            has_batch_pair = true;
            break;
        }
    }

    if (has_batch_pair) {
        for (positionals.items) |pos| {
            if (splitBatchPair(pos)) |pair| {
                try jobs.append(arena, .{
                    .input_path = pair.in_path,
                    .output_path = pair.out_path,
                });
            } else if (check_only) {
                try jobs.append(arena, .{
                    .input_path = pos,
                    .output_path = null,
                });
            } else {
                std.debug.print("error: expected '<input.zui>:<output.zig>' in batch mode, got '{s}'\n", .{pos});
                printUsage();
                std.process.exit(2);
            }
        }
    } else if (check_only) {
        for (positionals.items) |pos| {
            try jobs.append(arena, .{
                .input_path = pos,
                .output_path = null,
            });
        }
    } else if (positionals.items.len == 2 or positionals.items.len == 3) {
        if (positionals.items.len == 3) {
            types_import = positionals.items[2];
        }
        try jobs.append(arena, .{
            .input_path = positionals.items[0],
            .output_path = positionals.items[1],
        });
    } else if (positionals.items.len > 0) {
        printUsage();
        std.process.exit(2);
    }

    const results = try arena.alloc(JobResult, jobs.items.len);
    for (results) |*r| r.* = .{};

    if (jobs.items.len < PARALLEL_THRESHOLD) {
        for (jobs.items, results) |job, *res| {
            runCompileJob(gpa, io, job, types_import, arena_import, check_only, res);
        }
    } else {
        var group: std.Io.Group = .init;
        for (jobs.items, results) |job, *res| {
            group.async(io, runCompileJob, .{ gpa, io, job, types_import, arena_import, check_only, res });
        }
        group.await(io) catch {};
    }

    var any_failed = false;
    for (results) |res| {
        if (res.messages.len > 0) {
            std.debug.print("{s}", .{res.messages});
            gpa.free(res.messages);
        }
        if (res.failed) any_failed = true;
    }

    if (any_failed) {
        std.process.exit(1);
    }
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

    const res = try compile(alloc, src, .{
        .types_import = "../types.zig",
        .source_path = "zawra_shell.zui",
    });
    try std.testing.expect(res.ok());
    const zig_out = res.output.?;

    // Check key AOT codegen invariants.
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "pub const PALETTE: [2]types.Theme = types.DEFAULT_PALETTE;") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "const theme = PALETTE[theme_idx];") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "arena.setStaticText(") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "try arena.setText(") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.F_FILL_W") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.F_ELLIPSIS") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.F_CLIP") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.F_INTERACTIVE") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.F_HUG_H") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, ".layer = .overlay") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "@intCast(i)") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.Action{ .kind = .select_tab, .payload = @intCast(i) }") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, "types.Action{ .kind = .submit_omnibar }") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_out, ".input_slot = 0") != null);

    // Ensure emitted Zig is syntactically valid per Zig 0.17.1 parser.
    const zig_z = try alloc.allocSentinel(u8, zig_out.len, 0);
    @memcpy(zig_z[0..zig_out.len], zig_out);
    var parsed = try std.zig.Ast.parse(alloc, zig_z, .{ .mode = .zig });
    defer parsed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), parsed.errors.len);
}

test "compile surfaces rich diagnostics and closest-match hints for syntax and semantic errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    // 1. Property '=' typo
    {
        const bad = "component A {\n  row(gap = 8) {}\n}\n";
        const res = try compile(alloc, bad, .{});
        try std.testing.expect(!res.ok());
        try std.testing.expect(res.diagnostic != null);
        const formatted = try diagnostics.formatDiagnostic(alloc, "test.zui", bad, res.diagnostic.?);
        try std.testing.expect(std.mem.indexOf(u8, formatted, "test.zui:2:") != null);
        try std.testing.expect(std.mem.indexOf(u8, formatted, "^") != null);
    }

    // 2. Unknown action with closest-match hint
    {
        const bad = "component A {\n  row(@click: Action.newTabb()) {}\n}\n";
        const res = try compile(alloc, bad, .{});
        try std.testing.expect(!res.ok());
        try std.testing.expect(res.diagnostic != null);
        try std.testing.expect(res.diagnostic.?.hint != null);
        try std.testing.expect(std.mem.indexOf(u8, res.diagnostic.?.hint.?, "newTab") != null);
    }

    // 3. Unknown property with closest-match hint
    {
        const bad = "component A {\n  row(padd: 8) {}\n}\n";
        const res = try compile(alloc, bad, .{});
        try std.testing.expect(!res.ok());
        try std.testing.expect(res.diagnostic != null);
        try std.testing.expect(res.diagnostic.?.hint != null);
        try std.testing.expect(std.mem.indexOf(u8, res.diagnostic.?.hint.?, "pad") != null);
    }

    // 4. Invalid icon name with closest-match hint
    {
        const bad = "component A {\n  icon { icon: closs, w: 16, h: 16 }\n}\n";
        const res = try compile(alloc, bad, .{});
        try std.testing.expect(!res.ok());
        try std.testing.expect(res.diagnostic != null);
        try std.testing.expect(res.diagnostic.?.hint != null);
        try std.testing.expect(std.mem.indexOf(u8, res.diagnostic.?.hint.?, "close") != null);
    }

    // 5. Out-of-range input slot
    {
        const bad = "component A {\n  input { slot: 9 }\n}\n";
        const res = try compile(alloc, bad, .{});
        try std.testing.expect(!res.ok());
        try std.testing.expect(res.diagnostic != null);
    }
}

test "codegen seeds widget IDs deterministically by source_path" {
    const src =
        \\component Box {
        \\  row(w: 100, h: 40) {
        \\    text("Hello")
        \\  }
        \\}
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const a1 = try compile(alloc, src, .{ .source_path = "a.zui" });
    const a2 = try compile(alloc, src, .{ .source_path = "a.zui" });
    const b1 = try compile(alloc, src, .{ .source_path = "b.zui" });

    try std.testing.expect(a1.ok() and a2.ok() and b1.ok());
    try std.testing.expectEqualStrings(a1.output.?, a2.output.?);
    try std.testing.expect(!std.mem.eql(u8, a1.output.?, b1.output.?));
}
