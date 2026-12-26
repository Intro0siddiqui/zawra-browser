//! ZUI (Zawra UI) library entry point consumed by `ui/build.zig`.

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
};

pub const render = struct {
    pub const utf8 = @import("render/utf8.zig");
    pub const font_atlas = @import("render/font_atlas.zig");
    pub const batcher = @import("render/batcher.zig");
    pub const ttf_rasterizer = @import("render/ttf_rasterizer.zig");
};

pub const shell = @import("experimental_ui/zawra_shell_gen.zig");
pub const pages = @import("experimental_ui/pages_gen.zig");
pub const modals = @import("experimental_ui/modals_gen.zig");
