//! Zero-allocation Zig code generator for the ZUI (Zawra UI) AOT compiler.
//! Emits flat SoA-friendly calls targeting `types.zig` and `runtime/` (`arena.push`,
//! `arena.pushChild`), with a comptime 2-slot `PALETTE[2]types.Theme` table.

const std = @import("std");
const ast = @import("ast.zig");
const diagnostics = @import("diagnostics.zig");

pub const Options = struct {
    types_import: []const u8 = "types.zig",
    /// Source file path used for deterministic FNV-1a widget ID seeding across files.
    source_path: []const u8 = "",
    /// Optional import path for the Arena module; when non-null, generated builders
    /// type `arena: *arena_mod.Arena` instead of `arena: anytype`.
    arena_import: ?[]const u8 = null,
    /// Optional diagnostic sink for semantic errors and warnings.
    /// When any `.err` diagnostic is recorded, `generate()` returns `error.SyntaxError`.
    diagnostics: ?*std.ArrayListUnmanaged(diagnostics.Diagnostic) = null,
};

pub const GenerateError = std.mem.Allocator.Error || error{SyntaxError};

const MAX_TEXT_INPUTS: i64 = 4;

const ThemeSlots = struct {
    bg_sidebar: [2]u32 = .{ 0x14161BFF, 0xF3F4F6FF },
    bg_surface: [2]u32 = .{ 0x1B1E25FF, 0xFFFFFFFF },
    surface_hover: [2]u32 = .{ 0x242832FF, 0xE7E9EEFF },
    surface_active: [2]u32 = .{ 0x2E3340FF, 0xDCE0E8FF },
    border_subtle: [2]u32 = .{ 0xFFFFFF14, 0x00000014 },
    accent: [2]u32 = .{ 0xE5A04AFF, 0xC67A1BFF },
    text_primary: [2]u32 = .{ 0xECEEF2FF, 0x181A1FFF },
    text_muted: [2]u32 = .{ 0x9096A2FF, 0x5C6270FF },
    danger: [2]u32 = .{ 0xE06C75FF, 0xC0392BFF },
};

const DEFAULT_THEME_SLOTS = ThemeSlots{};

const KNOWN_THEME_NAMES = [_][]const u8{ "dark", "light" };

const KNOWN_THEME_FIELDS = [_][]const u8{
    "bg_sidebar",
    "bg_surface",
    "surface_hover",
    "surface_active",
    "border_subtle",
    "accent",
    "text_primary",
    "text_muted",
    "danger",
};

const KNOWN_PROPS = [_][]const u8{
    "w",
    "h",
    "min_w",
    "min_h",
    "max_w",
    "max_h",
    "pad",
    "px",
    "py",
    "pad_l",
    "pad_r",
    "pad_t",
    "pad_b",
    "gap",
    "layer",
    "align",
    "align_main",
    "align_cross",
    "ellipsis",
    "clip",
    "interactive",
    "bg",
    "border",
    "border_w",
    "r",
    "color",
    "size",
    "weight",
    "icon",
    "src",
    "slot",
    "key",
};

const KNOWN_ICONS = [_][]const u8{
    "none",
    "back",
    "forward",
    "reload",
    "close",
    "plus",
    "search",
    "sidebar_toggle",
    "history",
    "bookmarks",
    "downloads",
    "settings",
    "sun",
    "moon",
    "chevron_down",
    "chevron_right",
    "lock",
    "globe",
};

const KNOWN_LAYERS = [_][]const u8{ "base", "overlay", "modal" };
const KNOWN_ALIGNS = [_][]const u8{ "start", "center", "end", "stretch" };
const KNOWN_WEIGHTS = [_][]const u8{ "regular", "medium", "semibold", "bold" };

const ACTION_MAP = std.StaticStringMap([]const u8).initComptime(.{
    .{ "selectTab", "select_tab" },
    .{ "select_tab", "select_tab" },
    .{ "closeTab", "close_tab" },
    .{ "close_tab", "close_tab" },
    .{ "newTab", "new_tab" },
    .{ "new_tab", "new_tab" },
    .{ "navBack", "nav_back" },
    .{ "nav_back", "nav_back" },
    .{ "navForward", "nav_forward" },
    .{ "nav_forward", "nav_forward" },
    .{ "navReload", "nav_reload" },
    .{ "nav_reload", "nav_reload" },
    .{ "navHome", "nav_home" },
    .{ "nav_home", "nav_home" },
    .{ "toggleSidebar", "toggle_sidebar" },
    .{ "toggle_sidebar", "toggle_sidebar" },
    .{ "openHistory", "open_history" },
    .{ "open_history", "open_history" },
    .{ "openBookmarks", "open_bookmarks" },
    .{ "open_bookmarks", "open_bookmarks" },
    .{ "openDownloads", "open_downloads" },
    .{ "open_downloads", "open_downloads" },
    .{ "openSettings", "open_settings" },
    .{ "open_settings", "open_settings" },
    .{ "focusOmnibar", "focus_omnibar" },
    .{ "focus_omnibar", "focus_omnibar" },
    .{ "submitOmnibar", "submit_omnibar" },
    .{ "submit_omnibar", "submit_omnibar" },
    .{ "toggleFind", "toggle_find" },
    .{ "toggle_find", "toggle_find" },
    .{ "dismissOverlay", "dismiss_overlay" },
    .{ "dismiss_overlay", "dismiss_overlay" },
    .{ "toggleTheme", "toggle_theme" },
    .{ "toggle_theme", "toggle_theme" },
    .{ "selectSuggestion", "select_suggestion" },
    .{ "select_suggestion", "select_suggestion" },
    .{ "openShortcut", "open_shortcut" },
    .{ "open_shortcut", "open_shortcut" },
    .{ "openHistoryItem", "open_history_item" },
    .{ "open_history_item", "open_history_item" },
    .{ "openBookmarkItem", "open_bookmark_item" },
    .{ "open_bookmark_item", "open_bookmark_item" },
    .{ "addBookmark", "add_bookmark" },
    .{ "add_bookmark", "add_bookmark" },
    .{ "findNext", "find_next" },
    .{ "find_next", "find_next" },
    .{ "findPrev", "find_prev" },
    .{ "find_prev", "find_prev" },
    .{ "promptAllow", "prompt_allow" },
    .{ "prompt_allow", "prompt_allow" },
    .{ "promptDeny", "prompt_deny" },
    .{ "prompt_deny", "prompt_deny" },
    .{ "contextMenuItem", "context_menu_item" },
    .{ "context_menu_item", "context_menu_item" },
    .{ "custom", "custom" },
});

const KNOWN_ACTIONS = [_][]const u8{
    "selectTab",
    "select_tab",
    "closeTab",
    "close_tab",
    "newTab",
    "new_tab",
    "navBack",
    "nav_back",
    "navForward",
    "nav_forward",
    "navReload",
    "nav_reload",
    "navHome",
    "nav_home",
    "toggleSidebar",
    "toggle_sidebar",
    "openHistory",
    "open_history",
    "openBookmarks",
    "open_bookmarks",
    "openDownloads",
    "open_downloads",
    "openSettings",
    "open_settings",
    "focusOmnibar",
    "focus_omnibar",
    "submitOmnibar",
    "submit_omnibar",
    "toggleFind",
    "toggle_find",
    "dismissOverlay",
    "dismiss_overlay",
    "toggleTheme",
    "toggle_theme",
    "selectSuggestion",
    "select_suggestion",
    "openShortcut",
    "open_shortcut",
    "openHistoryItem",
    "open_history_item",
    "openBookmarkItem",
    "open_bookmark_item",
    "addBookmark",
    "add_bookmark",
    "findNext",
    "find_next",
    "findPrev",
    "find_prev",
    "promptAllow",
    "prompt_allow",
    "promptDeny",
    "prompt_deny",
    "contextMenuItem",
    "context_menu_item",
    "custom",
};

const ParentRef = union(enum) {
    none,
    root,
    node: u32,
};

fn fnv1a32(bytes: []const u8) u32 {
    var h: u32 = 0x811c9dc5;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x01000193;
    }
    return h;
}

pub const Codegen = struct {
    allocator: std.mem.Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    next_id: u32 = 0x1000,
    next_var: u32 = 0,
    opts: Options,
    theme_name: ?[]const u8 = null,
    used_theme: bool = false,
    has_errors: bool = false,

    pub fn init(allocator: std.mem.Allocator, opts: Options) Codegen {
        const seed: u32 = if (opts.source_path.len > 0)
            ((fnv1a32(opts.source_path) & 0xFFFF) << 16) | 0x0100
        else
            0x1000;
        return .{ .allocator = allocator, .opts = opts, .next_id = seed };
    }

    pub fn generate(self: *Codegen, file: ast.SourceFile) GenerateError![]const u8 {
        try self.buf.ensureTotalCapacity(self.allocator, 8192);

        try self.write("// Generated by zui-gen — DO NOT EDIT.\n");
        try self.write("const types = @import(\"");
        try self.write(self.opts.types_import);
        if (std.mem.endsWith(u8, self.opts.types_import, ".zig")) {
            try self.write("\");\n");
        } else {
            try self.write("\").types;\n");
        }
        if (self.opts.arena_import) |ai| {
            try self.write("const arena_mod = @import(\"");
            try self.write(ai);
            try self.write("\");\n");
        }
        try self.write("\n");

        try self.emitPalette(file.themes);

        for (file.components) |comp| {
            try self.emitComponent(comp);
        }

        if (self.has_errors) {
            return error.SyntaxError;
        }

        return self.buf.toOwnedSlice(self.allocator);
    }

    fn recordError(
        self: *Codegen,
        line: u32,
        col: u32,
        len: u32,
        message: []const u8,
        hint: ?[]const u8,
    ) std.mem.Allocator.Error!void {
        self.has_errors = true;
        if (self.opts.diagnostics) |list| {
            try list.append(self.allocator, .{
                .severity = .err,
                .line = line,
                .col = col,
                .len = len,
                .message = message,
                .hint = hint,
            });
        }
    }

    fn recordClosestHint(
        self: *Codegen,
        needle: []const u8,
        candidates: []const []const u8,
    ) std.mem.Allocator.Error!?[]const u8 {
        const match = diagnostics.closestMatch(needle, candidates, 3) orelse return null;
        return try std.fmt.allocPrint(self.allocator, "did you mean '{s}'?", .{match});
    }

    fn emitPalette(self: *Codegen, themes: []const ast.ThemeDef) std.mem.Allocator.Error!void {
        var slots = ThemeSlots{};
        for (themes) |th| {
            if (self.theme_name == null) self.theme_name = th.name;
            const slot_idx: ?usize = if (std.mem.eql(u8, th.name, "dark") or std.mem.eql(u8, th.name, "Dark"))
                0
            else if (std.mem.eql(u8, th.name, "light") or std.mem.eql(u8, th.name, "Light"))
                1
            else
                null;

            if (slot_idx == null) {
                const msg = try std.fmt.allocPrint(self.allocator, "unknown theme '{s}'; expected 'dark' or 'light'", .{th.name});
                const hint = try self.recordClosestHint(th.name, &KNOWN_THEME_NAMES);
                try self.recordError(th.line, th.col, @intCast(@max(th.name.len, 1)), msg, hint);
            }

            for (th.entries) |entry| {
                if (getThemeField(slots, entry.name) == null) {
                    const msg = try std.fmt.allocPrint(self.allocator, "unknown theme field '{s}'", .{entry.name});
                    const hint = try self.recordClosestHint(entry.name, &KNOWN_THEME_FIELDS);
                    try self.recordError(entry.line, entry.col, @intCast(@max(entry.name.len, 1)), msg, hint);
                    continue;
                }
                const pair: ?[2]u32 = switch (entry.value) {
                    .color => |c| if (slot_idx) |si| blk: {
                        var p = getThemeField(slots, entry.name) orelse [2]u32{ c, c };
                        p[si] = c;
                        break :blk p;
                    } else [2]u32{ c, c },
                    .color_pair => |cp| cp,
                    else => null,
                };
                if (pair) |p| {
                    setThemeField(&slots, entry.name, p);
                }
            }
        }

        if (themes.len == 0 or std.meta.eql(slots, DEFAULT_THEME_SLOTS)) {
            try self.write("pub const PALETTE: [2]types.Theme = types.DEFAULT_PALETTE;\n\n");
            return;
        }

        try self.write("pub const PALETTE: [2]types.Theme = .{\n");
        inline for (.{ 0, 1 }) |idx| {
            try self.write(if (idx == 0) "    // 0: Dark\n    .{\n" else "    // 1: Light\n    .{\n");
            try self.printColorField("bg_sidebar", slots.bg_sidebar[idx]);
            try self.printColorField("bg_surface", slots.bg_surface[idx]);
            try self.printColorField("surface_hover", slots.surface_hover[idx]);
            try self.printColorField("surface_active", slots.surface_active[idx]);
            try self.printColorField("border_subtle", slots.border_subtle[idx]);
            try self.printColorField("accent", slots.accent[idx]);
            try self.printColorField("text_primary", slots.text_primary[idx]);
            try self.printColorField("text_muted", slots.text_muted[idx]);
            try self.printColorField("danger", slots.danger[idx]);
            try self.write("    },\n");
        }
        try self.write("};\n\n");
    }

    fn printColorField(self: *Codegen, name: []const u8, color: u32) std.mem.Allocator.Error!void {
        try self.write("        .");
        try self.write(name);
        try self.write(" = ");
        try self.writeHexColor(color);
        try self.write(",\n");
    }

    fn emitComponent(self: *Codegen, comp: ast.ComponentDef) std.mem.Allocator.Error!void {
        self.next_var = 0;
        self.used_theme = false;

        // Emit header and buffer body separately so we know `used_theme` before emitting `_ = theme;`.
        try self.write("pub fn build");
        try self.write(comp.name);
        if (self.opts.arena_import != null) {
            try self.write("(arena: *arena_mod.Arena, theme_idx: u1");
        } else {
            try self.write("(arena: anytype, theme_idx: u1");
        }
        for (comp.params) |p| {
            try self.write(", ");
            try self.write(p.name);
            try self.write(": ");
            try self.write(mapParamType(p.type_name));
        }
        try self.write(") types.ZuiError!u16 {\n");

        if (comp.body.len == 0) {
            try self.write("    _ = PALETTE[theme_idx];\n");
            try self.write("    _ = arena;\n");
            try self.write("    return types.NO_NODE;\n");
            try self.write("}\n\n");
            return;
        }

        const body_start = self.buf.items.len;
        if (comp.body.len == 1 and comp.body[0] == .node) {
            const root_id = try self.emitNode(comp.body[0].node, .none, &.{}, 1);
            try self.write("    return ");
            try self.writeVarName(root_id);
            try self.write(";\n");
        } else {
            try self.write("    const root = try arena.push(.{ .kind = .col, .id = ");
            try self.writeU32(self.allocId());
            try self.write(", .flags = types.F_FILL_W | types.F_FILL_H }, .{});\n");
            for (comp.body) |stmt| {
                try self.emitStmt(stmt, .root, &.{}, 1);
            }
            try self.write("    return root;\n");
        }

        // Insert `const theme = PALETTE[theme_idx];` (and `_ = theme;` only if unused).
        const prefix = if (self.used_theme)
            "    const theme = PALETTE[theme_idx];\n"
        else
            "    const theme = PALETTE[theme_idx];\n    _ = theme;\n";
        try self.buf.insertSlice(self.allocator, body_start, prefix);

        try self.write("}\n\n");
    }

    fn emitStmt(
        self: *Codegen,
        stmt: ast.Stmt,
        parent: ParentRef,
        loop_indices: []const []const u8,
        indent: usize,
    ) std.mem.Allocator.Error!void {
        switch (stmt) {
            .node => |n| {
                _ = try self.emitNode(n, parent, loop_indices, indent);
            },
            .if_stmt => |if_s| {
                try self.writeIndent(indent);
                try self.write("if (");
                try self.emitExprUnwrapped(if_s.cond);
                try self.write(") {\n");
                for (if_s.then_body) |s| {
                    try self.emitStmt(s, parent, loop_indices, indent + 1);
                }
                if (if_s.else_body.len > 0) {
                    try self.writeIndent(indent);
                    try self.write("} else {\n");
                    for (if_s.else_body) |s| {
                        try self.emitStmt(s, parent, loop_indices, indent + 1);
                    }
                }
                try self.writeIndent(indent);
                try self.write("}\n");
            },
            .for_stmt => |for_s| {
                var idx_buf: [24]u8 = undefined;
                const idx_name: []const u8 = for_s.index_name orelse
                    (std.fmt.bufPrint(&idx_buf, "zui_i_{d}", .{loop_indices.len}) catch "zui_i");
                try self.writeIndent(indent);
                try self.write("for (");
                try self.emitExpr(for_s.iterable);
                try self.write(", 0..) |");
                try self.write(for_s.item_name);
                try self.write(", ");
                try self.write(idx_name);
                try self.write("| {\n");

                var next_indices = try self.allocator.alloc([]const u8, loop_indices.len + 1);
                defer self.allocator.free(next_indices);
                @memcpy(next_indices[0..loop_indices.len], loop_indices);
                next_indices[loop_indices.len] = idx_name;

                for (for_s.body) |s| {
                    try self.emitStmt(s, parent, next_indices, indent + 1);
                }

                try self.writeIndent(indent);
                try self.write("}\n");
            },
        }
    }

    fn emitNode(
        self: *Codegen,
        node: ast.NodeStmt,
        parent: ParentRef,
        loop_indices: []const []const u8,
        indent: usize,
    ) std.mem.Allocator.Error!u32 {
        const var_id = self.next_var;
        self.next_var += 1;
        const base_id = self.allocId();

        // Validate multiple events on a single node.
        if (node.events.len > 1) {
            const ev = node.events[1];
            try self.recordError(
                ev.line,
                ev.col,
                1,
                "multiple event handlers on a single node are not supported; only the first handler is emitted",
                null,
            );
        }

        // First pass: validate properties, collect flags, key expr, and dynamic icon expr.
        var flags: std.ArrayListUnmanaged([]const u8) = .empty;
        defer flags.deinit(self.allocator);
        var has_ellipsis = false;
        var has_clip = node.kind == .scroll;
        var has_interactive = node.events.len > 0;
        var key_expr: ?ast.Expr = null;
        var dyn_icon_expr: ?ast.Expr = null;

        for (node.props) |p| {
            var handled = false;
            if (std.mem.eql(u8, p.name, "w")) {
                handled = true;
                if (isKeywordIdent(p.value, "fill")) {
                    try flags.append(self.allocator, "types.F_FILL_W");
                } else if (isKeywordIdent(p.value, "hug")) {
                    try flags.append(self.allocator, "types.F_HUG_W");
                }
            } else if (std.mem.eql(u8, p.name, "h")) {
                handled = true;
                if (isKeywordIdent(p.value, "fill")) {
                    try flags.append(self.allocator, "types.F_FILL_H");
                } else if (isKeywordIdent(p.value, "hug")) {
                    try flags.append(self.allocator, "types.F_HUG_H");
                }
            } else if (std.mem.eql(u8, p.name, "ellipsis")) {
                handled = true;
                if (isBoolTrue(p.value)) has_ellipsis = true;
            } else if (std.mem.eql(u8, p.name, "clip")) {
                handled = true;
                if (isBoolTrue(p.value)) has_clip = true;
            } else if (std.mem.eql(u8, p.name, "interactive")) {
                handled = true;
                if (isBoolTrue(p.value)) has_interactive = true;
            } else if (std.mem.eql(u8, p.name, "key")) {
                handled = true;
                key_expr = p.value;
            } else if (std.mem.eql(u8, p.name, "layer")) {
                handled = true;
                try self.validateEnumProp(p, &KNOWN_LAYERS, "layer");
            } else if (std.mem.eql(u8, p.name, "align") or std.mem.eql(u8, p.name, "align_cross")) {
                handled = true;
                try self.validateEnumProp(p, &KNOWN_ALIGNS, p.name);
            } else if (std.mem.eql(u8, p.name, "align_main")) {
                handled = true;
                try self.validateEnumProp(p, &KNOWN_ALIGNS, p.name);
            } else if (std.mem.eql(u8, p.name, "weight")) {
                handled = true;
                try self.validateEnumProp(p, &KNOWN_WEIGHTS, "weight");
            } else if (std.mem.eql(u8, p.name, "icon")) {
                handled = true;
                switch (p.value) {
                    .ident => |id| {
                        if (!containsStr(&KNOWN_ICONS, id)) {
                            const msg = try std.fmt.allocPrint(self.allocator, "unknown icon '{s}'", .{id});
                            const hint = try self.recordClosestHint(id, &KNOWN_ICONS);
                            try self.recordError(p.line, p.col, @intCast(@max(id.len, 1)), msg, hint);
                        }
                    },
                    else => dyn_icon_expr = p.value,
                }
            } else if (std.mem.eql(u8, p.name, "slot")) {
                handled = true;
                if (p.value == .int_lit) {
                    const slot_val = p.value.int_lit;
                    if (slot_val < 0 or slot_val >= MAX_TEXT_INPUTS) {
                        const msg = try std.fmt.allocPrint(
                            self.allocator,
                            "input slot {d} out of range (must be 0..{d})",
                            .{ slot_val, MAX_TEXT_INPUTS - 1 },
                        );
                        try self.recordError(p.line, p.col, 1, msg, null);
                    }
                }
            } else if (std.mem.eql(u8, p.name, "gap") or
                std.mem.eql(u8, p.name, "pad") or
                std.mem.eql(u8, p.name, "px") or
                std.mem.eql(u8, p.name, "py") or
                std.mem.eql(u8, p.name, "pad_l") or
                std.mem.eql(u8, p.name, "pad_r") or
                std.mem.eql(u8, p.name, "pad_t") or
                std.mem.eql(u8, p.name, "pad_b") or
                std.mem.eql(u8, p.name, "min_w") or
                std.mem.eql(u8, p.name, "min_h") or
                std.mem.eql(u8, p.name, "max_w") or
                std.mem.eql(u8, p.name, "max_h") or
                std.mem.eql(u8, p.name, "bg") or
                std.mem.eql(u8, p.name, "border") or
                std.mem.eql(u8, p.name, "border_w") or
                std.mem.eql(u8, p.name, "r") or
                std.mem.eql(u8, p.name, "color") or
                std.mem.eql(u8, p.name, "size") or
                std.mem.eql(u8, p.name, "src"))
            {
                handled = true;
            }

            if (!handled) {
                const msg = try std.fmt.allocPrint(self.allocator, "unknown property '{s}'", .{p.name});
                const hint = try self.recordClosestHint(p.name, &KNOWN_PROPS);
                try self.recordError(p.line, p.col, @intCast(@max(p.name.len, 1)), msg, hint);
            }
        }

        if (has_ellipsis) try flags.append(self.allocator, "types.F_ELLIPSIS");
        if (has_clip) try flags.append(self.allocator, "types.F_CLIP");
        if (has_interactive) try flags.append(self.allocator, "types.F_INTERACTIVE");

        // Bind dynamic icon expression once before push/pushChild to avoid 3x evaluation.
        if (dyn_icon_expr) |ie| {
            try self.writeIndent(indent);
            try self.write("const zui_icon_");
            try self.writeU32Dec(var_id);
            try self.write(" = ");
            try self.emitExpr(ie);
            try self.write(";\n");
        }

        // Discard leaf node return directly when unused (no `const n_X = ...; _ = n_X;`).
        const is_discarded_leaf = node.children.len == 0 and parent != .none and node.arg == null;

        try self.writeIndent(indent);
        if (is_discarded_leaf) {
            try self.write("_ = try arena.");
        } else {
            try self.write("const ");
            try self.writeVarName(var_id);
            try self.write(" = try arena.");
        }
        switch (parent) {
            .none => try self.write("push("),
            .root => try self.write("pushChild(root, "),
            .node => |pid| {
                try self.write("pushChild(");
                try self.writeVarName(pid);
                try self.write(", ");
            },
        }

        // LayoutInput
        try self.write(".{ .kind = .");
        try self.write(node.kind.asString());
        try self.write(", .id = ");
        try self.writeWidgetId(base_id, key_expr, loop_indices);

        if (flags.items.len > 0) {
            try self.write(", .flags = ");
            for (flags.items, 0..) |f, i| {
                if (i > 0) try self.write(" | ");
                try self.write(f);
            }
        }

        for (node.props) |p| {
            if (std.mem.eql(u8, p.name, "layer")) {
                if (!isKeywordIdent(p.value, "base")) {
                    try self.write(", .layer = .");
                    try self.emitEnumVal(p.value, "base");
                }
            } else if (std.mem.eql(u8, p.name, "gap")) {
                try self.write(", .gap = ");
                try self.emitFloatExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "pad")) {
                try self.write(", .pad_l = ");
                try self.emitFloatExpr(p.value);
                try self.write(", .pad_r = ");
                try self.emitFloatExpr(p.value);
                try self.write(", .pad_t = ");
                try self.emitFloatExpr(p.value);
                try self.write(", .pad_b = ");
                try self.emitFloatExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "px")) {
                try self.write(", .pad_l = ");
                try self.emitFloatExpr(p.value);
                try self.write(", .pad_r = ");
                try self.emitFloatExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "py")) {
                try self.write(", .pad_t = ");
                try self.emitFloatExpr(p.value);
                try self.write(", .pad_b = ");
                try self.emitFloatExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "pad_l") or
                std.mem.eql(u8, p.name, "pad_r") or
                std.mem.eql(u8, p.name, "pad_t") or
                std.mem.eql(u8, p.name, "pad_b"))
            {
                try self.write(", .");
                try self.write(p.name);
                try self.write(" = ");
                try self.emitFloatExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "w") and !isSizingKeyword(p.value)) {
                try self.write(", .w = ");
                try self.emitFloatExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "h") and !isSizingKeyword(p.value)) {
                try self.write(", .h = ");
                try self.emitFloatExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "min_w") or
                std.mem.eql(u8, p.name, "min_h") or
                std.mem.eql(u8, p.name, "max_w") or
                std.mem.eql(u8, p.name, "max_h"))
            {
                try self.write(", .");
                try self.write(p.name);
                try self.write(" = ");
                try self.emitFloatExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "align") or std.mem.eql(u8, p.name, "align_cross")) {
                if (!isKeywordIdent(p.value, "center")) {
                    try self.write(", .align_cross = .");
                    try self.emitEnumVal(p.value, "center");
                }
            } else if (std.mem.eql(u8, p.name, "align_main")) {
                if (!isKeywordIdent(p.value, "start")) {
                    try self.write(", .align_main = .");
                    try self.emitEnumVal(p.value, "start");
                }
            }
        }
        try self.write(" }, ");

        // VisualStyle
        try self.write(".{");
        var first_vis = true;
        for (node.props) |p| {
            if (std.mem.eql(u8, p.name, "bg")) {
                try self.visSep(&first_vis);
                try self.write(".bg = ");
                try self.emitExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "border")) {
                try self.visSep(&first_vis);
                try self.write(".border_color = ");
                try self.emitExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "border_w")) {
                try self.visSep(&first_vis);
                try self.write(".border_width = ");
                try self.emitFloatExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "r")) {
                try self.visSep(&first_vis);
                try self.write(".radius = ");
                try self.emitFloatExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "color")) {
                try self.visSep(&first_vis);
                try self.write(".text_color = ");
                try self.emitExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "size")) {
                try self.visSep(&first_vis);
                try self.write(".font_size = ");
                try self.emitFloatExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "weight")) {
                if (!isKeywordIdent(p.value, "regular")) {
                    try self.visSep(&first_vis);
                    try self.write(".font_weight = .");
                    try self.emitEnumVal(p.value, "regular");
                }
            } else if (std.mem.eql(u8, p.name, "icon")) {
                try self.visSep(&first_vis);
                switch (p.value) {
                    .ident => |id| {
                        try self.write(".icon_id = .");
                        try self.write(id);
                    },
                    else => {
                        try self.write(".icon_id = if (@typeInfo(@TypeOf(zui_icon_");
                        try self.writeU32Dec(var_id);
                        try self.write(")) == .optional) (zui_icon_");
                        try self.writeU32Dec(var_id);
                        try self.write(" orelse .none) else zui_icon_");
                        try self.writeU32Dec(var_id);
                    },
                }
            } else if (std.mem.eql(u8, p.name, "src")) {
                try self.visSep(&first_vis);
                try self.write(".texture_id = ");
                try self.emitTextureExpr(p.value);
            } else if (std.mem.eql(u8, p.name, "slot")) {
                try self.visSep(&first_vis);
                try self.write(".input_slot = ");
                try self.emitExpr(p.value);
            }
        }

        // Inline Action (zero closures/vtables)
        if (node.events.len > 0) {
            try self.visSep(&first_vis);
            try self.write(".action = ");
            try self.emitAction(node.events[0]);
        }

        if (!first_vis) try self.write(" ");
        try self.write("});\n");

        // Positional text/label argument if present
        if (node.arg) |arg_expr| {
            try self.writeIndent(indent);
            if (node.kind == .text and arg_expr.* == .string) {
                try self.write("arena.setStaticText(");
                try self.writeVarName(var_id);
                try self.write(", ");
                try self.emitEscapedString(arg_expr.string);
                try self.write(");\n");
            } else {
                try self.write("try arena.setText(");
                try self.writeVarName(var_id);
                try self.write(", ");
                try self.emitExpr(arg_expr.*);
                try self.write(");\n");
            }
        }

        for (node.children) |child| {
            try self.emitStmt(child, .{ .node = var_id }, loop_indices, indent);
        }

        return var_id;
    }

    fn validateEnumProp(
        self: *Codegen,
        p: ast.Prop,
        allowed: []const []const u8,
        label: []const u8,
    ) std.mem.Allocator.Error!void {
        const val: ?[]const u8 = switch (p.value) {
            .ident => |id| id,
            .string => |s| s,
            else => null,
        };
        if (val) |v| {
            if (!containsStr(allowed, v)) {
                const msg = try std.fmt.allocPrint(self.allocator, "invalid {s} value '{s}'", .{ label, v });
                const hint = try self.recordClosestHint(v, allowed);
                try self.recordError(p.line, p.col, @intCast(@max(v.len, 1)), msg, hint);
            }
        }
    }

    fn emitAction(self: *Codegen, ev: ast.EventHandler) std.mem.Allocator.Error!void {
        const expr = ev.action;
        switch (expr) {
            .call => |call| {
                const name = extractActionName(call.callee.*);
                const kind = try self.resolveActionKind(name, ev.line, ev.col);
                try self.write("types.Action{ .kind = .");
                try self.write(kind);
                if (call.args.len > 0 and !(call.args[0] == .int_lit and call.args[0].int_lit == 0)) {
                    try self.write(", .payload = ");
                    try self.emitPayloadExpr(call.args[0]);
                }
                try self.write(" }");
            },
            .field => |f| {
                const kind = try self.resolveActionKind(f.name, ev.line, ev.col);
                try self.write("types.Action{ .kind = .");
                try self.write(kind);
                try self.write(" }");
            },
            .ident => |id| {
                const kind = try self.resolveActionKind(id, ev.line, ev.col);
                try self.write("types.Action{ .kind = .");
                try self.write(kind);
                try self.write(" }");
            },
            else => {
                try self.write("types.Action.none");
            },
        }
    }

    fn resolveActionKind(self: *Codegen, name: []const u8, line: u32, col: u32) std.mem.Allocator.Error![]const u8 {
        if (ACTION_MAP.get(name)) |mapped| return mapped;
        const msg = try std.fmt.allocPrint(self.allocator, "unknown action '{s}'", .{name});
        const hint = try self.recordClosestHint(name, &KNOWN_ACTIONS);
        try self.recordError(line, col, @intCast(@max(name.len, 1)), msg, hint);
        return "custom";
    }

    fn emitPayloadExpr(self: *Codegen, expr: ast.Expr) std.mem.Allocator.Error!void {
        switch (expr) {
            .int_lit => |v| try self.writeInt(v),
            else => {
                try self.write("@intCast(");
                try self.emitExpr(expr);
                try self.write(")");
            },
        }
    }

    fn emitExprUnwrapped(self: *Codegen, expr: ast.Expr) std.mem.Allocator.Error!void {
        switch (expr) {
            .binary => |b| {
                try self.emitExpr(b.lhs.*);
                try self.write(binaryOpStr(b.op));
                try self.emitExpr(b.rhs.*);
            },
            else => try self.emitExpr(expr),
        }
    }

    fn emitExpr(self: *Codegen, expr: ast.Expr) std.mem.Allocator.Error!void {
        switch (expr) {
            .ident => |id| {
                if (std.mem.eql(u8, id, "theme")) self.used_theme = true;
                try self.write(id);
            },
            .field => |f| {
                // Normalize any custom theme name (e.g. `zawra.accent`) to `theme.accent`
                if (f.object.* == .ident) {
                    if (std.mem.eql(u8, f.object.ident, "theme")) {
                        self.used_theme = true;
                        try self.write("theme.");
                        try self.write(f.name);
                        return;
                    }
                    if (self.theme_name) |tn| {
                        if (std.mem.eql(u8, f.object.ident, tn)) {
                            self.used_theme = true;
                            try self.write("theme.");
                            try self.write(f.name);
                            return;
                        }
                    }
                }
                try self.emitExpr(f.object.*);
                try self.write(".");
                try self.write(f.name);
            },
            .string => |s| try self.emitEscapedString(s),
            .int_lit => |v| try self.writeInt(v),
            .float_lit => |v| try self.writeFloat(v),
            .color => |c| try self.writeHexColor(c),
            .color_pair => |cp| {
                try self.write("(if (theme_idx == 0) ");
                try self.writeHexColor(cp[0]);
                try self.write(" else ");
                try self.writeHexColor(cp[1]);
                try self.write(")");
            },
            .bool_lit => |b| try self.write(if (b) "true" else "false"),
            .ternary => |t| {
                try self.write("if (");
                try self.emitExprUnwrapped(t.cond.*);
                try self.write(") ");
                try self.emitExpr(t.then_expr.*);
                try self.write(" else ");
                try self.emitExpr(t.else_expr.*);
            },
            .unary => |u| {
                try self.write(switch (u.op) {
                    .not => "!",
                    .neg => "-",
                });
                try self.emitExpr(u.operand.*);
            },
            .binary => |b| {
                try self.write("(");
                try self.emitExpr(b.lhs.*);
                try self.write(binaryOpStr(b.op));
                try self.emitExpr(b.rhs.*);
                try self.write(")");
            },
            .call => |c| {
                try self.emitExpr(c.callee.*);
                try self.write("(");
                for (c.args, 0..) |a, i| {
                    if (i > 0) try self.write(", ");
                    try self.emitExpr(a);
                }
                try self.write(")");
            },
        }
    }

    fn emitEscapedString(self: *Codegen, s: []const u8) std.mem.Allocator.Error!void {
        try self.write("\"");
        for (s) |ch| {
            switch (ch) {
                '"' => try self.write("\\\""),
                '\\' => try self.write("\\\\"),
                '\n' => try self.write("\\n"),
                '\r' => try self.write("\\r"),
                '\t' => try self.write("\\t"),
                else => try self.buf.append(self.allocator, ch),
            }
        }
        try self.write("\"");
    }

    fn emitFloatExpr(self: *Codegen, expr: ast.Expr) std.mem.Allocator.Error!void {
        switch (expr) {
            .int_lit => |v| try self.writeInt(v),
            .float_lit => |v| try self.writeFloat(v),
            else => try self.emitExpr(expr),
        }
    }

    fn emitEnumVal(self: *Codegen, expr: ast.Expr, fallback: []const u8) std.mem.Allocator.Error!void {
        switch (expr) {
            .ident => |id| try self.write(id),
            .string => |s| try self.write(s),
            else => try self.write(fallback),
        }
    }

    fn emitTextureExpr(self: *Codegen, expr: ast.Expr) std.mem.Allocator.Error!void {
        switch (expr) {
            .int_lit => |v| try self.writeInt(v),
            .string => try self.write("0"),
            else => try self.emitExpr(expr),
        }
    }

    fn writeWidgetId(
        self: *Codegen,
        base_id: u32,
        key_expr: ?ast.Expr,
        loop_indices: []const []const u8,
    ) std.mem.Allocator.Error!void {
        if (key_expr) |ke| {
            try self.write("(");
            try self.writeU32(base_id);
            try self.write(" ^ (@as(u32, @intCast(");
            try self.emitExpr(ke);
            try self.write(")) *% 0x9E3779B1))");
            return;
        }
        if (loop_indices.len == 0) {
            try self.writeU32(base_id);
            return;
        }
        for (loop_indices) |_| {
            try self.write("(");
        }
        try self.writeU32(base_id);
        for (loop_indices, 0..) |idx, depth| {
            if (depth > 0) try self.write(" *% 0x85EBCA6B");
            try self.write(" ^ (@as(u32, @intCast(");
            try self.write(idx);
            try self.write(")) *% 0x9E3779B1))");
        }
    }

    fn visSep(self: *Codegen, first: *bool) std.mem.Allocator.Error!void {
        if (first.*) {
            try self.write(" ");
            first.* = false;
        } else {
            try self.write(", ");
        }
    }

    fn allocId(self: *Codegen) u32 {
        const id = self.next_id;
        self.next_id +%= 0x100;
        return id;
    }

    fn writeIndent(self: *Codegen, levels: usize) std.mem.Allocator.Error!void {
        for (0..levels) |_| {
            try self.write("    ");
        }
    }

    fn write(self: *Codegen, s: []const u8) std.mem.Allocator.Error!void {
        try self.buf.appendSlice(self.allocator, s);
    }

    fn writeVarName(self: *Codegen, var_id: u32) std.mem.Allocator.Error!void {
        var tmp: [16]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "n_{d}", .{var_id}) catch unreachable;
        try self.write(s);
    }

    fn writeU32Dec(self: *Codegen, v: u32) std.mem.Allocator.Error!void {
        var tmp: [16]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch unreachable;
        try self.write(s);
    }

    fn writeHexColor(self: *Codegen, c: u32) std.mem.Allocator.Error!void {
        var tmp: [16]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "0x{X:0>8}", .{c}) catch unreachable;
        try self.write(s);
    }

    fn writeU32(self: *Codegen, v: u32) std.mem.Allocator.Error!void {
        var tmp: [16]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "0x{X}", .{v}) catch unreachable;
        try self.write(s);
    }

    fn writeInt(self: *Codegen, v: i64) std.mem.Allocator.Error!void {
        var tmp: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch unreachable;
        try self.write(s);
    }

    fn writeFloat(self: *Codegen, v: f64) std.mem.Allocator.Error!void {
        var tmp: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch unreachable;
        try self.write(s);
    }
};

fn binaryOpStr(op: ast.BinaryOp) []const u8 {
    return switch (op) {
        .or_op => " or ",
        .and_op => " and ",
        .eq => " == ",
        .neq => " != ",
        .lt => " < ",
        .lte => " <= ",
        .gt => " > ",
        .gte => " >= ",
        .add => " + ",
        .sub => " - ",
        .mul => " * ",
        .div => " / ",
    };
}

fn containsStr(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn isKeywordIdent(expr: ast.Expr, kw: []const u8) bool {
    return switch (expr) {
        .ident => |id| std.mem.eql(u8, id, kw),
        .string => |s| std.mem.eql(u8, s, kw),
        else => false,
    };
}

fn isSizingKeyword(expr: ast.Expr) bool {
    return isKeywordIdent(expr, "fill") or isKeywordIdent(expr, "hug");
}

fn isBoolTrue(expr: ast.Expr) bool {
    return switch (expr) {
        .bool_lit => |b| b,
        else => false,
    };
}

fn extractActionName(callee: ast.Expr) []const u8 {
    return switch (callee) {
        .field => |f| f.name,
        .ident => |id| id,
        else => "custom",
    };
}

fn mapParamType(t: []const u8) []const u8 {
    if (std.mem.eql(u8, t, "str") or std.mem.eql(u8, t, "string")) return "[]const u8";
    if (std.mem.eql(u8, t, "u1") or
        std.mem.eql(u8, t, "u8") or
        std.mem.eql(u8, t, "u16") or
        std.mem.eql(u8, t, "u32") or
        std.mem.eql(u8, t, "u64") or
        std.mem.eql(u8, t, "i32") or
        std.mem.eql(u8, t, "f32") or
        std.mem.eql(u8, t, "usize") or
        std.mem.eql(u8, t, "bool"))
    {
        return t;
    }
    return "anytype";
}

fn getThemeField(slots: ThemeSlots, name: []const u8) ?[2]u32 {
    if (std.mem.eql(u8, name, "bg_sidebar")) return slots.bg_sidebar;
    if (std.mem.eql(u8, name, "bg_surface")) return slots.bg_surface;
    if (std.mem.eql(u8, name, "surface_hover")) return slots.surface_hover;
    if (std.mem.eql(u8, name, "surface_active")) return slots.surface_active;
    if (std.mem.eql(u8, name, "border_subtle")) return slots.border_subtle;
    if (std.mem.eql(u8, name, "accent")) return slots.accent;
    if (std.mem.eql(u8, name, "text_primary")) return slots.text_primary;
    if (std.mem.eql(u8, name, "text_muted")) return slots.text_muted;
    if (std.mem.eql(u8, name, "danger")) return slots.danger;
    return null;
}

fn setThemeField(slots: *ThemeSlots, name: []const u8, val: [2]u32) void {
    if (std.mem.eql(u8, name, "bg_sidebar")) slots.bg_sidebar = val;
    if (std.mem.eql(u8, name, "bg_surface")) slots.bg_surface = val;
    if (std.mem.eql(u8, name, "surface_hover")) slots.surface_hover = val;
    if (std.mem.eql(u8, name, "surface_active")) slots.surface_active = val;
    if (std.mem.eql(u8, name, "border_subtle")) slots.border_subtle = val;
    if (std.mem.eql(u8, name, "accent")) slots.accent = val;
    if (std.mem.eql(u8, name, "text_primary")) slots.text_primary = val;
    if (std.mem.eql(u8, name, "text_muted")) slots.text_muted = val;
    if (std.mem.eql(u8, name, "danger")) slots.danger = val;
}
