const std = @import("std");
const font = @import("../font.zig");
const state_mod = @import("../state.zig");

pub const Rect = state_mod.Rect;
pub const Color = state_mod.Color;
pub const RGBA = [4]f32;

pub const transparent: RGBA = .{ 0.0, 0.0, 0.0, 0.0 };
pub const white: RGBA = .{ 1.0, 1.0, 1.0, 1.0 };

pub inline fn withAlpha(color: RGBA, alpha: f32) RGBA {
    return .{ color[0], color[1], color[2], alpha };
}

pub inline fn clampText(text: []const u8, comptime max_len: usize) []const u8 {
    return if (text.len > max_len) text[0..max_len] else text;
}

pub const CardStyle = struct {
    radius: f32 = 10.0,
    fill: RGBA = Color.sidebar_bg,
    border_width: f32 = 1.0,
    border: RGBA = Color.border_subtle,
    shadow_offset_y: f32 = 4.0,
    shadow_spread: f32 = 10.0,
    shadow_opacity: f32 = 0.35,
};

pub const ButtonStyle = struct {
    radius: f32 = 6.0,
    bg: RGBA = Color.pill_bg,
    hover_bg: RGBA = Color.hover_bg,
    border_width: f32 = 1.0,
    border: RGBA = Color.border_subtle,
    hover_border: RGBA = Color.accent_amber,
    text_color: RGBA = Color.text_muted,
    hover_text_color: RGBA = Color.text_white,
    text_scale: f32 = 0.8,
    text_offset: [2]f32 = .{ 8.0, 4.0 },
    centered: bool = false,
};

pub const PillStyle = struct {
    radius: f32 = 6.0,
    bg: RGBA = Color.pill_bg,
    border_width: f32 = 1.0,
    border: RGBA = Color.border_subtle,
    text_color: RGBA = Color.text_white,
    text_scale: f32 = 0.8,
    text_offset: [2]f32 = .{ 12.0, 7.0 },
    centered: bool = false,
    halo_color: ?RGBA = null,
    halo_spread: f32 = 6.0,
};

pub const ToggleRowConfig = struct {
    title: []const u8,
    subtitle: []const u8,
    toggle_rect: Rect,
    toggle_label: []const u8,
    active: bool,
    hovered: bool,
    enabled: bool = true,
    active_border: RGBA = Color.accent_amber,
    inactive_border: RGBA = Color.border_subtle,
    active_text: RGBA = Color.text_gold,
    inactive_text: RGBA = Color.text_muted,
    toggle_text_offset: [2]f32 = .{ 24.0, 9.0 },
};

/// Draws a drop-shadowed frosted glass card with rounded corners.
pub fn drawRoundedCard(r: anytype, rect: Rect, style: CardStyle) void {
    r.drawDropShadow(rect, style.radius, style.shadow_offset_y, style.shadow_spread, style.shadow_opacity);
    r.drawGlassCard(rect, style.radius, style.fill, style.border_width, style.border);
}

/// Draws a standard interactive list-item card with hover fill and amber highlight border.
pub fn drawInteractiveRowCard(r: anytype, rect: Rect, hovered: bool) void {
    drawRoundedCard(r, rect, .{
        .radius = 8.0,
        .fill = if (hovered) Color.hover_bg else Color.pill_bg,
        .border_width = 1.0,
        .border = if (hovered) Color.accent_amber else Color.border_subtle,
        .shadow_offset_y = 3.0,
        .shadow_spread = 8.0,
        .shadow_opacity = 0.35,
    });
}

/// Draws a standard empty-state glass card with headline and muted explanatory subtext.
pub fn drawEmptyStateCard(r: anytype, rect: Rect, headline: []const u8, subtext: []const u8) void {
    drawRoundedCard(r, rect, .{});
    r.drawText(headline, rect.x + 20.0, rect.y + 22.0, Color.text_white, 0.95);
    r.drawText(subtext, rect.x + 20.0, rect.y + 46.0, Color.text_muted, 0.8);
}

/// Draws text centered horizontally inside `rect` (and vertically if `y_override` is null).
pub fn drawCenteredLabel(
    r: anytype,
    rect: Rect,
    text: []const u8,
    y_override: ?f32,
    color: RGBA,
    scale: f32,
) void {
    const tw = font.getTextWidth(text, scale);
    const tx = rect.x + (rect.w - tw) * 0.5;
    const ty = y_override orelse (rect.y + (rect.h - 16.0 * scale) * 0.5);
    r.drawText(text, tx, ty, color, scale);
}

/// Draws a rounded button with hover state and label positioned by offset or centered.
pub fn drawButton(r: anytype, rect: Rect, label: []const u8, hovered: bool, style: ButtonStyle) void {
    const bg = if (hovered) style.hover_bg else style.bg;
    const border = if (hovered) style.hover_border else style.border;
    const text_col = if (hovered) style.hover_text_color else style.text_color;
    r.drawRoundedRect(rect, style.radius, bg, style.border_width, border);
    if (style.centered) {
        drawCenteredLabel(r, rect, label, null, text_col, style.text_scale);
    } else {
        r.drawText(label, rect.x + style.text_offset[0], rect.y + style.text_offset[1], text_col, style.text_scale);
    }
}

/// Draws a rounded button with hover state and an explicit layout-provided text position.
pub fn drawButtonAt(
    r: anytype,
    rect: Rect,
    label: []const u8,
    text_pos: [2]f32,
    hovered: bool,
    style: ButtonStyle,
) void {
    const bg = if (hovered) style.hover_bg else style.bg;
    const border = if (hovered) style.hover_border else style.border;
    const text_col = if (hovered) style.hover_text_color else style.text_color;
    r.drawRoundedRect(rect, style.radius, bg, style.border_width, border);
    r.drawText(label, text_pos[0], text_pos[1], text_col, style.text_scale);
}

/// Draws a rounded pill/badge with optional active halo glow and label.
pub fn drawPill(r: anytype, rect: Rect, label: []const u8, style: PillStyle) void {
    if (style.halo_color) |halo| {
        r.drawHalo(rect, style.radius, halo, style.halo_spread);
    }
    r.drawRoundedRect(rect, style.radius, style.bg, style.border_width, style.border);
    if (style.centered) {
        drawCenteredLabel(r, rect, label, null, style.text_color, style.text_scale);
    } else {
        r.drawText(label, rect.x + style.text_offset[0], rect.y + style.text_offset[1], style.text_color, style.text_scale);
    }
}

/// Draws a selectable search-engine pill with active amber glow when selected.
pub fn drawEnginePill(r: anytype, rect: Rect, label: []const u8, text_offset_x: f32, selected: bool) void {
    drawPill(r, rect, label, .{
        .radius = 14.0,
        .bg = if (selected) .{ 0.90, 0.60, 0.22, 0.16 } else .{ 1.0, 1.0, 1.0, 0.04 },
        .border_width = if (selected) 1.5 else 1.0,
        .border = if (selected) Color.accent_amber else Color.border_subtle,
        .text_color = if (selected) Color.text_white else Color.text_muted,
        .text_scale = 0.8,
        .text_offset = .{ text_offset_x, 7.0 },
        .halo_color = if (selected) Color.accent_amber else null,
    });
}

/// Draws a settings section card containing a title, subtitle, and right-aligned toggle button.
pub fn drawToggleRow(r: anytype, card_rect: Rect, cfg: ToggleRowConfig) void {
    drawRoundedCard(r, card_rect, .{});
    r.drawText(cfg.title, card_rect.x + 20.0, card_rect.y + 18.0, Color.text_gold, 1.0);
    r.drawText(cfg.subtitle, card_rect.x + 20.0, card_rect.y + 44.0, Color.text_muted, 0.80);

    const border = if (!cfg.enabled)
        Color.border_subtle
    else if (cfg.active or cfg.hovered)
        cfg.active_border
    else
        cfg.inactive_border;
    const bg = if (cfg.hovered and cfg.enabled) Color.hover_bg else Color.pill_bg;
    const text_col = if (!cfg.enabled)
        Color.text_muted
    else if (cfg.active)
        cfg.active_text
    else
        cfg.inactive_text;

    r.drawRoundedRect(cfg.toggle_rect, 6.0, bg, 1.2, border);
    r.drawText(
        cfg.toggle_label,
        cfg.toggle_rect.x + cfg.toggle_text_offset[0],
        cfg.toggle_rect.y + cfg.toggle_text_offset[1],
        text_col,
        0.82,
    );
}

/// Draws a recessed search/filter input bar with focus halo, icon, text/placeholder, and caret.
pub fn drawSearchInput(
    r: anytype,
    rect: Rect,
    icon_rect: Rect,
    text_pos: [2]f32,
    text: []const u8,
    placeholder: []const u8,
    focused: bool,
) void {
    if (focused) {
        r.drawHalo(rect, 8.0, Color.accent_amber, 6.0);
        r.drawRoundedRect(rect, 8.0, .{ 0.04, 0.06, 0.10, 0.96 }, 1.5, Color.accent_amber);
    } else {
        r.drawDropShadow(rect, 8.0, 4.0, 10.0, 0.45);
        r.drawRoundedRect(rect, 8.0, .{ 0.04, 0.06, 0.10, 0.94 }, 1.0, .{ 1.0, 1.0, 1.0, 0.10 });
    }
    r.drawSearchIcon(icon_rect);

    const tx = text_pos[0];
    const ty = text_pos[1];
    if (text.len > 0) {
        r.drawText(text, tx, ty, Color.text_white, 0.85);
        if (focused) {
            const tw = font.getTextWidth(text, 0.85);
            r.drawText("|", tx + tw + 2.0, ty, Color.accent_amber, 0.85);
        }
    } else if (focused) {
        r.drawText("|", tx, ty, Color.accent_amber, 0.85);
        r.drawText(placeholder, tx + 8.0, ty, Color.text_muted, 0.85);
    } else {
        r.drawText(placeholder, tx, ty, Color.text_muted, 0.85);
    }
}

/// Draws a horizontal progress bar track and filled indicator.
pub fn drawProgressBar(r: anytype, rect: Rect, progress: f64, fill_color: RGBA) void {
    const radius = rect.h * 0.5;
    r.drawRoundedRect(rect, radius, Color.bg_dark, 1.0, Color.border_subtle);
    const clamped: f32 = @floatCast(@max(0.0, @min(1.0, progress)));
    if (clamped > 0.0) {
        r.drawRoundedRect(
            Rect{ .x = rect.x, .y = rect.y, .w = @max(rect.h, rect.w * clamped), .h = rect.h },
            radius,
            fill_color,
            0.0,
            transparent,
        );
    }
}

/// Draws pixel-measured text truncated with "..." when wider than `max_width`.
pub fn drawEllipsizedText(
    r: anytype,
    text: []const u8,
    x: f32,
    y: f32,
    max_width: f32,
    color: RGBA,
    scale: f32,
) void {
    if (font.getTextWidth(text, scale) <= max_width) {
        r.drawText(text, x, y, color, scale);
        return;
    }
    const ellipsis_w = font.getTextWidth("...", scale);
    var end_idx: usize = text.len;
    while (end_idx > 0 and font.getTextWidth(text[0..end_idx], scale) + ellipsis_w > max_width) : (end_idx -= 1) {}
    var trunc_buf: [256]u8 = undefined;
    const fit_len = @min(end_idx, 250);
    @memcpy(trunc_buf[0..fit_len], text[0..fit_len]);
    @memcpy(trunc_buf[fit_len .. fit_len + 3], "...");
    r.drawText(trunc_buf[0 .. fit_len + 3], x, y, color, scale);
}

/// Draws single-line editable input text scrolled from the right edge with an optional caret.
pub fn drawScrollableInputText(
    r: anytype,
    text: []const u8,
    x: f32,
    y: f32,
    max_width: f32,
    caret_padding: f32,
    caret_gap: f32,
    focused: bool,
    color: RGBA,
    scale: f32,
) void {
    var start_idx: usize = 0;
    while (start_idx < text.len and font.getTextWidth(text[start_idx..], scale) > max_width - caret_padding) : (start_idx += 1) {}
    const visible_text = text[start_idx..];
    r.drawText(visible_text, x, y, color, scale);
    if (focused) {
        const tw = font.getTextWidth(visible_text, scale);
        r.drawText("|", x + tw + caret_gap, y, Color.accent_amber, scale);
    }
}
