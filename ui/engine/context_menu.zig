//! Zawra Browser — Context Menu State & Hit-Testing
//!
//! Pure-Zig model for right-click context menus over WebKit hit-test results.
//! Supports bounded URI storage, dynamic item population based on hit target,
//! row hit-testing, and clean dismissal with zero heap allocations.

const std = @import("std");

pub const MAX_URI_LEN: usize = 1024;
pub const MAX_MENU_ITEMS: usize = 20;

pub const ContextAction = enum {
    back,
    forward,
    reload,
    open_link_new_tab,
    open_link_bg_tab,
    open_link_private_tab,
    copy_link,
    open_image_new_tab,
    save_image,
    copy_image_addr,
    copy_text,
    cut,
    paste,
    select_all,
    view_source,
    print_page,
    inspect,
};

pub const ContextMenuItem = struct {
    action: ContextAction,
    label: []const u8,
    enabled: bool = true,
};

pub const ContextMenuState = struct {
    open: bool = false,
    x: f32 = 0,
    y: f32 = 0,
    link_uri_len: usize = 0,
    link_uri: [MAX_URI_LEN]u8 = @splat(0),
    image_uri_len: usize = 0,
    image_uri: [MAX_URI_LEN]u8 = @splat(0),
    has_selection: bool = false,
    items: [MAX_MENU_ITEMS]ContextMenuItem = undefined,
    item_count: usize = 0,

    fn appendItem(self: *ContextMenuState, item: ContextMenuItem) void {
        if (self.item_count >= MAX_MENU_ITEMS) return;
        self.items[self.item_count] = item;
        self.item_count += 1;
    }

    fn copyBounded(dest: []u8, src: []const u8) usize {
        const len = @min(src.len, dest.len);
        if (len > 0) @memcpy(dest[0..len], src[0..len]);
        return len;
    }

    pub fn linkUri(self: *const ContextMenuState) []const u8 {
        return self.link_uri[0..@min(self.link_uri_len, self.link_uri.len)];
    }

    pub fn imageUri(self: *const ContextMenuState) []const u8 {
        return self.image_uri[0..@min(self.image_uri_len, self.image_uri.len)];
    }

    pub fn activeItems(self: *const ContextMenuState) []const ContextMenuItem {
        return self.items[0..@min(self.item_count, self.items.len)];
    }

    /// Open the context menu at `(x, y)` and dynamically populate items for the
    /// hit-test target (link, image, selection, editing, and page actions).
    pub fn openForHit(
        self: *ContextMenuState,
        x: f32,
        y: f32,
        link_uri: []const u8,
        image_uri: []const u8,
        has_selection: bool,
        can_go_back: bool,
        can_go_forward: bool,
    ) void {
        self.open = true;
        self.x = x;
        self.y = y;
        self.link_uri_len = copyBounded(&self.link_uri, link_uri);
        self.image_uri_len = copyBounded(&self.image_uri, image_uri);
        self.has_selection = has_selection;
        self.item_count = 0;

        if (self.link_uri_len > 0) {
            self.appendItem(.{ .action = .open_link_new_tab, .label = "Open Link in New Tab", .enabled = true });
            self.appendItem(.{ .action = .open_link_bg_tab, .label = "Open Link in Background Tab", .enabled = true });
            self.appendItem(.{ .action = .open_link_private_tab, .label = "Open Link in Private Tab", .enabled = true });
            self.appendItem(.{ .action = .copy_link, .label = "Copy Link Address", .enabled = true });
        }
        if (self.image_uri_len > 0) {
            self.appendItem(.{ .action = .open_image_new_tab, .label = "Open Image in New Tab", .enabled = true });
            self.appendItem(.{ .action = .save_image, .label = "Save Image As", .enabled = true });
            self.appendItem(.{ .action = .copy_image_addr, .label = "Copy Image Address", .enabled = true });
        }
        if (has_selection) {
            self.appendItem(.{ .action = .copy_text, .label = "Copy", .enabled = true });
            self.appendItem(.{ .action = .cut, .label = "Cut", .enabled = true });
        }
        self.appendItem(.{ .action = .paste, .label = "Paste", .enabled = true });
        self.appendItem(.{ .action = .select_all, .label = "Select All", .enabled = true });

        self.appendItem(.{ .action = .back, .label = "Back", .enabled = can_go_back });
        self.appendItem(.{ .action = .forward, .label = "Forward", .enabled = can_go_forward });
        self.appendItem(.{ .action = .reload, .label = "Reload", .enabled = true });
        self.appendItem(.{ .action = .view_source, .label = "View Page Source", .enabled = true });
        self.appendItem(.{ .action = .print_page, .label = "Print...", .enabled = true });
        self.appendItem(.{ .action = .inspect, .label = "Inspect", .enabled = true });
    }

    /// Hit-test a pointer position `(px, py)` against the menu rectangle defined
    /// by `(self.x, self.y, menu_w, item_count * row_h)`.
    /// Returns `null` when closed, out of bounds, or hovering a disabled item.
    pub fn hitTestItem(self: *const ContextMenuState, px: f32, py: f32, menu_w: f32, row_h: f32) ?ContextAction {
        if (!self.open or self.item_count == 0 or menu_w <= 0 or row_h <= 0) return null;
        if (px < self.x or px >= self.x + menu_w) return null;
        if (py < self.y) return null;

        const rel_y = py - self.y;
        const count = @min(self.item_count, self.items.len);
        const total_h = @as(f32, @floatFromInt(count)) * row_h;
        if (rel_y >= total_h) return null;

        const idx: usize = @intFromFloat(@floor(rel_y / row_h));
        if (idx >= count) return null;

        const item = self.items[idx];
        if (!item.enabled) return null;
        return item.action;
    }

    /// Dismiss the menu and clear target metadata.
    pub fn close(self: *ContextMenuState) void {
        self.open = false;
        self.link_uri_len = 0;
        self.image_uri_len = 0;
        self.has_selection = false;
        self.item_count = 0;
    }
};

test "context_menu: link hit populates link, editing, and page actions" {
    var menu: ContextMenuState = .{};
    menu.openForHit(120, 80, "https://example.com/page", "", false, true, false);

    try std.testing.expect(menu.open);
    try std.testing.expectEqual(@as(f32, 120), menu.x);
    try std.testing.expectEqual(@as(f32, 80), menu.y);
    try std.testing.expectEqualStrings("https://example.com/page", menu.linkUri());
    try std.testing.expectEqualStrings("", menu.imageUri());
    try std.testing.expect(!menu.has_selection);

    const items = menu.activeItems();
    // 4 link + 2 edit (paste, select_all) + 6 page (back, forward, reload, view_source, print_page, inspect) = 12
    try std.testing.expectEqual(@as(usize, 12), items.len);
    try std.testing.expectEqual(ContextAction.open_link_new_tab, items[0].action);
    try std.testing.expectEqual(ContextAction.open_link_bg_tab, items[1].action);
    try std.testing.expectEqual(ContextAction.open_link_private_tab, items[2].action);
    try std.testing.expectEqual(ContextAction.copy_link, items[3].action);
    try std.testing.expectEqual(ContextAction.paste, items[4].action);
    try std.testing.expectEqual(ContextAction.select_all, items[5].action);
    try std.testing.expectEqual(ContextAction.back, items[6].action);
    try std.testing.expect(items[6].enabled);
    try std.testing.expectEqual(ContextAction.forward, items[7].action);
    try std.testing.expect(!items[7].enabled);
    try std.testing.expectEqual(ContextAction.reload, items[8].action);
    try std.testing.expectEqual(ContextAction.view_source, items[9].action);
    try std.testing.expectEqual(ContextAction.print_page, items[10].action);
    try std.testing.expectEqual(ContextAction.inspect, items[11].action);
}

test "context_menu: image hit populates image, selection, editing, and clamps long URIs" {
    var menu: ContextMenuState = .{};
    var long_uri: [MAX_URI_LEN + 64]u8 = @splat('a');
    menu.openForHit(10, 20, "", &long_uri, true, false, true);

    try std.testing.expectEqual(@as(usize, MAX_URI_LEN), menu.imageUri().len);
    const items = menu.activeItems();
    // 3 image + 4 edit (copy_text, cut, paste, select_all) + 6 page = 13
    try std.testing.expectEqual(@as(usize, 13), items.len);
    try std.testing.expectEqual(ContextAction.open_image_new_tab, items[0].action);
    try std.testing.expectEqual(ContextAction.save_image, items[1].action);
    try std.testing.expectEqual(ContextAction.copy_image_addr, items[2].action);
    try std.testing.expectEqual(ContextAction.copy_text, items[3].action);
    try std.testing.expectEqual(ContextAction.cut, items[4].action);
    try std.testing.expectEqual(ContextAction.paste, items[5].action);
    try std.testing.expectEqual(ContextAction.select_all, items[6].action);
    try std.testing.expectEqual(ContextAction.back, items[7].action);
    try std.testing.expect(!items[7].enabled);
    try std.testing.expectEqual(ContextAction.forward, items[8].action);
    try std.testing.expect(items[8].enabled);
    try std.testing.expectEqual(ContextAction.reload, items[9].action);
    try std.testing.expectEqual(ContextAction.view_source, items[10].action);
    try std.testing.expectEqual(ContextAction.print_page, items[11].action);
    try std.testing.expectEqual(ContextAction.inspect, items[12].action);
}

test "context_menu: plain page hit and full combined hit without truncation" {
    var menu: ContextMenuState = .{};
    menu.openForHit(0, 0, "", "", false, false, false);

    const plain = menu.activeItems();
    // 2 edit (paste, select_all) + 6 page = 8
    try std.testing.expectEqual(@as(usize, 8), plain.len);
    try std.testing.expectEqual(ContextAction.paste, plain[0].action);
    try std.testing.expectEqual(ContextAction.select_all, plain[1].action);
    try std.testing.expectEqual(ContextAction.back, plain[2].action);
    try std.testing.expectEqual(ContextAction.forward, plain[3].action);
    try std.testing.expectEqual(ContextAction.reload, plain[4].action);
    try std.testing.expectEqual(ContextAction.view_source, plain[5].action);
    try std.testing.expectEqual(ContextAction.print_page, plain[6].action);
    try std.testing.expectEqual(ContextAction.inspect, plain[7].action);

    menu.openForHit(50, 60, "https://a.example", "https://a.example/img.png", true, true, true);
    // 4 link + 3 image + 4 edit + 6 page = 17 (fits within MAX_MENU_ITEMS = 20)
    try std.testing.expectEqual(@as(usize, 17), menu.activeItems().len);
    try std.testing.expectEqual(ContextAction.inspect, menu.activeItems()[16].action);
}

test "context_menu: hitTestItem respects bounds, disabled rows, and invalid dimensions" {
    var menu: ContextMenuState = .{};
    menu.openForHit(100, 200, "https://example.com", "", false, false, true);
    const w: f32 = 180;
    const h: f32 = 28;

    // Row 0: open_link_new_tab (enabled)
    try std.testing.expectEqual(ContextAction.open_link_new_tab, menu.hitTestItem(100, 200, w, h).?);
    try std.testing.expectEqual(ContextAction.open_link_new_tab, menu.hitTestItem(279, 227, w, h).?);
    // Row 1: open_link_bg_tab (enabled)
    try std.testing.expectEqual(ContextAction.open_link_bg_tab, menu.hitTestItem(150, 200 + 1 * h + 1, w, h).?);
    // Row 6: back (disabled) -> null
    try std.testing.expect(menu.hitTestItem(150, 200 + 6 * h + 10, w, h) == null);
    // Row 7: forward (enabled)
    try std.testing.expectEqual(ContextAction.forward, menu.hitTestItem(150, 200 + 7 * h + 1, w, h).?);
    // Row 11: inspect (enabled)
    try std.testing.expectEqual(ContextAction.inspect, menu.hitTestItem(150, 200 + 11 * h + 14, w, h).?);

    // Out of bounds
    try std.testing.expect(menu.hitTestItem(99, 205, w, h) == null);
    try std.testing.expect(menu.hitTestItem(280, 205, w, h) == null);
    try std.testing.expect(menu.hitTestItem(150, 199, w, h) == null);
    try std.testing.expect(menu.hitTestItem(150, 200 + 12 * h, w, h) == null);

    // Non-positive dimensions
    try std.testing.expect(menu.hitTestItem(110, 210, 0, h) == null);
    try std.testing.expect(menu.hitTestItem(110, 210, w, -1) == null);
}

test "context_menu: close resets state and blocks hit-testing" {
    var menu: ContextMenuState = .{};
    menu.openForHit(10, 20, "https://example.com", "https://example.com/i.png", true, true, true);
    try std.testing.expect(menu.open);

    menu.close();
    try std.testing.expect(!menu.open);
    try std.testing.expectEqual(@as(usize, 0), menu.activeItems().len);
    try std.testing.expectEqualStrings("", menu.linkUri());
    try std.testing.expectEqualStrings("", menu.imageUri());
    try std.testing.expect(!menu.has_selection);
    try std.testing.expect(menu.hitTestItem(15, 25, 160, 24) == null);
}
