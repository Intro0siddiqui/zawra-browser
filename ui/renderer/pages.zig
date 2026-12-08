const std = @import("std");
const font = @import("../font.zig");
const state_mod = @import("../state.zig");
const wpe = @import("../wpe.zig");
const widgets = @import("widgets.zig");

const Rect = state_mod.Rect;
const Color = state_mod.Color;

/// Dispatches rendering of the active `zawra://` internal page to its page renderer.
pub fn renderInternalPage(r: anytype, state: *const state_mod.ShellState, active_url: []const u8) void {
    if (state_mod.isHistoryPage(active_url)) {
        renderHistoryPage(r, state);
    } else if (state_mod.isBookmarksPage(active_url)) {
        renderBookmarksPage(r, state);
    } else if (state_mod.isDownloadsPage(active_url)) {
        renderDownloadsPage(r, state);
    } else if (state_mod.isSettingsPage(active_url)) {
        renderSettingsPage(r, state);
    } else {
        renderStartPage(r, state);
    }
}

/// Renders `zawra://history`.
pub fn renderHistoryPage(r: anytype, state: *const state_mod.ShellState) void {
    const vp = state.layout.viewport_rect;
    r.drawTexturedQuad(vp, font.AtlasUV.circuit_bg, widgets.white, 0.0);

    // Title and Clock Emblem
    const title_x = state.layout.history_page_title_pos[0];
    const title_y = state.layout.history_page_title_pos[1];
    r.drawClockIcon(Rect{ .x = title_x, .y = title_y - 4.0, .w = 26.0, .h = 26.0 });
    r.drawText("Browsing History", title_x + 36.0, title_y, Color.text_gold, 1.6);

    // Subtitle
    const sub_x = state.layout.history_page_subtitle_pos[0];
    const sub_y = state.layout.history_page_subtitle_pos[1];
    r.drawText("Encrypted timeline stored locally in BrowserDB", sub_x + 36.0, sub_y, Color.text_muted, 0.85);

    // Search/Filter Bar
    const hsearch = state.layout.history_page_search_rect;
    widgets.drawSearchInput(
        r,
        hsearch,
        state.layout.history_page_search_icon_rect,
        state.layout.history_page_search_text_pos,
        state.history_search_input.getText(),
        state.history_search_input.placeholder,
        state.focus == .history_search,
    );

    // Clear 1h & Clear All History Buttons
    widgets.drawButtonAt(
        r,
        state.layout.history_page_clear_1h_btn_rect,
        "Clear 1h",
        state.layout.history_page_clear_1h_text_pos,
        false,
        .{},
    );
    widgets.drawButtonAt(
        r,
        state.layout.history_page_clear_btn_rect,
        "Clear All",
        state.layout.history_page_clear_text_pos,
        state.history_clear_hovered,
        .{ .hover_bg = Color.tab_close_hover_bg },
    );

    // History entries
    if (state.history_items.items.len == 0) {
        const empty_rect = Rect{ .x = title_x, .y = 176.0, .w = hsearch.w + 114.0, .h = 80.0 };
        widgets.drawEmptyStateCard(
            r,
            empty_rect,
            "No browsing history recorded yet.",
            "Pages you visit will automatically be recorded into BrowserDB.",
        );
        return;
    }

    for (state.history_items.items, 0..) |item, i| {
        if (i >= state.layout.history_page_item_count) break;
        const irect = state.layout.history_page_item_rects[i];
        const hovered = item.hovered;

        widgets.drawInteractiveRowCard(r, irect, hovered);
        r.drawClockIcon(Rect{ .x = irect.x + 14.0, .y = irect.y + 17.0, .w = 16.0, .h = 16.0 });

        r.drawText(
            widgets.clampText(item.title, 55),
            irect.x + 40.0,
            irect.y + 8.0,
            if (hovered) Color.text_gold else Color.text_white,
            0.9,
        );
        r.drawText(widgets.clampText(item.url, 70), irect.x + 40.0, irect.y + 28.0, Color.accent_amber, 0.75);
        var time_buf: [24]u8 = undefined;
        const time_label = formatRelativeTime(&time_buf, item.visit_time);
        r.drawText(time_label, irect.x + irect.w - 92.0, irect.y + 18.0, Color.text_muted, 0.75);

        widgets.drawButton(r, state.layout.history_page_item_delete_rects[i], "x", false, .{ .radius = 4.0 });
    }
}

fn formatRelativeTime(buf: *[24]u8, visit_time: u64) []const u8 {
    if (visit_time == 0) return "Recent";
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (std.posix.system.clock_gettime(.REALTIME, &ts) != 0) return "Recent";
    const now: u64 = @intCast(@max(@as(i64, 0), ts.sec));
    const diff: u64 = if (now > visit_time) now - visit_time else 0;
    if (diff < 60) return "just now";
    if (diff < 3600) return std.fmt.bufPrint(buf, "{d}m ago", .{diff / 60}) catch "Recent";
    if (diff < 86400) return std.fmt.bufPrint(buf, "{d}h ago", .{diff / 3600}) catch "Recent";
    return std.fmt.bufPrint(buf, "{d}d ago", .{diff / 86400}) catch "Recent";
}

/// Renders `zawra://bookmarks`.
pub fn renderBookmarksPage(r: anytype, state: *const state_mod.ShellState) void {
    const vp = state.layout.viewport_rect;
    r.drawTexturedQuad(vp, font.AtlasUV.circuit_bg, widgets.white, 0.0);

    const title_x = state.layout.bookmarks_page_title_pos[0];
    const title_y = state.layout.bookmarks_page_title_pos[1];
    r.drawStarIcon(Rect{ .x = title_x, .y = title_y - 2.0, .w = 26.0, .h = 26.0 }, true, Color.accent_amber);
    r.drawText("Bookmarks", title_x + 36.0, title_y, Color.text_gold, 1.6);

    const sub_x = state.layout.bookmarks_page_subtitle_pos[0];
    const sub_y = state.layout.bookmarks_page_subtitle_pos[1];
    r.drawText("Saved pages persisted locally in BrowserDB (Ctrl+D to toggle)", sub_x + 36.0, sub_y, Color.text_muted, 0.85);

    // Search/Filter Bar
    const bsearch = state.layout.bookmarks_page_search_rect;
    widgets.drawSearchInput(
        r,
        bsearch,
        state.layout.bookmarks_page_search_icon_rect,
        state.layout.bookmarks_page_search_text_pos,
        state.bookmarks_search_input.getText(),
        state.bookmarks_search_input.placeholder,
        state.focus == .bookmarks_search,
    );

    if (state.layout.bookmarks_page_item_count == 0) {
        const empty_rect = Rect{ .x = title_x, .y = 176.0, .w = bsearch.w, .h = 80.0 };
        if (state.bookmarks.items.len == 0) {
            widgets.drawEmptyStateCard(
                r,
                empty_rect,
                "No bookmarks saved yet.",
                "Press Ctrl+D or click the star in the omnibar to bookmark any page.",
            );
        } else {
            widgets.drawEmptyStateCard(
                r,
                empty_rect,
                "No bookmarks match your filter.",
                "Clear or adjust your search query to view all saved bookmarks.",
            );
        }
        return;
    }

    for (0..state.layout.bookmarks_page_item_count) |slot| {
        const idx = state.layout.bookmarks_page_item_indices[slot];
        if (idx >= state.bookmarks.items.len) continue;
        const item = state.bookmarks.items[idx];
        const irect = state.layout.bookmarks_page_item_rects[slot];
        const hovered = item.hovered;

        widgets.drawInteractiveRowCard(r, irect, hovered);
        r.drawStarIcon(Rect{ .x = irect.x + 12.0, .y = irect.y + 16.0, .w = 20.0, .h = 20.0 }, true, Color.accent_amber);

        r.drawText(
            widgets.clampText(item.title, 55),
            irect.x + 42.0,
            irect.y + 8.0,
            if (hovered) Color.text_gold else Color.text_white,
            0.9,
        );
        r.drawText(widgets.clampText(item.url, 70), irect.x + 42.0, irect.y + 28.0, Color.accent_amber, 0.75);

        widgets.drawButton(r, state.layout.bookmarks_page_item_delete_rects[slot], "x", item.delete_hovered, .{
            .radius = 4.0,
            .hover_bg = Color.tab_close_hover_bg,
            .hover_border = Color.dot_close,
        });
    }
}

/// Renders `zawra://downloads`.
pub fn renderDownloadsPage(r: anytype, state: *const state_mod.ShellState) void {
    const vp = state.layout.viewport_rect;
    r.drawTexturedQuad(vp, font.AtlasUV.circuit_bg, widgets.white, 0.0);

    const title_x = state.layout.downloads_page_title_pos[0];
    const title_y = state.layout.downloads_page_title_pos[1];
    r.drawDownloadIcon(Rect{ .x = title_x, .y = title_y - 2.0, .w = 24.0, .h = 24.0 }, Color.accent_amber);
    r.drawText("Downloads", title_x + 34.0, title_y, Color.text_gold, 1.6);

    const sub_x = state.layout.downloads_page_subtitle_pos[0];
    const sub_y = state.layout.downloads_page_subtitle_pos[1];
    r.drawText("Files saved directly to ~/Downloads", sub_x + 34.0, sub_y, Color.text_muted, 0.85);

    // Clear Completed Button
    widgets.drawButtonAt(
        r,
        state.layout.downloads_page_clear_btn_rect,
        "Clear Completed",
        state.layout.downloads_page_clear_text_pos,
        state.downloads_clear_hovered,
        .{
            .hover_text_color = Color.text_gold,
            .text_scale = 0.78,
        },
    );

    if (state.downloads.items.len == 0) {
        const empty_w = @min(vp.w - 100.0, 760.0);
        const empty_rect = Rect{ .x = title_x, .y = 124.0, .w = empty_w, .h = 80.0 };
        widgets.drawEmptyStateCard(
            r,
            empty_rect,
            "No downloads in this session.",
            "Downloaded files are saved automatically to ~/Downloads.",
        );
        return;
    }

    for (state.downloads.items, 0..) |*item, i| {
        if (i >= state.layout.downloads_page_item_count) break;
        const irect = state.layout.downloads_page_item_rects[i];
        const hovered = item.hovered;

        widgets.drawInteractiveRowCard(r, irect, hovered);
        r.drawDownloadIcon(Rect{ .x = irect.x + 14.0, .y = irect.y + 22.0, .w = 18.0, .h = 18.0 }, Color.accent_amber);

        r.drawText(
            widgets.clampText(item.getFilename(), 48),
            irect.x + 42.0,
            irect.y + 8.0,
            if (hovered) Color.text_gold else Color.text_white,
            0.9,
        );

        const subtitle = if (item.getDestPath().len > 0) item.getDestPath() else item.getUrl();
        r.drawText(widgets.clampText(subtitle, 64), irect.x + 42.0, irect.y + 26.0, Color.accent_amber, 0.72);

        const status_col: widgets.RGBA = switch (item.status) {
            .in_progress => Color.accent_amber,
            .completed => Color.dot_maximize,
            .failed => Color.dot_close,
        };

        // Progress bar track + status fill
        const bar_rect = Rect{
            .x = irect.x + 42.0,
            .y = irect.y + 48.0,
            .w = @max(120.0, irect.w - 220.0),
            .h = 6.0,
        };
        widgets.drawProgressBar(r, bar_rect, item.progress, status_col);

        // Bytes downloaded label
        var size_buf: [32]u8 = undefined;
        const size_str = formatByteSize(&size_buf, item.received_bytes);
        r.drawText(size_str, bar_rect.x + bar_rect.w + 12.0, irect.y + 43.0, Color.text_muted, 0.72);

        // Status badge on right
        const badge_text: []const u8 = switch (item.status) {
            .in_progress => "Downloading",
            .completed => "Completed",
            .failed => "Failed",
        };
        const badge_rect = Rect{
            .x = irect.x + irect.w - 102.0,
            .y = irect.y + 10.0,
            .w = 88.0,
            .h = 22.0,
        };
        widgets.drawPill(r, badge_rect, badge_text, .{
            .radius = 4.0,
            .bg = widgets.withAlpha(status_col, 0.16),
            .border = status_col,
            .text_color = status_col,
            .text_scale = 0.72,
            .text_offset = .{ 8.0, 4.0 },
        });
    }
}

/// Renders `zawra://settings`.
pub fn renderSettingsPage(r: anytype, state: *const state_mod.ShellState) void {
    const vp = state.layout.viewport_rect;
    r.drawTexturedQuad(vp, font.AtlasUV.circuit_bg, widgets.white, 0.0);

    const title_x = state.layout.settings_page_title_pos[0];
    const title_y = state.layout.settings_page_title_pos[1];
    r.drawSettingsIcon(Rect{ .x = title_x, .y = title_y - 2.0, .w = 24.0, .h = 24.0 }, Color.accent_amber);
    r.drawText("Settings", title_x + 34.0, title_y, Color.text_gold, 1.6);

    const sub_x = state.layout.settings_page_subtitle_pos[0];
    const sub_y = state.layout.settings_page_subtitle_pos[1];
    r.drawText("Privacy, appearance, and search preferences", sub_x + 34.0, sub_y, Color.text_muted, 0.85);

    // Section 1: Zawra Sieve (Ad & Tracker Filter)
    const sieve_card = state.layout.settings_sieve_card_rect;
    widgets.drawRoundedCard(r, sieve_card, .{});
    r.drawText("Zawra Sieve - Ad & Tracker Filter", sieve_card.x + 20.0, sieve_card.y + 14.0, Color.text_gold, 1.0);
    r.drawText("Live network & cosmetic filter engine", sieve_card.x + 20.0, sieve_card.y + 34.0, Color.text_muted, 0.76);

    const blocked_count = wpe.sieveGetBlockedCount();
    const total_count = wpe.sieveGetTotalRequests();
    var blocked_buf: [64]u8 = undefined;
    const blocked_str: []const u8 = std.fmt.bufPrint(&blocked_buf, "Blocked: {d}", .{blocked_count}) catch "Blocked: 0";
    var total_buf: [64]u8 = undefined;
    const total_str: []const u8 = std.fmt.bufPrint(&total_buf, "Total Requests: {d}", .{total_count}) catch "Total Requests: 0";

    const stat_w: f32 = @min(220.0, (sieve_card.w - 56.0) * 0.5);
    const blocked_pill = Rect{ .x = sieve_card.x + 20.0, .y = sieve_card.y + 56.0, .w = stat_w, .h = 30.0 };
    const total_pill = Rect{ .x = blocked_pill.x + stat_w + 12.0, .y = sieve_card.y + 56.0, .w = stat_w, .h = 30.0 };
    widgets.drawPill(r, blocked_pill, blocked_str, .{
        .border = Color.accent_amber,
        .text_color = Color.text_gold,
    });
    widgets.drawPill(r, total_pill, total_str, .{});

    const recent_domain = state.getLastWebDomain();
    var domain_buf: [128]u8 = undefined;
    const domain_label: []const u8 = if (recent_domain.len > 0)
        (std.fmt.bufPrint(&domain_buf, "Recent site: {s}", .{recent_domain[0..@min(recent_domain.len, 64)]}) catch "Recent site")
    else
        "Recent site: No web domain visited yet";
    r.drawText(domain_label, sieve_card.x + 20.0, sieve_card.y + 106.0, Color.text_white, 0.82);

    const has_domain = recent_domain.len > 0;
    const sieve_on = has_domain and state.sieve_domain_enabled;
    const stog_col = if (!has_domain)
        Color.text_muted
    else if (sieve_on)
        Color.dot_maximize
    else
        Color.dot_close;
    const stog_text: []const u8 = if (!has_domain) "No Site" else if (sieve_on) "Shield: ON" else "Shield: OFF";
    widgets.drawPill(r, state.layout.settings_sieve_toggle_rect, stog_text, .{
        .bg = if (state.settings_sieve_toggle_hovered and has_domain) Color.hover_bg else Color.pill_bg,
        .border_width = 1.2,
        .border = if (!has_domain) Color.border_subtle else stog_col,
        .text_color = stog_col,
        .text_scale = 0.82,
        .text_offset = .{ 16.0, 9.0 },
    });

    // Section 2: Appearance (Web Dark Mode)
    widgets.drawToggleRow(r, state.layout.settings_appearance_card_rect, .{
        .title = "Appearance",
        .subtitle = "Web Dark Mode (prefers-color-scheme: dark)",
        .toggle_rect = state.layout.settings_dark_mode_toggle_rect,
        .toggle_label = if (state.web_dark_mode) @as([]const u8, "Dark: ON") else @as([]const u8, "Dark: OFF"),
        .active = state.web_dark_mode,
        .hovered = state.settings_dark_mode_hovered,
    });

    // Section 3: Search Engine
    const eng_card = state.layout.settings_search_card_rect;
    widgets.drawRoundedCard(r, eng_card, .{});
    r.drawText("Search Engine", eng_card.x + 20.0, eng_card.y + 16.0, Color.text_gold, 1.0);
    r.drawText("Default engine for omnibar and Start Page queries", eng_card.x + 20.0, eng_card.y + 36.0, Color.text_muted, 0.76);

    const engine_defs = [_]struct { eng: state_mod.SearchEngine, label: []const u8 }{
        .{ .eng = .google, .label = "Google" },
        .{ .eng = .duckduckgo, .label = "DuckDuckGo" },
        .{ .eng = .brave, .label = "Brave Search" },
    };
    for (engine_defs, 0..) |item, i| {
        const erect = state.layout.settings_engine_rects[i];
        const selected = (state.search_engine == item.eng);
        const hov = state.settings_engine_hovered[i];
        widgets.drawPill(r, erect, item.label, .{
            .bg = if (selected or hov) Color.hover_bg else Color.pill_bg,
            .border_width = if (selected) 1.5 else 1.0,
            .border = if (selected) Color.accent_amber else if (hov) Color.border_pill else Color.border_subtle,
            .text_color = if (selected) Color.text_gold else Color.text_white,
            .text_scale = 0.82,
            .text_offset = .{ 16.0, 9.0 },
        });
    }

    // Section 4: Browser Data & Cookie Import
    const cookies_card = state.layout.settings_cookies_card_rect;
    widgets.drawRoundedCard(r, cookies_card, .{});
    r.drawText("Browser Data & Cookies", cookies_card.x + 20.0, cookies_card.y + 16.0, Color.text_gold, 1.0);
    r.drawText("Import session cookies from installed browsers", cookies_card.x + 20.0, cookies_card.y + 36.0, Color.text_muted, 0.76);

    const import_btn_style = widgets.ButtonStyle{
        .border = Color.border_pill,
        .text_color = Color.text_white,
        .text_scale = 0.78,
        .text_offset = .{ 12.0, 9.0 },
    };
    widgets.drawButton(r, state.layout.settings_import_brave_rect, "Import Cookies from Brave", state.settings_import_brave_hovered, import_btn_style);
    widgets.drawButton(r, state.layout.settings_import_firefox_rect, "Import Cookies from Firefox", state.settings_import_firefox_hovered, import_btn_style);

    const import_status = state.getCookieImportStatus();
    if (import_status.len > 0) {
        const status_col = if (state.cookie_import_status_is_error) Color.dot_close else Color.dot_maximize;
        r.drawText(import_status, cookies_card.x + 20.0, cookies_card.y + 100.0, status_col, 0.78);
    }
}

/// Renders `zawra://start`.
pub fn renderStartPage(r: anytype, state: *const state_mod.ShellState) void {
    const vp = state.layout.viewport_rect;
    r.drawTexturedQuad(vp, font.AtlasUV.circuit_bg, widgets.white, 0.0);

    // Ambient warm radial amber glow behind 3D hero emblem
    r.drawRadialGlow(state.layout.start_logo_rect, 48.0, Color.accent_amber, 55.0);

    // 3D Hero Emblem (~96x96)
    r.drawTexturedQuad(state.layout.start_logo_rect, font.AtlasUV.hero_emblem, widgets.white, 0.0);

    // Centered Bold Typography: "Z A W R A"
    r.drawText("Z A W R A", state.layout.start_title_pos[0], state.layout.start_title_pos[1], Color.text_white, 2.0);

    // Recessed Search HUD Container
    widgets.drawSearchInput(
        r,
        state.layout.start_search_rect,
        state.layout.start_search_icon_rect,
        state.layout.start_search_text_pos,
        state.search_hud_input.getText(),
        state.search_hud_input.placeholder,
        state.focus == .search_hud,
    );

    // Embedded Pill Toggles inside Search HUD
    widgets.drawEnginePill(r, state.layout.pill_google_rect, "Google", 15.0, state.search_engine == .google);
    widgets.drawEnginePill(r, state.layout.pill_duck_rect, "DuckDuckGo", 10.0, state.search_engine == .duckduckgo);

    // 4 Neumorphic Glass Quick-Dial Cards
    const card_data = [_]struct { title: []const u8, uv: font.AtlasUV }{
        .{ .title = "GitHub", .uv = font.AtlasUV.icon_github },
        .{ .title = "Rust Docs", .uv = font.AtlasUV.icon_rust },
        .{ .title = "Wayland Specs", .uv = font.AtlasUV.icon_wayland },
        .{ .title = "Hajr Dev", .uv = font.AtlasUV.icon_hajr },
    };

    for (card_data, 0..) |cinfo, i| {
        const srect = state.layout.shortcut_rects[i];
        const shover = state.shortcuts[i].hovered;

        widgets.drawRoundedCard(r, srect, .{
            .radius = 12.0,
            .fill = if (shover) .{ 1.0, 1.0, 1.0, 0.09 } else .{ 1.0, 1.0, 1.0, 0.05 },
            .border = if (shover) Color.accent_amber else .{ 1.0, 1.0, 1.0, 0.15 },
            .shadow_offset_y = 6.0,
            .shadow_spread = 12.0,
            .shadow_opacity = 0.4,
        });

        const icon_x = srect.x + (srect.w - 36.0) * 0.5;
        const icon_y = srect.y + 16.0;
        r.drawTexturedQuad(Rect{ .x = icon_x, .y = icon_y, .w = 36.0, .h = 36.0 }, cinfo.uv, widgets.white, 0.0);

        widgets.drawCenteredLabel(
            r,
            srect,
            cinfo.title,
            srect.y + 68.0,
            if (shover) Color.text_gold else Color.text_white,
            0.82,
        );
    }

    // Bottom Right Icons: Sparkle & Toggle
    r.drawTexturedQuad(state.layout.sparkle_icon_rect, font.AtlasUV.icon_sparkle, .{ 1.0, 1.0, 1.0, 0.85 }, 0.0);
    r.drawTexturedQuad(state.layout.toggle_icon_rect, font.AtlasUV.icon_toggle, .{ 1.0, 1.0, 1.0, 0.85 }, 0.0);
}

fn formatByteSize(buf: *[32]u8, bytes: u64) []const u8 {
    if (bytes >= 1024 * 1024 * 1024) {
        const gb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0 * 1024.0);
        return std.fmt.bufPrint(buf, "{d:.2} GB", .{gb}) catch "0 B";
    } else if (bytes >= 1024 * 1024) {
        const mb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
        return std.fmt.bufPrint(buf, "{d:.1} MB", .{mb}) catch "0 B";
    } else if (bytes >= 1024) {
        const kb = @as(f64, @floatFromInt(bytes)) / 1024.0;
        return std.fmt.bufPrint(buf, "{d:.1} KB", .{kb}) catch "0 B";
    } else {
        return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "0 B";
    }
}
