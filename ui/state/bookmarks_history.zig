const std = @import("std");
const storage_ffi = @import("storage_ffi.zig");
const types = @import("types.zig");
const url_nav = @import("url_nav.zig");

const MAX_URL_LEN = types.MAX_URL_LEN;
const warnUrlTruncation = types.warnUrlTruncation;
const AutocompleteItem = types.AutocompleteItem;
const isStartPage = url_nav.isStartPage;
const isInternalPage = url_nav.isInternalPage;
const ZawraHistoryEntry = storage_ffi.ZawraHistoryEntry;
const getRecentHistoryEntries = storage_ffi.getRecentHistoryEntries;
const clearHistoryStorage = storage_ffi.clearHistoryStorage;
const clearHistoryLastHourStorage = storage_ffi.clearHistoryLastHourStorage;
const deleteHistoryUrlStorage = storage_ffi.deleteHistoryUrlStorage;
const addBookmarkStorage = storage_ffi.addBookmarkStorage;
const removeBookmarkStorage = storage_ffi.removeBookmarkStorage;
const isBookmarkedStorage = storage_ffi.isBookmarkedStorage;
const listBookmarksStorage = storage_ffi.listBookmarksStorage;
const freeStorageBuffer = storage_ffi.freeStorageBuffer;

pub const HistoryEntryItem = struct {
    title: []const u8,
    url: []const u8,
    visit_time: u64 = 0,
    hovered: bool = false,
};

pub const BookmarkEntry = struct {
    title: []const u8,
    url: []const u8,
    created_at: u64 = 0,
    hovered: bool = false,
    delete_hovered: bool = false,
};

pub fn toggleHistory(self: anytype) void {
    self.history_open = !self.history_open;
    if (self.history_open) {
        loadRecentHistory(self);
    }
    self.ui_dirty = true;
    self.recomputeLayout();
}

pub fn toggleSidebar(self: anytype) void {
    self.sidebar_collapsed = !self.sidebar_collapsed;
    if (self.sidebar_collapsed) {
        const on_start = if (self.getActiveTabConst()) |tab| isStartPage(tab.getUrl()) else true;
        self.focus = if (on_start) .search_hud else .none;
        self.omnibar.focused = false;
        self.find_open = false;
        clearAutocomplete(self);
    }
    self.ui_dirty = true;
    self.recomputeLayout();
}

pub fn loadRecentHistory(self: anytype) void {
    _ = self.history_arena.reset(.retain_capacity);
    self.history_items.clearRetainingCapacity();
    const arena = self.history_arena.allocator();

    var entries: [16]ZawraHistoryEntry = undefined;
    const count = getRecentHistoryEntries(&entries, 16);
    const safe_count = @min(count, entries.len);
    for (entries[0..safe_count]) |entry| {
        const title_len = @min(entry.title_len, entry.title.len);
        const url_len = @min(entry.url_len, entry.url.len);
        const title_slice = entry.title[0..title_len];
        const url_slice = entry.url[0..url_len];
        const title = arena.dupe(u8, title_slice) catch "";
        const url = arena.dupe(u8, url_slice) catch "";
        self.history_items.append(self.allocator, HistoryEntryItem{
            .title = title,
            .url = url,
            .visit_time = entry.visit_time,
            .hovered = false,
        }) catch |err| {
            std.debug.print("[ZAWRA-STATE] loadRecentHistory append failed: {}\n", .{err});
            break;
        };
    }
}

pub fn clearHistory(self: anytype) void {
    _ = clearHistoryStorage();
    _ = self.history_arena.reset(.retain_capacity);
    self.history_items.clearRetainingCapacity();
    self.ui_dirty = true;
    self.recomputeLayout();
}

pub fn clearHistoryLastHour(self: anytype) void {
    _ = clearHistoryLastHourStorage();
    loadRecentHistory(self);
    self.ui_dirty = true;
    self.recomputeLayout();
}

pub fn deleteHistoryItem(self: anytype, idx: usize) void {
    if (idx >= self.history_items.items.len) return;
    const url = self.history_items.items[idx].url;
    var buf: [2048]u8 = undefined;
    const n = @min(url.len, buf.len - 1);
    @memcpy(buf[0..n], url[0..n]);
    buf[n] = 0;
    _ = deleteHistoryUrlStorage(@ptrCast(&buf[0]));
    loadRecentHistory(self);
    self.ui_dirty = true;
    self.recomputeLayout();
}

pub fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var matched = true;
        for (needle, 0..) |nc, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(nc)) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

pub fn matchesBookmarkFilter(self: anytype, item: BookmarkEntry) bool {
    const q = std.mem.trim(u8, self.bookmarks_search_input.getText(), " \t\r\n");
    if (q.len == 0) return true;
    return containsAsciiIgnoreCase(item.title, q) or containsAsciiIgnoreCase(item.url, q);
}

pub fn refreshBookmarkStatus(self: anytype) void {
    const active_tab = self.getActiveTabConst() orelse {
        self.is_current_bookmarked = false;
        return;
    };
    const url = active_tab.getUrl();
    if (isInternalPage(url)) {
        self.is_current_bookmarked = false;
        return;
    }
    var c_url: [MAX_URL_LEN + 1:0]u8 = undefined;
    warnUrlTruncation("refreshBookmarkStatus c_url", url.len, MAX_URL_LEN);
    const n = @min(url.len, MAX_URL_LEN);
    @memcpy(c_url[0..n], url[0..n]);
    c_url[n] = 0;
    self.is_current_bookmarked = (isBookmarkedStorage(&c_url) != 0);
}

pub fn loadBookmarks(self: anytype) void {
    _ = self.bookmarks_arena.reset(.retain_capacity);
    self.bookmarks.clearRetainingCapacity();
    const arena = self.bookmarks_arena.allocator();

    var raw_ptr: ?[*]u8 = null;
    var raw_len: usize = 0;
    if (listBookmarksStorage(&raw_ptr, &raw_len) != 0) return;
    const ptr = raw_ptr orelse return;
    defer freeStorageBuffer(ptr, raw_len);
    if (raw_len == 0) return;

    const data = ptr[0..raw_len];
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var cols = std.mem.splitScalar(u8, line, '\t');
        const url_raw = cols.next() orelse continue;
        if (url_raw.len == 0) continue;
        const title_raw = cols.next() orelse url_raw;
        const created_raw = cols.next() orelse "0";

        const url_copy = arena.dupe(u8, url_raw) catch continue;
        const title_copy = arena.dupe(u8, if (title_raw.len > 0) title_raw else url_raw) catch continue;
        const created_at = std.fmt.parseInt(u64, created_raw, 10) catch 0;

        self.bookmarks.append(self.allocator, BookmarkEntry{
            .title = title_copy,
            .url = url_copy,
            .created_at = created_at,
            .hovered = false,
            .delete_hovered = false,
        }) catch {
            break;
        };
    }
}

pub fn toggleBookmark(self: anytype) void {
    const active_tab = self.getActiveTabConst() orelse return;
    const url = active_tab.getUrl();
    if (isInternalPage(url)) return;

    var c_url: [MAX_URL_LEN + 1:0]u8 = undefined;
    warnUrlTruncation("toggleBookmark c_url", url.len, MAX_URL_LEN);
    const u_len = @min(url.len, MAX_URL_LEN);
    @memcpy(c_url[0..u_len], url[0..u_len]);
    c_url[u_len] = 0;

    if (self.is_current_bookmarked) {
        _ = removeBookmarkStorage(&c_url);
    } else {
        const title = active_tab.getTitle();
        var c_title: [256:0]u8 = undefined;
        const t_len = @min(title.len, 255);
        @memcpy(c_title[0..t_len], title[0..t_len]);
        c_title[t_len] = 0;
        _ = addBookmarkStorage(&c_url, &c_title);
    }

    refreshBookmarkStatus(self);
    loadBookmarks(self);
    self.ui_dirty = true;
    self.recomputeLayout();
}

pub fn deleteBookmarkByUrl(self: anytype, url: []const u8) void {
    if (url.len == 0) return;
    var c_url: [MAX_URL_LEN + 1:0]u8 = undefined;
    warnUrlTruncation("deleteBookmarkByUrl c_url", url.len, MAX_URL_LEN);
    const n = @min(url.len, MAX_URL_LEN);
    @memcpy(c_url[0..n], url[0..n]);
    c_url[n] = 0;
    _ = removeBookmarkStorage(&c_url);
    refreshBookmarkStatus(self);
    loadBookmarks(self);
    self.ui_dirty = true;
    self.recomputeLayout();
}

pub fn clearAutocomplete(self: anytype) void {
    self.autocomplete_count = 0;
    self.autocomplete_selected = null;
    self.autocomplete_hovered = null;
}

pub fn autocompleteHasUrl(self: anytype, url: []const u8) bool {
    for (0..self.autocomplete_count) |i| {
        if (std.ascii.eqlIgnoreCase(self.autocomplete_items[i].getUrl(), url)) {
            return true;
        }
    }
    return false;
}

pub fn updateAutocomplete(self: anytype) void {
    clearAutocomplete(self);
    if (!self.omnibar.focused or self.omnibar.len == 0) {
        self.recomputeLayout();
        return;
    }
    const query = std.mem.trim(u8, self.omnibar.getText(), " \t\r\n");
    if (query.len == 0) {
        self.recomputeLayout();
        return;
    }

    for (self.bookmarks.items) |bm| {
        if (self.autocomplete_count >= self.autocomplete_items.len) break;
        if (bm.url.len == 0) continue;
        if (containsAsciiIgnoreCase(bm.title, query) or containsAsciiIgnoreCase(bm.url, query)) {
            if (!autocompleteHasUrl(self, bm.url)) {
                var item = AutocompleteItem{ .source = .bookmark };
                item.setTitle(bm.title);
                item.setUrl(bm.url);
                self.autocomplete_items[self.autocomplete_count] = item;
                self.autocomplete_count += 1;
            }
        }
    }

    for (self.history_items.items) |hist| {
        if (self.autocomplete_count >= self.autocomplete_items.len) break;
        if (hist.url.len == 0) continue;
        if (containsAsciiIgnoreCase(hist.title, query) or containsAsciiIgnoreCase(hist.url, query)) {
            if (!autocompleteHasUrl(self, hist.url)) {
                var item = AutocompleteItem{ .source = .history };
                item.setTitle(hist.title);
                item.setUrl(hist.url);
                self.autocomplete_items[self.autocomplete_count] = item;
                self.autocomplete_count += 1;
            }
        }
    }
    self.recomputeLayout();
}
