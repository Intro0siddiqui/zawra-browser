//! Shared GPU vertex format for Zawra's `shaders/ui_sdf.{vert,frag}` pipeline.
//! Extracted from legacy `ui/font.zig` so `ui/renderer.zig` and `ui/zui_bridge.zig`
//! have zero dependency on the legacy 4 MB bitmap atlas.

pub const MAX_VERTICES: usize = 16384;

pub const UIVertex = extern struct {
    position: [2]f32, // screen coordinates in pixels (x, y)
    tex_coord: [2]f32, // (u, v) coordinates in texture atlas
    local_pos: [2]f32, // local coordinates relative to quad center: [-half_w, -half_h]..[half_w, half_h]
    half_size: [2]f32, // half-width and half-height (w/2, h/2)
    color: [4]f32, // fill RGBA color
    border_color: [4]f32, // border RGBA color
    params: [4]f32, // x: corner_radius, y: border_width, z: mode (0=SDF, 1=glyph, 2=textured, 3=halo/glow, 4=glass), w: extra (glow_spread)
};
