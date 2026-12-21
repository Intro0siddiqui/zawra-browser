const std = @import("std");
const wpe = @import("../wpe.zig");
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
