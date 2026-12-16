const std = @import("std");
const zrt = @import("zrt");
const url_util = @import("url_util.zig");
pub const wpe = @import("wpe.zig");
pub const storage_ffi = @import("state/storage_ffi.zig");
pub const layout_mod = @import("state/layout.zig");
pub const input_mod = @import("state/input.zig");

pub const ZawraHistoryEntry = storage_ffi.ZawraHistoryEntry;
const getRecentHistoryEntries = storage_ffi.getRecentHistoryEntries;
pub const recordHistory = storage_ffi.recordHistory;
pub const clearHistoryStorage = storage_ffi.clearHistoryStorage;
pub const clearHistoryLastHourStorage = storage_ffi.clearHistoryLastHourStorage;
pub const deleteHistoryUrlStorage = storage_ffi.deleteHistoryUrlStorage;

pub const addBookmarkStorage = storage_ffi.addBookmarkStorage;
pub const removeBookmarkStorage = storage_ffi.removeBookmarkStorage;
pub const isBookmarkedStorage = storage_ffi.isBookmarkedStorage;
pub const listBookmarksStorage = storage_ffi.listBookmarksStorage;
pub const freeStorageBuffer = storage_ffi.freeStorageBuffer;

/// Maximum URL length held by fixed-size state buffers (16 KiB).
/// Comfortably above the 10 KB repro and real-world OAuth/SSO callback URLs.
pub const MAX_URL_LEN: usize = 16384;

/// Emit a visible diagnostic when a URL exceeds a fixed buffer's capacity.
/// Truncation remains as a last-resort guard but must never be silent.
fn warnUrlTruncation(site: []const u8, input_len: usize, capacity: usize) void {
    if (input_len <= capacity) return;
    std.debug.print("[ZAWRA-URL] {s}: input {d} bytes exceeds capacity {d} bytes; truncating\n", .{ site, input_len, capacity });
}

pub const resetMockTier1Storage = storage_ffi.resetMockTier1Storage;
pub const settingSetStorage = storage_ffi.settingSetStorage;
pub const settingGetStorage = storage_ffi.settingGetStorage;
pub const sessionSaveStorage = storage_ffi.sessionSaveStorage;
pub const sessionLoadStorage = storage_ffi.sessionLoadStorage;
pub const importCookiesStorage = storage_ffi.importCookiesStorage;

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

/// Return the byte offset of the '@' that terminates the RFC 3986 userinfo
/// component of `url`, or null when it has none.
pub const findUrlUserinfoEnd = url_util.findUrlUserinfoEnd;

/// Strip the RFC 3986 userinfo component (credentials) from `url`.
pub const stripUrlUserinfo = url_util.stripUrlUserinfo;

fn getMonotonicNs() i64 {
    return @intCast(zrt.time.monotonicNs());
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
    url_buf: [MAX_URL_LEN]u8 = [_]u8{0} ** MAX_URL_LEN,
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
    url_buf: [MAX_URL_LEN]u8 = [_]u8{0} ** MAX_URL_LEN,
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
        warnUrlTruncation("DownloadItem.setUrl", url.len, self.url_buf.len);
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

// ── Downloads persistence ────────────────────────────────────────────────────
// BrowserDB has no dedicated downloads table and the C-ABI bridge exposes no
// download FFI, so records are stored as an escaped TSV payload under the
// `downloads` settings key (settings are BrowserDB-backed via `setting:`
// keys). All fields are escaped so URLs/paths containing tab/newline can
// never corrupt the encoding. Writes are throttled: state transitions
// (start / destination / finish / fail / clear) persist immediately, while
// per-frame progress updates persist at most once per second.

pub const DOWNLOADS_STORAGE_KEY = "downloads";
pub const DOWNLOADS_STORAGE_HEADER = "zawra-downloads-v1";
/// Upper bound on records rehydrated at startup (each DownloadItem embeds
/// ~17 KiB of fixed buffers; the downloads page renders 16 anyway).
pub const DOWNLOADS_RESTORE_LIMIT: usize = 64;
/// Minimum spacing between progress-only persistence writes.
pub const DOWNLOADS_SAVE_INTERVAL_NS: i64 = 1_000_000_000;

fn downloadStatusCode(status: DownloadStatus) u8 {
    return switch (status) {
        .in_progress => 0,
        .completed => 1,
        .failed => 2,
    };
}

fn downloadStatusFromCode(code: u8) ?DownloadStatus {
    return switch (code) {
        0 => .in_progress,
        1 => .completed,
        2 => .failed,
        else => null,
    };
}

fn appendDownloadField(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    field: []const u8,
) !void {
    for (field) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            0 => try out.appendSlice(allocator, "\\0"),
            else => try out.append(allocator, ch),
        }
    }
}

fn unescapeDownloadField(field: []const u8, out: []u8) []const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < field.len and len < out.len) {
        if (field[i] == '\\' and i + 1 < field.len) {
            out[len] = switch (field[i + 1]) {
                '\\' => '\\',
                't' => '\t',
                'n' => '\n',
                'r' => '\r',
                '0' => 0,
                else => field[i + 1],
            };
            i += 2;
        } else {
            out[len] = field[i];
            i += 1;
        }
        len += 1;
    }
    return out[0..len];
}

pub const OmnibarInput = struct {
    buffer: [MAX_URL_LEN]u8 = [_]u8{0} ** MAX_URL_LEN,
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
        warnUrlTruncation("OmnibarInput.setText", text.len, self.buffer.len);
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
    url_buf: [MAX_URL_LEN]u8 = [_]u8{0} ** MAX_URL_LEN,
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
        warnUrlTruncation("AutocompleteItem.setUrl", u.len, self.url_buf.len);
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
    /// Monotonic timestamp of the last downloads snapshot write (throttles
    /// per-frame progress persistence; see DOWNLOADS_SAVE_INTERVAL_NS).
    downloads_last_save_ns: i64 = 0,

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
    headless: bool = false,
    // Pending PERF-NAV for an internal-page navigation (bypasses WebKit
    // load-changed); flushed by the shell loop on the first frame shown.
    pending_internal_nav_url_buf: [MAX_URL_LEN]u8 = [_]u8{0} ** MAX_URL_LEN,
    pending_internal_nav_url_len: usize = 0,
    pending_internal_nav_t0_ns: i64 = 0,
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
        state.loadDownloads();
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
        var buf: [2048]u8 = undefined;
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
        var c_url: [MAX_URL_LEN + 1 : 0]u8 = undefined;
        warnUrlTruncation("refreshBookmarkStatus c_url", url.len, MAX_URL_LEN);
        const n = @min(url.len, MAX_URL_LEN);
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

        var c_url: [MAX_URL_LEN + 1 : 0]u8 = undefined;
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

        self.refreshBookmarkStatus();
        self.loadBookmarks();
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    pub fn deleteBookmarkByUrl(self: *ShellState, url: []const u8) void {
        if (url.len == 0) return;
        var c_url: [MAX_URL_LEN + 1 : 0]u8 = undefined;
        warnUrlTruncation("deleteBookmarkByUrl c_url", url.len, MAX_URL_LEN);
        const n = @min(url.len, MAX_URL_LEN);
        @memcpy(c_url[0..n], url[0..n]);
        c_url[n] = 0;
        _ = removeBookmarkStorage(&c_url);
        self.refreshBookmarkStatus();
        self.loadBookmarks();
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    /// Serialize the current downloads list into the `downloads` settings key.
    /// URL and destination path fields are persisted without userinfo.
    pub fn saveDownloads(self: *ShellState) void {
        self.downloads_last_save_ns = getMonotonicNs();
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.allocator);

        payload.appendSlice(self.allocator, DOWNLOADS_STORAGE_HEADER ++ "\n") catch return;
        for (self.downloads.items) |item| {
            var url_buf: [MAX_URL_LEN]u8 = undefined;
            const safe_url = stripUrlUserinfo(item.getUrl(), &url_buf);
            var dest_buf: [512]u8 = undefined;
            const safe_dest = stripUrlUserinfo(item.getDestPath(), &dest_buf);

            var num_buf: [96]u8 = undefined;
            const nums = std.fmt.bufPrint(
                &num_buf,
                "{d}\t{d}\t{d}\t{d:.6}\t",
                .{ item.id, downloadStatusCode(item.status), item.received_bytes, item.progress },
            ) catch return;
            payload.appendSlice(self.allocator, nums) catch return;
            appendDownloadField(&payload, self.allocator, safe_dest) catch return;
            payload.append(self.allocator, '\t') catch return;
            appendDownloadField(&payload, self.allocator, item.getFilename()) catch return;
            payload.append(self.allocator, '\t') catch return;
            appendDownloadField(&payload, self.allocator, safe_url) catch return;
            payload.append(self.allocator, '\n') catch return;
        }
        // settingSetStorage takes a NUL-terminated string.
        payload.append(self.allocator, 0) catch return;
        const value: [:0]const u8 = payload.items[0 .. payload.items.len - 1 :0];
        _ = settingSetStorage(DOWNLOADS_STORAGE_KEY, value.ptr);
    }

    /// Rehydrate persisted download records (called once from `init`).
    pub fn loadDownloads(self: *ShellState) void {
        var out_len: usize = 0;
        const ptr = settingGetStorage(DOWNLOADS_STORAGE_KEY, &out_len) orelse return;
        defer freeStorageBuffer(ptr, out_len);
        if (out_len == 0) return;

        var lines = std.mem.splitScalar(u8, ptr[0..out_len], '\n');
        const header = lines.next() orelse return;
        if (!std.mem.eql(u8, std.mem.trim(u8, header, " \r"), DOWNLOADS_STORAGE_HEADER)) return;

        var url_buf: [MAX_URL_LEN]u8 = undefined;
        var url_strip: [MAX_URL_LEN]u8 = undefined;
        var dest_buf: [512]u8 = undefined;
        var dest_strip: [512]u8 = undefined;
        var name_buf: [256]u8 = undefined;
        var restored: usize = 0;

        while (lines.next()) |line| {
            if (restored >= DOWNLOADS_RESTORE_LIMIT) break;
            if (line.len == 0) continue;
            var cols = std.mem.splitScalar(u8, line, '\t');
            const id_raw = cols.next() orelse continue;
            const status_raw = cols.next() orelse continue;
            const received_raw = cols.next() orelse continue;
            const progress_raw = cols.next() orelse continue;
            const dest_raw = cols.next() orelse continue;
            const name_raw = cols.next() orelse continue;
            const url_raw = cols.next() orelse continue;

            const id = std.fmt.parseInt(u64, id_raw, 10) catch continue;
            const status_code = std.fmt.parseInt(u8, status_raw, 10) catch continue;
            const status = downloadStatusFromCode(status_code) orelse continue;
            const received = std.fmt.parseInt(u64, received_raw, 10) catch continue;
            const progress = std.fmt.parseFloat(f64, progress_raw) catch continue;

            var item = DownloadItem{ .id = id };
            item.status = status;
            item.received_bytes = received;
            item.progress = @max(0.0, @min(1.0, progress));
            // Re-sanitize on load: payloads written before the userinfo fix
            // (or by a future caller) must not resurrect credentials.
            item.setUrl(stripUrlUserinfo(unescapeDownloadField(url_raw, &url_buf), &url_strip));
            item.setDestPath(stripUrlUserinfo(unescapeDownloadField(dest_raw, &dest_buf), &dest_strip));
            item.setFilename(unescapeDownloadField(name_raw, &name_buf));
            self.downloads.append(self.allocator, item) catch break;
            restored += 1;
        }
    }

    pub fn handleDownloadEvent(self: *ShellState, ev: wpe.DownloadEvent) void {
        var existing: ?*DownloadItem = null;
        for (self.downloads.items) |*item| {
            if (item.id == ev.id) {
                existing = item;
                break;
            }
        }
        var persist = false;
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
            persist = true;
        } else if (existing) |item| {
            const prev_status = item.status;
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
            persist = item.status != prev_status or ev.kind == .destination_decided;
        }
        // Transitions persist immediately; progress-only updates are
        // throttled to at most one write per DOWNLOADS_SAVE_INTERVAL_NS.
        if (persist or getMonotonicNs() - self.downloads_last_save_ns >= DOWNLOADS_SAVE_INTERVAL_NS) {
            self.saveDownloads();
        }
        self.ui_dirty = true;
        self.recomputeLayout();
    }

    pub fn clearCompletedDownloads(self: *ShellState) void {
        var removed = false;
        var i: usize = 0;
        while (i < self.downloads.items.len) {
            if (self.downloads.items[i].status != .in_progress) {
                _ = self.downloads.orderedRemove(i);
                removed = true;
            } else {
                i += 1;
            }
        }
        if (removed) self.saveDownloads();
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

    fn hasPreservedUrlScheme(input: []const u8) bool {
        const schemes = [_][]const u8{
            "http://",
            "https://",
            "file://",
            "data:",
            "about:",
            "blob:",
            "view-source:",
            "zawra:",
        };
        for (schemes) |scheme| {
            if (input.len >= scheme.len and std.ascii.eqlIgnoreCase(input[0..scheme.len], scheme)) {
                return true;
            }
        }
        return false;
    }

    pub fn normaliseSearchOrUrl(buf: []u8, input: []const u8, engine: SearchEngine) []const u8 {
        const trimmed = std.mem.trim(u8, input, " \t\r\n");
        if (trimmed.len == 0) return "";

        if (hasPreservedUrlScheme(trimmed)) {
            warnUrlTruncation("normaliseSearchOrUrl (preserved scheme)", trimmed.len, buf.len);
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
            warnUrlTruncation("normaliseSearchOrUrl (bare domain)", prefix.len + trimmed.len, buf.len);
            if (buf.len < prefix.len) {
                const n = @min(prefix.len, buf.len);
                @memcpy(buf[0..n], prefix[0..n]);
                return buf[0..n];
            }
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
        warnUrlTruncation("normaliseSearchOrUrl (search query)", prefix.len + trimmed.len, buf.len);
        if (buf.len < prefix.len) {
            const n = @min(prefix.len, buf.len);
            @memcpy(buf[0..n], prefix[0..n]);
            return buf[0..n];
        }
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

    pub fn normaliseUrlBuf(buf: []u8, input: []const u8) []const u8 {
        return normaliseSearchOrUrl(buf, input, .duckduckgo);
    }

    pub fn navigateToUrl(self: *ShellState, input_url: []const u8) void {
        self.ui_dirty = true;
        var norm_buf: [MAX_URL_LEN]u8 = undefined;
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
            // Internal pages (zawra://*, about:blank) never reach WebKit
            // load-changed, so no [PERF-NAV] fires. Record the start here;
            // the shell loop emits it on the first frame the page is shown.
            warnUrlTruncation("navigateToUrl pending_internal_nav_url_buf", url.len, self.pending_internal_nav_url_buf.len);
            const copy_len = @min(url.len, self.pending_internal_nav_url_buf.len);
            @memcpy(self.pending_internal_nav_url_buf[0..copy_len], url[0..copy_len]);
            self.pending_internal_nav_url_len = copy_len;
            self.pending_internal_nav_t0_ns = getMonotonicNs();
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
            // Real navigation supersedes any unflushed internal one; WebKit
            // load-changed will emit its own [PERF-NAV] (no double-emit).
            self.pending_internal_nav_t0_ns = 0;
            self.pending_internal_nav_url_len = 0;
            self.recordLastWebDomain(url);
            if (!active_is_private) {
                // Never persist URL credentials (RFC 3986 userinfo) into
                // BrowserDB: strip them from both the URL and the title (the
                // title is often the raw URL for real navigations).
                var safe_url_buf: [MAX_URL_LEN]u8 = undefined;
                const safe_url = stripUrlUserinfo(url, &safe_url_buf);

                var c_url: [MAX_URL_LEN + 1 : 0]u8 = undefined;
                warnUrlTruncation("navigateToUrl recordHistory c_url", safe_url.len, MAX_URL_LEN);
                const u_len = @min(safe_url.len, MAX_URL_LEN);
                @memcpy(c_url[0..u_len], safe_url[0..u_len]);
                c_url[u_len] = 0;

                var c_title: [256:0]u8 = undefined;
                const t_title = if (self.getActiveTab()) |tab| tab.getTitle() else safe_url;
                var safe_title_buf: [256]u8 = undefined;
                const safe_title = stripUrlUserinfo(t_title, &safe_title_buf);
                const t_len = @min(safe_title.len, 255);
                @memcpy(c_title[0..t_len], safe_title[0..t_len]);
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

    /// Emit the pending internal-navigation [PERF-NAV] line (same format as
    /// ui/wpe.zig onLoadChanged) once, when the shell has shown the page.
    /// Called every frame by the shell loop; no-op when nothing is pending
    /// or the active tab no longer shows the pending internal URL.
    pub fn flushPendingInternalNavPerf(self: *ShellState) void {
        if (self.pending_internal_nav_t0_ns == 0 or self.pending_internal_nav_url_len == 0) return;
        const url = self.pending_internal_nav_url_buf[0..self.pending_internal_nav_url_len];
        const active_url = if (self.getActiveTabConst()) |tab| tab.getUrl() else "";
        if (!std.mem.eql(u8, active_url, url) or !isInternalPage(active_url)) {
            self.pending_internal_nav_t0_ns = 0;
            self.pending_internal_nav_url_len = 0;
            return;
        }
        const elapsed_ms = @as(f64, @floatFromInt(@max(0, getMonotonicNs() - self.pending_internal_nav_t0_ns))) / 1_000_000.0;
        // Floor at 0.1ms so finished>0 in the %.1f output, matching a
        // WebKit FINISHED line even for a sub-0.05ms synchronous show.
        const shown_ms = @max(elapsed_ms, 0.1);
        self.pending_internal_nav_t0_ns = 0;
        self.pending_internal_nav_url_len = 0;
        var safe_url_buf: [MAX_URL_LEN]u8 = undefined;
        const safe_url = stripUrlUserinfo(url, &safe_url_buf);
        std.debug.print("[PERF-NAV] {s} | started={d:.1}ms committed={d:.1}ms finished={d:.1}ms\n", .{
            safe_url, 0.0, shown_ms, shown_ms,
        });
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
            const raw_url_trimmed = std.mem.trim(u8, tab.getUrl(), " \t\r\n");
            // Never persist credentials embedded in the URL (session:open_tabs
            // lands in BrowserDB). Fail closed on overflow: strip returns "".
            var url_buf: [MAX_URL_LEN]u8 = undefined;
            const raw_url = stripUrlUserinfo(raw_url_trimmed, &url_buf);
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

    pub fn handleKey(self: *ShellState, key: u32, is_down: bool, is_ctrl: bool) void {
        input_mod.handleKey(self, key, is_down, is_ctrl);
    }

    pub fn handleMouseMove(self: *ShellState, mx: f32, my: f32) void {
        input_mod.handleMouseMove(self, mx, my);
    }

    pub fn handleMouseDown(self: *ShellState, mx: f32, my: f32) void {
        input_mod.handleMouseDown(self, mx, my);
    }

    pub fn handleMouseUp(self: *ShellState, mx: f32, my: f32) void {
        input_mod.handleMouseUp(self, mx, my);
    }

    pub fn recomputeLayout(self: *ShellState) void {
        layout_mod.recomputeLayout(self);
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

test "internal navigation queues a one-shot PERF-NAV flush, external clears it" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    state.navigateToUrl("zawra://settings");
    try std.testing.expect(state.pending_internal_nav_t0_ns != 0);
    try std.testing.expectEqualStrings("zawra://settings", state.pending_internal_nav_url_buf[0..state.pending_internal_nav_url_len]);

    state.flushPendingInternalNavPerf();
    try std.testing.expectEqual(@as(i64, 0), state.pending_internal_nav_t0_ns);
    state.flushPendingInternalNavPerf(); // second flush is a no-op (no double-emit)
    try std.testing.expectEqual(@as(i64, 0), state.pending_internal_nav_t0_ns);

    state.navigateToUrl("about:blank");
    try std.testing.expectEqualStrings("about:blank", state.pending_internal_nav_url_buf[0..state.pending_internal_nav_url_len]);

    // A real navigation supersedes the pending internal one; WebKit emits
    // its own [PERF-NAV] for it via load-changed.
    state.navigateToUrl("https://example.com");
    try std.testing.expectEqual(@as(i64, 0), state.pending_internal_nav_t0_ns);
    try std.testing.expectEqual(@as(usize, 0), state.pending_internal_nav_url_len);
}

test "history page navigation and persistent record" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // Reset mock history storage
    _ = clearHistoryStorage();

    // Navigate to external website: triggers recordHistory
    state.navigateToUrl("https://news.ycombinator.com");
    try std.testing.expectEqual(@as(u32, 1), storage_ffi.mock_history_count);
    try std.testing.expectEqualStrings("https://news.ycombinator.com", storage_ffi.mock_history_entries[0].url[0..storage_ffi.mock_history_entries[0].url_len]);

    // Navigate to a second external website
    state.navigateToUrl("https://ziglang.org");
    try std.testing.expectEqual(@as(u32, 2), storage_ffi.mock_history_count);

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
    try std.testing.expectEqual(@as(u32, 0), storage_ffi.mock_history_count);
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
    storage_ffi.mock_bookmark_count = 0;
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
    try std.testing.expectEqualStrings(
        "data:text/html,<h1>Hello</h1>",
        ShellState.normaliseSearchOrUrl(&buf, "data:text/html,<h1>Hello</h1>", .google),
    );
    try std.testing.expectEqualStrings(
        "data:text/plain;charset=utf-8,hello world",
        ShellState.normaliseSearchOrUrl(&buf, "data:text/plain;charset=utf-8,hello world", .google),
    );
    try std.testing.expectEqualStrings(
        "DATA:text/html,<h1>Case</h1>",
        ShellState.normaliseSearchOrUrl(&buf, "DATA:text/html,<h1>Case</h1>", .google),
    );
    try std.testing.expectEqualStrings(
        "blob:https://example.com/550e8400-e29b-41d4-a716-446655440000",
        ShellState.normaliseSearchOrUrl(&buf, "blob:https://example.com/550e8400-e29b-41d4-a716-446655440000", .google),
    );
    try std.testing.expectEqualStrings(
        "view-source:https://example.com",
        ShellState.normaliseSearchOrUrl(&buf, "view-source:https://example.com", .google),
    );
    try std.testing.expectEqualStrings(
        "zawra:settings",
        ShellState.normaliseSearchOrUrl(&buf, "zawra:settings", .google),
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
    try std.testing.expectEqual(@as(u32, 0), storage_ffi.mock_history_count);

    // Opening a target="_blank" link from a private tab inherits is_private = true
    try state.openUrlInNewTab("https://private.example.org/popup", true);
    try std.testing.expectEqual(@as(usize, 3), state.tabs.items.len);
    try std.testing.expect(state.tabs.items[2].active);
    try std.testing.expect(state.tabs.items[2].is_private);
    try std.testing.expectEqualStrings("https://private.example.org/popup", state.tabs.items[2].getUrl());
    try std.testing.expectEqual(@as(u32, 0), storage_ffi.mock_history_count);

    // Opening a normal new tab records history
    try state.openUrlInNewTab("https://public.example.org", false);
    try std.testing.expectEqual(@as(usize, 4), state.tabs.items.len);
    try std.testing.expect(!state.tabs.items[3].is_private);
    try std.testing.expectEqual(@as(u32, 1), storage_ffi.mock_history_count);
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
    storage_ffi.mock_bookmark_count = 0;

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

test "syncHoverRects updates ShellState hover fields and sets ui_dirty only on change" {
    const allocator = std.testing.allocator;
    resetMockTier1Storage();
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    const bindings = [_]input_mod.HoverBinding{
        .{ .hover_field = "nav_back_hovered", .rect_field = "nav_back_rect", .require_expanded = true },
        .{ .hover_field = "collapse_btn_hovered", .rect_field = "collapse_btn_rect" },
    };

    state.ui_dirty = false;
    input_mod.syncHoverRects(&state, 0.0, 0.0, bindings);
    try std.testing.expect(!state.nav_back_hovered);
    try std.testing.expect(!state.collapse_btn_hovered);
    try std.testing.expect(!state.ui_dirty);

    const back = state.layout.nav_back_rect;
    input_mod.syncHoverRects(&state, back.x + 4.0, back.y + 4.0, bindings);
    try std.testing.expect(state.nav_back_hovered);
    try std.testing.expect(state.ui_dirty);

    state.ui_dirty = false;
    input_mod.syncHoverRects(&state, back.x + 5.0, back.y + 5.0, bindings);
    try std.testing.expect(state.nav_back_hovered);
    try std.testing.expect(!state.ui_dirty);

    state.sidebar_collapsed = true;
    input_mod.syncHoverRects(&state, back.x + 4.0, back.y + 4.0, bindings);
    try std.testing.expect(!state.nav_back_hovered);
    try std.testing.expect(state.ui_dirty);
}

test "MAX_URL_LEN: 10KB URL round-trips through TabItem.setUrl/getUrl and normaliseSearchOrUrl without truncation" {
    const allocator = std.testing.allocator;

    // 10 KiB-class URL (the r14 repro scale): 22-byte origin + long path.
    const prefix = "https://example.com/";
    const long_url = try allocator.alloc(u8, 10240);
    defer allocator.free(long_url);
    @memcpy(long_url[0..prefix.len], prefix);
    @memset(long_url[prefix.len..], 'a');

    var tab = TabItem{ .id = 1 };
    tab.setUrl(long_url);
    try std.testing.expectEqual(@as(usize, 10240), tab.url_len);
    try std.testing.expectEqualStrings(long_url, tab.getUrl());

    // Preserved-scheme path copies verbatim into a MAX_URL_LEN buffer.
    var buf: [MAX_URL_LEN]u8 = undefined;
    try std.testing.expectEqualStrings(long_url, ShellState.normaliseSearchOrUrl(&buf, long_url, .google));

    // Bare-domain path (>512 bytes, no spaces) gains only the https:// prefix.
    const bare = try allocator.alloc(u8, 2048);
    defer allocator.free(bare);
    @memcpy(bare[0..prefix.len], prefix);
    @memset(bare[prefix.len..], 'b');
    // Strip the scheme so it takes the bare-domain branch.
    const bare_domain = bare[8..];
    const bare_out = ShellState.normaliseSearchOrUrl(&buf, bare_domain, .duckduckgo);
    try std.testing.expectEqual(@as(usize, 8 + bare_domain.len), bare_out.len);
    try std.testing.expectEqualStrings("https://", bare_out[0..8]);
    try std.testing.expectEqualStrings(bare_domain, bare_out[8..]);

    // Long search query (>512 bytes) is fully captured after the engine prefix.
    const query = try allocator.alloc(u8, 2048);
    defer allocator.free(query);
    @memset(query, 'x');
    query[10] = ' ';
    const search_out = ShellState.normaliseSearchOrUrl(&buf, query, .google);
    try std.testing.expectEqual(@as(usize, "https://www.google.com/search?q=".len + query.len), search_out.len);
    try std.testing.expectEqual(@as(u8, '+'), search_out["https://www.google.com/search?q=".len + 10]);

    // Omnibar text holds the long URL too (navigateToUrl copies via setText).
    var omnibar = OmnibarInput{};
    omnibar.setText(long_url);
    try std.testing.expectEqualStrings(long_url, omnibar.getText());
}

test {
    _ = @import("state/storage_ffi.zig");
    _ = @import("state/layout.zig");
    _ = @import("state/input.zig");
}

test "stripUrlUserinfo drops RFC 3986 userinfo only" {
    var buf: [512]u8 = undefined;

    // No userinfo: returned unchanged.
    try std.testing.expectEqualStrings("https://example.com/a?b#c", stripUrlUserinfo("https://example.com/a?b#c", &buf));
    // '@' after the authority is not userinfo.
    try std.testing.expectEqualStrings("https://example.com/@x", stripUrlUserinfo("https://example.com/@x", &buf));
    // Non-URL strings are returned defensively unchanged.
    try std.testing.expectEqualStrings("mailto:user@example.com", stripUrlUserinfo("mailto:user@example.com", &buf));

    // Userinfo (with and without password) is dropped together with its '@'.
    try std.testing.expectEqualStrings("https://example.com/a", stripUrlUserinfo("https://user:pass@example.com/a", &buf));
    try std.testing.expectEqualStrings("http://host", stripUrlUserinfo("http://user@host", &buf));
    // RFC 3986: everything before the *last* '@' in the authority.
    try std.testing.expectEqualStrings("http://host", stripUrlUserinfo("http://a@b@host", &buf));

    // Fail closed when the output buffer is too small.
    var tiny: [4]u8 = undefined;
    try std.testing.expectEqualStrings("", stripUrlUserinfo("https://u:p@example.com", &tiny));
}

test "downloads persist across ShellState instances without URL userinfo" {
    const allocator = std.testing.allocator;
    resetMockTier1Storage();
    defer resetMockTier1Storage();

    {
        var state = try ShellState.init(allocator, 1280, 800);
        defer state.deinit();
        state.handleDownloadEvent(.{
            .id = 7,
            .kind = .started,
            .url = "https://user:pass@example.com/file.zip",
            .filename = "file.zip",
            .dest_path = "/tmp/file.zip",
            .received_bytes = 0,
            .progress = 0.0,
        });
        try std.testing.expectEqual(@as(usize, 1), state.downloads.items.len);
    }

    {
        var restored = try ShellState.init(allocator, 1280, 800);
        defer restored.deinit();
        try std.testing.expectEqual(@as(usize, 1), restored.downloads.items.len);
        try std.testing.expectEqualStrings("file.zip", restored.downloads.items[0].getFilename());
        try std.testing.expectEqualStrings("/tmp/file.zip", restored.downloads.items[0].getDestPath());
        // Credentials never reach the settings/BrowserDB store.
        try std.testing.expectEqualStrings("https://example.com/file.zip", restored.downloads.items[0].getUrl());
    }
}
