const std = @import("std");
const builtin = @import("builtin");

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
extern "c" fn Zawra_History_Record(url: [*:0]const u8, title: [*:0]const u8) callconv(.c) i32;
extern "c" fn Zawra_History_Clear() callconv(.c) i32;
extern "c" fn Zawra_History_Clear_Last_Hour() callconv(.c) i32;
extern "c" fn Zawra_History_Delete_Url(url: [*:0]const u8) callconv(.c) i32;

extern "c" fn Zawra_Bookmark_Add(url: [*:0]const u8, title: [*:0]const u8) callconv(.c) c_int;
extern "c" fn Zawra_Bookmark_Remove(url: [*:0]const u8) callconv(.c) c_int;
extern "c" fn Zawra_Bookmark_IsBookmarked(url: [*:0]const u8) callconv(.c) c_int;
extern "c" fn Zawra_Bookmark_List(out_buf: *?[*]u8, out_len: *usize) callconv(.c) c_int;
extern "c" fn Z_Free_Buffer(ptr: ?[*]u8, len: usize) callconv(.c) void;

extern "c" fn Zawra_Setting_Set(key: [*:0]const u8, value: [*:0]const u8) callconv(.c) c_int;
extern "c" fn Zawra_Setting_Get(key: [*:0]const u8, out_len: *usize) callconv(.c) ?[*]u8;
extern "c" fn Zawra_Session_Save(urls_tsv: [*:0]const u8) callconv(.c) c_int;
extern "c" fn Zawra_Session_Load(out_len: *usize) callconv(.c) ?[*]u8;
extern "c" fn Zawra_Import_Cookies_From_Browser(browser_id: u32) callconv(.c) i32;

// ── In-memory test mocks (active only under `builtin.is_test`) ───────────────

pub var mock_history_count: u32 = 0;
pub var mock_history_entries: [16]ZawraHistoryEntry = undefined;

fn mockGetRecentHistoryEntries(entries_out: [*]ZawraHistoryEntry, max_count: u32) callconv(.c) u32 {
    const count = @min(mock_history_count, max_count);
    if (count > 0) {
        @memcpy(entries_out[0..count], mock_history_entries[0..count]);
    }
    return count;
}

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

fn mockHistoryClear() callconv(.c) i32 {
    mock_history_count = 0;
    return 0;
}

fn mockHistoryDeleteUrl(_: [*:0]const u8) callconv(.c) i32 {
    if (mock_history_count > 0) mock_history_count -= 1;
    return 0;
}

const MockBookmarkRecord = struct {
    url: [256]u8 = [_]u8{0} ** 256,
    url_len: usize = 0,
    title: [128]u8 = [_]u8{0} ** 128,
    title_len: usize = 0,
    created_at: u64 = 1700000000,
};

pub var mock_bookmark_count: usize = 0;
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
pub var mock_import_cookies_override: ?i32 = null;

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

// ── Public FFI bindings (routed to mocks in unit tests) ──────────────────────

pub const getRecentHistoryEntries = if (builtin.is_test) mockGetRecentHistoryEntries else Zawra_GetRecentHistoryEntries;
pub const recordHistory = if (builtin.is_test) mockHistoryRecord else Zawra_History_Record;
pub const clearHistoryStorage = if (builtin.is_test) mockHistoryClear else Zawra_History_Clear;
pub const clearHistoryLastHourStorage = if (builtin.is_test) mockHistoryClear else Zawra_History_Clear_Last_Hour;
pub const deleteHistoryUrlStorage = if (builtin.is_test) mockHistoryDeleteUrl else Zawra_History_Delete_Url;

pub const addBookmarkStorage = if (builtin.is_test) mockBookmarkAdd else Zawra_Bookmark_Add;
pub const removeBookmarkStorage = if (builtin.is_test) mockBookmarkRemove else Zawra_Bookmark_Remove;
pub const isBookmarkedStorage = if (builtin.is_test) mockBookmarkIsBookmarked else Zawra_Bookmark_IsBookmarked;
pub const listBookmarksStorage = if (builtin.is_test) mockBookmarkList else Zawra_Bookmark_List;
pub const freeStorageBuffer = if (builtin.is_test) mockFreeBuffer else Z_Free_Buffer;

pub const settingSetStorage = if (builtin.is_test) mockSettingSet else Zawra_Setting_Set;
pub const settingGetStorage = if (builtin.is_test) mockSettingGet else Zawra_Setting_Get;
pub const sessionSaveStorage = if (builtin.is_test) mockSessionSave else Zawra_Session_Save;
pub const sessionLoadStorage = if (builtin.is_test) mockSessionLoad else Zawra_Session_Load;
pub const importCookiesStorage = if (builtin.is_test) mockImportCookiesFromBrowser else Zawra_Import_Cookies_From_Browser;

test "storage_ffi mock settings and session round-trip" {
    resetMockTier1Storage();
    defer resetMockTier1Storage();

    try std.testing.expectEqual(@as(c_int, 0), settingSetStorage("search_engine", "brave"));
    var val_len: usize = 0;
    const val_ptr = settingGetStorage("search_engine", &val_len) orelse return error.TestUnexpectedResult;
    defer freeStorageBuffer(val_ptr, val_len);
    try std.testing.expectEqualStrings("brave", val_ptr[0..val_len]);

    try std.testing.expectEqual(@as(c_int, 0), sessionSaveStorage("https://ziglang.org\thttps://github.com"));
    var sess_len: usize = 0;
    const sess_ptr = sessionLoadStorage(&sess_len) orelse return error.TestUnexpectedResult;
    defer freeStorageBuffer(sess_ptr, sess_len);
    try std.testing.expectEqualStrings("https://ziglang.org\thttps://github.com", sess_ptr[0..sess_len]);
}
