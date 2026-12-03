const std = @import("std");
const builtin = @import("builtin");
const zgraphics = @import("lib");
const wpe = @import("wpe.zig");

pub const ZawraHistoryEntry = extern struct {
    title: [128]u8,
    title_len: u32,
    url: [256]u8,
    url_len: u32,
    visit_time: u64,
};

comptime {
    std.debug.assert(@sizeOf(ZawraHistoryEntry) == 400);
}

extern "c" fn Zawra_GetRecentHistoryEntries(entries_out: [*]ZawraHistoryEntry, max_count: u32) callconv(.c) u32;

var mock_history_count: u32 = 0;
var mock_history_entries: [16]ZawraHistoryEntry = undefined;

fn mockGetRecentHistoryEntries(entries_out: [*]ZawraHistoryEntry, max_count: u32) callconv(.c) u32 {
    const count = @min(mock_history_count, max_count);
    if (count > 0) {
        @memcpy(entries_out[0..count], mock_history_entries[0..count]);
    }
    return count;
}

const getRecentHistoryEntries = if (builtin.is_test) mockGetRecentHistoryEntries else Zawra_GetRecentHistoryEntries;

extern "c" fn Zawra_History_Record(url: [*:0]const u8, title: [*:0]const u8) callconv(.c) i32;

fn mockHistoryRecord(url: [*:0]const u8, title: [*:0]const u8) callconv(.c) i32 {
    if (mock_history_count < 16) {
        var entry: ZawraHistoryEntry = undefined;
        const u_slice = std.mem.span(url);
        const t_slice = std.mem.span(title);
        const u_len = @min(u_slice.len, 256);
        @memcpy(entry.url[0..u_len], u_slice[0..u_len]);
        entry.url_len = @intCast(u_len);
        const t_len = @min(t_slice.len, 128);
        @memcpy(entry.title[0..t_len], t_slice[0..t_len]);
        entry.title_len = @intCast(t_len);
        entry.visit_time = 1700000000;
        mock_history_entries[mock_history_count] = entry;
        mock_history_count += 1;
    }
    return 0;
}

pub const recordHistory = if (builtin.is_test) mockHistoryRecord else Zawra_History_Record;

extern "c" fn Zawra_History_Clear() callconv(.c) i32;
extern "c" fn Zawra_History_Clear_Last_Hour() callconv(.c) i32;
extern "c" fn Zawra_History_Delete_Url(url: [*:0]const u8) callconv(.c) i32;

fn mockHistoryClear() callconv(.c) i32 {
    mock_history_count = 0;
    return 0;
}

fn mockHistoryDeleteUrl(_: [*:0]const u8) callconv(.c) i32 {
    if (mock_history_count > 0) mock_history_count -= 1;
    return 0;
}

pub const clearHistoryStorage = if (builtin.is_test) mockHistoryClear else Zawra_History_Clear;
pub const clearHistoryLastHourStorage = if (builtin.is_test) mockHistoryClear else Zawra_History_Clear_Last_Hour;
pub const deleteHistoryUrlStorage = if (builtin.is_test) mockHistoryDeleteUrl else Zawra_History_Delete_Url;

extern "c" fn Zawra_Bookmark_Add(url: [*:0]const u8, title: [*:0]const u8) callconv(.c) c_int;
extern "c" fn Zawra_Bookmark_Remove(url: [*:0]const u8) callconv(.c) c_int;
extern "c" fn Zawra_Bookmark_IsBookmarked(url: [*:0]const u8) callconv(.c) c_int;
extern "c" fn Zawra_Bookmark_List(out_buf: *?[*]u8, out_len: *usize) callconv(.c) c_int;
extern "c" fn Z_Free_Buffer(ptr: ?[*]u8, len: usize) callconv(.c) void;

const MockBookmarkRecord = struct {
    url: [256]u8 = [_]u8{0} ** 256,
    url_len: usize = 0,
    title: [128]u8 = [_]u8{0} ** 128,
    title_len: usize = 0,
    created_at: u64 = 1700000000,
};

var mock_bookmark_count: usize = 0;
var mock_bookmarks: [16]MockBookmarkRecord = undefined;
var mock_bookmark_list_buf: [8192]u8 = undefined;

fn mockBookmarkAdd(url: [*:0]const u8, title: [*:0]const u8) callconv(.c) c_int {
    const u_slice = std.mem.span(url);
    const t_slice = std.mem.span(title);
    if (u_slice.len == 0 or std.mem.startsWith(u8, u_slice, "zawra://") or std.mem.startsWith(u8, u_slice, "about:")) {
        return -1;
    }
    for (mock_bookmarks[0..mock_bookmark_count]) |*rec| {
        if (std.mem.eql(u8, rec.url[0..rec.url_len], u_slice)) {
            const t_len = @min(t_slice.len, rec.title.len);
            @memcpy(rec.title[0..t_len], t_slice[0..t_len]);
            rec.title_len = t_len;
            return 0;
        }
    }
    if (mock_bookmark_count < mock_bookmarks.len) {
        var rec = MockBookmarkRecord{};
        const u_len = @min(u_slice.len, rec.url.len);
        @memcpy(rec.url[0..u_len], u_slice[0..u_len]);
        rec.url_len = u_len;
        const t_len = @min(t_slice.len, rec.title.len);
        @memcpy(rec.title[0..t_len], t_slice[0..t_len]);
        rec.title_len = t_len;
        mock_bookmarks[mock_bookmark_count] = rec;
        mock_bookmark_count += 1;
    }
    return 0;
}

fn mockBookmarkRemove(url: [*:0]const u8) callconv(.c) c_int {
    const u_slice = std.mem.span(url);
    var i: usize = 0;
    while (i < mock_bookmark_count) : (i += 1) {
        if (std.mem.eql(u8, mock_bookmarks[i].url[0..mock_bookmarks[i].url_len], u_slice)) {
            var j = i;
            while (j + 1 < mock_bookmark_count) : (j += 1) {
                mock_bookmarks[j] = mock_bookmarks[j + 1];
            }
            mock_bookmark_count -= 1;
            return 0;
        }
    }
    return 0;
}

fn mockBookmarkIsBookmarked(url: [*:0]const u8) callconv(.c) c_int {
    const u_slice = std.mem.span(url);
    for (mock_bookmarks[0..mock_bookmark_count]) |rec| {
        if (std.mem.eql(u8, rec.url[0..rec.url_len], u_slice)) return 1;
    }
    return 0;
}

fn mockBookmarkList(out_buf: *?[*]u8, out_len: *usize) callconv(.c) c_int {
    var offset: usize = 0;
    for (mock_bookmarks[0..mock_bookmark_count]) |rec| {
        const written = std.fmt.bufPrint(
            mock_bookmark_list_buf[offset..],
            "{s}\t{s}\t{d}\n",
            .{ rec.url[0..rec.url_len], rec.title[0..rec.title_len], rec.created_at },
        ) catch break;
        offset += written.len;
    }
    if (offset == 0) {
        out_buf.* = null;
        out_len.* = 0;
    } else {
        out_buf.* = &mock_bookmark_list_buf;
        out_len.* = offset;
    }
    return 0;
}

fn mockFreeBuffer(_: ?[*]u8, _: usize) callconv(.c) void {}

pub const addBookmarkStorage = if (builtin.is_test) mockBookmarkAdd else Zawra_Bookmark_Add;
pub const removeBookmarkStorage = if (builtin.is_test) mockBookmarkRemove else Zawra_Bookmark_Remove;
pub const isBookmarkedStorage = if (builtin.is_test) mockBookmarkIsBookmarked else Zawra_Bookmark_IsBookmarked;
pub const listBookmarksStorage = if (builtin.is_test) mockBookmarkList else Zawra_Bookmark_List;
pub const freeStorageBuffer = if (builtin.is_test) mockFreeBuffer else Z_Free_Buffer;

extern "c" fn Zawra_Setting_Set(key: [*:0]const u8, value: [*:0]const u8) callconv(.c) c_int;
extern "c" fn Zawra_Setting_Get(key: [*:0]const u8, out_len: *usize) callconv(.c) ?[*]u8;
extern "c" fn Zawra_Session_Save(urls_tsv: [*:0]const u8) callconv(.c) c_int;
extern "c" fn Zawra_Session_Load(out_len: *usize) callconv(.c) ?[*]u8;
extern "c" fn Zawra_Import_Cookies_From_Browser(browser_id: u32) callconv(.c) i32;

const MockSettingRecord = struct {
    key: [64]u8 = [_]u8{0} ** 64,
    key_len: usize = 0,
    val: [128]u8 = [_]u8{0} ** 128,
    val_len: usize = 0,
};

var mock_setting_count: usize = 0;
var mock_settings: [16]MockSettingRecord = undefined;
var mock_setting_get_buf: [128]u8 = undefined;
var mock_session_buf: [8192]u8 = undefined;
var mock_session_len: usize = 0;
var mock_session_out_buf: [8192]u8 = undefined;
var mock_import_cookies_override: ?i32 = null;

pub fn resetMockTier1Storage() void {
    mock_setting_count = 0;
    mock_session_len = 0;
    mock_import_cookies_override = null;
}

fn mockSettingSet(key: [*:0]const u8, value: [*:0]const u8) callconv(.c) c_int {
    const k_slice = std.mem.span(key);
    const v_slice = std.mem.span(value);
    if (k_slice.len == 0) return -1;
    for (mock_settings[0..mock_setting_count]) |*rec| {
        if (std.mem.eql(u8, rec.key[0..rec.key_len], k_slice)) {
            const v_len = @min(v_slice.len, rec.val.len);
            @memcpy(rec.val[0..v_len], v_slice[0..v_len]);
            rec.val_len = v_len;
            return 0;
        }
    }
    if (mock_setting_count < mock_settings.len) {
        var rec = MockSettingRecord{};
        const k_len = @min(k_slice.len, rec.key.len);
        @memcpy(rec.key[0..k_len], k_slice[0..k_len]);
        rec.key_len = k_len;
        const v_len = @min(v_slice.len, rec.val.len);
        @memcpy(rec.val[0..v_len], v_slice[0..v_len]);
        rec.val_len = v_len;
        mock_settings[mock_setting_count] = rec;
        mock_setting_count += 1;
        return 0;
    }
    return -1;
}

fn mockSettingGet(key: [*:0]const u8, out_len: *usize) callconv(.c) ?[*]u8 {
    out_len.* = 0;
    const k_slice = std.mem.span(key);
    if (k_slice.len == 0) return null;
    for (mock_settings[0..mock_setting_count]) |rec| {
        if (std.mem.eql(u8, rec.key[0..rec.key_len], k_slice)) {
            const copy_len = @min(rec.val_len, mock_setting_get_buf.len);
            @memcpy(mock_setting_get_buf[0..copy_len], rec.val[0..copy_len]);
            out_len.* = copy_len;
            return &mock_setting_get_buf;
        }
    }
    return null;
}

fn mockSessionSave(urls_tsv: [*:0]const u8) callconv(.c) c_int {
    const tsv_slice = std.mem.span(urls_tsv);
    const copy_len = @min(tsv_slice.len, mock_session_buf.len);
    @memcpy(mock_session_buf[0..copy_len], tsv_slice[0..copy_len]);
    mock_session_len = copy_len;
    return 0;
}

fn mockSessionLoad(out_len: *usize) callconv(.c) ?[*]u8 {
    out_len.* = 0;
    if (mock_session_len == 0) return null;
    const copy_len = @min(mock_session_len, mock_session_out_buf.len);
    @memcpy(mock_session_out_buf[0..copy_len], mock_session_buf[0..copy_len]);
    out_len.* = copy_len;
    return &mock_session_out_buf;
}

fn mockImportCookiesFromBrowser(browser_id: u32) callconv(.c) i32 {
    if (mock_import_cookies_override) |forced| return forced;
    return switch (browser_id) {
        1 => 14,
        2 => 9,
        else => -2,
    };
}

pub const settingSetStorage = if (builtin.is_test) mockSettingSet else Zawra_Setting_Set;
pub const settingGetStorage = if (builtin.is_test) mockSettingGet else Zawra_Setting_Get;
pub const sessionSaveStorage = if (builtin.is_test) mockSessionSave else Zawra_Session_Save;
pub const sessionLoadStorage = if (builtin.is_test) mockSessionLoad else Zawra_Session_Load;
pub const importCookiesStorage = if (builtin.is_test) mockImportCookiesFromBrowser else Zawra_Import_Cookies_From_Browser;

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px <= (self.x + self.w) and py >= self.y and py <= (self.y + self.h);
    }
};

pub const Color = struct {
    pub const bg_dark: [4]f32 = .{ 0.043, 0.063, 0.106, 1.0 }; // #0b101b Deep Midnight Cyber Navy
    pub const sidebar_bg: [4]f32 = .{ 0.067, 0.098, 0.161, 1.0 }; // #111929 Midnight Slate
    pub const border_subtle: [4]f32 = .{ 1.0, 1.0, 1.0, 0.06 };
    pub const border_pill: [4]f32 = .{ 1.0, 1.0, 1.0, 0.12 };
    pub const pill_bg: [4]f32 = .{ 1.0, 1.0, 1.0, 0.04 };
    pub const pill_bg_hover: [4]f32 = .{ 1.0, 1.0, 1.0, 0.09 };
    pub const text_main: [4]f32 = .{ 0.88, 0.91, 0.94, 1.0 }; // #e2e8f0
    pub const text_muted: [4]f32 = .{ 0.40, 0.48, 0.60, 1.0 }; // #64748b
    pub const text_header: [4]f32 = .{ 0.58, 0.64, 0.72, 1.0 }; // #94a3b8
    pub const text_white: [4]f32 = .{ 1.0, 1.0, 1.0, 1.0 };
    pub const text_gold: [4]f32 = .{ 0.984, 0.690, 0.251, 1.0 }; // #fbb040
    pub const accent_amber: [4]f32 = .{ 0.90, 0.60, 0.22, 1.0 }; // #e59a38
    pub const active_bg: [4]f32 = .{ 0.90, 0.60, 0.22, 0.12 };
    pub const hover_bg: [4]f32 = .{ 1.0, 1.0, 1.0, 0.06 };
    pub const tab_close_hover_bg: [4]f32 = .{ 0.90, 0.25, 0.25, 0.35 };
    pub const private_violet: [4]f32 = .{ 0.659, 0.333, 0.969, 1.0 }; // #a855f7
    pub const private_bg: [4]f32 = .{ 0.659, 0.333, 0.969, 0.16 };
    pub const private_border: [4]f32 = .{ 0.659, 0.333, 0.969, 0.55 };
    pub const private_text: [4]f32 = .{ 0.847, 0.706, 0.996, 1.0 }; // #d8b4fe

    // Window control dots
    pub const dot_close: [4]f32 = .{ 1.0, 0.3725, 0.3373, 1.0 }; // #ff5f56
    pub const dot_minimize: [4]f32 = .{ 1.0, 0.7412, 0.1804, 1.0 }; // #ffbd2e
    pub const dot_maximize: [4]f32 = .{ 0.1529, 0.7882, 0.2471, 1.0 }; // #27c93f
};

pub fn isStartPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    return std.mem.eql(u8, trimmed, "zawra://start") or
        std.mem.eql(u8, trimmed, "about:blank") or
        trimmed.len == 0;
}

pub fn isHistoryPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    return std.mem.eql(u8, trimmed, "zawra://history");
}

pub fn isBookmarksPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    return std.mem.eql(u8, trimmed, "zawra://bookmarks");
}

pub fn isDownloadsPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    return std.mem.eql(u8, trimmed, "zawra://downloads");
}

pub fn isSettingsPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    return std.mem.eql(u8, trimmed, "zawra://settings");
}

pub fn extractHost(url: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    if (isInternalPage(trimmed)) return "";
    var rest = trimmed;
    if (std.mem.startsWith(u8, rest, "https://")) {
        rest = rest[8..];
    } else if (std.mem.startsWith(u8, rest, "http://")) {
        rest = rest[7..];
    } else {
        return "";
    }
    var end: usize = rest.len;
    for (rest, 0..) |ch, idx| {
        if (ch == '/' or ch == '?' or ch == '#' or ch == ':') {
            end = idx;
            break;
        }
    }
    return rest[0..end];
}

pub fn isInternalPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    if (trimmed.len == 0) return true;
    if (std.mem.eql(u8, trimmed, "about:blank")) return true;
    if (std.mem.startsWith(u8, trimmed, "zawra://")) return true;
    return false;
}

pub const FocusTarget = enum {
    none,
    omnibar,
    search_hud,
    history_search,
    bookmarks_search,
    find_bar,
};

pub const SearchEngine = enum {
    google,
    duckduckgo,
    brave,
};

pub const TabItem = struct {
    id: u32,
    title_buf: [128]u8 = [_]u8{0} ** 128,
    title_len: usize = 0,
    url_buf: [512]u8 = [_]u8{0} ** 512,
    url_len: usize = 0,
    active: bool = false,
    is_private: bool = false,
    hovered: bool = false,
    close_hovered: bool = false,
    has_favicon: bool = false,
    favicon_gen: u32 = 0,
    favicon_rgba: [32 * 32 * 4]u8 = [_]u8{0} ** (32 * 32 * 4),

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
        const copy_len = @min(new_url.len, self.url_buf.len);
        @memcpy(self.url_buf[0..copy_len], new_url[0..copy_len]);
        self.url_len = copy_len;
    }

    pub fn clearFavicon(self: *TabItem) void {
        self.has_favicon = false;
        self.favicon_gen = 0;
    }
};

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

pub const DownloadStatus = enum {
    in_progress,
    completed,
    failed,
};

pub const DownloadItem = struct {
    id: u64,
    url_buf: [512]u8 = [_]u8{0} ** 512,
    url_len: usize = 0,
    filename_buf: [256]u8 = [_]u8{0} ** 256,
    filename_len: usize = 0,
    dest_path_buf: [512]u8 = [_]u8{0} ** 512,
    dest_path_len: usize = 0,
    received_bytes: u64 = 0,
    progress: f64 = 0.0,
    status: DownloadStatus = .in_progress,
    hovered: bool = false,

    pub fn getUrl(self: *const DownloadItem) []const u8 {
        return self.url_buf[0..self.url_len];
    }

    pub fn setUrl(self: *DownloadItem, url: []const u8) void {
        const n = @min(url.len, self.url_buf.len);
        @memcpy(self.url_buf[0..n], url[0..n]);
        self.url_len = n;
    }

    pub fn getFilename(self: *const DownloadItem) []const u8 {
        if (self.filename_len == 0) return "download";
        return self.filename_buf[0..self.filename_len];
    }

    pub fn setFilename(self: *DownloadItem, name: []const u8) void {
        const n = @min(name.len, self.filename_buf.len);
        @memcpy(self.filename_buf[0..n], name[0..n]);
        self.filename_len = n;
    }

    pub fn getDestPath(self: *const DownloadItem) []const u8 {
        return self.dest_path_buf[0..self.dest_path_len];
    }

    pub fn setDestPath(self: *DownloadItem, path: []const u8) void {
        const n = @min(path.len, self.dest_path_buf.len);
        @memcpy(self.dest_path_buf[0..n], path[0..n]);
        self.dest_path_len = n;
    }
};

pub const OmnibarInput = struct {
    buffer: [512]u8 = [_]u8{0} ** 512,
    len: usize = 0,
    cursor_pos: usize = 0,
    selection_start: ?usize = null,
    selection_end: ?usize = null,
    placeholder: []const u8 = "Search or enter address...",
    focused: bool = false,

    pub fn getText(self: *const OmnibarInput) []const u8 {
        if (self.len == 0) return "";
        return self.buffer[0..self.len];
    }

    pub fn setText(self: *OmnibarInput, text: []const u8) void {
        const copy_len = @min(text.len, self.buffer.len);
        @memcpy(self.buffer[0..copy_len], text[0..copy_len]);
        self.len = copy_len;
        self.cursor_pos = copy_len;
    }
};

pub const AutocompleteSource = enum {
    bookmark,
    history,
};

pub const AutocompleteItem = struct {
    title_buf: [128]u8 = [_]u8{0} ** 128,
    title_len: usize = 0,
    url_buf: [256]u8 = [_]u8{0} ** 256,
    url_len: usize = 0,
    source: AutocompleteSource = .history,

    pub fn getTitle(self: *const AutocompleteItem) []const u8 {
        if (self.title_len == 0) return self.getUrl();
        return self.title_buf[0..self.title_len];
    }

    pub fn getUrl(self: *const AutocompleteItem) []const u8 {
        return self.url_buf[0..self.url_len];
    }

    pub fn setTitle(self: *AutocompleteItem, t: []const u8) void {
        const n = @min(t.len, self.title_buf.len);
        @memcpy(self.title_buf[0..n], t[0..n]);
        self.title_len = n;
    }

    pub fn setUrl(self: *AutocompleteItem, u: []const u8) void {
        const n = @min(u.len, self.url_buf.len);
        @memcpy(self.url_buf[0..n], u[0..n]);
        self.url_len = n;
    }
};

pub const ExploreItem = struct {
    name: []const u8,
    icon: []const u8,
    active: bool = false,
    hovered: bool = false,
};

pub const PillItem = struct {
    name: []const u8,
    icon: []const u8,
    hovered: bool = false,
    url_template: []const u8,
};

pub const ShortcutCard = struct {
    name: []const u8,
    url: []const u8,
    icon: []const u8,
    hovered: bool = false,
};

pub const WindowControlKind = enum {
    close,
    minimize,
    maximize,
};

pub const WindowControlDot = struct {
    kind: WindowControlKind,
    color: [4]f32,
    hovered: bool = false,
};

pub const ShellLayout = struct {
    sidebar_rect: Rect,
    viewport_rect: Rect,

    // Window controls
    dot_close_rect: Rect,
    dot_minimize_rect: Rect,
    dot_maximize_rect: Rect,

    // Header
    header_logo_rect: Rect,
    header_title_pos: [2]f32,
    header_subtitle_pos: [2]f32,

    // Nav Cluster
    nav_back_rect: Rect,
    nav_fwd_rect: Rect,
    nav_reload_rect: Rect,

    // Pills (embedded in Search HUD)
    pill_google_rect: Rect,
    pill_duck_rect: Rect,

    // Omnibar
    omnibar_rect: Rect,
    search_icon_rect: Rect,
    omnibar_star_rect: Rect,
    address_text_pos: [2]f32,

    // Find in Page Bar (inside sidebar, x < 260)
    find_bar_rect: Rect,
    find_prev_rect: Rect,
    find_next_rect: Rect,
    find_close_rect: Rect,

    // Omnibar Autocomplete Dropdown (inside sidebar, x < 260)
    autocomplete_container_rect: Rect,
    autocomplete_item_rects: [4]Rect,

    // Explore section
    explore_heading_pos: [2]f32,
    explore_item_rects: [4]Rect,

    // Tabs section
    tabs_heading_pos: [2]f32,
    tab_new_btn_rect: Rect,
    tab_rects: [16]Rect,
    tab_close_rects: [16]Rect,
    tab_count: usize,

    // Start Page elements (viewport)
    start_logo_rect: Rect,
    start_title_pos: [2]f32,
    start_subtitle_pos: [2]f32,
    start_search_rect: Rect,
    start_search_icon_rect: Rect,
    start_search_text_pos: [2]f32,
    shortcut_rects: [4]Rect,

    // Bottom Right Icons
    sparkle_icon_rect: Rect,
    toggle_icon_rect: Rect,

    // Sidebar footer: History, Settings, Collapse
    history_btn_rect: Rect,
    history_btn_text_pos: [2]f32,
    settings_btn_rect: Rect,
    collapse_btn_rect: Rect,

    // Slide-out History Drawer
    history_drawer_rect: Rect,
    history_close_btn_rect: Rect,
    history_drawer_clear_1h_rect: Rect,
    history_drawer_clear_all_rect: Rect,
    history_item_rects: [16]Rect,
    history_drawer_item_delete_rects: [16]Rect,
    history_item_count: usize,

    // History Page (zawra://history viewport)
    history_page_title_pos: [2]f32,
    history_page_subtitle_pos: [2]f32,
    history_page_search_rect: Rect,
    history_page_search_icon_rect: Rect,
    history_page_search_text_pos: [2]f32,
    history_page_clear_1h_btn_rect: Rect,
    history_page_clear_1h_text_pos: [2]f32,
    history_page_clear_btn_rect: Rect,
    history_page_clear_text_pos: [2]f32,
    history_page_item_rects: [16]Rect,
    history_page_item_delete_rects: [16]Rect,
    history_page_item_count: usize,

    // Bookmarks Page (zawra://bookmarks viewport)
    bookmarks_page_title_pos: [2]f32,
    bookmarks_page_subtitle_pos: [2]f32,
    bookmarks_page_search_rect: Rect,
    bookmarks_page_search_icon_rect: Rect,
    bookmarks_page_search_text_pos: [2]f32,
    bookmarks_page_item_rects: [16]Rect,
    bookmarks_page_item_delete_rects: [16]Rect,
    bookmarks_page_item_indices: [16]usize,
    bookmarks_page_item_count: usize,

    // Downloads Page (zawra://downloads viewport)
    downloads_page_title_pos: [2]f32,
    downloads_page_subtitle_pos: [2]f32,
    downloads_page_clear_btn_rect: Rect,
    downloads_page_clear_text_pos: [2]f32,
    downloads_page_item_rects: [16]Rect,
    downloads_page_item_count: usize,

    // Settings Page (zawra://settings viewport)
    settings_page_title_pos: [2]f32,
    settings_page_subtitle_pos: [2]f32,
    settings_sieve_card_rect: Rect,
    settings_sieve_toggle_rect: Rect,
    settings_appearance_card_rect: Rect,
    settings_dark_mode_toggle_rect: Rect,
    settings_search_card_rect: Rect,
    settings_engine_rects: [3]Rect,
    settings_cookies_card_rect: Rect,
    settings_import_brave_rect: Rect,
    settings_import_firefox_rect: Rect,

    // Notification pill
    notification_rect: Rect,
    notification_visible: bool,
};

pub const ShellState = struct {
    window_width: u32 = 1280,
    window_height: u32 = 800,
    ui_dirty: bool = true,

    tabs: std.ArrayList(TabItem) = .empty,
    next_tab_id: u32 = 1,
    next_favicon_gen: u32 = 1,

    focus: FocusTarget = .none,
    search_engine: SearchEngine = .google,

    omnibar: OmnibarInput = .{},
    search_hud_input: OmnibarInput = .{
        .placeholder = "Search the web or type URL...",
    },
    history_search_input: OmnibarInput = .{
        .placeholder = "Search browsing history...",
    },
    bookmarks_search_input: OmnibarInput = .{
        .placeholder = "Search bookmarks...",
    },

    explore_items: [4]ExploreItem,
    pills: [2]PillItem,
    control_dots: [3]WindowControlDot,
    shortcuts: [4]ShortcutCard,

    tab_new_btn_hovered: bool = false,

    history_open: bool = false,
    history_btn_hovered: bool = false,
    history_close_hovered: bool = false,
    history_clear_hovered: bool = false,
    history_items: std.ArrayList(HistoryEntryItem) = .empty,
    history_arena: std.heap.ArenaAllocator,

    bookmarks: std.ArrayList(BookmarkEntry) = .empty,
    bookmarks_arena: std.heap.ArenaAllocator,
    is_current_bookmarked: bool = false,
    omnibar_star_hovered: bool = false,

    // Find in Page (Ctrl+F)
    find_open: bool = false,
    find_buf: [128]u8 = [_]u8{0} ** 128,
    find_len: usize = 0,

    // Omnibar Autocomplete (Bookmarks + History)
    autocomplete_items: [4]AutocompleteItem = [_]AutocompleteItem{.{}} ** 4,
    autocomplete_count: usize = 0,
    autocomplete_selected: ?usize = null,
    autocomplete_hovered: ?usize = null,

    downloads: std.ArrayList(DownloadItem) = .empty,
    downloads_clear_hovered: bool = false,

    settings_btn_hovered: bool = false,
    web_dark_mode: bool = true,
    last_web_domain_buf: [256]u8 = [_]u8{0} ** 256,
    last_web_domain_len: usize = 0,
    sieve_blocked_count: u64 = 0,
    sieve_total_requests: u64 = 0,
    sieve_domain_enabled: bool = true,
    sieve_enabled: bool = true,
    restoring_session: bool = false,
    settings_sieve_toggle_hovered: bool = false,
    settings_dark_mode_hovered: bool = false,
    settings_engine_hovered: [3]bool = .{ false, false, false },
    settings_import_brave_hovered: bool = false,
    settings_import_firefox_hovered: bool = false,
    cookie_import_status_buf: [128]u8 = [_]u8{0} ** 128,
    cookie_import_status_len: usize = 0,
    cookie_import_status_is_error: bool = false,

    start_search_hovered: bool = false,
    notification_text: []const u8 = "✨ Zawra Native Wayland UI Shell: Live WebKit DMA-BUF Engine",
    notification_visible: bool = false,

    shift_pressed: bool = false,
    alt_pressed: bool = false,

    nav_back_hovered: bool = false,
    nav_fwd_hovered: bool = false,
    nav_reload_hovered: bool = false,
    collapse_btn_hovered: bool = false,
    sidebar_collapsed: bool = false,
    can_go_back: bool = false,
    can_go_forward: bool = false,

    mouse_x: f32 = 0,
    mouse_y: f32 = 0,
    frame_count: u32 = 0,

    layout: ShellLayout = undefined,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) !ShellState {
        var state = ShellState{
            .window_width = width,
            .window_height = height,
            .ui_dirty = true,
            .tabs = .empty,
            .allocator = allocator,
            .history_arena = std.heap.ArenaAllocator.init(allocator),
            .history_items = .empty,
            .bookmarks_arena = std.heap.ArenaAllocator.init(allocator),
            .bookmarks = .empty,
            .downloads = .empty,
            .explore_items = [_]ExploreItem{
                .{ .name = "History", .icon = "H", .active = false },
                .{ .name = "Bookmarks", .icon = "B", .active = false },
                .{ .name = "Downloads", .icon = "D", .active = false },
                .{ .name = "Settings", .icon = "S", .active = false },
            },
            .pills = [_]PillItem{
                .{ .name = "Google Search", .icon = "G", .url_template = "https://google.com/search?q=" },
                .{ .name = "DuckDuckGo", .icon = "🦆", .url_template = "https://duckduckgo.com/?q=" },
            },
            .control_dots = [_]WindowControlDot{
                .{ .kind = .close, .color = Color.dot_close },
                .{ .kind = .minimize, .color = Color.dot_minimize },
                .{ .kind = .maximize, .color = Color.dot_maximize },
            },
            .shortcuts = [_]ShortcutCard{
                .{ .name = "GitHub", .url = "https://github.com", .icon = "GH" },
                .{ .name = "Rust Docs", .url = "https://doc.rust-lang.org", .icon = "Rust" },
                .{ .name = "Wayland Specs", .url = "https://wayland.freedesktop.org", .icon = "Wayland" },
                .{ .name = "Hajr Dev", .url = "https://github.com", .icon = "Hajr" },
            },
        };

        // Shell boots with EXACTLY 1 clean dynamic tab: "New Tab" / "zawra://start"
        var start_tab = TabItem{
            .id = state.next_tab_id,
            .active = true,
        };
        start_tab.setUrl("zawra://start");
        start_tab.setTitle("New Tab");
        state.next_tab_id += 1;
        try state.tabs.append(state.allocator, start_tab);

        state.omnibar.setText("zawra://start");
        state.focus = .search_hud;

        state.loadSettings();
        state.loadRecentHistory();
        state.loadBookmarks();
        state.refreshBookmarkStatus();
        state.recomputeLayout();
        return state;
    }

    pub fn deinit(self: *ShellState) void {
        self.downloads.deinit(self.allocator);
        self.bookmarks.deinit(self.allocator);
        self.bookmarks_arena.deinit();
        self.history_items.deinit(self.allocator);
        self.history_arena.deinit();
        self.tabs.deinit(self.allocator);
    }

    pub fn newTab(self: *ShellState) !void {
        return self.addNewTab();
    }

    fn getViewportCoords(self: *const ShellState) struct { x: i32, y: i32, w: u32, h: u32 } {
        const vp = self.layout.viewport_rect;
        return .{
            .x = @intFromFloat(vp.x),
            .y = @intFromFloat(vp.y),
            .w = if (vp.w > 0) @intFromFloat(vp.w) else 1,
            .h = if (vp.h > 0) @intFromFloat(vp.h) else 1,
        };
    }

    pub fn addNewTab(self: *ShellState) !void {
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
            const vp = self.getViewportCoords();
            wpe.createTabView(tab.id, vp.x, vp.y, vp.w, vp.h) catch |err| {
                std.debug.print("[ZAWRA-STATE] createTabView({d}) failed: {}\n", .{ tab.id, err });
            };
        }
        self.setActiveTab(self.tabs.items.len - 1);
        self.saveSession();
    }

    pub fn addNewPrivateTab(self: *ShellState) !void {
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
            const vp = self.getViewportCoords();
            wpe.createTabViewEx(tab.id, true, vp.x, vp.y, vp.w, vp.h) catch |err| {
                std.debug.print("[ZAWRA-STATE] createTabViewEx({d}, true) failed: {}\n", .{ tab.id, err });
            };
        }
        self.setActiveTab(self.tabs.items.len - 1);
    }

    pub fn openUrlInNewTab(self: *ShellState, url: []const u8, is_private: bool) !void {
        if (is_private) {
            try self.addNewPrivateTab();
        } else {
            try self.addNewTab();
        }
        if (url.len > 0) {
            self.navigateToUrl(url);
        }
    }

    pub fn addTab(self: *ShellState, title: []const u8, url: []const u8) !void {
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
            const vp = self.getViewportCoords();
            wpe.createTabView(tab.id, vp.x, vp.y, vp.w, vp.h) catch |err| {
                std.debug.print("[ZAWRA-STATE] createTabView({d}) failed: {}\n", .{ tab.id, err });
            };
        }
        self.recomputeLayout();
        self.saveSession();
    }

    pub fn closeTab(self: *ShellState, index: usize) !void {
        self.ui_dirty = true;
        if (index >= self.tabs.items.len) return;
        const closed_tab_id = self.tabs.items[index].id;
        const was_active = self.tabs.items[index].active;
        wpe.destroyTabView(closed_tab_id);
        _ = self.tabs.orderedRemove(index);

        if (self.tabs.items.len == 0) {
            try self.addNewTab();
        } else if (was_active) {
            const new_active = if (index < self.tabs.items.len) index else self.tabs.items.len - 1;
            self.setActiveTab(new_active);
        } else {
            self.recomputeLayout();
        }
        self.saveSession();
    }

    pub fn switchToTab(self: *ShellState, index: usize) void {
        self.setActiveTab(index);
    }

    pub fn setActiveTab(self: *ShellState, index: usize) void {
        self.ui_dirty = true;
        if (index >= self.tabs.items.len) return;
        if (self.tabs.items[index].active) return; // Already active: never reload or cancel in-flight navigation
        const vp = self.getViewportCoords();
        for (self.tabs.items, 0..) |*tab, i| {
            tab.active = (i == index);
            if (i == index) {
                self.omnibar.setText(tab.getUrl());
                const is_internal = isInternalPage(tab.getUrl());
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

    pub fn getActiveTab(self: *ShellState) ?*TabItem {
        for (self.tabs.items) |*tab| {
            if (tab.active) return tab;
        }
        if (self.tabs.items.len > 0) return &self.tabs.items[0];
        return null;
    }

    pub fn getActiveTabConst(self: *const ShellState) ?*const TabItem {
        for (self.tabs.items) |*tab| {
            if (tab.active) return tab;
        }
        if (self.tabs.items.len > 0) return &self.tabs.items[0];
        return null;
    }

    pub fn setTabFavicon(self: *ShellState, tab_index: usize, rgba: *const [32 * 32 * 4]u8) void {
        if (tab_index >= self.tabs.items.len) return;
        var tab = &self.tabs.items[tab_index];
        @memcpy(&tab.favicon_rgba, rgba);
        tab.has_favicon = true;
        tab.favicon_gen = self.next_favicon_gen;
        self.next_favicon_gen +%= 1;
        if (self.next_favicon_gen == 0) self.next_favicon_gen = 1;
        self.ui_dirty = true;
    }

    pub fn setWindowSize(self: *ShellState, width: u32, height: u32) void {
        self.window_width = width;
        self.window_height = height;
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    pub fn toggleHistory(self: *ShellState) void {
        self.history_open = !self.history_open;
        if (self.history_open) {
            self.loadRecentHistory();
        }
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    pub fn toggleSidebar(self: *ShellState) void {
        self.sidebar_collapsed = !self.sidebar_collapsed;
        if (self.sidebar_collapsed) {
            const on_start = if (self.getActiveTabConst()) |tab| isStartPage(tab.getUrl()) else true;
            self.focus = if (on_start) .search_hud else .none;
            self.omnibar.focused = false;
            self.find_open = false;
            self.clearAutocomplete();
        }
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    pub fn loadRecentHistory(self: *ShellState) void {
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

    pub fn clearHistory(self: *ShellState) void {
        _ = clearHistoryStorage();
        _ = self.history_arena.reset(.retain_capacity);
        self.history_items.clearRetainingCapacity();
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    pub fn clearHistoryLastHour(self: *ShellState) void {
        _ = clearHistoryLastHourStorage();
        self.loadRecentHistory();
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    pub fn deleteHistoryItem(self: *ShellState, idx: usize) void {
        if (idx >= self.history_items.items.len) return;
        const url = self.history_items.items[idx].url;
        var buf: [256]u8 = undefined;
        const n = @min(url.len, buf.len - 1);
        @memcpy(buf[0..n], url[0..n]);
        buf[n] = 0;
        _ = deleteHistoryUrlStorage(@ptrCast(&buf[0]));
        self.loadRecentHistory();
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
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

    pub fn matchesBookmarkFilter(self: *const ShellState, item: BookmarkEntry) bool {
        const q = std.mem.trim(u8, self.bookmarks_search_input.getText(), " \t\r\n");
        if (q.len == 0) return true;
        return containsAsciiIgnoreCase(item.title, q) or containsAsciiIgnoreCase(item.url, q);
    }

    pub fn refreshBookmarkStatus(self: *ShellState) void {
        const active_tab = self.getActiveTabConst() orelse {
            self.is_current_bookmarked = false;
            return;
        };
        const url = active_tab.getUrl();
        if (isInternalPage(url)) {
            self.is_current_bookmarked = false;
            return;
        }
        var c_url: [512:0]u8 = undefined;
        const n = @min(url.len, 511);
        @memcpy(c_url[0..n], url[0..n]);
        c_url[n] = 0;
        self.is_current_bookmarked = (isBookmarkedStorage(&c_url) != 0);
    }

    pub fn loadBookmarks(self: *ShellState) void {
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

    pub fn toggleBookmark(self: *ShellState) void {
        const active_tab = self.getActiveTabConst() orelse return;
        const url = active_tab.getUrl();
        if (isInternalPage(url)) return;

        var c_url: [512:0]u8 = undefined;
        const u_len = @min(url.len, 511);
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

        self.refreshBookmarkStatus();
        self.loadBookmarks();
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    pub fn deleteBookmarkByUrl(self: *ShellState, url: []const u8) void {
        if (url.len == 0) return;
        var c_url: [512:0]u8 = undefined;
        const n = @min(url.len, 511);
        @memcpy(c_url[0..n], url[0..n]);
        c_url[n] = 0;
        _ = removeBookmarkStorage(&c_url);
        self.refreshBookmarkStatus();
        self.loadBookmarks();
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    pub fn handleDownloadEvent(self: *ShellState, ev: wpe.DownloadEvent) void {
        var existing: ?*DownloadItem = null;
        for (self.downloads.items) |*item| {
            if (item.id == ev.id) {
                existing = item;
                break;
            }
        }
        if (existing == null) {
            var new_item = DownloadItem{ .id = ev.id };
            if (ev.url.len > 0) new_item.setUrl(ev.url);
            if (ev.filename.len > 0) new_item.setFilename(ev.filename);
            if (ev.dest_path.len > 0) new_item.setDestPath(ev.dest_path);
            new_item.received_bytes = ev.received_bytes;
            new_item.progress = ev.progress;
            new_item.status = switch (ev.kind) {
                .finished => .completed,
                .failed => .failed,
                else => .in_progress,
            };
            self.downloads.insert(self.allocator, 0, new_item) catch {
                return;
            };
        } else if (existing) |item| {
            if (ev.url.len > 0) item.setUrl(ev.url);
            if (ev.filename.len > 0) item.setFilename(ev.filename);
            if (ev.dest_path.len > 0) item.setDestPath(ev.dest_path);
            if (ev.received_bytes > 0 or ev.kind == .started) {
                item.received_bytes = ev.received_bytes;
            }
            item.progress = switch (ev.kind) {
                .finished => 1.0,
                else => @max(0.0, @min(1.0, ev.progress)),
            };
            item.status = switch (ev.kind) {
                .finished => .completed,
                .failed => .failed,
                else => .in_progress,
            };
        }
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    pub fn clearCompletedDownloads(self: *ShellState) void {
        var i: usize = 0;
        while (i < self.downloads.items.len) {
            if (self.downloads.items[i].status != .in_progress) {
                _ = self.downloads.orderedRemove(i);
            } else {
                i += 1;
            }
        }
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    pub fn activeDownloadCount(self: *const ShellState) usize {
        var count: usize = 0;
        for (self.downloads.items) |item| {
            if (item.status == .in_progress) count += 1;
        }
        return count;
    }

    fn hasCommonFileExtension(token: []const u8) bool {
        const dot_idx = std.mem.lastIndexOfScalar(u8, token, '.') orelse return false;
        const ext = token[dot_idx..];
        const file_exts = [_][]const u8{
            ".png",  ".jpg",  ".jpeg", ".gif",  ".webp", ".svg",  ".ico",
            ".pdf",  ".zip",  ".tar",  ".gz",   ".txt",  ".md",   ".rs",
            ".zig",  ".c",    ".cpp",  ".h",    ".py",   ".js",   ".ts",
            ".json", ".toml", ".html", ".css",  ".mp3",  ".mp4",  ".wav",
        };
        for (file_exts) |candidate| {
            if (std.ascii.eqlIgnoreCase(ext, candidate)) return true;
        }
        return false;
    }

    pub fn normaliseSearchOrUrl(buf: *[512]u8, input: []const u8, engine: SearchEngine) []const u8 {
        const trimmed = std.mem.trim(u8, input, " \t\r\n");
        if (trimmed.len == 0) return "";

        if (std.mem.startsWith(u8, trimmed, "http://") or
            std.mem.startsWith(u8, trimmed, "https://") or
            std.mem.startsWith(u8, trimmed, "file://") or
            std.mem.startsWith(u8, trimmed, "zawra://") or
            std.mem.startsWith(u8, trimmed, "about:"))
        {
            const copy_len = @min(trimmed.len, buf.len);
            @memcpy(buf[0..copy_len], trimmed[0..copy_len]);
            return buf[0..copy_len];
        }

        const has_space = std.mem.indexOfScalar(u8, trimmed, ' ') != null;
        const has_dot = std.mem.indexOfScalar(u8, trimmed, '.') != null;
        const has_slash = std.mem.indexOfScalar(u8, trimmed, '/') != null;
        const is_bare_file = !has_slash and hasCommonFileExtension(trimmed);

        if (!has_space and has_dot and !is_bare_file) {
            const prefix = "https://";
            const copy_len = @min(trimmed.len, buf.len - prefix.len);
            @memcpy(buf[0..prefix.len], prefix);
            @memcpy(buf[prefix.len .. prefix.len + copy_len], trimmed[0..copy_len]);
            return buf[0 .. prefix.len + copy_len];
        }

        const prefix = switch (engine) {
            .google => "https://www.google.com/search?q=",
            .duckduckgo => "https://duckduckgo.com/?q=",
            .brave => "https://search.brave.com/search?q=",
        };
        var out_idx: usize = 0;
        @memcpy(buf[0..prefix.len], prefix);
        out_idx += prefix.len;

        for (trimmed) |ch| {
            if (out_idx >= buf.len) break;
            if (ch == ' ') {
                buf[out_idx] = '+';
                out_idx += 1;
            } else {
                buf[out_idx] = ch;
                out_idx += 1;
            }
        }
        return buf[0..out_idx];
    }

    pub fn normaliseUrlBuf(buf: *[512]u8, input: []const u8) []const u8 {
        return normaliseSearchOrUrl(buf, input, .duckduckgo);
    }

    pub fn navigateToUrl(self: *ShellState, input_url: []const u8) void {
        self.ui_dirty = true;
        var norm_buf: [512]u8 = undefined;
        const url = normaliseSearchOrUrl(&norm_buf, input_url, self.search_engine);
        if (url.len == 0) return;

        const is_internal = isInternalPage(url);
        const is_hist = isHistoryPage(url);
        const is_bmark = isBookmarksPage(url);
        const is_dl = isDownloadsPage(url);
        const is_settings = isSettingsPage(url);

        if (self.getActiveTab()) |tab| {
            tab.clearFavicon();
            tab.setUrl(url);
            const title = if (isStartPage(url))
                "New Tab"
            else if (is_hist)
                "Browsing History"
            else if (is_bmark)
                "Bookmarks"
            else if (is_dl)
                "Downloads"
            else if (is_settings)
                "Settings"
            else if (is_internal)
                url
            else
                url;
            tab.setTitle(title);
            self.omnibar.setText(url);
        }
        self.focus = .none;
        self.omnibar.focused = false;
        self.clearAutocomplete();

        const active_is_private = if (self.getActiveTabConst()) |tab| tab.is_private else false;

        if (is_internal) {
            wpe.setSubsurfaceVisible(false);
            wpe.detachSubsurfaceBuffer();
            if (is_hist) {
                self.loadRecentHistory();
            } else if (is_bmark) {
                self.loadBookmarks();
            } else if (is_settings) {
                self.refreshSettingsState();
            }
        } else {
            self.recordLastWebDomain(url);
            if (!active_is_private) {
                var c_url: [512:0]u8 = undefined;
                const u_len = @min(url.len, 511);
                @memcpy(c_url[0..u_len], url[0..u_len]);
                c_url[u_len] = 0;

                var c_title: [256:0]u8 = undefined;
                const t_title = if (self.getActiveTab()) |tab| tab.getTitle() else url;
                const t_len = @min(t_title.len, 255);
                @memcpy(c_title[0..t_len], t_title[0..t_len]);
                c_title[t_len] = 0;

                _ = recordHistory(&c_url, &c_title);
            }

            if (self.getActiveTabConst()) |tab| {
                if (wpe.getActiveTabId() != tab.id) {
                    const vp = self.getViewportCoords();
                    wpe.setActiveTab(tab.id, false, vp.x, vp.y, vp.w, vp.h);
                }
            }
            wpe.loadUrl(url);
            wpe.setSubsurfaceVisible(!self.history_open);
        }
        if (!active_is_private) {
            self.saveSession();
        }
        self.refreshBookmarkStatus();
        self.syncNavState();
        self.recomputeLayout();
    }

    pub fn syncNavState(self: *ShellState) void {
        self.can_go_back = wpe.canGoBack();
        self.can_go_forward = wpe.canGoForward();
    }

    pub fn getLastWebDomain(self: *const ShellState) []const u8 {
        return self.last_web_domain_buf[0..self.last_web_domain_len];
    }

    pub fn recordLastWebDomain(self: *ShellState, url: []const u8) void {
        const host = extractHost(url);
        if (host.len == 0) return;
        const copy_len = @min(host.len, self.last_web_domain_buf.len);
        @memcpy(self.last_web_domain_buf[0..copy_len], host[0..copy_len]);
        self.last_web_domain_len = copy_len;
        self.sieve_domain_enabled = wpe.sieveIsDomainEnabled(self.getLastWebDomain());
    }

    fn saveSetting(key: [*:0]const u8, value: [*:0]const u8) void {
        _ = settingSetStorage(key, value);
    }

    fn parseBoolSetting(raw: []const u8) ?bool {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.mem.eql(u8, trimmed, "1") or std.mem.eql(u8, trimmed, "true")) return true;
        if (std.mem.eql(u8, trimmed, "0") or std.mem.eql(u8, trimmed, "false")) return false;
        return null;
    }

    pub fn loadSettings(self: *ShellState) void {
        var sieve_len: usize = 0;
        if (settingGetStorage("sieve_enabled", &sieve_len)) |ptr| {
            defer freeStorageBuffer(ptr, sieve_len);
            if (parseBoolSetting(ptr[0..sieve_len])) |enabled| {
                self.sieve_enabled = enabled;
                self.sieve_domain_enabled = enabled;
            }
        }

        var dark_len: usize = 0;
        if (settingGetStorage("dark_mode", &dark_len)) |ptr| {
            defer freeStorageBuffer(ptr, dark_len);
            if (parseBoolSetting(ptr[0..dark_len])) |enabled| {
                self.web_dark_mode = enabled;
                wpe.setDarkMode(enabled);
            }
        }

        var eng_len: usize = 0;
        if (settingGetStorage("search_engine", &eng_len)) |ptr| {
            defer freeStorageBuffer(ptr, eng_len);
            const raw = std.mem.trim(u8, ptr[0..eng_len], " \t\r\n");
            if (std.mem.eql(u8, raw, "google")) {
                self.search_engine = .google;
            } else if (std.mem.eql(u8, raw, "duckduckgo")) {
                self.search_engine = .duckduckgo;
            } else if (std.mem.eql(u8, raw, "brave")) {
                self.search_engine = .brave;
            }
        }
    }

    pub fn saveSession(self: *const ShellState) void {
        if (self.restoring_session) return;
        var tsv_buf: [8192:0]u8 = undefined;
        var offset: usize = 0;
        var first: bool = true;

        for (self.tabs.items) |tab| {
            if (tab.is_private) continue;
            const raw_url = std.mem.trim(u8, tab.getUrl(), " \t\r\n");
            if (raw_url.len == 0 or isStartPage(raw_url)) continue;
            if (std.mem.indexOfAny(u8, raw_url, "\t\r\n") != null) continue;

            const sep_len: usize = if (first) 0 else 1;
            if (offset + sep_len + raw_url.len >= tsv_buf.len) break;
            if (!first) {
                tsv_buf[offset] = '\t';
                offset += 1;
            }
            @memcpy(tsv_buf[offset .. offset + raw_url.len], raw_url);
            offset += raw_url.len;
            first = false;
        }
        tsv_buf[offset] = 0;
        _ = sessionSaveStorage(&tsv_buf);
    }

    pub fn restoreSession(self: *ShellState) void {
        var out_len: usize = 0;
        const ptr = sessionLoadStorage(&out_len) orelse return;
        defer freeStorageBuffer(ptr, out_len);
        if (out_len == 0) return;

        self.restoring_session = true;
        defer self.restoring_session = false;

        const raw = ptr[0..out_len];
        var it = std.mem.splitScalar(u8, raw, '\t');
        var restored_count: usize = 0;
        while (it.next()) |segment| {
            if (restored_count >= 32) break;
            const url = std.mem.trim(u8, segment, " \t\r\n");
            if (url.len == 0 or isStartPage(url)) continue;
            if (restored_count == 0) {
                self.navigateToUrl(url);
            } else {
                self.openUrlInNewTab(url, false) catch |err| {
                    std.debug.print("[ZAWRA-STATE] restoreSession openUrlInNewTab failed: {}\n", .{err});
                    break;
                };
            }
            restored_count += 1;
        }
    }

    pub fn getCookieImportStatus(self: *const ShellState) []const u8 {
        return self.cookie_import_status_buf[0..self.cookie_import_status_len];
    }

    pub fn importCookiesFromBrowser(self: *ShellState, browser_id: u32) void {
        const browser_name: []const u8 = switch (browser_id) {
            1 => "Brave",
            2 => "Firefox",
            else => "Browser",
        };
        const res = importCookiesStorage(browser_id);
        if (res >= 0) {
            const msg = std.fmt.bufPrint(
                &self.cookie_import_status_buf,
                "Imported {d} cookies from {s}",
                .{ res, browser_name },
            ) catch "Cookies imported";
            self.cookie_import_status_len = msg.len;
            self.cookie_import_status_is_error = false;
        } else if (res == -2) {
            const msg = std.fmt.bufPrint(
                &self.cookie_import_status_buf,
                "Unsupported browser for cookie import",
                .{},
            ) catch "Unsupported browser";
            self.cookie_import_status_len = msg.len;
            self.cookie_import_status_is_error = true;
        } else {
            const msg = std.fmt.bufPrint(
                &self.cookie_import_status_buf,
                "Failed to import cookies from {s}",
                .{browser_name},
            ) catch "Cookie import failed";
            self.cookie_import_status_len = msg.len;
            self.cookie_import_status_is_error = true;
        }
        self.ui_dirty = true;
    }

    pub fn refreshSettingsState(self: *ShellState) void {
        self.sieve_blocked_count = wpe.sieveGetBlockedCount();
        self.sieve_total_requests = wpe.sieveGetTotalRequests();
        const domain = self.getLastWebDomain();
        self.sieve_domain_enabled = if (domain.len > 0) wpe.sieveIsDomainEnabled(domain) else self.sieve_enabled;
        self.ui_dirty = true;
    }

    pub fn toggleSieveForLastDomain(self: *ShellState) void {
        const domain = self.getLastWebDomain();
        if (domain.len == 0) return;
        const next_enabled = !self.sieve_domain_enabled;
        _ = wpe.sieveSetDomainEnabled(domain, next_enabled);
        self.sieve_domain_enabled = wpe.sieveIsDomainEnabled(domain);
        self.sieve_enabled = self.sieve_domain_enabled;
        saveSetting("sieve_enabled", if (self.sieve_enabled) "1" else "0");
        self.sieve_blocked_count = wpe.sieveGetBlockedCount();
        self.sieve_total_requests = wpe.sieveGetTotalRequests();
        self.ui_dirty = true;
    }

    pub fn toggleDarkMode(self: *ShellState) void {
        self.web_dark_mode = !self.web_dark_mode;
        wpe.setDarkMode(self.web_dark_mode);
        saveSetting("dark_mode", if (self.web_dark_mode) "1" else "0");
        self.ui_dirty = true;
    }

    pub fn setSearchEngine(self: *ShellState, engine: SearchEngine) void {
        self.search_engine = engine;
        saveSetting("search_engine", switch (engine) {
            .google => "google",
            .duckduckgo => "duckduckgo",
            .brave => "brave",
        });
        self.ui_dirty = true;
    }

    pub fn cycleSearchEngine(self: *ShellState) void {
        const next: SearchEngine = switch (self.search_engine) {
            .google => .duckduckgo,
            .duckduckgo => .brave,
            .brave => .google,
        };
        self.setSearchEngine(next);
    }

    pub fn getFindText(self: *const ShellState) []const u8 {
        return self.find_buf[0..self.find_len];
    }

    pub fn openFindBar(self: *ShellState) void {
        self.find_open = true;
        self.sidebar_collapsed = false;
        self.focus = .find_bar;
        self.omnibar.focused = false;
        self.clearAutocomplete();
        self.ui_dirty = true;
        self.recomputeLayout();
        if (self.find_len > 0) {
            wpe.findText(self.getFindText());
        }
    }

    pub fn closeFindBar(self: *ShellState) void {
        self.find_open = false;
        self.find_len = 0;
        if (self.focus == .find_bar) {
            self.focus = .none;
        }
        wpe.findFinish();
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    pub fn clearAutocomplete(self: *ShellState) void {
        self.autocomplete_count = 0;
        self.autocomplete_selected = null;
        self.autocomplete_hovered = null;
    }

    fn autocompleteHasUrl(self: *const ShellState, url: []const u8) bool {
        for (0..self.autocomplete_count) |i| {
            if (std.ascii.eqlIgnoreCase(self.autocomplete_items[i].getUrl(), url)) {
                return true;
            }
        }
        return false;
    }

    pub fn updateAutocomplete(self: *ShellState) void {
        self.clearAutocomplete();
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
                if (!self.autocompleteHasUrl(bm.url)) {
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
                if (!self.autocompleteHasUrl(hist.url)) {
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

    fn evdevToAscii(code: u32, shift: bool) ?u8 {
        if (!shift) {
            return switch (code) {
                16 => 'q', 17 => 'w', 18 => 'e', 19 => 'r', 20 => 't',
                21 => 'y', 22 => 'u', 23 => 'i', 24 => 'o', 25 => 'p',
                26 => '[', 27 => ']',
                30 => 'a', 31 => 's', 32 => 'd', 33 => 'f', 34 => 'g',
                35 => 'h', 36 => 'j', 37 => 'k', 38 => 'l',
                39 => ';', 40 => '\'', 41 => '`', 43 => '\\',
                44 => 'z', 45 => 'x', 46 => 'c', 47 => 'v', 48 => 'b',
                49 => 'n', 50 => 'm',
                2 => '1', 3 => '2', 4 => '3', 5 => '4', 6 => '5',
                7 => '6', 8 => '7', 9 => '8', 10 => '9', 11 => '0',
                12 => '-', 13 => '=',
                51 => ',', 52 => '.', 53 => '/', 57 => ' ',
                else => null,
            };
        } else {
            return switch (code) {
                16 => 'Q', 17 => 'W', 18 => 'E', 19 => 'R', 20 => 'T',
                21 => 'Y', 22 => 'U', 23 => 'I', 24 => 'O', 25 => 'P',
                26 => '{', 27 => '}',
                30 => 'A', 31 => 'S', 32 => 'D', 33 => 'F', 34 => 'G',
                35 => 'H', 36 => 'J', 37 => 'K', 38 => 'L',
                39 => ':', 40 => '"', 41 => '~', 43 => '|',
                44 => 'Z', 45 => 'X', 46 => 'C', 47 => 'V', 48 => 'B',
                49 => 'N', 50 => 'M',
                2 => '!', 3 => '@', 4 => '#', 5 => '$', 6 => '%',
                7 => '^', 8 => '&', 9 => '*', 10 => '(', 11 => ')',
                12 => '_', 13 => '+',
                51 => '<', 52 => '>', 53 => '?', 57 => ' ',
                else => null,
            };
        }
    }

    pub fn handleKey(self: *ShellState, key: u32, is_down: bool, is_ctrl: bool) void {
        // Track shift key modifiers
        if (key == 42 or key == 54) {
            if (self.shift_pressed != is_down) {
                self.shift_pressed = is_down;
                self.ui_dirty = true;
            }
            return;
        }

        // Track alt key modifiers (evdev 56 = KEY_LEFTALT, 100 = KEY_RIGHTALT)
        if (key == 56 or key == 100) {
            if (self.alt_pressed != is_down) {
                self.alt_pressed = is_down;
                self.ui_dirty = true;
            }
            return;
        }

        if (!is_down) return;

        // Reload shortcut: Ctrl+R (evdev 19, 'r', 'R') or F5 (evdev 63)
        // Shift modifier triggers reloadBypassCache()
        if ((is_ctrl and (key == 19 or key == 'r' or key == 'R')) or key == 63) {
            self.ui_dirty = true;
            if (self.shift_pressed) {
                wpe.reloadBypassCache();
            } else {
                wpe.reload();
            }
            self.syncNavState();
            return;
        }

        // Back shortcut: Alt+Left Arrow (evdev 105) or AC Back (evdev 158)
        if ((self.alt_pressed and key == 105) or key == 158) {
            self.ui_dirty = true;
            wpe.goBack();
            self.syncNavState();
            return;
        }

        // Forward shortcut: Alt+Right Arrow (evdev 106) or AC Forward (evdev 159)
        if ((self.alt_pressed and key == 106) or key == 159) {
            self.ui_dirty = true;
            wpe.goForward();
            self.syncNavState();
            return;
        }

        // Ctrl+H toggles history drawer (ASCII 'h', 'H', or Linux KEY_H 35)
        if (is_ctrl and (key == 'h' or key == 'H' or key == 35 or key == 0x23)) {
            self.ui_dirty = true;
            self.toggleHistory();
            return;
        }

        // Ctrl+D toggles bookmark for the current page (ASCII 'd', 'D', or Linux KEY_D 32)
        if (is_ctrl and (key == 'd' or key == 'D' or key == 32)) {
            self.toggleBookmark();
            return;
        }

        // Ctrl+B toggles sidebar collapse
        if (is_ctrl and (key == 'b' or key == 'B' or key == 48)) {
            self.toggleSidebar();
            return;
        }

        // Ctrl+Shift+N opens new Private / Ephemeral tab and focuses omnibar (or search HUD if collapsed)
        if (is_ctrl and self.shift_pressed and (key == 'n' or key == 'N' or key == 49)) {
            self.ui_dirty = true;
            self.addNewPrivateTab() catch |err| {
                std.debug.print("[ZAWRA-STATE] Ctrl+Shift+N addNewPrivateTab failed: {}\n", .{err});
                return;
            };
            if (self.sidebar_collapsed) {
                self.focus = .search_hud;
                self.omnibar.focused = false;
                self.clearAutocomplete();
            } else {
                self.focus = .omnibar;
                self.omnibar.focused = true;
                self.updateAutocomplete();
            }
            return;
        }

        // Ctrl+F opens and focuses Find in Page bar
        if (is_ctrl and (key == 'f' or key == 'F' or key == 33)) {
            self.openFindBar();
            return;
        }

        // Ctrl+T opens new tab (zawra://start) and focuses omnibar (or search HUD if collapsed)
        if (is_ctrl and (key == 't' or key == 'T' or key == 20)) {
            self.ui_dirty = true;
            self.addNewTab() catch |err| {
                std.debug.print("[ZAWRA-STATE] Ctrl+T addNewTab failed: {}\n", .{err});
                return;
            };
            if (self.sidebar_collapsed) {
                self.focus = .search_hud;
                self.omnibar.focused = false;
                self.clearAutocomplete();
            } else {
                self.focus = .omnibar;
                self.omnibar.focused = true;
                self.updateAutocomplete();
            }
            return;
        }

        // Ctrl+W closes active tab
        if (is_ctrl and (key == 'w' or key == 'W' or key == 17)) {
            for (self.tabs.items, 0..) |tab, i| {
                if (tab.active) {
                    self.ui_dirty = true;
                    self.closeTab(i) catch |err| {
                        std.debug.print("[ZAWRA-STATE] Ctrl+W closeTab failed: {}\n", .{err});
                    };
                    return;
                }
            }
            return;
        }

        // Ctrl+Tab / Ctrl+Shift+Tab cycles next / previous tab
        if (is_ctrl and (key == 15 or key == '\t')) {
            if (self.tabs.items.len > 1) {
                var active_idx: usize = 0;
                for (self.tabs.items, 0..) |tab, i| {
                    if (tab.active) {
                        active_idx = i;
                        break;
                    }
                }
                const next_idx = if (self.shift_pressed)
                    (if (active_idx == 0) self.tabs.items.len - 1 else active_idx - 1)
                else
                    (active_idx + 1) % self.tabs.items.len;
                self.setActiveTab(next_idx);
            }
            return;
        }

        // Ctrl+1..Ctrl+9 (evdev KEY_1=2 .. KEY_9=10) switches directly to tab index 0..8
        if (is_ctrl and key >= 2 and key <= 10) {
            const target_idx: usize = @intCast(key - 2);
            if (target_idx < self.tabs.items.len) {
                self.setActiveTab(target_idx);
            }
            return;
        }

        // Page zoom: Ctrl++ (KEY_EQUAL=13, KEY_KPPLUS=78), Ctrl+- (KEY_MINUS=12, KEY_KPMINUS=74), Ctrl+0 (KEY_0=11, KEY_KP0=82)
        if (is_ctrl and (key == 13 or key == 78)) {
            wpe.zoomIn();
            self.ui_dirty = true;
            return;
        }
        if (is_ctrl and (key == 12 or key == 74)) {
            wpe.zoomOut();
            self.ui_dirty = true;
            return;
        }
        if (is_ctrl and (key == 11 or key == 82)) {
            wpe.zoomReset();
            self.ui_dirty = true;
            return;
        }

        // Ctrl+L focuses omnibar (expanding collapsed sidebar if needed)
        if (is_ctrl and (key == 'l' or key == 'L' or key == 38)) {
            if (self.sidebar_collapsed) {
                self.sidebar_collapsed = false;
                self.recomputeLayout();
            }
            self.focus = .omnibar;
            self.omnibar.focused = true;
            self.updateAutocomplete();
            self.ui_dirty = true;
            return;
        }

        // Auto-focus search hud or history search when typing and nothing is currently focused
        if (self.focus == .none) {
            const active_tab = self.getActiveTabConst();
            if (active_tab) |tab| {
                if (isStartPage(tab.getUrl())) {
                    self.focus = .search_hud;
                    self.ui_dirty = true;
                } else if (isHistoryPage(tab.getUrl())) {
                    self.focus = .history_search;
                    self.ui_dirty = true;
                } else if (isBookmarksPage(tab.getUrl())) {
                    self.focus = .bookmarks_search;
                    self.ui_dirty = true;
                }
            }
        }

        if (self.focus == .search_hud) {
            // Enter key (Linux keycode 28, '\r', '\n')
            if (key == 28 or key == '\r' or key == '\n') {
                const raw_text = self.search_hud_input.getText();
                if (raw_text.len > 0) {
                    var norm_buf: [512]u8 = undefined;
                    const url = normaliseSearchOrUrl(&norm_buf, raw_text, self.search_engine);
                    self.search_hud_input.setText("");
                    self.navigateToUrl(url);
                }
                self.ui_dirty = true;
                return;
            }

            // Backspace (Linux keycode 14 or 8)
            if (key == 14 or key == 8) {
                if (self.search_hud_input.len > 0) {
                    self.search_hud_input.len -= 1;
                    self.search_hud_input.cursor_pos = self.search_hud_input.len;
                    self.ui_dirty = true;
                }
                return;
            }

            // Escape to unfocus
            if (key == 1 or key == 27) {
                self.focus = .none;
                self.ui_dirty = true;
                return;
            }

            // Printable character (prioritize evdev keycode, fallback to direct ASCII)
            const char_byte: ?u8 = if (evdevToAscii(key, self.shift_pressed)) |c|
                c
            else if (key >= 32 and key <= 126)
                @intCast(key)
            else
                null;

            if (char_byte) |c| {
                if (self.search_hud_input.len < self.search_hud_input.buffer.len) {
                    self.search_hud_input.buffer[self.search_hud_input.len] = c;
                    self.search_hud_input.len += 1;
                    self.search_hud_input.cursor_pos = self.search_hud_input.len;
                    self.ui_dirty = true;
                }
            }
        } else if (self.focus == .omnibar) {
            // Down arrow (evdev KEY_DOWN = 108)
            if (key == 108) {
                if (self.autocomplete_count > 0) {
                    if (self.autocomplete_selected) |sel| {
                        self.autocomplete_selected = (sel + 1) % self.autocomplete_count;
                    } else {
                        self.autocomplete_selected = 0;
                    }
                    self.ui_dirty = true;
                }
                return;
            }

            // Up arrow (evdev KEY_UP = 103)
            if (key == 103) {
                if (self.autocomplete_count > 0) {
                    if (self.autocomplete_selected) |sel| {
                        self.autocomplete_selected = if (sel == 0) self.autocomplete_count - 1 else sel - 1;
                    } else {
                        self.autocomplete_selected = self.autocomplete_count - 1;
                    }
                    self.ui_dirty = true;
                }
                return;
            }

            // Enter key
            if (key == 28 or key == '\r' or key == '\n') {
                if (self.autocomplete_selected) |sel| {
                    if (sel < self.autocomplete_count) {
                        var selected_buf: [256]u8 = undefined;
                        const sel_url = self.autocomplete_items[sel].getUrl();
                        const copy_len = @min(sel_url.len, selected_buf.len);
                        @memcpy(selected_buf[0..copy_len], sel_url[0..copy_len]);
                        self.clearAutocomplete();
                        self.navigateToUrl(selected_buf[0..copy_len]);
                        return;
                    }
                }
                const raw_text = self.omnibar.getText();
                if (raw_text.len > 0) {
                    var norm_buf: [512]u8 = undefined;
                    const url = normaliseSearchOrUrl(&norm_buf, raw_text, self.search_engine);
                    self.clearAutocomplete();
                    self.navigateToUrl(url);
                }
                self.focus = .none;
                self.omnibar.focused = false;
                self.clearAutocomplete();
                self.ui_dirty = true;
                return;
            }

            // Backspace
            if (key == 14 or key == 8) {
                if (self.omnibar.len > 0) {
                    self.omnibar.len -= 1;
                    self.omnibar.cursor_pos = self.omnibar.len;
                    self.updateAutocomplete();
                    self.ui_dirty = true;
                }
                return;
            }

            // Escape
            if (key == 1 or key == 27) {
                self.focus = .none;
                self.omnibar.focused = false;
                self.clearAutocomplete();
                self.recomputeLayout();
                self.ui_dirty = true;
                return;
            }

            // Printable character (prioritize evdev keycode, fallback to direct ASCII)
            const char_byte: ?u8 = if (evdevToAscii(key, self.shift_pressed)) |c|
                c
            else if (key >= 32 and key <= 126)
                @intCast(key)
            else
                null;

            if (char_byte) |c| {
                if (self.omnibar.len < self.omnibar.buffer.len) {
                    self.omnibar.buffer[self.omnibar.len] = c;
                    self.omnibar.len += 1;
                    self.omnibar.cursor_pos = self.omnibar.len;
                    self.updateAutocomplete();
                    self.ui_dirty = true;
                }
            }
        } else if (self.focus == .find_bar) {
            // Enter / Shift+Enter
            if (key == 28 or key == '\r' or key == '\n') {
                if (self.shift_pressed) {
                    wpe.findPrev();
                } else {
                    wpe.findNext();
                }
                self.ui_dirty = true;
                return;
            }

            // Backspace
            if (key == 14 or key == 8) {
                if (self.find_len > 0) {
                    self.find_len -= 1;
                    wpe.findText(self.getFindText());
                    self.ui_dirty = true;
                }
                return;
            }

            // Escape closes Find bar
            if (key == 1 or key == 27) {
                self.closeFindBar();
                return;
            }

            // Printable character
            const char_byte: ?u8 = if (evdevToAscii(key, self.shift_pressed)) |c|
                c
            else if (key >= 32 and key <= 126)
                @intCast(key)
            else
                null;

            if (char_byte) |c| {
                if (self.find_len < self.find_buf.len) {
                    self.find_buf[self.find_len] = c;
                    self.find_len += 1;
                    wpe.findText(self.getFindText());
                    self.ui_dirty = true;
                }
            }
        } else if (self.focus == .history_search) {
            // Enter key
            if (key == 28 or key == '\r' or key == '\n') {
                const raw_text = self.history_search_input.getText();
                if (raw_text.len > 0) {
                    var norm_buf: [512]u8 = undefined;
                    const url = normaliseSearchOrUrl(&norm_buf, raw_text, self.search_engine);
                    self.history_search_input.setText("");
                    self.navigateToUrl(url);
                }
                self.ui_dirty = true;
                return;
            }

            // Backspace
            if (key == 14 or key == 8) {
                if (self.history_search_input.len > 0) {
                    self.history_search_input.len -= 1;
                    self.history_search_input.cursor_pos = self.history_search_input.len;
                    self.ui_dirty = true;
                }
                return;
            }

            // Escape
            if (key == 1 or key == 27) {
                self.focus = .none;
                self.ui_dirty = true;
                return;
            }

            // Printable character
            const char_byte: ?u8 = if (evdevToAscii(key, self.shift_pressed)) |c|
                c
            else if (key >= 32 and key <= 126)
                @intCast(key)
            else
                null;

            if (char_byte) |c| {
                if (self.history_search_input.len < self.history_search_input.buffer.len) {
                    self.history_search_input.buffer[self.history_search_input.len] = c;
                    self.history_search_input.len += 1;
                    self.history_search_input.cursor_pos = self.history_search_input.len;
                    self.ui_dirty = true;
                }
            }
        } else if (self.focus == .bookmarks_search) {
            // Enter key navigates to first matching bookmark if any
            if (key == 28 or key == '\r' or key == '\n') {
                if (self.layout.bookmarks_page_item_count > 0) {
                    const idx = self.layout.bookmarks_page_item_indices[0];
                    if (idx < self.bookmarks.items.len) {
                        self.navigateToUrl(self.bookmarks.items[idx].url);
                    }
                }
                self.ui_dirty = true;
                return;
            }

            // Backspace
            if (key == 14 or key == 8) {
                if (self.bookmarks_search_input.len > 0) {
                    self.bookmarks_search_input.len -= 1;
                    self.bookmarks_search_input.cursor_pos = self.bookmarks_search_input.len;
                    self.recomputeLayout();
                    self.ui_dirty = true;
                }
                return;
            }

            // Escape
            if (key == 1 or key == 27) {
                self.focus = .none;
                self.ui_dirty = true;
                return;
            }

            // Printable character
            const char_byte: ?u8 = if (evdevToAscii(key, self.shift_pressed)) |c|
                c
            else if (key >= 32 and key <= 126)
                @intCast(key)
            else
                null;

            if (char_byte) |c| {
                if (self.bookmarks_search_input.len < self.bookmarks_search_input.buffer.len) {
                    self.bookmarks_search_input.buffer[self.bookmarks_search_input.len] = c;
                    self.bookmarks_search_input.len += 1;
                    self.bookmarks_search_input.cursor_pos = self.bookmarks_search_input.len;
                    self.recomputeLayout();
                    self.ui_dirty = true;
                }
            }
        }
    }

    pub fn handleMouseMove(self: *ShellState, mx: f32, my: f32) void {
        self.mouse_x = mx;
        self.mouse_y = my;
        var hover_changed: bool = false;

        // Check dots hover
        const hov_dot0 = !self.sidebar_collapsed and self.layout.dot_close_rect.contains(mx, my);
        if (self.control_dots[0].hovered != hov_dot0) {
            self.control_dots[0].hovered = hov_dot0;
            hover_changed = true;
        }
        const hov_dot1 = !self.sidebar_collapsed and self.layout.dot_minimize_rect.contains(mx, my);
        if (self.control_dots[1].hovered != hov_dot1) {
            self.control_dots[1].hovered = hov_dot1;
            hover_changed = true;
        }
        const hov_dot2 = !self.sidebar_collapsed and self.layout.dot_maximize_rect.contains(mx, my);
        if (self.control_dots[2].hovered != hov_dot2) {
            self.control_dots[2].hovered = hov_dot2;
            hover_changed = true;
        }

        // Check pills hover
        const hov_pill0 = self.layout.pill_google_rect.contains(mx, my);
        if (self.pills[0].hovered != hov_pill0) {
            self.pills[0].hovered = hov_pill0;
            hover_changed = true;
        }
        const hov_pill1 = self.layout.pill_duck_rect.contains(mx, my);
        if (self.pills[1].hovered != hov_pill1) {
            self.pills[1].hovered = hov_pill1;
            hover_changed = true;
        }

        // Check explore items hover
        for (&self.explore_items, 0..) |*item, i| {
            if (i < 4) {
                const hov = !self.sidebar_collapsed and self.layout.explore_item_rects[i].contains(mx, my);
                if (item.hovered != hov) {
                    item.hovered = hov;
                    hover_changed = true;
                }
            }
        }

        // Check tab [+] button hover
        const hov_new_btn = !self.sidebar_collapsed and self.layout.tab_new_btn_rect.contains(mx, my);
        if (self.tab_new_btn_hovered != hov_new_btn) {
            self.tab_new_btn_hovered = hov_new_btn;
            hover_changed = true;
        }

        // Check tab cards and [x] close button hover
        for (self.tabs.items, 0..) |*tab, i| {
            if (i < self.layout.tab_count) {
                const close_hov = self.layout.tab_close_rects[i].contains(mx, my);
                if (tab.close_hovered != close_hov) {
                    tab.close_hovered = close_hov;
                    hover_changed = true;
                }
                const tab_hov = self.layout.tab_rects[i].contains(mx, my) and !close_hov;
                if (tab.hovered != tab_hov) {
                    tab.hovered = tab_hov;
                    hover_changed = true;
                }
            }
        }

        // Check navigation cluster hover (Back, Forward, Reload)
        const hov_nav_back = !self.sidebar_collapsed and self.layout.nav_back_rect.contains(mx, my);
        if (self.nav_back_hovered != hov_nav_back) {
            self.nav_back_hovered = hov_nav_back;
            hover_changed = true;
        }
        const hov_nav_fwd = !self.sidebar_collapsed and self.layout.nav_fwd_rect.contains(mx, my);
        if (self.nav_fwd_hovered != hov_nav_fwd) {
            self.nav_fwd_hovered = hov_nav_fwd;
            hover_changed = true;
        }
        const hov_nav_reload = !self.sidebar_collapsed and self.layout.nav_reload_rect.contains(mx, my);
        if (self.nav_reload_hovered != hov_nav_reload) {
            self.nav_reload_hovered = hov_nav_reload;
            hover_changed = true;
        }

        // Check history button in sidebar footer
        const hov_hist_btn = !self.sidebar_collapsed and self.layout.history_btn_rect.contains(mx, my);
        if (self.history_btn_hovered != hov_hist_btn) {
            self.history_btn_hovered = hov_hist_btn;
            hover_changed = true;
        }
        const hov_col_btn = self.layout.collapse_btn_rect.contains(mx, my);
        if (self.collapse_btn_hovered != hov_col_btn) {
            self.collapse_btn_hovered = hov_col_btn;
            hover_changed = true;
        }

        // Check history drawer hover
        if (self.history_open) {
            const hov_hist_close = self.layout.history_close_btn_rect.contains(mx, my);
            if (self.history_close_hovered != hov_hist_close) {
                self.history_close_hovered = hov_hist_close;
                hover_changed = true;
            }
            for (self.history_items.items, 0..) |*item, i| {
                if (i < self.layout.history_item_count) {
                    const hov = self.layout.history_item_rects[i].contains(mx, my);
                    if (item.hovered != hov) {
                        item.hovered = hov;
                        hover_changed = true;
                    }
                }
            }
        }

        // Start page shortcuts hover
        for (&self.shortcuts, 0..) |*item, i| {
            const hov = self.layout.shortcut_rects[i].contains(mx, my);
            if (item.hovered != hov) {
                item.hovered = hov;
                hover_changed = true;
            }
        }
        const hov_start_search = self.layout.start_search_rect.contains(mx, my);
        if (self.start_search_hovered != hov_start_search) {
            self.start_search_hovered = hov_start_search;
            hover_changed = true;
        }

        // Check omnibar autocomplete hover
        var new_ac_hov: ?usize = null;
        if (!self.sidebar_collapsed and self.omnibar.focused and self.autocomplete_count > 0) {
            for (0..self.autocomplete_count) |i| {
                if (self.layout.autocomplete_item_rects[i].contains(mx, my)) {
                    new_ac_hov = i;
                    break;
                }
            }
        }
        if (self.autocomplete_hovered != new_ac_hov) {
            self.autocomplete_hovered = new_ac_hov;
            hover_changed = true;
        }

        // Check omnibar bookmark star button hover
        const hov_star = !self.sidebar_collapsed and self.layout.omnibar_star_rect.contains(mx, my);
        if (self.omnibar_star_hovered != hov_star) {
            self.omnibar_star_hovered = hov_star;
            hover_changed = true;
        }

        // Check History / Bookmarks / Downloads page hover
        if (self.getActiveTabConst()) |tab| {
            if (isHistoryPage(tab.getUrl())) {
                const hov_clear = self.layout.history_page_clear_btn_rect.contains(mx, my);
                if (self.history_clear_hovered != hov_clear) {
                    self.history_clear_hovered = hov_clear;
                    hover_changed = true;
                }
                for (self.history_items.items, 0..) |*item, i| {
                    if (i < self.layout.history_page_item_count) {
                        const hov = self.layout.history_page_item_rects[i].contains(mx, my);
                        if (item.hovered != hov) {
                            item.hovered = hov;
                            hover_changed = true;
                        }
                    }
                }
            } else if (isBookmarksPage(tab.getUrl())) {
                for (self.bookmarks.items) |*item| {
                    item.hovered = false;
                    item.delete_hovered = false;
                }
                for (0..self.layout.bookmarks_page_item_count) |slot| {
                    const idx = self.layout.bookmarks_page_item_indices[slot];
                    if (idx < self.bookmarks.items.len) {
                        const del_hov = self.layout.bookmarks_page_item_delete_rects[slot].contains(mx, my);
                        const card_hov = self.layout.bookmarks_page_item_rects[slot].contains(mx, my) and !del_hov;
                        if (self.bookmarks.items[idx].delete_hovered != del_hov or self.bookmarks.items[idx].hovered != card_hov) {
                            self.bookmarks.items[idx].delete_hovered = del_hov;
                            self.bookmarks.items[idx].hovered = card_hov;
                            hover_changed = true;
                        }
                    }
                }
            } else if (isDownloadsPage(tab.getUrl())) {
                const hov_dl_clear = self.layout.downloads_page_clear_btn_rect.contains(mx, my);
                if (self.downloads_clear_hovered != hov_dl_clear) {
                    self.downloads_clear_hovered = hov_dl_clear;
                    hover_changed = true;
                }
                for (self.downloads.items, 0..) |*item, i| {
                    if (i < self.layout.downloads_page_item_count) {
                        const hov = self.layout.downloads_page_item_rects[i].contains(mx, my);
                        if (item.hovered != hov) {
                            item.hovered = hov;
                            hover_changed = true;
                        }
                    }
                }
            } else if (isSettingsPage(tab.getUrl())) {
                const hov_sieve = self.layout.settings_sieve_toggle_rect.contains(mx, my);
                if (self.settings_sieve_toggle_hovered != hov_sieve) {
                    self.settings_sieve_toggle_hovered = hov_sieve;
                    hover_changed = true;
                }
                const hov_dark = self.layout.settings_dark_mode_toggle_rect.contains(mx, my);
                if (self.settings_dark_mode_hovered != hov_dark) {
                    self.settings_dark_mode_hovered = hov_dark;
                    hover_changed = true;
                }
                for (0..3) |i| {
                    const hov_eng = self.layout.settings_engine_rects[i].contains(mx, my);
                    if (self.settings_engine_hovered[i] != hov_eng) {
                        self.settings_engine_hovered[i] = hov_eng;
                        hover_changed = true;
                    }
                }
                const hov_brave_imp = self.layout.settings_import_brave_rect.contains(mx, my);
                if (self.settings_import_brave_hovered != hov_brave_imp) {
                    self.settings_import_brave_hovered = hov_brave_imp;
                    hover_changed = true;
                }
                const hov_ff_imp = self.layout.settings_import_firefox_rect.contains(mx, my);
                if (self.settings_import_firefox_hovered != hov_ff_imp) {
                    self.settings_import_firefox_hovered = hov_ff_imp;
                    hover_changed = true;
                }
            }
        }
        const hov_settings_btn = !self.sidebar_collapsed and self.layout.settings_btn_rect.contains(mx, my);
        if (self.settings_btn_hovered != hov_settings_btn) {
            self.settings_btn_hovered = hov_settings_btn;
            hover_changed = true;
        }

        if (hover_changed) {
            self.ui_dirty = true;
        }
    }

    pub fn handleMouseDown(self: *ShellState, mx: f32, my: f32) void {
        self.ui_dirty = true;

        // Collapse/Expand button click in footer (always active)
        if (self.layout.collapse_btn_rect.contains(mx, my)) {
            self.toggleSidebar();
            return;
        }

        // Collapsed tab-rail icon clicks switch tabs
        if (self.sidebar_collapsed) {
            for (self.tabs.items, 0..) |_, i| {
                if (i < self.layout.tab_count and self.layout.tab_rects[i].contains(mx, my)) {
                    self.setActiveTab(i);
                    return;
                }
            }
        } else {
            // Nav cluster controls (Back, Forward, Reload)
            if (self.layout.nav_reload_rect.contains(mx, my)) {
                wpe.reload();
                self.syncNavState();
                self.ui_dirty = true;
                return;
            }
            if (self.layout.nav_back_rect.contains(mx, my)) {
                wpe.goBack();
                self.syncNavState();
                self.ui_dirty = true;
                return;
            }
            if (self.layout.nav_fwd_rect.contains(mx, my)) {
                wpe.goForward();
                self.syncNavState();
                self.ui_dirty = true;
                return;
            }

            // 0. History & Settings button click in footer
            if (self.layout.history_btn_rect.contains(mx, my)) {
                self.toggleHistory();
                return;
            }
            if (self.layout.settings_btn_rect.contains(mx, my)) {
                self.history_open = false;
                self.navigateToUrl("zawra://settings");
                return;
            }
        }

        // If History drawer is open
        if (self.history_open) {
            if (self.layout.history_close_btn_rect.contains(mx, my)) {
                self.history_open = false;
                return;
            }
            if (self.layout.history_drawer_clear_1h_rect.contains(mx, my)) {
                self.clearHistoryLastHour();
                return;
            }
            if (self.layout.history_drawer_clear_all_rect.contains(mx, my)) {
                self.clearHistory();
                return;
            }
            for (self.history_items.items, 0..) |item, i| {
                if (i < self.layout.history_item_count) {
                    if (self.layout.history_drawer_item_delete_rects[i].contains(mx, my)) {
                        self.deleteHistoryItem(i);
                        return;
                    }
                    if (self.layout.history_item_rects[i].contains(mx, my)) {
                        self.navigateToUrl(item.url);
                        self.history_open = false;
                        return;
                    }
                }
            }
            if (self.layout.history_drawer_rect.contains(mx, my)) {
                return;
            }
        }

        if (!self.sidebar_collapsed) {
            // Omnibar Autocomplete suggestion clicks (drawn above Explore/Tabs inside sidebar)
            if (self.omnibar.focused and self.autocomplete_count > 0) {
                for (0..self.autocomplete_count) |i| {
                    if (self.layout.autocomplete_item_rects[i].contains(mx, my)) {
                        var selected_buf: [256]u8 = undefined;
                        const sel_url = self.autocomplete_items[i].getUrl();
                        const copy_len = @min(sel_url.len, selected_buf.len);
                        @memcpy(selected_buf[0..copy_len], sel_url[0..copy_len]);
                        self.clearAutocomplete();
                        self.navigateToUrl(selected_buf[0..copy_len]);
                        return;
                    }
                }
                if (self.layout.autocomplete_container_rect.contains(mx, my)) {
                    return;
                }
            }

            // Find in Page bar clicks
            if (self.find_open) {
                if (self.layout.find_close_rect.contains(mx, my)) {
                    self.closeFindBar();
                    return;
                }
                if (self.layout.find_prev_rect.contains(mx, my)) {
                    wpe.findPrev();
                    return;
                }
                if (self.layout.find_next_rect.contains(mx, my)) {
                    wpe.findNext();
                    return;
                }
                if (self.layout.find_bar_rect.contains(mx, my)) {
                    self.focus = .find_bar;
                    self.omnibar.focused = false;
                    self.clearAutocomplete();
                    return;
                }
            }

            // Tab [+] button click
            if (self.layout.tab_new_btn_rect.contains(mx, my)) {
                self.addNewTab() catch |err| {
                    std.debug.print("[ZAWRA-STATE] tab [+] addNewTab failed: {}\n", .{err});
                };
                return;
            }

            // Tab [x] close click & tab selection click
            for (self.tabs.items, 0..) |_, i| {
                if (i < self.layout.tab_count) {
                    if (self.layout.tab_close_rects[i].contains(mx, my)) {
                        self.closeTab(i) catch |err| {
                            std.debug.print("[ZAWRA-STATE] tab [x] closeTab failed: {}\n", .{err});
                        };
                        return;
                    }
                    if (self.layout.tab_rects[i].contains(mx, my)) {
                        self.setActiveTab(i);
                        return;
                    }
                }
            }

            // Explore click
            for (&self.explore_items, 0..) |*item, i| {
                if (i < 4 and self.layout.explore_item_rects[i].contains(mx, my)) {
                    for (&self.explore_items) |*other| other.active = false;
                    item.active = true;
                    if (std.mem.eql(u8, item.name, "History")) {
                        self.history_open = false;
                        self.navigateToUrl("zawra://history");
                    } else if (std.mem.eql(u8, item.name, "Bookmarks")) {
                        self.history_open = false;
                        self.navigateToUrl("zawra://bookmarks");
                    } else if (std.mem.eql(u8, item.name, "Downloads")) {
                        self.history_open = false;
                        self.navigateToUrl("zawra://downloads");
                    } else if (std.mem.eql(u8, item.name, "Settings")) {
                        self.history_open = false;
                        self.navigateToUrl("zawra://settings");
                    }
                    return;
                }
            }
        }

        // Viewport elements: History Page vs Start Page
        if (self.getActiveTab()) |tab| {
            if (isHistoryPage(tab.getUrl())) {
                if (self.layout.history_page_clear_1h_btn_rect.contains(mx, my)) {
                    self.clearHistoryLastHour();
                    return;
                }
                if (self.layout.history_page_clear_btn_rect.contains(mx, my)) {
                    self.clearHistory();
                    return;
                }
                if (self.layout.history_page_search_rect.contains(mx, my)) {
                    self.focus = .history_search;
                    self.omnibar.focused = false;
                    return;
                }
                for (self.history_items.items, 0..) |item, i| {
                    if (i < self.layout.history_page_item_count) {
                        if (self.layout.history_page_item_delete_rects[i].contains(mx, my)) {
                            self.deleteHistoryItem(i);
                            return;
                        }
                        if (self.layout.history_page_item_rects[i].contains(mx, my)) {
                            self.navigateToUrl(item.url);
                            return;
                        }
                    }
                }
            } else if (isBookmarksPage(tab.getUrl())) {
                if (self.layout.bookmarks_page_search_rect.contains(mx, my)) {
                    self.focus = .bookmarks_search;
                    self.omnibar.focused = false;
                    return;
                }
                for (0..self.layout.bookmarks_page_item_count) |slot| {
                    const idx = self.layout.bookmarks_page_item_indices[slot];
                    if (idx < self.bookmarks.items.len) {
                        if (self.layout.bookmarks_page_item_delete_rects[slot].contains(mx, my)) {
                            const target_url = self.bookmarks.items[idx].url;
                            self.deleteBookmarkByUrl(target_url);
                            return;
                        }
                        if (self.layout.bookmarks_page_item_rects[slot].contains(mx, my)) {
                            self.navigateToUrl(self.bookmarks.items[idx].url);
                            return;
                        }
                    }
                }
            } else if (isDownloadsPage(tab.getUrl())) {
                if (self.layout.downloads_page_clear_btn_rect.contains(mx, my)) {
                    self.clearCompletedDownloads();
                    return;
                }
            } else if (isSettingsPage(tab.getUrl())) {
                if (self.layout.settings_sieve_toggle_rect.contains(mx, my)) {
                    self.toggleSieveForLastDomain();
                    return;
                }
                if (self.layout.settings_dark_mode_toggle_rect.contains(mx, my)) {
                    self.toggleDarkMode();
                    return;
                }
                const engines = [_]SearchEngine{ .google, .duckduckgo, .brave };
                for (engines, 0..) |eng, i| {
                    if (self.layout.settings_engine_rects[i].contains(mx, my)) {
                        self.setSearchEngine(eng);
                        return;
                    }
                }
                if (self.layout.settings_import_brave_rect.contains(mx, my)) {
                    self.importCookiesFromBrowser(1);
                    return;
                }
                if (self.layout.settings_import_firefox_rect.contains(mx, my)) {
                    self.importCookiesFromBrowser(2);
                    return;
                }
            } else if (isStartPage(tab.getUrl())) {
                // Search pills inside HUD
                if (self.layout.pill_google_rect.contains(mx, my)) {
                    self.setSearchEngine(.google);
                    self.focus = .search_hud;
                    self.omnibar.focused = false;
                    return;
                }
                if (self.layout.pill_duck_rect.contains(mx, my)) {
                    self.setSearchEngine(.duckduckgo);
                    self.focus = .search_hud;
                    self.omnibar.focused = false;
                    return;
                }

                // Shortcuts (GitHub, Rust Docs, Wayland Specs, Hajr Dev)
                for (self.shortcuts, 0..) |item, i| {
                    if (self.layout.shortcut_rects[i].contains(mx, my)) {
                        self.navigateToUrl(item.url);
                        return;
                    }
                }

                // Central Search HUD focus
                if (self.layout.start_search_rect.contains(mx, my)) {
                    self.focus = .search_hud;
                    self.omnibar.focused = false;
                    return;
                }
            }
        }

        if (!self.sidebar_collapsed) {
            // Omnibar bookmark star toggle (checked before omnibar_rect)
            if (self.layout.omnibar_star_rect.contains(mx, my)) {
                self.toggleBookmark();
                return;
            }

            // Omnibar focus
            if (self.layout.omnibar_rect.contains(mx, my)) {
                self.focus = .omnibar;
                self.omnibar.focused = true;
                self.updateAutocomplete();
                return;
            }
        }

        self.focus = .none;
        self.omnibar.focused = false;
        self.clearAutocomplete();
    }

    pub fn handleMouseUp(self: *ShellState, mx: f32, my: f32) void {
        self.ui_dirty = true;
        _ = mx;
        _ = my;
    }

    pub fn recomputeLayout(self: *ShellState) void {
        self.ui_dirty = true;
        const w: f32 = @floatFromInt(self.window_width);
        const h: f32 = @floatFromInt(self.window_height);

        // Sidebar width is fixed at 260px matching official mockup
        const sidebar_w: f32 = if (self.sidebar_collapsed) 36.0 else 260.0;
        self.layout.sidebar_rect = Rect{ .x = 0, .y = 0, .w = sidebar_w, .h = h };
        self.layout.viewport_rect = Rect{ .x = sidebar_w, .y = 0, .w = w - sidebar_w, .h = h };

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
            self.layout.find_bar_rect = Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
            self.layout.find_prev_rect = Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
            self.layout.find_next_rect = Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
            self.layout.find_close_rect = Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
        }

        // 4c. Omnibar Autocomplete Suggestion List (inside sidebar, x < 260)
        if (self.omnibar.focused and self.autocomplete_count > 0 and !self.sidebar_collapsed) {
            const ac_y: f32 = omnibar_y + 38.0;
            const ac_h: f32 = 8.0 + @as(f32, @floatFromInt(self.autocomplete_count)) * 38.0;
            self.layout.autocomplete_container_rect = Rect{ .x = 16.0, .y = ac_y, .w = 228.0, .h = ac_h };
            for (0..4) |i| {
                if (i < self.autocomplete_count) {
                    self.layout.autocomplete_item_rects[i] = Rect{
                        .x = 20.0,
                        .y = ac_y + 4.0 + @as(f32, @floatFromInt(i)) * 38.0,
                        .w = 220.0,
                        .h = 34.0,
                    };
                } else {
                    self.layout.autocomplete_item_rects[i] = Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
                }
            }
        } else {
            self.layout.autocomplete_container_rect = Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
            for (0..4) |i| {
                self.layout.autocomplete_item_rects[i] = Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
            }
        }

        // 5. Explore Section (History, Bookmarks, Downloads, Settings)
        const explore_y: f32 = if (self.find_open and !self.sidebar_collapsed) 198.0 else 164.0;
        self.layout.explore_heading_pos = .{ 20.0, explore_y };

        const item_start_y: f32 = explore_y + 18.0;
        for (0..4) |i| {
            const item_y = item_start_y + @as(f32, @floatFromInt(i)) * 32.0;
            self.layout.explore_item_rects[i] = Rect{ .x = 16.0, .y = item_y, .w = 228.0, .h = 28.0 };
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
                const rail_y = 12.0 + @as(f32, @floatFromInt(i)) * 32.0;
                self.layout.tab_rects[i] = Rect{ .x = 6.0, .y = rail_y, .w = 24.0, .h = 24.0 };
                self.layout.tab_close_rects[i] = Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
            } else {
                const ty = tab_start_y + @as(f32, @floatFromInt(i)) * 36.0;
                const trect = Rect{ .x = 16.0, .y = ty, .w = 228.0, .h = 32.0 };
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
            const iy = 70.0 + @as(f32, @floatFromInt(i)) * 52.0;
            self.layout.history_item_rects[i] = Rect{
                .x = sidebar_w + 14.0,
                .y = iy,
                .w = drawer_w - 28.0,
                .h = 44.0,
            };
            self.layout.history_drawer_item_delete_rects[i] = Rect{
                .x = sidebar_w + drawer_w - 38.0,
                .y = iy + 11.0,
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
            const fi: f32 = @floatFromInt(i);
            self.layout.shortcut_rects[i] = Rect{
                .x = card_start_x + fi * (card_w + card_gap),
                .y = cards_y,
                .w = card_w,
                .h = card_h,
            };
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
        const hp_w = @min((w - sidebar_w) - 100.0, 760.0);
        self.layout.history_page_title_pos = .{ hp_x, 50.0 };
        self.layout.history_page_subtitle_pos = .{ hp_x, 82.0 };

        const hp_search_w = @min(hp_w - 220.0, 440.0);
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

        const hp_items_y = 176.0;
        const max_hp_items = @min(self.history_items.items.len, 10);
        self.layout.history_page_item_count = max_hp_items;
        for (0..max_hp_items) |i| {
            const iy = hp_items_y + @as(f32, @floatFromInt(i)) * 62.0;
            self.layout.history_page_item_rects[i] = Rect{
                .x = hp_x,
                .y = iy,
                .w = hp_w,
                .h = 52.0,
            };
            self.layout.history_page_item_delete_rects[i] = Rect{
                .x = hp_x + hp_w - 36.0,
                .y = iy + 14.0,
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
            const iy = hp_items_y + @as(f32, @floatFromInt(bm_slot)) * 62.0;
            self.layout.bookmarks_page_item_rects[bm_slot] = Rect{
                .x = hp_x,
                .y = iy,
                .w = hp_w,
                .h = 52.0,
            };
            self.layout.bookmarks_page_item_delete_rects[bm_slot] = Rect{
                .x = hp_x + hp_w - 36.0,
                .y = iy + 14.0,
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
            const iy = dl_items_y + @as(f32, @floatFromInt(i)) * 78.0;
            self.layout.downloads_page_item_rects[i] = Rect{
                .x = hp_x,
                .y = iy,
                .w = hp_w,
                .h = 68.0,
            };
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
            self.layout.settings_engine_rects[i] = Rect{
                .x = search_card.x + 20.0 + @as(f32, @floatFromInt(i)) * (eng_w + eng_gap),
                .y = search_card.y + 58.0,
                .w = eng_w,
                .h = 34.0,
            };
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
};

// ── Unit Tests ───────────────────────────────────────────────────────────────

test "boot with exactly 1 tab" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    try std.testing.expectEqual(@as(usize, 1), state.tabs.items.len);
    try std.testing.expectEqualStrings("New Tab", state.tabs.items[0].getTitle());
    try std.testing.expectEqualStrings("zawra://start", state.tabs.items[0].getUrl());
    try std.testing.expect(state.tabs.items[0].active);
    try std.testing.expectEqual(FocusTarget.search_hud, state.focus);
}

test "addNewTab and closeTab functionality" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // Spawn 2nd tab
    try state.addNewTab();
    try std.testing.expectEqual(@as(usize, 2), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[1].active);
    try std.testing.expect(!state.tabs.items[0].active);

    // Spawn 3rd tab
    try state.addNewTab();
    try std.testing.expectEqual(@as(usize, 3), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[2].active);

    // Close 3rd tab -> 2nd tab becomes active
    try state.closeTab(2);
    try std.testing.expectEqual(@as(usize, 2), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[1].active);

    // Close remaining tabs -> never leaves 0 tabs, spawns clean new tab
    try state.closeTab(1);
    try state.closeTab(0);
    try std.testing.expectEqual(@as(usize, 1), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[0].active);
}

test "tab new button click via handleMouseDown" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // Initially 1 tab
    state.navigateToUrl("https://doc.rust-lang.org/book/");
    try std.testing.expectEqualStrings("https://doc.rust-lang.org/book/", state.tabs.items[0].getUrl());

    // Click [+] button
    const btn = state.layout.tab_new_btn_rect;
    state.handleMouseDown(btn.x + 2.0, btn.y + 2.0);

    // Now 2 tabs, tab 1 active and is start page
    try std.testing.expectEqual(@as(usize, 2), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[1].active);
    try std.testing.expectEqualStrings("New Tab", state.tabs.items[1].getTitle());
    try std.testing.expectEqualStrings("zawra://start", state.tabs.items[1].getUrl());

    // Switch back to tab 0 by clicking tab 0 rect
    const tab0_rect = state.layout.tab_rects[0];
    state.handleMouseDown(tab0_rect.x + 10.0, tab0_rect.y + 10.0);
    try std.testing.expect(state.tabs.items[0].active);
    try std.testing.expect(!state.tabs.items[1].active);
    try std.testing.expectEqualStrings("https://doc.rust-lang.org/book/", state.tabs.items[0].getUrl());
}

test "normaliseSearchOrUrl resolution" {
    var buf: [512]u8 = undefined;

    // Direct URLs
    const url1 = ShellState.normaliseSearchOrUrl(&buf, "https://example.com", .google);
    try std.testing.expectEqualStrings("https://example.com", url1);

    const url2 = ShellState.normaliseSearchOrUrl(&buf, "github.com", .google);
    try std.testing.expectEqualStrings("https://github.com", url2);

    // Search query with Google
    const q1 = ShellState.normaliseSearchOrUrl(&buf, "vulkan graphics guide", .google);
    try std.testing.expectEqualStrings("https://www.google.com/search?q=vulkan+graphics+guide", q1);

    // Search query with DuckDuckGo
    const q2 = ShellState.normaliseSearchOrUrl(&buf, "vulkan graphics guide", .duckduckgo);
    try std.testing.expectEqualStrings("https://duckduckgo.com/?q=vulkan+graphics+guide", q2);
}

test "search hud click to focus, typing and navigation" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // Click outside unfocuses
    state.handleMouseDown(500, 50);
    try std.testing.expectEqual(FocusTarget.none, state.focus);

    // Click on search hud focuses
    const hud = state.layout.start_search_rect;
    state.handleMouseDown(hud.x + 10, hud.y + 10);
    try std.testing.expectEqual(FocusTarget.search_hud, state.focus);

    // Type "wayland" (keycodes 17, 30, 21, 38, 30, 49, 32)
    state.handleKey(17, true, false); // w
    state.handleKey(30, true, false); // a
    state.handleKey(21, true, false); // y
    state.handleKey(38, true, false); // l
    state.handleKey(30, true, false); // a
    state.handleKey(49, true, false); // n
    state.handleKey(32, true, false); // d
    try std.testing.expectEqualStrings("wayland", state.search_hud_input.getText());

    // Backspace
    state.handleKey(14, true, false); // backspace deletes 'd'
    try std.testing.expectEqualStrings("waylan", state.search_hud_input.getText());

    // Switch search engine to DuckDuckGo via pill click
    const dp = state.layout.pill_duck_rect;
    state.handleMouseDown(dp.x + 5, dp.y + 5);
    try std.testing.expectEqual(SearchEngine.duckduckgo, state.search_engine);
    try std.testing.expectEqual(FocusTarget.search_hud, state.focus);

    // Press Enter (keycode 28)
    state.handleKey(28, true, false);
    // Tab url should now be navigated to duckduckgo search
    const active_tab = state.getActiveTab().?;
    try std.testing.expectEqualStrings("https://duckduckgo.com/?q=waylan", active_tab.getUrl());
    try std.testing.expectEqual(FocusTarget.none, state.focus);
}

test "ui_dirty flag tracking" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // After init, ui_dirty should be true
    try std.testing.expect(state.ui_dirty);

    // Clear dirty flag (simulating frame render)
    state.ui_dirty = false;
    try std.testing.expect(!state.ui_dirty);

    // Mouse move without hover change should NOT dirty UI
    state.handleMouseMove(500, 500);
    state.ui_dirty = false;
    state.handleMouseMove(501, 501);
    try std.testing.expect(!state.ui_dirty);

    // Hovering a known button changes hover state and dirties UI
    const btn = state.layout.tab_new_btn_rect;
    state.handleMouseMove(btn.x + 2.0, btn.y + 2.0);
    try std.testing.expect(state.ui_dirty);

    // Reset and test key press
    state.ui_dirty = false;
    state.handleKey(30, true, false); // type 'a'
    try std.testing.expect(state.ui_dirty);

    // Reset and test tab creation
    state.ui_dirty = false;
    try state.addNewTab();
    try std.testing.expect(state.ui_dirty);

    // Reset and test mouse up
    state.ui_dirty = false;
    state.handleMouseUp(100, 100);
    try std.testing.expect(state.ui_dirty);
}

test "loadRecentHistory buffer boundary and clamping safety" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    state.loadRecentHistory();
    state.loadRecentHistory();
    try std.testing.expect(state.history_items.items.len <= 16);
}

test "navigation buttons mouse down triggers reload, back, and forward" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    wpe.test_reload_count = 0;
    wpe.test_reload_bypass_count = 0;
    wpe.test_back_count = 0;
    wpe.test_forward_count = 0;

    // Click Reload button
    const reload_rect = state.layout.nav_reload_rect;
    state.handleMouseDown(reload_rect.x + 5.0, reload_rect.y + 5.0);
    try std.testing.expectEqual(@as(u32, 1), wpe.test_reload_count);
    try std.testing.expect(state.ui_dirty);

    // Click Back button
    const back_rect = state.layout.nav_back_rect;
    state.handleMouseDown(back_rect.x + 5.0, back_rect.y + 5.0);
    try std.testing.expectEqual(@as(u32, 1), wpe.test_back_count);
    try std.testing.expect(state.ui_dirty);

    // Click Forward button
    const fwd_rect = state.layout.nav_fwd_rect;
    state.handleMouseDown(fwd_rect.x + 5.0, fwd_rect.y + 5.0);
    try std.testing.expectEqual(@as(u32, 1), wpe.test_forward_count);
    try std.testing.expect(state.ui_dirty);
}

test "navigation buttons hover tracking" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    try std.testing.expect(!state.nav_back_hovered);
    try std.testing.expect(!state.nav_fwd_hovered);
    try std.testing.expect(!state.nav_reload_hovered);

    // Hover Reload
    const reload_rect = state.layout.nav_reload_rect;
    state.handleMouseMove(reload_rect.x + 4.0, reload_rect.y + 4.0);
    try std.testing.expect(state.nav_reload_hovered);
    try std.testing.expect(!state.nav_back_hovered);
    try std.testing.expect(!state.nav_fwd_hovered);
    try std.testing.expect(state.ui_dirty);

    // Hover Back
    const back_rect = state.layout.nav_back_rect;
    state.handleMouseMove(back_rect.x + 4.0, back_rect.y + 4.0);
    try std.testing.expect(state.nav_back_hovered);
    try std.testing.expect(!state.nav_reload_hovered);
    try std.testing.expect(!state.nav_fwd_hovered);

    // Hover Forward
    const fwd_rect = state.layout.nav_fwd_rect;
    state.handleMouseMove(fwd_rect.x + 4.0, fwd_rect.y + 4.0);
    try std.testing.expect(state.nav_fwd_hovered);
    try std.testing.expect(!state.nav_back_hovered);
    try std.testing.expect(!state.nav_reload_hovered);

    // Move away
    state.handleMouseMove(0.0, 0.0);
    try std.testing.expect(!state.nav_back_hovered);
    try std.testing.expect(!state.nav_fwd_hovered);
    try std.testing.expect(!state.nav_reload_hovered);
}

test "keyboard shortcuts for reload, back, and forward" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    wpe.test_reload_count = 0;
    wpe.test_reload_bypass_count = 0;
    wpe.test_back_count = 0;
    wpe.test_forward_count = 0;

    // F5 Reload
    state.handleKey(63, true, false);
    try std.testing.expectEqual(@as(u32, 1), wpe.test_reload_count);

    // Shift + F5 Reload (bypass cache)
    state.handleKey(42, true, false); // shift down
    try std.testing.expect(state.shift_pressed);
    state.handleKey(63, true, false); // F5
    try std.testing.expectEqual(@as(u32, 1), wpe.test_reload_bypass_count);
    state.handleKey(42, false, false); // shift up
    try std.testing.expect(!state.shift_pressed);

    // Ctrl+R Reload (evdev 19)
    state.handleKey(19, true, true);
    try std.testing.expectEqual(@as(u32, 2), wpe.test_reload_count);

    // Ctrl+Shift+R Reload (bypass cache)
    state.handleKey(54, true, false); // right shift down
    state.handleKey('r', true, true); // 'r' with ctrl
    try std.testing.expectEqual(@as(u32, 2), wpe.test_reload_bypass_count);
    state.handleKey(54, false, false); // shift up

    // Alt + Left Arrow (evdev 105) -> Back
    state.handleKey(56, true, false); // left alt down
    try std.testing.expect(state.alt_pressed);
    state.handleKey(105, true, false); // left arrow
    try std.testing.expectEqual(@as(u32, 1), wpe.test_back_count);
    state.handleKey(56, false, false); // alt up
    try std.testing.expect(!state.alt_pressed);

    // Alt + Right Arrow (evdev 106) -> Forward
    state.handleKey(100, true, false); // right alt down
    try std.testing.expect(state.alt_pressed);
    state.handleKey(106, true, false); // right arrow
    try std.testing.expectEqual(@as(u32, 1), wpe.test_forward_count);
    state.handleKey(100, false, false); // alt up
    try std.testing.expect(!state.alt_pressed);

    // AC Back (evdev 158) -> Back
    state.handleKey(158, true, false);
    try std.testing.expectEqual(@as(u32, 2), wpe.test_back_count);

    // AC Forward (evdev 159) -> Forward
    state.handleKey(159, true, false);
    try std.testing.expectEqual(@as(u32, 2), wpe.test_forward_count);
}

test "isInternalPage classification" {
    try std.testing.expect(isInternalPage("zawra://start"));
    try std.testing.expect(isInternalPage("zawra://history"));
    try std.testing.expect(isInternalPage("zawra://settings"));
    try std.testing.expect(isInternalPage("zawra://bookmarks"));
    try std.testing.expect(isInternalPage("about:blank"));
    try std.testing.expect(isInternalPage(""));
    try std.testing.expect(isInternalPage("   "));

    try std.testing.expect(!isInternalPage("https://example.com"));
    try std.testing.expect(!isInternalPage("http://localhost:8080"));
    try std.testing.expect(!isInternalPage("file:///home/user/test.html"));
}

test "history page navigation and persistent record" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // Reset mock history storage
    _ = clearHistoryStorage();

    // Navigate to external website: triggers recordHistory
    state.navigateToUrl("https://news.ycombinator.com");
    try std.testing.expectEqual(@as(u32, 1), mock_history_count);
    try std.testing.expectEqualStrings("https://news.ycombinator.com", mock_history_entries[0].url[0..mock_history_entries[0].url_len]);

    // Navigate to a second external website
    state.navigateToUrl("https://ziglang.org");
    try std.testing.expectEqual(@as(u32, 2), mock_history_count);

    // Navigate to zawra://history: should load recorded history into history_items
    state.navigateToUrl("zawra://history");
    const active_tab = state.getActiveTab().?;
    try std.testing.expectEqualStrings("zawra://history", active_tab.getUrl());
    try std.testing.expectEqualStrings("Browsing History", active_tab.getTitle());
    try std.testing.expect(state.history_items.items.len >= 2);

    // Verify history entries loaded in state
    try std.testing.expectEqualStrings("https://news.ycombinator.com", state.history_items.items[0].url);
    try std.testing.expectEqualStrings("https://ziglang.org", state.history_items.items[1].url);

    // Click on history entry to navigate
    const item0_rect = state.layout.history_page_item_rects[0];
    state.handleMouseDown(item0_rect.x + 10.0, item0_rect.y + 10.0);
    try std.testing.expectEqualStrings("https://news.ycombinator.com", active_tab.getUrl());

    // Navigate back to history and test Clear History
    state.navigateToUrl("zawra://history");
    try std.testing.expect(state.history_items.items.len > 0);
    const clear_btn = state.layout.history_page_clear_btn_rect;
    state.handleMouseDown(clear_btn.x + 5.0, clear_btn.y + 5.0);
    try std.testing.expectEqual(@as(usize, 0), state.history_items.items.len);
    try std.testing.expectEqual(@as(u32, 0), mock_history_count);
}

test "history search filter typing and focus" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    state.navigateToUrl("zawra://history");
    try std.testing.expectEqual(FocusTarget.none, state.focus);

    // Click on search bar inside history page
    const search_bar = state.layout.history_page_search_rect;
    state.handleMouseDown(search_bar.x + 10.0, search_bar.y + 10.0);
    try std.testing.expectEqual(FocusTarget.history_search, state.focus);

    // Type query "rust"
    state.handleKey(19, true, false); // r
    state.handleKey(22, true, false); // u
    state.handleKey(31, true, false); // s
    state.handleKey(20, true, false); // t
    try std.testing.expectEqualStrings("rust", state.history_search_input.getText());

    // Backspace
    state.handleKey(14, true, false);
    try std.testing.expectEqualStrings("rus", state.history_search_input.getText());

    // Escape unfocuses
    state.handleKey(1, true, false);
    try std.testing.expectEqual(FocusTarget.none, state.focus);
}

test "bookmarks toggle via Ctrl+D, star click, zawra://bookmarks search and delete" {
    const allocator = std.testing.allocator;
    mock_bookmark_count = 0;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    state.navigateToUrl("https://ziglang.org");
    try std.testing.expect(!state.is_current_bookmarked);

    // Toggle on via Ctrl+D (evdev KEY_D = 32)
    state.handleKey(32, true, true);
    try std.testing.expect(state.is_current_bookmarked);
    try std.testing.expectEqual(@as(usize, 1), state.bookmarks.items.len);

    // Navigate to zawra://bookmarks and verify card click & delete
    state.navigateToUrl("zawra://bookmarks");
    try std.testing.expect(isBookmarksPage(state.getActiveTab().?.getUrl()));
    try std.testing.expectEqual(@as(usize, 1), state.layout.bookmarks_page_item_count);

    // Delete via [x] button
    const del_rect = state.layout.bookmarks_page_item_delete_rects[0];
    state.handleMouseDown(del_rect.x + 4.0, del_rect.y + 4.0);
    try std.testing.expectEqual(@as(usize, 0), state.bookmarks.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.layout.bookmarks_page_item_count);

    // Toggle on via omnibar star click
    state.navigateToUrl("https://rust-lang.org");
    const star = state.layout.omnibar_star_rect;
    state.handleMouseDown(star.x + 4.0, star.y + 4.0);
    try std.testing.expect(state.is_current_bookmarked);
}

test "downloads tracking, active count, and Clear Completed" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    state.handleDownloadEvent(.{
        .id = 101,
        .kind = .started,
        .url = "https://example.com/file.tar.gz",
        .filename = "",
        .dest_path = "",
        .received_bytes = 0,
        .progress = 0.0,
    });
    try std.testing.expectEqual(@as(usize, 1), state.downloads.items.len);
    try std.testing.expectEqual(@as(usize, 1), state.activeDownloadCount());

    state.handleDownloadEvent(.{
        .id = 101,
        .kind = .destination_decided,
        .url = "https://example.com/file.tar.gz",
        .filename = "file.tar.gz",
        .dest_path = "/home/user/Downloads/file.tar.gz",
        .received_bytes = 0,
        .progress = 0.0,
    });
    try std.testing.expectEqualStrings("file.tar.gz", state.downloads.items[0].getFilename());

    state.handleDownloadEvent(.{
        .id = 101,
        .kind = .finished,
        .url = "https://example.com/file.tar.gz",
        .filename = "",
        .dest_path = "",
        .received_bytes = 2048,
        .progress = 1.0,
    });
    try std.testing.expectEqual(@as(usize, 0), state.activeDownloadCount());
    try std.testing.expectEqual(DownloadStatus.completed, state.downloads.items[0].status);

    state.navigateToUrl("zawra://downloads");
    try std.testing.expect(isDownloadsPage(state.getActiveTab().?.getUrl()));
    const clr = state.layout.downloads_page_clear_btn_rect;
    state.handleMouseDown(clr.x + 5.0, clr.y + 5.0);
    try std.testing.expectEqual(@as(usize, 0), state.downloads.items.len);
}

test "normaliseSearchOrUrl routes bare file extensions to search while keeping domains and explicit schemes as URLs" {
    var buf: [512]u8 = undefined;

    // Bare file extensions without scheme must route to search engine
    try std.testing.expectEqualStrings(
        "https://www.google.com/search?q=example.png",
        ShellState.normaliseSearchOrUrl(&buf, "example.png", .google),
    );
    try std.testing.expectEqualStrings(
        "https://duckduckgo.com/?q=example.png",
        ShellState.normaliseSearchOrUrl(&buf, "example.png", .duckduckgo),
    );
    try std.testing.expectEqualStrings(
        "https://www.google.com/search?q=PHOTO.JPG",
        ShellState.normaliseSearchOrUrl(&buf, "PHOTO.JPG", .google),
    );
    try std.testing.expectEqualStrings(
        "https://www.google.com/search?q=main.zig",
        ShellState.normaliseSearchOrUrl(&buf, "main.zig", .google),
    );
    try std.testing.expectEqualStrings(
        "https://www.google.com/search?q=archive.tar.gz",
        ShellState.normaliseSearchOrUrl(&buf, "archive.tar.gz", .google),
    );

    // Regular domains and explicit schemes must route as URLs
    try std.testing.expectEqualStrings(
        "https://example.com",
        ShellState.normaliseSearchOrUrl(&buf, "example.com", .google),
    );
    try std.testing.expectEqualStrings(
        "https://example.png",
        ShellState.normaliseSearchOrUrl(&buf, "https://example.png", .google),
    );
    try std.testing.expectEqualStrings(
        "http://example.png",
        ShellState.normaliseSearchOrUrl(&buf, "http://example.png", .google),
    );
    try std.testing.expectEqualStrings(
        "https://example.com/logo.png",
        ShellState.normaliseSearchOrUrl(&buf, "example.com/logo.png", .google),
    );
}

test "zawra://settings routing, Sieve FFI toggle, dark mode, and search engine selection" {
    const allocator = std.testing.allocator;
    wpe.resetMockSieveState();
    wpe.mock_sieve_blocked_count = 42;
    wpe.mock_sieve_total_requests = 310;
    wpe.web_dark_mode = true;
    const initial_dark_calls = wpe.test_dark_mode_calls;

    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // Visit a web page so last_web_domain is populated
    state.navigateToUrl("https://news.ycombinator.com/newest");
    try std.testing.expectEqualStrings("news.ycombinator.com", state.getLastWebDomain());

    // Click sidebar footer Settings button -> routes to zawra://settings
    const sbtn = state.layout.settings_btn_rect;
    state.handleMouseDown(sbtn.x + 10.0, sbtn.y + 10.0);
    const active = state.getActiveTab().?;
    try std.testing.expectEqualStrings("zawra://settings", active.getUrl());
    try std.testing.expectEqualStrings("Settings", active.getTitle());
    try std.testing.expect(isInternalPage(active.getUrl()));
    try std.testing.expect(isSettingsPage(active.getUrl()));
    try std.testing.expectEqual(@as(u64, 42), state.sieve_blocked_count);
    try std.testing.expectEqual(@as(u64, 310), state.sieve_total_requests);
    try std.testing.expect(state.sieve_domain_enabled);

    // Toggle Sieve domain off then back on via settings card button
    const sieve_btn = state.layout.settings_sieve_toggle_rect;
    state.handleMouseDown(sieve_btn.x + 10.0, sieve_btn.y + 10.0);
    try std.testing.expect(!state.sieve_domain_enabled);
    try std.testing.expect(!wpe.sieveIsDomainEnabled("news.ycombinator.com"));

    state.handleMouseDown(sieve_btn.x + 10.0, sieve_btn.y + 10.0);
    try std.testing.expect(state.sieve_domain_enabled);
    try std.testing.expect(wpe.sieveIsDomainEnabled("news.ycombinator.com"));

    // Toggle Web Dark Mode off then back on
    const dark_btn = state.layout.settings_dark_mode_toggle_rect;
    state.handleMouseDown(dark_btn.x + 10.0, dark_btn.y + 10.0);
    try std.testing.expect(!state.web_dark_mode);
    try std.testing.expect(!wpe.web_dark_mode);
    try std.testing.expectEqual(initial_dark_calls + 1, wpe.test_dark_mode_calls);

    state.handleMouseDown(dark_btn.x + 10.0, dark_btn.y + 10.0);
    try std.testing.expect(state.web_dark_mode);
    try std.testing.expect(wpe.web_dark_mode);
    try std.testing.expectEqual(initial_dark_calls + 2, wpe.test_dark_mode_calls);

    // Select Brave Search (index 2), then DuckDuckGo (index 1), then Google (index 0)
    const brave_btn = state.layout.settings_engine_rects[2];
    state.handleMouseDown(brave_btn.x + 10.0, brave_btn.y + 10.0);
    try std.testing.expectEqual(SearchEngine.brave, state.search_engine);

    var url_buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "https://search.brave.com/search?q=zig+wayland",
        ShellState.normaliseSearchOrUrl(&url_buf, "zig wayland", state.search_engine),
    );

    const ddg_btn = state.layout.settings_engine_rects[1];
    state.handleMouseDown(ddg_btn.x + 10.0, ddg_btn.y + 10.0);
    try std.testing.expectEqual(SearchEngine.duckduckgo, state.search_engine);

    const google_btn = state.layout.settings_engine_rects[0];
    state.handleMouseDown(google_btn.x + 10.0, google_btn.y + 10.0);
    try std.testing.expectEqual(SearchEngine.google, state.search_engine);
}

test "keyboard tab ergonomics: Ctrl+T, Ctrl+W, Ctrl+Tab, Ctrl+Shift+Tab, Ctrl+1..9" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // Ctrl+T opens new tab (zawra://start) and focuses omnibar
    state.handleKey(20, true, true); // evdev KEY_T
    try std.testing.expectEqual(@as(usize, 2), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[1].active);
    try std.testing.expectEqualStrings("zawra://start", state.tabs.items[1].getUrl());
    try std.testing.expectEqual(FocusTarget.omnibar, state.focus);
    try std.testing.expect(state.omnibar.focused);

    // Open a 3rd tab
    state.handleKey(20, true, true);
    try std.testing.expectEqual(@as(usize, 3), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[2].active);

    // Ctrl+Tab wraps from tab 2 -> tab 0
    state.handleKey(15, true, true); // evdev KEY_TAB
    try std.testing.expect(state.tabs.items[0].active);

    // Ctrl+Tab moves tab 0 -> tab 1
    state.handleKey(15, true, true);
    try std.testing.expect(state.tabs.items[1].active);

    // Ctrl+Shift+Tab moves tab 1 -> tab 0, then wraps 0 -> 2
    state.handleKey(42, true, false); // shift down
    state.handleKey(15, true, true);
    try std.testing.expect(state.tabs.items[0].active);
    state.handleKey(15, true, true);
    try std.testing.expect(state.tabs.items[2].active);
    state.handleKey(42, false, false); // shift up

    // Ctrl+1..Ctrl+9 direct tab selection (evdev 2..10)
    state.handleKey(2, true, true); // Ctrl+1 -> index 0
    try std.testing.expect(state.tabs.items[0].active);
    state.handleKey(4, true, true); // Ctrl+3 -> index 2
    try std.testing.expect(state.tabs.items[2].active);
    state.handleKey(10, true, true); // Ctrl+9 -> out of range, stays on index 2
    try std.testing.expect(state.tabs.items[2].active);

    // Ctrl+W closes active tab (index 2 -> leaves 2 tabs)
    state.handleKey(17, true, true); // evdev KEY_W
    try std.testing.expectEqual(@as(usize, 2), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[1].active);
}

test "keyboard page zoom shortcuts: Ctrl++, Ctrl+-, Ctrl+0 and bounds clamping" {
    const allocator = std.testing.allocator;
    wpe.setZoomLevel(1.0);
    const in_before = wpe.test_zoom_in_count;
    const out_before = wpe.test_zoom_out_count;
    const reset_before = wpe.test_zoom_reset_count;

    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // Ctrl+= (evdev 13) zooms in +0.1 -> 1.1
    state.handleKey(13, true, true);
    try std.testing.expectEqual(in_before + 1, wpe.test_zoom_in_count);
    try std.testing.expectApproxEqAbs(@as(f64, 1.1), wpe.getZoomLevel(), 0.001);

    // Ctrl+KP+ (evdev 78) zooms in +0.1 -> 1.2
    state.handleKey(78, true, true);
    try std.testing.expectEqual(in_before + 2, wpe.test_zoom_in_count);
    try std.testing.expectApproxEqAbs(@as(f64, 1.2), wpe.getZoomLevel(), 0.001);

    // Ctrl+- (evdev 12) and Ctrl+KP- (evdev 74) zoom out -> 1.0
    state.handleKey(12, true, true);
    state.handleKey(74, true, true);
    try std.testing.expectEqual(out_before + 2, wpe.test_zoom_out_count);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), wpe.getZoomLevel(), 0.001);

    // Upper clamp at 3.0
    wpe.setZoomLevel(3.0);
    state.handleKey(13, true, true);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), wpe.getZoomLevel(), 0.001);

    // Lower clamp at 0.5
    wpe.setZoomLevel(0.5);
    state.handleKey(12, true, true);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), wpe.getZoomLevel(), 0.001);

    // Ctrl+0 (evdev 11) and Ctrl+KP0 (evdev 82) reset to 1.0
    state.handleKey(11, true, true);
    try std.testing.expectEqual(reset_before + 1, wpe.test_zoom_reset_count);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), wpe.getZoomLevel(), 0.001);

    wpe.setZoomLevel(1.5);
    state.handleKey(82, true, true);
    try std.testing.expectEqual(reset_before + 2, wpe.test_zoom_reset_count);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), wpe.getZoomLevel(), 0.001);
}

test "Ctrl+Shift+N creates private tab, enforces history privacy, and openUrlInNewTab inherits privacy" {
    const allocator = std.testing.allocator;
    _ = clearHistoryStorage();

    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    try std.testing.expect(!state.tabs.items[0].is_private);

    // Press Shift + Ctrl+N (evdev KEY_N = 49)
    state.handleKey(42, true, false); // shift down
    state.handleKey(49, true, true); // Ctrl+Shift+N
    state.handleKey(42, false, false); // shift up

    try std.testing.expectEqual(@as(usize, 2), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[1].active);
    try std.testing.expect(state.tabs.items[1].is_private);
    try std.testing.expectEqual(FocusTarget.omnibar, state.focus);
    try std.testing.expect(state.omnibar.focused);

    // Navigating in a private tab must NOT record history
    state.navigateToUrl("https://private.example.org/secret");
    try std.testing.expectEqual(@as(u32, 0), mock_history_count);

    // Opening a target="_blank" link from a private tab inherits is_private = true
    try state.openUrlInNewTab("https://private.example.org/popup", true);
    try std.testing.expectEqual(@as(usize, 3), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[2].active);
    try std.testing.expect(state.tabs.items[2].is_private);
    try std.testing.expectEqualStrings("https://private.example.org/popup", state.tabs.items[2].getUrl());
    try std.testing.expectEqual(@as(u32, 0), mock_history_count);

    // Opening a normal new tab records history
    try state.openUrlInNewTab("https://public.example.org", false);
    try std.testing.expectEqual(@as(usize, 4), state.tabs.items.len);
    try std.testing.expect(!state.tabs.items[3].is_private);
    try std.testing.expectEqual(@as(u32, 1), mock_history_count);
}

test "Ctrl+F find in page state, typing, next/prev, and Esc close" {
    const allocator = std.testing.allocator;
    const search_before = wpe.test_find_search_count;
    const next_before = wpe.test_find_next_count;
    const prev_before = wpe.test_find_prev_count;
    const finish_before = wpe.test_find_finish_count;

    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    try std.testing.expect(!state.find_open);

    // Ctrl+F (evdev KEY_F = 33) opens and focuses Find bar inside sidebar (x < 260)
    state.handleKey(33, true, true);
    try std.testing.expect(state.find_open);
    try std.testing.expectEqual(FocusTarget.find_bar, state.focus);
    try std.testing.expect(state.layout.find_bar_rect.x + state.layout.find_bar_rect.w < 260.0);

    // Type "zig" (evdev 44='z', 23='i', 34='g')
    state.handleKey(44, true, false);
    state.handleKey(23, true, false);
    state.handleKey(34, true, false);
    try std.testing.expectEqualStrings("zig", state.getFindText());
    try std.testing.expectEqual(search_before + 3, wpe.test_find_search_count);

    // Backspace deletes 'g' and re-runs findText
    state.handleKey(14, true, false);
    try std.testing.expectEqualStrings("zi", state.getFindText());
    try std.testing.expectEqual(search_before + 4, wpe.test_find_search_count);

    // Enter -> findNext, Shift+Enter -> findPrev
    state.handleKey(28, true, false);
    try std.testing.expectEqual(next_before + 1, wpe.test_find_next_count);

    state.handleKey(42, true, false); // shift down
    state.handleKey(28, true, false); // Shift+Enter
    state.handleKey(42, false, false); // shift up
    try std.testing.expectEqual(prev_before + 1, wpe.test_find_prev_count);

    // Esc closes Find bar, clears buffer, and invokes findFinish
    state.handleKey(1, true, false);
    try std.testing.expect(!state.find_open);
    try std.testing.expectEqual(@as(usize, 0), state.find_len);
    try std.testing.expectEqual(FocusTarget.none, state.focus);
    try std.testing.expectEqual(finish_before + 1, wpe.test_find_finish_count);
}

test "omnibar autocomplete matches bookmarks and history, deduplicates, and navigates via arrow/Enter" {
    const allocator = std.testing.allocator;
    _ = clearHistoryStorage();
    mock_bookmark_count = 0;

    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // Populate history & bookmarks (including a duplicate URL across both)
    state.navigateToUrl("https://ziglang.org/documentation/");
    state.toggleBookmark(); // bookmarks https://ziglang.org/documentation/
    state.navigateToUrl("https://github.com/ziglang/zig");
    state.navigateToUrl("https://example.com/unrelated");
    state.loadRecentHistory();
    state.loadBookmarks();

    // Focus omnibar via Ctrl+L, clear text, and type "zig" (case-insensitive match)
    state.handleKey(38, true, true); // Ctrl+L
    state.omnibar.setText("");
    state.handleKey(44, true, false); // z
    state.handleKey(23, true, false); // i
    state.handleKey(34, true, false); // g

    // Expect 2 deduplicated matches (bookmark + github/ziglang), strictly inside sidebar (x < 260)
    try std.testing.expectEqual(@as(usize, 2), state.autocomplete_count);
    try std.testing.expectEqual(AutocompleteSource.bookmark, state.autocomplete_items[0].source);
    try std.testing.expectEqualStrings("https://ziglang.org/documentation/", state.autocomplete_items[0].getUrl());
    try std.testing.expectEqual(AutocompleteSource.history, state.autocomplete_items[1].source);
    try std.testing.expectEqualStrings("https://github.com/ziglang/zig", state.autocomplete_items[1].getUrl());
    try std.testing.expect(state.layout.autocomplete_container_rect.x + state.layout.autocomplete_container_rect.w < 260.0);

    // Down arrow twice selects index 1, Up arrow selects index 0, Down arrow back to index 1
    state.handleKey(108, true, false); // Down -> 0
    try std.testing.expectEqual(@as(?usize, 0), state.autocomplete_selected);
    state.handleKey(108, true, false); // Down -> 1
    try std.testing.expectEqual(@as(?usize, 1), state.autocomplete_selected);
    state.handleKey(103, true, false); // Up -> 0
    try std.testing.expectEqual(@as(?usize, 0), state.autocomplete_selected);
    state.handleKey(108, true, false); // Down -> 1
    try std.testing.expectEqual(@as(?usize, 1), state.autocomplete_selected);

    // Enter navigates directly to selected suggestion and closes autocomplete
    state.handleKey(28, true, false);
    try std.testing.expectEqualStrings("https://github.com/ziglang/zig", state.getActiveTab().?.getUrl());
    try std.testing.expectEqual(@as(usize, 0), state.autocomplete_count);
    try std.testing.expect(!state.omnibar.focused);
}

test "Ctrl+T and Ctrl+Shift+N focus search_hud when sidebar is collapsed" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    state.toggleSidebar();
    try std.testing.expect(state.sidebar_collapsed);

    // Ctrl+T (evdev KEY_T = 20) opens new tab and focuses search_hud without expanding sidebar
    state.handleKey(20, true, true);
    try std.testing.expectEqual(@as(usize, 2), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[1].active);
    try std.testing.expect(state.sidebar_collapsed);
    try std.testing.expectEqual(FocusTarget.search_hud, state.focus);
    try std.testing.expect(!state.omnibar.focused);

    // Typing goes directly into Start Page Search HUD
    state.handleKey(44, true, false); // z
    state.handleKey(23, true, false); // i
    state.handleKey(34, true, false); // g
    try std.testing.expectEqualStrings("zig", state.search_hud_input.getText());

    // Ctrl+Shift+N (evdev KEY_N = 49) opens private tab and also focuses search_hud when collapsed
    state.handleKey(42, true, false); // shift down
    state.handleKey(49, true, true); // Ctrl+Shift+N
    state.handleKey(42, false, false); // shift up
    try std.testing.expectEqual(@as(usize, 3), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[2].active);
    try std.testing.expect(state.tabs.items[2].is_private);
    try std.testing.expect(state.sidebar_collapsed);
    try std.testing.expectEqual(FocusTarget.search_hud, state.focus);
    try std.testing.expect(!state.omnibar.focused);
}

test "Ctrl+L auto-expands collapsed sidebar and focuses omnibar" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    state.toggleSidebar();
    try std.testing.expect(state.sidebar_collapsed);
    try std.testing.expectApproxEqAbs(@as(f32, 36.0), state.layout.sidebar_rect.w, 0.001);

    // Ctrl+L (evdev KEY_L = 38) expands sidebar, recomputes layout, and focuses omnibar
    state.handleKey(38, true, true);
    try std.testing.expect(!state.sidebar_collapsed);
    try std.testing.expectApproxEqAbs(@as(f32, 260.0), state.layout.sidebar_rect.w, 0.001);
    try std.testing.expectEqual(FocusTarget.omnibar, state.focus);
    try std.testing.expect(state.omnibar.focused);
}

test "collapsed tab_rects geometry and click switching" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    state.navigateToUrl("https://ziglang.org");
    try state.addNewTab();
    try std.testing.expectEqual(@as(usize, 2), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[1].active);

    state.toggleSidebar();
    try std.testing.expect(state.sidebar_collapsed);

    // Verify collapsed rail geometry matches renderer (x=6, y=12+i*32, w=24, h=24)
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), state.layout.tab_rects[0].x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), state.layout.tab_rects[0].y, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 24.0), state.layout.tab_rects[0].w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 24.0), state.layout.tab_rects[0].h, 0.001);

    try std.testing.expectApproxEqAbs(@as(f32, 6.0), state.layout.tab_rects[1].x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 44.0), state.layout.tab_rects[1].y, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 24.0), state.layout.tab_rects[1].w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 24.0), state.layout.tab_rects[1].h, 0.001);

    // Click collapsed tab_rects[0] -> switches back to tab 0
    state.handleMouseDown(state.layout.tab_rects[0].x + 12.0, state.layout.tab_rects[0].y + 12.0);
    try std.testing.expect(state.tabs.items[0].active);
    try std.testing.expect(!state.tabs.items[1].active);
    try std.testing.expect(state.sidebar_collapsed);

    // Expanded-only omnibar rect must not focus omnibar when collapsed
    const omni = state.layout.omnibar_rect;
    state.handleMouseDown(omni.x + 10.0, omni.y + 10.0);
    try std.testing.expect(!state.omnibar.focused);
    try std.testing.expect(state.focus != .omnibar);
}

test "Start Page click handling works when sidebar is collapsed" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    state.toggleSidebar();
    try std.testing.expect(state.sidebar_collapsed);

    // Click empty area to unfocus
    state.handleMouseDown(500.0, 50.0);
    try std.testing.expectEqual(FocusTarget.none, state.focus);

    // Click Start Page search box -> focuses search_hud
    const hud = state.layout.start_search_rect;
    state.handleMouseDown(hud.x + 10.0, hud.y + 10.0);
    try std.testing.expectEqual(FocusTarget.search_hud, state.focus);
    try std.testing.expect(!state.omnibar.focused);

    // Click DuckDuckGo pill -> updates search_engine and keeps search_hud focus
    const dp = state.layout.pill_duck_rect;
    state.handleMouseDown(dp.x + 5.0, dp.y + 5.0);
    try std.testing.expectEqual(SearchEngine.duckduckgo, state.search_engine);
    try std.testing.expectEqual(FocusTarget.search_hud, state.focus);

    // Click shortcut card -> navigates to shortcut URL
    const sc = state.layout.shortcut_rects[0];
    state.handleMouseDown(sc.x + 10.0, sc.y + 10.0);
    try std.testing.expectEqualStrings(state.shortcuts[0].url, state.getActiveTab().?.getUrl());
}

test "toggleSidebar resets focus, omnibar, find bar, and autocomplete when collapsed" {
    const allocator = std.testing.allocator;
    resetMockTier1Storage();
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // Case 1: Web page -> focus resets to .none
    state.navigateToUrl("https://ziglang.org");
    state.focus = .omnibar;
    state.omnibar.focused = true;
    state.find_open = true;
    state.autocomplete_count = 2;

    state.toggleSidebar();
    try std.testing.expect(state.sidebar_collapsed);
    try std.testing.expectEqual(FocusTarget.none, state.focus);
    try std.testing.expect(!state.omnibar.focused);
    try std.testing.expect(!state.find_open);
    try std.testing.expectEqual(@as(usize, 0), state.autocomplete_count);

    // Expand back and test Case 2: Start Page -> focus resets to .search_hud
    state.toggleSidebar();
    try std.testing.expect(!state.sidebar_collapsed);
    state.navigateToUrl("zawra://start");
    state.focus = .find_bar;
    state.omnibar.focused = true;
    state.find_open = true;
    state.autocomplete_count = 1;

    state.toggleSidebar();
    try std.testing.expect(state.sidebar_collapsed);
    try std.testing.expectEqual(FocusTarget.search_hud, state.focus);
    try std.testing.expect(!state.omnibar.focused);
    try std.testing.expect(!state.find_open);
    try std.testing.expectEqual(@as(usize, 0), state.autocomplete_count);
}

test "handleMouseMove gates sidebar hover targets when collapsed" {
    const allocator = std.testing.allocator;
    resetMockTier1Storage();
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // Capture expanded rects before collapsing
    const dot0 = state.layout.dot_close_rect;
    const exp0 = state.layout.explore_item_rects[0];
    const new_btn = state.layout.tab_new_btn_rect;
    const nav_back = state.layout.nav_back_rect;
    const nav_fwd = state.layout.nav_fwd_rect;
    const nav_reload = state.layout.nav_reload_rect;

    // Hover while expanded -> active
    state.handleMouseMove(dot0.x + 2.0, dot0.y + 2.0);
    try std.testing.expect(state.control_dots[0].hovered);

    // Collapse sidebar -> hovering over old sidebar rects must clear/gate hover
    state.toggleSidebar();
    try std.testing.expect(state.sidebar_collapsed);

    state.handleMouseMove(dot0.x + 2.0, dot0.y + 2.0);
    try std.testing.expect(!state.control_dots[0].hovered);

    state.handleMouseMove(exp0.x + 5.0, exp0.y + 5.0);
    try std.testing.expect(!state.explore_items[0].hovered);

    state.handleMouseMove(new_btn.x + 5.0, new_btn.y + 5.0);
    try std.testing.expect(!state.tab_new_btn_hovered);

    state.handleMouseMove(nav_back.x + 5.0, nav_back.y + 5.0);
    try std.testing.expect(!state.nav_back_hovered);

    state.handleMouseMove(nav_fwd.x + 5.0, nav_fwd.y + 5.0);
    try std.testing.expect(!state.nav_fwd_hovered);

    state.handleMouseMove(nav_reload.x + 5.0, nav_reload.y + 5.0);
    try std.testing.expect(!state.nav_reload_hovered);
}

test "Tier 1 persistent settings, session restore, and cookie import" {
    const allocator = std.testing.allocator;
    resetMockTier1Storage();
    defer resetMockTier1Storage();

    wpe.resetMockSieveState();
    wpe.web_dark_mode = true;

    {
        var state = try ShellState.init(allocator, 1280, 800);
        defer state.deinit();

        state.navigateToUrl("https://ziglang.org");
        try state.openUrlInNewTab("https://github.com", false);
        try state.openUrlInNewTab("https://private.example.org", true);

        // Switch to settings, toggle dark mode, search engine, sieve, and import cookies
        state.navigateToUrl("zawra://settings");
        const dark_btn = state.layout.settings_dark_mode_toggle_rect;
        state.handleMouseDown(dark_btn.x + 10.0, dark_btn.y + 10.0);
        try std.testing.expect(!state.web_dark_mode);

        const brave_eng = state.layout.settings_engine_rects[2];
        state.handleMouseDown(brave_eng.x + 10.0, brave_eng.y + 10.0);
        try std.testing.expectEqual(SearchEngine.brave, state.search_engine);

        const sieve_btn = state.layout.settings_sieve_toggle_rect;
        state.handleMouseDown(sieve_btn.x + 10.0, sieve_btn.y + 10.0);
        try std.testing.expect(!state.sieve_enabled);

        const imp_brave = state.layout.settings_import_brave_rect;
        state.handleMouseDown(imp_brave.x + 10.0, imp_brave.y + 10.0);
        try std.testing.expect(!state.cookie_import_status_is_error);
        try std.testing.expectEqualStrings("Imported 14 cookies from Brave", state.getCookieImportStatus());

        const imp_ff = state.layout.settings_import_firefox_rect;
        state.handleMouseDown(imp_ff.x + 10.0, imp_ff.y + 10.0);
        try std.testing.expect(!state.cookie_import_status_is_error);
        try std.testing.expectEqualStrings("Imported 9 cookies from Firefox", state.getCookieImportStatus());

        // Close settings tab so only web tabs + private tab remain, then saveSession
        try state.closeTab(3);
        state.saveSession();
    }

    // Re-init fresh ShellState -> settings & session should restore (excluding private tab)
    var restored = try ShellState.init(allocator, 1280, 800);
    defer restored.deinit();
    try std.testing.expect(!restored.web_dark_mode);
    try std.testing.expectEqual(SearchEngine.brave, restored.search_engine);
    try std.testing.expect(!restored.sieve_enabled);

    restored.restoreSession();
    try std.testing.expectEqual(@as(usize, 2), restored.tabs.items.len);
    try std.testing.expectEqualStrings("https://ziglang.org", restored.tabs.items[0].getUrl());
    try std.testing.expectEqualStrings("https://github.com", restored.tabs.items[1].getUrl());
}
