//! Shared ZUI (Zawra UI) architecture contract.
//! Zero-heap-allocation, SoA-friendly data types shared across:
//! - Track A: `compiler/` (`zui-gen` AOT `.zui` -> `.zig` compiler)
//! - Track B: `runtime/`  (SoA flat arena, two-sweep O(N) layout, hit-testing, input)
//! - Track C: `render/`   (R8_Unorm FontAtlas, UTF-8/ellipsis, SDF quad/clip batcher, lerp)

const std = @import("std");

// ---------------------------------------------------------------------------
// Fixed Capacities (Zero per-frame heap allocations)
// ---------------------------------------------------------------------------

pub const MAX_NODES: usize = 1024;
pub const MAX_QUADS: usize = 4096;
pub const TEXT_SCRATCH_CAP: usize = 16 * 1024;
pub const MAX_SCROLL_SLOTS: usize = 16;
pub const MAX_ANIM_SLOTS: usize = 64;
pub const MAX_TEXT_INPUTS: usize = 16;
pub const TEXT_INPUT_BUF_CAP: usize = 2048;
pub const ATLAS_WIDTH: u32 = 1024;
pub const ATLAS_HEIGHT: u32 = 1024;
pub const MAX_GLYPH_ENTRIES: usize = 2048;

/// Sentinel index for "no node" / "no parent" / "no sibling".
pub const NO_NODE: u16 = std.math.maxInt(u16);

// ---------------------------------------------------------------------------
// Geometry & Color
// ---------------------------------------------------------------------------

pub const Rect = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub inline fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px < (self.x + self.w) and
            py >= self.y and py < (self.y + self.h);
    }

    pub inline fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        if (x1 <= x0 or y1 <= y0) return .{ .x = x0, .y = y0, .w = 0, .h = 0 };
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }
};

/// Packed RGBA8 color (0xRRGGBBAA).
pub const Color = u32;

pub inline fn colorR(c: Color) f32 {
    return @as(f32, @floatFromInt((c >> 24) & 0xFF)) / 255.0;
}
pub inline fn colorG(c: Color) f32 {
    return @as(f32, @floatFromInt((c >> 16) & 0xFF)) / 255.0;
}
pub inline fn colorB(c: Color) f32 {
    return @as(f32, @floatFromInt((c >> 8) & 0xFF)) / 255.0;
}
pub inline fn colorA(c: Color) f32 {
    return @as(f32, @floatFromInt(c & 0xFF)) / 255.0;
}

// ---------------------------------------------------------------------------
// Node Kind, Layer, Flags, Sizing
// ---------------------------------------------------------------------------

pub const Layer = enum(u2) {
    base = 0,
    overlay = 1,
    modal = 2,
};

pub const NodeKind = enum(u4) {
    none = 0,
    row = 1,
    col = 2,
    stack = 3,
    scroll = 4,
    spacer = 5,
    rect = 6,
    text = 7,
    icon = 8,
    image = 9,
    input = 10,
};

pub const Align = enum(u2) {
    start = 0,
    center = 1,
    end = 2,
    stretch = 3,
};

pub const FontWeight = enum(u2) {
    regular = 0,
    medium = 1,
    semibold = 2,
    bold = 3,
};

pub const F_FILL_W: u16 = 1 << 0;
pub const F_FILL_H: u16 = 1 << 1;
pub const F_HUG_W: u16 = 1 << 2;
pub const F_HUG_H: u16 = 1 << 3;
pub const F_ELLIPSIS: u16 = 1 << 4;
pub const F_CLIP: u16 = 1 << 5;
pub const F_INTERACTIVE: u16 = 1 << 6;
pub const F_HIDDEN: u16 = 1 << 7;
pub const F_DISABLED: u16 = 1 << 8;

// ---------------------------------------------------------------------------
// Focus & Actions
// ---------------------------------------------------------------------------

pub const FocusTarget = union(enum) {
    web_view,
    input: u32,
};

/// Typed flat action union stored inline per node (zero closures/vtables).
pub const ActionKind = enum(u8) {
    none = 0,
    select_tab,
    close_tab,
    new_tab,
    nav_back,
    nav_forward,
    nav_reload,
    nav_home,
    toggle_sidebar,
    open_history,
    open_bookmarks,
    open_downloads,
    open_settings,
    focus_omnibar,
    submit_omnibar,
    toggle_find,
    dismiss_overlay,
    toggle_theme,
    select_suggestion,
    open_shortcut,
    open_history_item,
    open_bookmark_item,
    add_bookmark,
    find_next,
    find_prev,
    prompt_allow,
    prompt_deny,
    context_menu_item,
    custom,
};

pub const Action = extern struct {
    kind: ActionKind = .none,
    _pad: [3]u8 = .{ 0, 0, 0 },
    payload: u32 = 0,

    pub const none: Action = .{ .kind = .none, .payload = 0 };
};

// ---------------------------------------------------------------------------
// Built-in Monochrome Icon IDs (vector/SDF rendered)
// ---------------------------------------------------------------------------

pub const IconId = enum(u16) {
    none = 0,
    back,
    forward,
    reload,
    close,
    plus,
    search,
    sidebar_toggle,
    history,
    bookmarks,
    downloads,
    settings,
    sun,
    moon,
    chevron_down,
    chevron_right,
    lock,
    globe,
};

// ---------------------------------------------------------------------------
// SoA Node Components (Hot layout data separated from cold visual data)
// ---------------------------------------------------------------------------

/// Hot layout input written by generated `.zig` code and read during sweep 1 & 2.
pub const LayoutInput = struct {
    kind: NodeKind = .none,
    layer: Layer = .base,
    align_main: Align = .start,
    align_cross: Align = .center,
    flags: u16 = 0,
    parent: u16 = NO_NODE,
    first_child: u16 = NO_NODE,
    last_child: u16 = NO_NODE,
    next_sibling: u16 = NO_NODE,
    id: u32 = 0,

    w: f32 = 0,
    h: f32 = 0,
    min_w: f32 = 0,
    min_h: f32 = 0,
    max_w: f32 = 0,
    max_h: f32 = 0,
    pad_l: f32 = 0,
    pad_r: f32 = 0,
    pad_t: f32 = 0,
    pad_b: f32 = 0,
    gap: f32 = 0,
};

/// Cold visual style data read only during quad emission.
pub const VisualStyle = struct {
    bg: Color = 0,
    border_color: Color = 0,
    border_width: f32 = 0,
    radius: f32 = 0,
    text_color: Color = 0xECEEF2FF,
    font_size: f32 = 13.0,
    font_weight: FontWeight = .regular,
    icon_id: IconId = .none,
    texture_id: u32 = 0,
    uv: Rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
    action: Action = Action.none,
    text_offset: u32 = 0,
    text_len: u32 = 0,
    static_text: []const u8 = "",
    /// For `.scroll` nodes, stores total content height/width computed by layout.
    content_size: f32 = 0,
    /// Reference index into persistent `TextInputState` array for `.input` nodes.
    input_slot: u8 = 0,
};

// ---------------------------------------------------------------------------
// Persistent UI State Slots
// ---------------------------------------------------------------------------

pub const ScrollSlot = struct {
    id: u32 = 0,
    offset_y: f32 = 0,
    max_y: f32 = 0,
    used: bool = false,
};

pub const AnimSlot = struct {
    id: u32 = 0,
    current: f32 = 0,
    target: f32 = 0,
    speed: f32 = 12.0, // ~120ms exponential settle
    used: bool = false,
};

pub const TextInputState = struct {
    id: u32 = 0,
    buf: [TEXT_INPUT_BUF_CAP]u8 = undefined,
    len: usize = 0,
    cursor: usize = 0,
    sel_anchor: usize = 0,
    used: bool = false,

    pub fn slice(self: *const TextInputState) []const u8 {
        return self.buf[0..self.len];
    }
};

// ---------------------------------------------------------------------------
// Text Measurement Callback (Connects Track B layout <-> Track C FontAtlas)
// ---------------------------------------------------------------------------

pub const TextMeasureFn = *const fn (
    ctx: ?*anyopaque,
    text: []const u8,
    font_size: f32,
    weight: FontWeight,
) f32;

// ---------------------------------------------------------------------------
// Font Atlas & SDF Render Contract (Matches z-graphics `ui_sdf` + R8_Unorm)
// ---------------------------------------------------------------------------

pub const GlyphKey = packed struct(u64) {
    codepoint: u21,
    px_size: u16,
    weight: FontWeight,
    _pad: u25 = 0,
};

pub const GlyphEntry = struct {
    key: GlyphKey = .{ .codepoint = 0, .px_size = 0, .weight = .regular },
    occupied: bool = false,
    /// Normalized UVs inside the 1024x1024 R8_Unorm atlas.
    u0: f32 = 0,
    v0: f32 = 0,
    u1: f32 = 0,
    v1: f32 = 0,
    /// Bearing offsets & advance in logical pixels.
    bearing_x: f32 = 0,
    bearing_y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
    advance: f32 = 0,
};

pub const QuadKind = enum(u32) {
    rect_sdf = 0,
    glyph_r8 = 1,
    image_rgba = 2,
    icon_sdf = 3,
};

/// GPU-ready instance quad matching `z-graphics` `ui_sdf` shader layout.
pub const SdfQuad = extern struct {
    rect: Rect,
    clip: Rect,
    uv: Rect,
    color: Color,
    border_color: Color,
    radius: f32,
    border_width: f32,
    kind: u32,
    texture_id: u32,
};

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------

pub const ZuiError = error{
    ArenaFull,
    TextScratchFull,
    QuadBufferFull,
    AtlasFull,
    InvalidUtf8,
    SlotTableFull,
    SyntaxError,
};

// ---------------------------------------------------------------------------
// Theme Palette Table (2-slot instant dark/light switching)
// ---------------------------------------------------------------------------

pub const Theme = struct {
    bg_sidebar: Color,
    bg_surface: Color,
    surface_hover: Color,
    surface_active: Color,
    border_subtle: Color,
    accent: Color,
    text_primary: Color,
    text_muted: Color,
    danger: Color,
};

pub const DEFAULT_PALETTE = [2]Theme{
    // 0: Dark (calm neutral slate, restrained amber accent)
    .{
        .bg_sidebar = 0x14161BFF,
        .bg_surface = 0x1B1E25FF,
        .surface_hover = 0x242832FF,
        .surface_active = 0x2E3340FF,
        .border_subtle = 0xFFFFFF14,
        .accent = 0xE5A04AFF,
        .text_primary = 0xECEEF2FF,
        .text_muted = 0x9096A2FF,
        .danger = 0xE06C75FF,
    },
    // 1: Light
    .{
        .bg_sidebar = 0xF3F4F6FF,
        .bg_surface = 0xFFFFFFFF,
        .surface_hover = 0xE7E9EEFF,
        .surface_active = 0xDCE0E8FF,
        .border_subtle = 0x00000014,
        .accent = 0xC67A1BFF,
        .text_primary = 0x181A1FFF,
        .text_muted = 0x5C6270FF,
        .danger = 0xC0392BFF,
    },
};
