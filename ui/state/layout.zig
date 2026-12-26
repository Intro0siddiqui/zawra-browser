const std = @import("std");

pub fn zeroRect(comptime RectT: type) RectT {
    return RectT{ .x = 0, .y = 0, .w = 0, .h = 0 };
}

pub fn verticalStackRect(
    comptime RectT: type,
    x: f32,
    start_y: f32,
    step_y: f32,
    w: f32,
    h: f32,
    index: usize,
) RectT {
    return RectT{
        .x = x,
        .y = start_y + @as(f32, @floatFromInt(index)) * step_y,
        .w = w,
        .h = h,
    };
}

pub fn horizontalStackRect(
    comptime RectT: type,
    start_x: f32,
    y: f32,
    step_x: f32,
    w: f32,
    h: f32,
    index: usize,
) RectT {
    return RectT{
        .x = start_x + @as(f32, @floatFromInt(index)) * step_x,
        .y = y,
        .w = w,
        .h = h,
    };
}

pub fn recomputeLayout(self: anytype) void {
    const Rect = @TypeOf(self.layout.sidebar_rect);
    const empty = zeroRect(Rect);

    self.ui_dirty = true;
    const w: f32 = @floatFromInt(self.window_width);
    const h: f32 = @floatFromInt(self.window_height);

    // Match ZUI sidebar geometry (244/48/0) when ZAWRA_ZUI=1, legacy (260/36/0) otherwise.
    const use_zui = if (std.c.getenv("ZAWRA_ZUI")) |v| v[0] == '1' else false;
    const expanded_w: f32 = if (use_zui) 244.0 else 260.0;
    const collapsed_w: f32 = if (use_zui) 48.0 else 36.0;
    const sidebar_w: f32 = if (self.headless) 0.0 else if (self.sidebar_collapsed) collapsed_w else expanded_w;
    self.layout.sidebar_rect = Rect{ .x = 0, .y = 0, .w = sidebar_w, .h = h };
    self.layout.viewport_rect = Rect{ .x = sidebar_w, .y = 0, .w = @max(0.0, w - sidebar_w), .h = h };

    // 1. Window controls (12px diameter dots with 8px gap)
    const dot_y: f32 = 18.0;
    const dot_size: f32 = 12.0;
    self.layout.dot_close_rect = Rect{ .x = 20.0, .y = dot_y, .w = dot_size, .h = dot_size };
    self.layout.dot_minimize_rect = Rect{ .x = 38.0, .y = dot_y, .w = dot_size, .h = dot_size };
    self.layout.dot_maximize_rect = Rect{ .x = 56.0, .y = dot_y, .w = dot_size, .h = dot_size };

    // 2. Header Area (Zawra emblem ~28x28 + bold white "Zawra")
    const header_y: f32 = 46.0;
    self.layout.header_logo_rect = Rect{ .x = 20.0, .y = header_y, .w = 26.0, .h = 26.0 };
    self.layout.header_title_pos = .{ 54.0, header_y + 4.0 };
    self.layout.header_subtitle_pos = .{ 54.0, header_y + 20.0 };

    // 3. Nav Cluster (Back, Forward, Reload)
    const nav_y: f32 = 82.0;
    self.layout.nav_back_rect = Rect{ .x = 20.0, .y = nav_y, .w = 26.0, .h = 24.0 };
    self.layout.nav_fwd_rect = Rect{ .x = 52.0, .y = nav_y, .w = 26.0, .h = 24.0 };
    self.layout.nav_reload_rect = Rect{ .x = 84.0, .y = nav_y, .w = 26.0, .h = 24.0 };

    // 4. Omnibar Container (pill with search icon)
    const omnibar_y: f32 = 116.0;
    self.layout.omnibar_rect = Rect{ .x = 16.0, .y = omnibar_y, .w = 228.0, .h = 34.0 };
    self.layout.search_icon_rect = Rect{ .x = 26.0, .y = omnibar_y + 10.0, .w = 14.0, .h = 14.0 };
    self.layout.omnibar_star_rect = Rect{ .x = 16.0 + 228.0 - 26.0, .y = omnibar_y + 7.0, .w = 20.0, .h = 20.0 };
    self.layout.address_text_pos = .{ 48.0, omnibar_y + 9.0 };

    // 4b. Find in Page Bar (inside sidebar, x < 260)
    if (self.find_open and !self.sidebar_collapsed) {
        const find_y: f32 = omnibar_y + 40.0;
        self.layout.find_bar_rect = Rect{ .x = 16.0, .y = find_y, .w = 228.0, .h = 30.0 };
        self.layout.find_prev_rect = Rect{ .x = 16.0 + 228.0 - 62.0, .y = find_y + 5.0, .w = 18.0, .h = 20.0 };
        self.layout.find_next_rect = Rect{ .x = 16.0 + 228.0 - 42.0, .y = find_y + 5.0, .w = 18.0, .h = 20.0 };
        self.layout.find_close_rect = Rect{ .x = 16.0 + 228.0 - 22.0, .y = find_y + 5.0, .w = 18.0, .h = 20.0 };
    } else {
        self.layout.find_bar_rect = empty;
        self.layout.find_prev_rect = empty;
        self.layout.find_next_rect = empty;
        self.layout.find_close_rect = empty;
    }

    // 4c. Omnibar Autocomplete Suggestion List (inside sidebar, x < 260)
    if (self.omnibar.focused and self.autocomplete_count > 0 and !self.sidebar_collapsed) {
        const ac_y: f32 = omnibar_y + 38.0;
        const ac_h: f32 = 8.0 + @as(f32, @floatFromInt(self.autocomplete_count)) * 38.0;
        self.layout.autocomplete_container_rect = Rect{ .x = 16.0, .y = ac_y, .w = 228.0, .h = ac_h };
        for (0..4) |i| {
            self.layout.autocomplete_item_rects[i] = if (i < self.autocomplete_count)
                verticalStackRect(Rect, 20.0, ac_y + 4.0, 38.0, 220.0, 34.0, i)
            else
                empty;
        }
    } else {
        self.layout.autocomplete_container_rect = empty;
        for (0..4) |i| {
            self.layout.autocomplete_item_rects[i] = empty;
        }
    }

    // 5. Explore Section (History, Bookmarks, Downloads, Settings)
    const explore_y: f32 = if (self.find_open and !self.sidebar_collapsed) 198.0 else 164.0;
    self.layout.explore_heading_pos = .{ 20.0, explore_y };

    const item_start_y: f32 = explore_y + 18.0;
    for (0..4) |i| {
        self.layout.explore_item_rects[i] = verticalStackRect(Rect, 16.0, item_start_y, 32.0, 228.0, 28.0, i);
    }

    // 6. Tabs Section with interactive [+] new tab button
    const tabs_y: f32 = item_start_y + 4.0 * 32.0 + 14.0;
    self.layout.tabs_heading_pos = .{ 20.0, tabs_y };
    self.layout.tab_new_btn_rect = Rect{ .x = 216.0, .y = tabs_y - 2.0, .w = 26.0, .h = 20.0 };

    const tab_start_y: f32 = tabs_y + 22.0;
    const visible_tab_count = @min(self.tabs.items.len, 16);
    self.layout.tab_count = visible_tab_count;
    for (0..visible_tab_count) |i| {
        if (self.sidebar_collapsed) {
            self.layout.tab_rects[i] = verticalStackRect(Rect, 6.0, 12.0, 32.0, 24.0, 24.0, i);
            self.layout.tab_close_rects[i] = empty;
        } else {
            const trect = verticalStackRect(Rect, 16.0, tab_start_y, 36.0, 228.0, 32.0, i);
            self.layout.tab_rects[i] = trect;
            self.layout.tab_close_rects[i] = Rect{
                .x = trect.x + trect.w - 22.0,
                .y = trect.y + (trect.h - 16.0) * 0.5,
                .w = 16.0,
                .h = 16.0,
            };
        }
    }

    // 7. Sidebar footer: History, Settings, Collapse
    const footer_y: f32 = h - 38.0;
    self.layout.history_btn_rect = Rect{ .x = 16.0, .y = footer_y, .w = 70.0, .h = 28.0 };
    self.layout.history_btn_text_pos = .{ 34.0, footer_y + 6.0 };
    self.layout.settings_btn_rect = Rect{ .x = 90.0, .y = footer_y, .w = 72.0, .h = 28.0 };
    self.layout.collapse_btn_rect = if (self.sidebar_collapsed)
        Rect{ .x = 4.0, .y = footer_y, .w = 28.0, .h = 28.0 }
    else
        Rect{ .x = 166.0, .y = footer_y, .w = 78.0, .h = 28.0 };

    // 8. History Drawer (slide-out glassmorphic panel)
    const drawer_w: f32 = 320.0;
    self.layout.history_drawer_rect = Rect{ .x = sidebar_w, .y = 0.0, .w = drawer_w, .h = h };
    self.layout.history_close_btn_rect = Rect{ .x = sidebar_w + drawer_w - 36.0, .y = 16.0, .w = 22.0, .h = 22.0 };
    self.layout.history_drawer_clear_all_rect = Rect{ .x = sidebar_w + drawer_w - 92.0, .y = 16.0, .w = 50.0, .h = 22.0 };
    self.layout.history_drawer_clear_1h_rect = Rect{ .x = sidebar_w + drawer_w - 130.0, .y = 16.0, .w = 32.0, .h = 22.0 };
    const max_history_items = @min(self.history_items.items.len, 16);
    self.layout.history_item_count = max_history_items;
    for (0..max_history_items) |i| {
        const item_rect = verticalStackRect(Rect, sidebar_w + 14.0, 70.0, 52.0, drawer_w - 28.0, 44.0, i);
        self.layout.history_item_rects[i] = item_rect;
        self.layout.history_drawer_item_delete_rects[i] = Rect{
            .x = sidebar_w + drawer_w - 38.0,
            .y = item_rect.y + 11.0,
            .w = 20.0,
            .h = 20.0,
        };
    }

    // 9. Start Page Layout (viewport)
    const vp_cx = sidebar_w + (w - sidebar_w) * 0.5;
    const start_base_y: f32 = 110.0;

    self.layout.start_logo_rect = Rect{
        .x = vp_cx - 48.0,
        .y = start_base_y,
        .w = 96.0,
        .h = 96.0,
    };
    self.layout.start_title_pos = .{ vp_cx - 55.0, start_base_y + 96.0 + 16.0 };
    self.layout.start_subtitle_pos = .{ vp_cx - 140.0, start_base_y + 96.0 + 44.0 };

    const hud_w: f32 = 640.0;
    const hud_h: f32 = 46.0;
    const hud_y: f32 = start_base_y + 96.0 + 58.0;
    const hud_x: f32 = vp_cx - hud_w * 0.5;
    self.layout.start_search_rect = Rect{
        .x = hud_x,
        .y = hud_y,
        .w = hud_w,
        .h = hud_h,
    };
    self.layout.start_search_icon_rect = Rect{
        .x = hud_x + 16.0,
        .y = hud_y + 15.0,
        .w = 16.0,
        .h = 16.0,
    };
    self.layout.start_search_text_pos = .{ hud_x + 40.0, hud_y + 15.0 };

    // Embedded search pills inside HUD
    self.layout.pill_google_rect = Rect{
        .x = hud_x + hud_w - 196.0,
        .y = hud_y + 7.0,
        .w = 78.0,
        .h = 32.0,
    };
    self.layout.pill_duck_rect = Rect{
        .x = hud_x + hud_w - 110.0,
        .y = hud_y + 7.0,
        .w = 100.0,
        .h = 32.0,
    };

    // 4 Neumorphic Glass Quick-Dial Cards
    const cards_y: f32 = hud_y + hud_h + 36.0;
    const card_w: f32 = 140.0;
    const card_h: f32 = 105.0;
    const card_gap: f32 = 20.0;
    const total_cards_w = 4.0 * card_w + 3.0 * card_gap;
    const card_start_x = vp_cx - total_cards_w * 0.5;

    for (0..4) |i| {
        self.layout.shortcut_rects[i] = horizontalStackRect(Rect, card_start_x, cards_y, card_w + card_gap, card_w, card_h, i);
    }

    // Bottom right icons
    self.layout.sparkle_icon_rect = Rect{
        .x = w - 68.0,
        .y = h - 38.0,
        .w = 20.0,
        .h = 20.0,
    };
    self.layout.toggle_icon_rect = Rect{
        .x = w - 38.0,
        .y = h - 38.0,
        .w = 20.0,
        .h = 20.0,
    };

    // Notification pill
    const notif_w: f32 = 420.0;
    self.layout.notification_rect = Rect{
        .x = w - notif_w - 24.0,
        .y = h - 46.0,
        .w = notif_w,
        .h = 38.0,
    };
    self.layout.notification_visible = false;

    // 10. History Page Layout (zawra://history viewport)
    const hp_x = sidebar_w + 50.0;
    const hp_w = @max(0.0, @min((w - sidebar_w) - 100.0, 760.0));
    self.layout.history_page_title_pos = .{ hp_x, 50.0 };
    self.layout.history_page_subtitle_pos = .{ hp_x, 82.0 };

    const hp_search_w = @max(0.0, @min(hp_w - 220.0, 440.0));
    self.layout.history_page_search_rect = Rect{
        .x = hp_x,
        .y = 114.0,
        .w = hp_search_w,
        .h = 40.0,
    };
    self.layout.history_page_search_icon_rect = Rect{
        .x = hp_x + 14.0,
        .y = 126.0,
        .w = 16.0,
        .h = 16.0,
    };
    self.layout.history_page_search_text_pos = .{ hp_x + 40.0, 126.0 };

    self.layout.history_page_clear_1h_btn_rect = Rect{
        .x = hp_x + hp_search_w + 12.0,
        .y = 114.0,
        .w = 90.0,
        .h = 40.0,
    };
    self.layout.history_page_clear_1h_text_pos = .{ hp_x + hp_search_w + 24.0, 126.0 };

    self.layout.history_page_clear_btn_rect = Rect{
        .x = hp_x + hp_search_w + 110.0,
        .y = 114.0,
        .w = 100.0,
        .h = 40.0,
    };
    self.layout.history_page_clear_text_pos = .{ hp_x + hp_search_w + 128.0, 126.0 };

    const hp_items_y: f32 = 176.0;
    const max_hp_items = @min(self.history_items.items.len, 10);
    self.layout.history_page_item_count = max_hp_items;
    for (0..max_hp_items) |i| {
        const item_rect = verticalStackRect(Rect, hp_x, hp_items_y, 62.0, hp_w, 52.0, i);
        self.layout.history_page_item_rects[i] = item_rect;
        self.layout.history_page_item_delete_rects[i] = Rect{
            .x = hp_x + hp_w - 36.0,
            .y = item_rect.y + 14.0,
            .w = 24.0,
            .h = 24.0,
        };
    }

    // 11. Bookmarks Page Layout (zawra://bookmarks viewport)
    self.layout.bookmarks_page_title_pos = .{ hp_x, 50.0 };
    self.layout.bookmarks_page_subtitle_pos = .{ hp_x, 82.0 };
    self.layout.bookmarks_page_search_rect = Rect{
        .x = hp_x,
        .y = 114.0,
        .w = hp_w,
        .h = 40.0,
    };
    self.layout.bookmarks_page_search_icon_rect = Rect{
        .x = hp_x + 14.0,
        .y = 126.0,
        .w = 16.0,
        .h = 16.0,
    };
    self.layout.bookmarks_page_search_text_pos = .{ hp_x + 40.0, 126.0 };

    var bm_slot: usize = 0;
    for (self.bookmarks.items, 0..) |item, idx| {
        if (bm_slot >= 10) break;
        if (!self.matchesBookmarkFilter(item)) continue;
        const item_rect = verticalStackRect(Rect, hp_x, hp_items_y, 62.0, hp_w, 52.0, bm_slot);
        self.layout.bookmarks_page_item_rects[bm_slot] = item_rect;
        self.layout.bookmarks_page_item_delete_rects[bm_slot] = Rect{
            .x = hp_x + hp_w - 36.0,
            .y = item_rect.y + 14.0,
            .w = 24.0,
            .h = 24.0,
        };
        self.layout.bookmarks_page_item_indices[bm_slot] = idx;
        bm_slot += 1;
    }
    self.layout.bookmarks_page_item_count = bm_slot;

    // 12. Downloads Page Layout (zawra://downloads viewport)
    self.layout.downloads_page_title_pos = .{ hp_x, 50.0 };
    self.layout.downloads_page_subtitle_pos = .{ hp_x, 82.0 };
    self.layout.downloads_page_clear_btn_rect = Rect{
        .x = hp_x + hp_w - 140.0,
        .y = 56.0,
        .w = 140.0,
        .h = 36.0,
    };
    self.layout.downloads_page_clear_text_pos = .{ hp_x + hp_w - 124.0, 66.0 };

    const dl_items_y: f32 = 124.0;
    const max_dl_items = @min(self.downloads.items.len, 10);
    self.layout.downloads_page_item_count = max_dl_items;
    for (0..max_dl_items) |i| {
        self.layout.downloads_page_item_rects[i] = verticalStackRect(Rect, hp_x, dl_items_y, 78.0, hp_w, 68.0, i);
    }

    // 13. Settings Page Layout (zawra://settings viewport)
    self.layout.settings_page_title_pos = .{ hp_x, 50.0 };
    self.layout.settings_page_subtitle_pos = .{ hp_x, 82.0 };

    const sieve_card = Rect{ .x = hp_x, .y = 124.0, .w = hp_w, .h = 148.0 };
    self.layout.settings_sieve_card_rect = sieve_card;
    self.layout.settings_sieve_toggle_rect = Rect{
        .x = sieve_card.x + sieve_card.w - 152.0,
        .y = sieve_card.y + 98.0,
        .w = 132.0,
        .h = 34.0,
    };

    const appearance_card = Rect{ .x = hp_x, .y = 290.0, .w = hp_w, .h = 98.0 };
    self.layout.settings_appearance_card_rect = appearance_card;
    self.layout.settings_dark_mode_toggle_rect = Rect{
        .x = appearance_card.x + appearance_card.w - 152.0,
        .y = appearance_card.y + 32.0,
        .w = 132.0,
        .h = 34.0,
    };

    const search_card = Rect{ .x = hp_x, .y = 406.0, .w = hp_w, .h = 112.0 };
    self.layout.settings_search_card_rect = search_card;
    const eng_w: f32 = 148.0;
    const eng_gap: f32 = 12.0;
    for (0..3) |i| {
        self.layout.settings_engine_rects[i] = horizontalStackRect(
            Rect,
            search_card.x + 20.0,
            search_card.y + 58.0,
            eng_w + eng_gap,
            eng_w,
            34.0,
            i,
        );
    }

    const cookies_card = Rect{ .x = hp_x, .y = 536.0, .w = hp_w, .h = 128.0 };
    self.layout.settings_cookies_card_rect = cookies_card;
    self.layout.settings_import_brave_rect = Rect{
        .x = cookies_card.x + 20.0,
        .y = cookies_card.y + 56.0,
        .w = 216.0,
        .h = 34.0,
    };
    self.layout.settings_import_firefox_rect = Rect{
        .x = cookies_card.x + 248.0,
        .y = cookies_card.y + 56.0,
        .w = 216.0,
        .h = 34.0,
    };
}

test "layout geometry stack helpers" {
    const TestRect = struct { x: f32, y: f32, w: f32, h: f32 };
    const z = zeroRect(TestRect);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), z.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), z.w, 0.001);

    const v2 = verticalStackRect(TestRect, 16.0, 100.0, 36.0, 228.0, 32.0, 2);
    try std.testing.expectApproxEqAbs(@as(f32, 16.0), v2.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 172.0), v2.y, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 228.0), v2.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 32.0), v2.h, 0.001);

    const h1 = horizontalStackRect(TestRect, 20.0, 58.0, 160.0, 148.0, 34.0, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 180.0), h1.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 58.0), h1.y, 0.001);
}
