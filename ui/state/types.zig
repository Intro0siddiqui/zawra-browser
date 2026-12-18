const std = @import("std");
const zrt = @import("zrt");

/// Maximum URL length held by fixed-size state buffers (16 KiB).
/// Comfortably above the 10 KB repro and real-world OAuth/SSO callback URLs.
pub const MAX_URL_LEN: usize = 16384;

/// Emit a visible diagnostic when a URL exceeds a fixed buffer's capacity.
/// Truncation remains as a last-resort guard but must never be silent.
pub fn warnUrlTruncation(site: []const u8, input_len: usize, capacity: usize) void {
    if (input_len <= capacity) return;
    std.debug.print("[ZAWRA-URL] {s}: input {d} bytes exceeds capacity {d} bytes; truncating\n", .{ site, input_len, capacity });
}

pub fn getMonotonicNs() i64 {
    return @intCast(zrt.time.monotonicNs());
}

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
