//! Zawra Browser — Context Menu State & Hit-Testing
//!
//! Pure-Zig model for right-click context menus over WebKit hit-test results.
//! Supports bounded URI storage, dynamic item population based on hit target,
//! row hit-testing, and clean dismissal with zero heap allocations.

const std = @import("std");

pub const MAX_URI_LEN: usize = 1024;
pub const MAX_MENU_ITEMS: usize = 8;

pub const ContextAction = enum {
    back,
    forward,
    reload,
    open_link_new_tab,
    copy_link,
    save_image,
    copy_text,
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
    /// hit-test target (link, image, selection, and page navigation actions).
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
            self.appendItem(.{ .action = .copy_link, .label = "Copy Link Address", .enabled = true });
        }
        if (self.image_uri_len > 0) {
            self.appendItem(.{ .action = .save_image, .label = "Save Image As", .enabled = true });
        }
        if (has_selection) {
            self.appendItem(.{ .action = .copy_text, .label = "Copy", .enabled = true });
        }

        self.appendItem(.{ .action = .back, .label = "Back", .enabled = can_go_back });
        self.appendItem(.{ .action = .forward, .label = "Forward", .enabled = can_go_forward });
        self.appendItem(.{ .action = .reload, .label = "Reload", .enabled = true });
        self.appendItem(.{ .action = .inspect, .label = "Inspect Element", .enabled = true });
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

test "context_menu: link hit populates link and navigation actions" {
    var menu: ContextMenuState = .{};
    menu.openForHit(120, 80, "https://example.com/page", "", false, true, false);

    try std.testing.expect(menu.open);
    try std.testing.expectEqual(@as(f32, 120), menu.x);
    try std.testing.expectEqual(@as(f32, 80), menu.y);
    try std.testing.expectEqualStrings("https://example.com/page", menu.linkUri());
    try std.testing.expectEqualStrings("", menu.imageUri());
    try std.testing.expect(!menu.has_selection);

    const items = menu.activeItems();
    try std.testing.expectEqual(@as(usize, 6), items.len);
    try std.testing.expectEqual(ContextAction.open_link_new_tab, items[0].action);
    try std.testing.expectEqual(ContextAction.copy_link, items[1].action);
    try std.testing.expectEqual(ContextAction.back, items[2].action);
    try std.testing.expect(items[2].enabled);
    try std.testing.expectEqual(ContextAction.forward, items[3].action);
    try std.testing.expect(!items[3].enabled);
    try std.testing.expectEqual(ContextAction.reload, items[4].action);
    try std.testing.expectEqual(ContextAction.inspect, items[5].action);
}

test "context_menu: image hit populates save_image and clamps long URIs" {
    var menu: ContextMenuState = .{};
    var long_uri: [MAX_URI_LEN + 64]u8 = @splat('a');
    menu.openForHit(10, 20, "", &long_uri, true, false, true);

    try std.testing.expectEqual(@as(usize, MAX_URI_LEN), menu.imageUri().len);
    const items = menu.activeItems();
    try std.testing.expectEqual(@as(usize, 6), items.len);
    try std.testing.expectEqual(ContextAction.save_image, items[0].action);
    try std.testing.expectEqual(ContextAction.copy_text, items[1].action);
    try std.testing.expectEqual(ContextAction.back, items[2].action);
    try std.testing.expect(!items[2].enabled);
    try std.testing.expectEqual(ContextAction.forward, items[3].action);
    try std.testing.expect(items[3].enabled);
    try std.testing.expectEqual(ContextAction.reload, items[4].action);
    try std.testing.expectEqual(ContextAction.inspect, items[5].action);
}

test "context_menu: plain page hit and full 8-item hit" {
    var menu: ContextMenuState = .{};
    menu.openForHit(0, 0, "", "", false, false, false);

    const plain = menu.activeItems();
    try std.testing.expectEqual(@as(usize, 4), plain.len);
    try std.testing.expectEqual(ContextAction.back, plain[0].action);
    try std.testing.expectEqual(ContextAction.forward, plain[1].action);
    try std.testing.expectEqual(ContextAction.reload, plain[2].action);
    try std.testing.expectEqual(ContextAction.inspect, plain[3].action);

    menu.openForHit(50, 60, "https://a.example", "https://a.example/img.png", true, true, true);
    try std.testing.expectEqual(@as(usize, MAX_MENU_ITEMS), menu.activeItems().len);
}

test "context_menu: hitTestItem respects bounds, disabled rows, and invalid dimensions" {
    var menu: ContextMenuState = .{};
    menu.openForHit(100, 200, "https://example.com", "", false, false, true);
    const w: f32 = 180;
    const h: f32 = 28;

    // Row 0: open_link_new_tab (enabled)
    try std.testing.expectEqual(ContextAction.open_link_new_tab, menu.hitTestItem(100, 200, w, h).?);
    try std.testing.expectEqual(ContextAction.open_link_new_tab, menu.hitTestItem(279, 227, w, h).?);
    // Row 2: back (disabled) -> null
    try std.testing.expect(menu.hitTestItem(150, 200 + 2 * h + 10, w, h) == null);
    // Row 3: forward (enabled)
    try std.testing.expectEqual(ContextAction.forward, menu.hitTestItem(150, 200 + 3 * h + 1, w, h).?);
    // Row 5: inspect (enabled)
    try std.testing.expectEqual(ContextAction.inspect, menu.hitTestItem(150, 200 + 5 * h + 14, w, h).?);

    // Out of bounds
    try std.testing.expect(menu.hitTestItem(99, 205, w, h) == null);
    try std.testing.expect(menu.hitTestItem(280, 205, w, h) == null);
    try std.testing.expect(menu.hitTestItem(150, 199, w, h) == null);
    try std.testing.expect(menu.hitTestItem(150, 200 + 6 * h, w, h) == null);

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
