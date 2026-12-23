const std = @import("std");
const wpe = @import("../webview.zig");
const types = @import("types.zig");
const url_nav = @import("url_nav.zig");

const MAX_URL_LEN = types.MAX_URL_LEN;
const warnUrlTruncation = types.warnUrlTruncation;
const isStartPage = url_nav.isStartPage;
const isHistoryPage = url_nav.isHistoryPage;
const isBookmarksPage = url_nav.isBookmarksPage;
const isSettingsPage = url_nav.isSettingsPage;
const isInternalPage = url_nav.isInternalPage;
const isNativeInternalPage = url_nav.isNativeInternalPage;

pub const TabItem = struct {
    id: u32,
    title_buf: [128]u8 = @splat(0),
    title_len: usize = 0,
    url_buf: [MAX_URL_LEN]u8 = @splat(0),
    url_len: usize = 0,
    active: bool = false,
    is_private: bool = false,
    hovered: bool = false,
    close_hovered: bool = false,
    has_favicon: bool = false,
    is_pinned: bool = false,
    is_muted: bool = false,
    is_playing_audio: bool = false,
    favicon_gen: u32 = 0,
    favicon_rgba: [32 * 32 * 4]u8 = @splat(0),

    pub fn getTitle(self: *const TabItem) []const u8 {
        if (self.title_len == 0) return "New Tab";
        return self.title_buf[0..self.title_len];
    }

    pub fn getUrl(self: *const TabItem) []const u8 {
        if (self.url_len == 0) return "zawra://start";
        return self.url_buf[0..self.url_len];
    }

    pub fn setTitle(self: *TabItem, new_title: []const u8) void {
        const copy_len = @min(new_title.len, self.title_buf.len);
        @memcpy(self.title_buf[0..copy_len], new_title[0..copy_len]);
        self.title_len = copy_len;
    }

    pub fn setUrl(self: *TabItem, new_url: []const u8) void {
        warnUrlTruncation("TabItem.setUrl", new_url.len, self.url_buf.len);
        const copy_len = @min(new_url.len, self.url_buf.len);
        @memcpy(self.url_buf[0..copy_len], new_url[0..copy_len]);
        self.url_len = copy_len;
    }

    pub fn clearFavicon(self: *TabItem) void {
        self.has_favicon = false;
        self.favicon_gen = 0;
    }
};

pub fn getViewportCoords(self: anytype) struct { x: i32, y: i32, w: u32, h: u32 } {
    const vp = self.layout.viewport_rect;
    return .{
        .x = @intFromFloat(vp.x),
        .y = @intFromFloat(vp.y),
        .w = if (vp.w > 0) @intFromFloat(vp.w) else 1,
        .h = if (vp.h > 0) @intFromFloat(vp.h) else 1,
    };
}

pub fn addNewTab(self: anytype) !void {
    self.ui_dirty = true;
    var tab = TabItem{
        .id = self.next_tab_id,
        .active = false,
        .is_private = false,
    };
    tab.setUrl("zawra://start");
    tab.setTitle("New Tab");
    self.next_tab_id += 1;
    try self.tabs.append(self.allocator, tab);
    if (wpe.isInitialized()) {
        const vp = getViewportCoords(self);
        wpe.createTabView(tab.id, vp.x, vp.y, vp.w, vp.h) catch |err| {
            std.debug.print("[ZAWRA-STATE] createTabView({d}) failed: {}\n", .{ tab.id, err });
        };
    }
    setActiveTab(self, self.tabs.items.len - 1);
    self.saveSession();
}

pub fn addNewPrivateTab(self: anytype) !void {
    self.ui_dirty = true;
    var tab = TabItem{
        .id = self.next_tab_id,
        .active = false,
        .is_private = true,
    };
    tab.setUrl("zawra://start");
    tab.setTitle("Private Tab");
    self.next_tab_id += 1;
    try self.tabs.append(self.allocator, tab);
    if (wpe.isInitialized()) {
        const vp = getViewportCoords(self);
        wpe.createTabViewEx(tab.id, true, vp.x, vp.y, vp.w, vp.h) catch |err| {
            std.debug.print("[ZAWRA-STATE] createTabViewEx({d}, true) failed: {}\n", .{ tab.id, err });
        };
    }
    setActiveTab(self, self.tabs.items.len - 1);
}

pub fn openUrlInNewTab(self: anytype, url: []const u8, is_private: bool) !void {
    if (is_private) {
        try addNewPrivateTab(self);
    } else {
        try addNewTab(self);
    }
    if (url.len > 0) {
        self.navigateToUrl(url);
    }
}

pub fn addTab(self: anytype, title: []const u8, url: []const u8) !void {
    self.ui_dirty = true;
    var tab = TabItem{
        .id = self.next_tab_id,
        .active = false,
    };
    tab.setUrl(url);
    tab.setTitle(title);
    self.next_tab_id += 1;
    try self.tabs.append(self.allocator, tab);
    if (wpe.isInitialized()) {
        const vp = getViewportCoords(self);
        wpe.createTabView(tab.id, vp.x, vp.y, vp.w, vp.h) catch |err| {
            std.debug.print("[ZAWRA-STATE] createTabView({d}) failed: {}\n", .{ tab.id, err });
        };
    }
    self.recomputeLayout();
    self.saveSession();
}

pub fn closeTab(self: anytype, index: usize) !void {
    self.ui_dirty = true;
    if (index >= self.tabs.items.len) return;
    const closed_tab_id = self.tabs.items[index].id;
    const was_active = self.tabs.items[index].active;
    if (!self.tabs.items[index].is_private and !isStartPage(self.tabs.items[index].getUrl())) {
        self.closed_tabs.push(self.tabs.items[index].getUrl(), self.tabs.items[index].getTitle());
    }
    wpe.destroyTabView(closed_tab_id);
    _ = self.tabs.orderedRemove(index);

    if (self.tabs.items.len == 0) {
        try addNewTab(self);
    } else if (was_active) {
        const new_active = if (index < self.tabs.items.len) index else self.tabs.items.len - 1;
        setActiveTab(self, new_active);
    } else {
        self.recomputeLayout();
    }
    self.saveSession();
}

pub fn setActiveTab(self: anytype, index: usize) void {
    self.ui_dirty = true;
    if (index >= self.tabs.items.len) return;
    if (self.tabs.items[index].active) return; // Already active: never reload or cancel in-flight navigation
    const vp = getViewportCoords(self);
    for (self.tabs.items, 0..) |*tab, i| {
        tab.active = (i == index);
        if (i == index) {
            self.omnibar.setText(tab.getUrl());
            const is_internal = isNativeInternalPage(tab.getUrl());
            if (is_internal) {
                if (isStartPage(tab.getUrl())) {
                    self.focus = .search_hud;
                } else if (isHistoryPage(tab.getUrl())) {
                    self.focus = .none;
                    self.loadRecentHistory();
                } else if (isBookmarksPage(tab.getUrl())) {
                    self.focus = .none;
                    self.loadBookmarks();
                } else if (isSettingsPage(tab.getUrl())) {
                    self.focus = .none;
                    self.refreshSettingsState();
                } else {
                    self.focus = .none;
                }
                wpe.setActiveTab(tab.id, false, vp.x, vp.y, vp.w, vp.h);
            } else {
                self.focus = .none;
                self.recordLastWebDomain(tab.getUrl());
                wpe.setActiveTab(tab.id, !self.history_open, vp.x, vp.y, vp.w, vp.h);
                self.applySavedZoomForUrl(tab.getUrl());
                if (wpe.isInitialized() and !wpe.tabHasLoaded(tab.id)) {
                    wpe.loadUrl(tab.getUrl());
                }
            }
        }
    }
    self.syncNavState();
    self.refreshBookmarkStatus();
    self.recomputeLayout();
}

pub fn getActiveTab(self: anytype) ?*TabItem {
    for (self.tabs.items) |*tab| {
        if (tab.active) return tab;
    }
    if (self.tabs.items.len > 0) return &self.tabs.items[0];
    return null;
}

pub fn getActiveTabConst(self: anytype) ?*const TabItem {
    for (self.tabs.items) |*tab| {
        if (tab.active) return tab;
    }
    if (self.tabs.items.len > 0) return &self.tabs.items[0];
    return null;
}

pub fn setTabFavicon(self: anytype, tab_index: usize, rgba: *const [32 * 32 * 4]u8) void {
    if (tab_index >= self.tabs.items.len) return;
    var tab = &self.tabs.items[tab_index];
    @memcpy(&tab.favicon_rgba, rgba);
    tab.has_favicon = true;
    tab.favicon_gen = self.next_favicon_gen;
    self.next_favicon_gen +%= 1;
    if (self.next_favicon_gen == 0) self.next_favicon_gen = 1;
    self.ui_dirty = true;
}

pub fn setWindowSize(self: anytype, width: u32, height: u32) void {
    self.window_width = width;
    self.window_height = height;
    self.ui_dirty = true;
    self.recomputeLayout();
}

pub fn toggleTabMute(self: anytype, index: usize) bool {
    if (index >= self.tabs.items.len) return false;
    self.tabs.items[index].is_muted = !self.tabs.items[index].is_muted;
    self.ui_dirty = true;
    return self.tabs.items[index].is_muted;
}

pub fn toggleTabPin(self: anytype, index: usize) usize {
    if (index >= self.tabs.items.len) return index;
    const tab = self.tabs.items[index];
    const new_pinned = !tab.is_pinned;

    // Count other pinned tabs so pinned tabs stay grouped at the front:
    // - pinning places the tab right after existing pinned tabs
    // - unpinning places the tab right after remaining pinned tabs
    var target: usize = 0;
    for (self.tabs.items, 0..) |item, i| {
        if (i != index and item.is_pinned) {
            target += 1;
        }
    }

    var moved = tab;
    moved.is_pinned = new_pinned;

    if (target < index) {
        var i = index;
        while (i > target) : (i -= 1) {
            self.tabs.items[i] = self.tabs.items[i - 1];
        }
    } else if (target > index) {
        var i = index;
        while (i < target) : (i += 1) {
            self.tabs.items[i] = self.tabs.items[i + 1];
        }
    }
    self.tabs.items[target] = moved;

    self.ui_dirty = true;
    self.recomputeLayout();
    self.saveSession();
    return target;
}

pub fn moveTab(self: anytype, from_index: usize, to_index: usize) usize {
    const len = self.tabs.items.len;
    if (from_index >= len or to_index >= len or from_index == to_index) {
        return from_index;
    }

    var pinned_count: usize = 0;
    for (self.tabs.items) |item| {
        if (item.is_pinned) {
            pinned_count += 1;
        }
    }

    const moving_pinned = self.tabs.items[from_index].is_pinned;
    const min_target: usize = if (moving_pinned) 0 else pinned_count;
    const max_target: usize = if (moving_pinned) pinned_count - 1 else len - 1;
    const target = std.math.clamp(to_index, min_target, max_target);

    if (target == from_index) return from_index;

    const moved = self.tabs.items[from_index];
    if (target < from_index) {
        var i = from_index;
        while (i > target) : (i -= 1) {
            self.tabs.items[i] = self.tabs.items[i - 1];
        }
    } else {
        var i = from_index;
        while (i < target) : (i += 1) {
            self.tabs.items[i] = self.tabs.items[i + 1];
        }
    }
    self.tabs.items[target] = moved;

    self.ui_dirty = true;
    self.recomputeLayout();
    self.saveSession();
    return target;
}

pub fn duplicateTab(self: anytype, index: usize) !void {
    if (index >= self.tabs.items.len) return;
    const src = &self.tabs.items[index];
    const is_private = src.is_private;

    var url_buf: [MAX_URL_LEN]u8 = @splat(0);
    const src_url = src.getUrl();
    const url_len = @min(src_url.len, url_buf.len);
    @memcpy(url_buf[0..url_len], src_url[0..url_len]);

    var title_buf: [128]u8 = @splat(0);
    const src_title = src.getTitle();
    const title_len = @min(src_title.len, title_buf.len);
    @memcpy(title_buf[0..title_len], src_title[0..title_len]);

    try openUrlInNewTab(self, url_buf[0..url_len], is_private);
    if (self.tabs.items.len > 0) {
        self.tabs.items[self.tabs.items.len - 1].setTitle(title_buf[0..title_len]);
    }
    self.ui_dirty = true;
}

const MockTabState = struct {
    allocator: std.mem.Allocator,
    tabs: std.ArrayList(TabItem),
    next_tab_id: u32 = 1,
    ui_dirty: bool = false,
    layout_count: usize = 0,
    save_count: usize = 0,
    last_nav_len: usize = 0,
    last_nav_buf: [MAX_URL_LEN]u8 = @splat(0),
    focus: enum { none, search_hud } = .none,
    history_open: bool = false,
    layout: struct {
        viewport_rect: struct { x: f32, y: f32, w: f32, h: f32 } = .{ .x = 0, .y = 0, .w = 800, .h = 600 },
    } = .{},
    omnibar: struct {
        buf: [MAX_URL_LEN]u8 = @splat(0),
        len: usize = 0,
        pub fn setText(o: *@This(), text: []const u8) void {
            const n = @min(text.len, o.buf.len);
            @memcpy(o.buf[0..n], text[0..n]);
            o.len = n;
        }
    } = .{},
    closed_tabs: struct {
        count: usize = 0,
        pub fn push(c: *@This(), _: []const u8, _: []const u8) void {
            c.count += 1;
        }
    } = .{},

    fn init(allocator: std.mem.Allocator) MockTabState {
        return .{
            .allocator = allocator,
            .tabs = .empty,
        };
    }

    fn deinit(s: *MockTabState) void {
        s.tabs.deinit(s.allocator);
    }

    pub fn recomputeLayout(s: *MockTabState) void {
        s.layout_count += 1;
    }

    pub fn saveSession(s: *MockTabState) void {
        s.save_count += 1;
    }

    pub fn navigateToUrl(s: *MockTabState, url: []const u8) void {
        const n = @min(url.len, s.last_nav_buf.len);
        @memcpy(s.last_nav_buf[0..n], url[0..n]);
        s.last_nav_len = n;
        if (s.tabs.items.len > 0) {
            s.tabs.items[s.tabs.items.len - 1].setUrl(url);
        }
    }

    pub fn loadRecentHistory(_: *MockTabState) void {}
    pub fn loadBookmarks(_: *MockTabState) void {}
    pub fn refreshSettingsState(_: *MockTabState) void {}
    pub fn recordLastWebDomain(_: *MockTabState, _: []const u8) void {}
    pub fn applySavedZoomForUrl(_: *MockTabState, _: []const u8) void {}
    pub fn syncNavState(_: *MockTabState) void {}
    pub fn refreshBookmarkStatus(_: *MockTabState) void {}
};

test "TabItem ergonomics defaults" {
    const tab = TabItem{ .id = 42 };
    try std.testing.expect(!tab.is_pinned);
    try std.testing.expect(!tab.is_muted);
    try std.testing.expect(!tab.is_playing_audio);
}

test "toggleTabMute flips state and bounds-checks" {
    var st = MockTabState.init(std.testing.allocator);
    defer st.deinit();

    // Out-of-bounds on empty list
    try std.testing.expect(!toggleTabMute(&st, 0));
    try std.testing.expect(!st.ui_dirty);

    try st.tabs.append(st.allocator, .{ .id = 1 });
    try std.testing.expect(toggleTabMute(&st, 0));
    try std.testing.expect(st.tabs.items[0].is_muted);
    try std.testing.expect(st.ui_dirty);

    st.ui_dirty = false;
    try std.testing.expect(!toggleTabMute(&st, 0));
    try std.testing.expect(!st.tabs.items[0].is_muted);
    try std.testing.expect(st.ui_dirty);

    // Out-of-bounds past end
    st.ui_dirty = false;
    try std.testing.expect(!toggleTabMute(&st, 5));
    try std.testing.expect(!st.ui_dirty);
}

test "toggleTabPin groups pinned tabs at front and unpins cleanly" {
    var st = MockTabState.init(std.testing.allocator);
    defer st.deinit();

    // Out-of-bounds returns original index
    try std.testing.expectEqual(@as(usize, 3), toggleTabPin(&st, 3));

    try st.tabs.append(st.allocator, .{ .id = 10 });
    try st.tabs.append(st.allocator, .{ .id = 20 });
    try st.tabs.append(st.allocator, .{ .id = 30 });
    try st.tabs.append(st.allocator, .{ .id = 40 });

    // Pin tab 30 (index 2) -> moves to index 0
    try std.testing.expectEqual(@as(usize, 0), toggleTabPin(&st, 2));
    try std.testing.expectEqual(@as(u32, 30), st.tabs.items[0].id);
    try std.testing.expect(st.tabs.items[0].is_pinned);
    try std.testing.expectEqual(@as(u32, 10), st.tabs.items[1].id);
    try std.testing.expectEqual(@as(u32, 20), st.tabs.items[2].id);
    try std.testing.expectEqual(@as(u32, 40), st.tabs.items[3].id);
    try std.testing.expect(st.ui_dirty);
    try std.testing.expectEqual(@as(usize, 1), st.layout_count);
    try std.testing.expectEqual(@as(usize, 1), st.save_count);

    // Pin tab 40 (index 3) -> moves to index 1 (right after pinned tab 30)
    try std.testing.expectEqual(@as(usize, 1), toggleTabPin(&st, 3));
    try std.testing.expectEqual(@as(u32, 30), st.tabs.items[0].id);
    try std.testing.expectEqual(@as(u32, 40), st.tabs.items[1].id);
    try std.testing.expect(st.tabs.items[1].is_pinned);
    try std.testing.expectEqual(@as(u32, 10), st.tabs.items[2].id);
    try std.testing.expectEqual(@as(u32, 20), st.tabs.items[3].id);

    // Unpin tab 30 (index 0) -> moves to index 1 (right after remaining pinned tab 40)
    try std.testing.expectEqual(@as(usize, 1), toggleTabPin(&st, 0));
    try std.testing.expectEqual(@as(u32, 40), st.tabs.items[0].id);
    try std.testing.expect(st.tabs.items[0].is_pinned);
    try std.testing.expectEqual(@as(u32, 30), st.tabs.items[1].id);
    try std.testing.expect(!st.tabs.items[1].is_pinned);
    try std.testing.expectEqual(@as(u32, 10), st.tabs.items[2].id);
    try std.testing.expectEqual(@as(u32, 20), st.tabs.items[3].id);

    // Closing a pinned tab still works cleanly
    try closeTab(&st, 0);
    try std.testing.expectEqual(@as(usize, 3), st.tabs.items.len);
    try std.testing.expectEqual(@as(u32, 30), st.tabs.items[0].id);
}

test "duplicateTab copies url, title, and privacy state" {
    var st = MockTabState.init(std.testing.allocator);
    defer st.deinit();

    // Out-of-bounds is a no-op
    try duplicateTab(&st, 0);
    try std.testing.expectEqual(@as(usize, 0), st.tabs.items.len);

    var src = TabItem{ .id = 1, .is_private = true };
    src.setUrl("https://example.com/page");
    src.setTitle("Example Page");
    try st.tabs.append(st.allocator, src);

    st.ui_dirty = false;
    try duplicateTab(&st, 0);
    try std.testing.expectEqual(@as(usize, 2), st.tabs.items.len);
    try std.testing.expectEqualStrings("https://example.com/page", st.tabs.items[1].getUrl());
    try std.testing.expectEqualStrings("Example Page", st.tabs.items[1].getTitle());
    try std.testing.expect(st.tabs.items[1].is_private);
    try std.testing.expect(st.ui_dirty);
}

test "moveTab reorders within unpinned and pinned groups and clamps boundary" {
    var st = MockTabState.init(std.testing.allocator);
    defer st.deinit();

    // Empty / out-of-bounds no-ops
    try std.testing.expectEqual(@as(usize, 0), moveTab(&st, 0, 1));
    try std.testing.expect(!st.ui_dirty);
    try std.testing.expectEqual(@as(usize, 0), st.layout_count);
    try std.testing.expectEqual(@as(usize, 0), st.save_count);

    try st.tabs.append(st.allocator, .{ .id = 1, .is_pinned = true });
    try st.tabs.append(st.allocator, .{ .id = 2, .is_pinned = true });
    try st.tabs.append(st.allocator, .{ .id = 10 });
    try st.tabs.append(st.allocator, .{ .id = 20 });
    try st.tabs.append(st.allocator, .{ .id = 30 });

    // Same-index and out-of-bounds are no-ops
    try std.testing.expectEqual(@as(usize, 2), moveTab(&st, 2, 2));
    try std.testing.expectEqual(@as(usize, 2), moveTab(&st, 2, 9));
    try std.testing.expectEqual(@as(usize, 9), moveTab(&st, 9, 1));
    try std.testing.expect(!st.ui_dirty);

    // Move unpinned forward: index 2 (id 10) -> index 4
    try std.testing.expectEqual(@as(usize, 4), moveTab(&st, 2, 4));
    try std.testing.expectEqual(@as(u32, 20), st.tabs.items[2].id);
    try std.testing.expectEqual(@as(u32, 30), st.tabs.items[3].id);
    try std.testing.expectEqual(@as(u32, 10), st.tabs.items[4].id);
    try std.testing.expect(st.ui_dirty);
    try std.testing.expectEqual(@as(usize, 1), st.layout_count);
    try std.testing.expectEqual(@as(usize, 1), st.save_count);

    // Move unpinned backward: index 4 (id 10) -> index 3
    try std.testing.expectEqual(@as(usize, 3), moveTab(&st, 4, 3));
    try std.testing.expectEqual(@as(u32, 20), st.tabs.items[2].id);
    try std.testing.expectEqual(@as(u32, 10), st.tabs.items[3].id);
    try std.testing.expectEqual(@as(u32, 30), st.tabs.items[4].id);

    // Move pinned forward: index 0 (id 1) -> index 1
    try std.testing.expectEqual(@as(usize, 1), moveTab(&st, 0, 1));
    try std.testing.expectEqual(@as(u32, 2), st.tabs.items[0].id);
    try std.testing.expectEqual(@as(u32, 1), st.tabs.items[1].id);

    // Move pinned backward: index 1 (id 1) -> index 0
    try std.testing.expectEqual(@as(usize, 0), moveTab(&st, 1, 0));
    try std.testing.expectEqual(@as(u32, 1), st.tabs.items[0].id);
    try std.testing.expectEqual(@as(u32, 2), st.tabs.items[1].id);

    // Clamp pinned moving into unpinned range: index 0 (id 1) -> 4 clamps to 1
    try std.testing.expectEqual(@as(usize, 1), moveTab(&st, 0, 4));
    try std.testing.expectEqual(@as(u32, 2), st.tabs.items[0].id);
    try std.testing.expectEqual(@as(u32, 1), st.tabs.items[1].id);
    try std.testing.expect(st.tabs.items[0].is_pinned);
    try std.testing.expect(st.tabs.items[1].is_pinned);
    try std.testing.expectEqual(@as(u32, 20), st.tabs.items[2].id);

    // Clamp unpinned moving into pinned range: index 4 (id 30) -> 0 clamps to 2
    try std.testing.expectEqual(@as(usize, 2), moveTab(&st, 4, 0));
    try std.testing.expectEqual(@as(u32, 2), st.tabs.items[0].id);
    try std.testing.expectEqual(@as(u32, 1), st.tabs.items[1].id);
    try std.testing.expectEqual(@as(u32, 30), st.tabs.items[2].id);
    try std.testing.expect(!st.tabs.items[2].is_pinned);
    try std.testing.expectEqual(@as(u32, 20), st.tabs.items[3].id);
    try std.testing.expectEqual(@as(u32, 10), st.tabs.items[4].id);

    // Unpinned at boundary clamping to pinned index is a no-op
    st.ui_dirty = false;
    const prev_layout = st.layout_count;
    const prev_save = st.save_count;
    try std.testing.expectEqual(@as(usize, 2), moveTab(&st, 2, 0));
    try std.testing.expect(!st.ui_dirty);
    try std.testing.expectEqual(prev_layout, st.layout_count);
    try std.testing.expectEqual(prev_save, st.save_count);
}
