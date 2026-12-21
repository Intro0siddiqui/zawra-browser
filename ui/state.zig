const std = @import("std");
pub const wpe = @import("wpe.zig");
pub const storage_ffi = @import("state/storage_ffi.zig");
pub const layout_mod = @import("state/layout.zig");
pub const input_mod = @import("state/input.zig");
pub const types = @import("state/types.zig");
pub const url_nav = @import("state/url_nav.zig");
pub const downloads_mod = @import("state/downloads.zig");
pub const settings_mod = @import("state/settings.zig");
pub const bookmarks_history_mod = @import("state/bookmarks_history.zig");
pub const tabs_mod = @import("state/tabs.zig");
pub const session = @import("state/session.zig");

// Storage FFI re-exports
pub const ZawraHistoryEntry = storage_ffi.ZawraHistoryEntry;
pub const recordHistory = storage_ffi.recordHistory;
pub const clearHistoryStorage = storage_ffi.clearHistoryStorage;
pub const clearHistoryLastHourStorage = storage_ffi.clearHistoryLastHourStorage;
pub const deleteHistoryUrlStorage = storage_ffi.deleteHistoryUrlStorage;

pub const addBookmarkStorage = storage_ffi.addBookmarkStorage;
pub const removeBookmarkStorage = storage_ffi.removeBookmarkStorage;
pub const isBookmarkedStorage = storage_ffi.isBookmarkedStorage;
pub const listBookmarksStorage = storage_ffi.listBookmarksStorage;
pub const freeStorageBuffer = storage_ffi.freeStorageBuffer;

pub const resetMockTier1Storage = storage_ffi.resetMockTier1Storage;
pub const settingSetStorage = storage_ffi.settingSetStorage;
pub const settingGetStorage = storage_ffi.settingGetStorage;
pub const sessionSaveStorage = storage_ffi.sessionSaveStorage;
pub const sessionLoadStorage = storage_ffi.sessionLoadStorage;
pub const importCookiesStorage = storage_ffi.importCookiesStorage;

// Leaf type & constant re-exports
pub const MAX_URL_LEN = types.MAX_URL_LEN;
pub const warnUrlTruncation = types.warnUrlTruncation;
pub const Rect = types.Rect;
pub const Color = types.Color;
pub const FocusTarget = types.FocusTarget;
pub const SearchEngine = types.SearchEngine;
pub const OmnibarInput = types.OmnibarInput;
pub const AutocompleteSource = types.AutocompleteSource;
pub const AutocompleteItem = types.AutocompleteItem;
pub const ExploreItem = types.ExploreItem;
pub const PillItem = types.PillItem;
pub const ShortcutCard = types.ShortcutCard;
pub const WindowControlKind = types.WindowControlKind;
pub const WindowControlDot = types.WindowControlDot;
pub const ShellLayout = types.ShellLayout;

// URL & navigation helper re-exports
pub const isStartPage = url_nav.isStartPage;
pub const isHistoryPage = url_nav.isHistoryPage;
pub const isBookmarksPage = url_nav.isBookmarksPage;
pub const isDownloadsPage = url_nav.isDownloadsPage;
pub const isSettingsPage = url_nav.isSettingsPage;
pub const extractHost = url_nav.extractHost;
pub const isPdfViewerPage = url_nav.isPdfViewerPage;
pub const isInternalPage = url_nav.isInternalPage;
pub const isNativeInternalPage = url_nav.isNativeInternalPage;
pub const findUrlUserinfoEnd = url_nav.findUrlUserinfoEnd;
pub const stripUrlUserinfo = url_nav.stripUrlUserinfo;
pub const hasCommonFileExtension = url_nav.hasCommonFileExtension;
pub const hasPreservedUrlScheme = url_nav.hasPreservedUrlScheme;
pub const normaliseSearchOrUrl = url_nav.normaliseSearchOrUrl;
pub const normaliseUrlBuf = url_nav.normaliseUrlBuf;

// Tab, History, Bookmark, and Download type & constant re-exports
pub const TabItem = tabs_mod.TabItem;
pub const HistoryEntryItem = bookmarks_history_mod.HistoryEntryItem;
pub const BookmarkEntry = bookmarks_history_mod.BookmarkEntry;
pub const DownloadStatus = downloads_mod.DownloadStatus;
pub const DownloadItem = downloads_mod.DownloadItem;
pub const DOWNLOADS_STORAGE_KEY = downloads_mod.DOWNLOADS_STORAGE_KEY;
pub const DOWNLOADS_STORAGE_HEADER = downloads_mod.DOWNLOADS_STORAGE_HEADER;
pub const DOWNLOADS_RESTORE_LIMIT = downloads_mod.DOWNLOADS_RESTORE_LIMIT;
pub const DOWNLOADS_SAVE_INTERVAL_NS = downloads_mod.DOWNLOADS_SAVE_INTERVAL_NS;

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
    find_buf: [128]u8 = @splat(0),
    find_len: usize = 0,

    // Omnibar Autocomplete (Bookmarks + History)
    autocomplete_items: [4]AutocompleteItem = @splat(.{}),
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
    last_web_domain_buf: [256]u8 = @splat(0),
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
    cookie_import_status_buf: [128]u8 = @splat(0),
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
    pending_internal_nav_url_buf: [MAX_URL_LEN]u8 = @splat(0),
    pending_internal_nav_url_len: usize = 0,
    pending_internal_nav_t0_ns: i64 = 0,
    can_go_back: bool = false,
    can_go_forward: bool = false,

    mouse_x: f32 = 0,
    mouse_y: f32 = 0,
    frame_count: u32 = 0,

    layout: ShellLayout = undefined,
    allocator: std.mem.Allocator,

    pub const normaliseSearchOrUrl = url_nav.normaliseSearchOrUrl;
    pub const normaliseUrlBuf = url_nav.normaliseUrlBuf;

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

    // ── Tabs ─────────────────────────────────────────────────────────────────

    pub fn newTab(self: *ShellState) !void {
        return tabs_mod.addNewTab(self);
    }

    pub fn addNewTab(self: *ShellState) !void {
        return tabs_mod.addNewTab(self);
    }

    pub fn addNewPrivateTab(self: *ShellState) !void {
        return tabs_mod.addNewPrivateTab(self);
    }

    pub fn openUrlInNewTab(self: *ShellState, url: []const u8, is_private: bool) !void {
        return tabs_mod.openUrlInNewTab(self, url, is_private);
    }

    pub fn addTab(self: *ShellState, title: []const u8, url: []const u8) !void {
        return tabs_mod.addTab(self, title, url);
    }

    pub fn closeTab(self: *ShellState, index: usize) !void {
        return tabs_mod.closeTab(self, index);
    }

    pub fn switchToTab(self: *ShellState, index: usize) void {
        tabs_mod.setActiveTab(self, index);
    }

    pub fn setActiveTab(self: *ShellState, index: usize) void {
        tabs_mod.setActiveTab(self, index);
    }

    pub fn getActiveTab(self: *ShellState) ?*TabItem {
        return tabs_mod.getActiveTab(self);
    }

    pub fn getActiveTabConst(self: *const ShellState) ?*const TabItem {
        return tabs_mod.getActiveTabConst(self);
    }

    pub fn setTabFavicon(self: *ShellState, tab_index: usize, rgba: *const [32 * 32 * 4]u8) void {
        tabs_mod.setTabFavicon(self, tab_index, rgba);
    }

    pub fn setWindowSize(self: *ShellState, width: u32, height: u32) void {
        tabs_mod.setWindowSize(self, width, height);
    }

    // ── History, Bookmarks & Autocomplete ────────────────────────────────────

    pub fn toggleHistory(self: *ShellState) void {
        bookmarks_history_mod.toggleHistory(self);
    }

    pub fn toggleSidebar(self: *ShellState) void {
        bookmarks_history_mod.toggleSidebar(self);
    }

    pub fn loadRecentHistory(self: *ShellState) void {
        bookmarks_history_mod.loadRecentHistory(self);
    }

    pub fn clearHistory(self: *ShellState) void {
        bookmarks_history_mod.clearHistory(self);
    }

    pub fn clearHistoryLastHour(self: *ShellState) void {
        bookmarks_history_mod.clearHistoryLastHour(self);
    }

    pub fn deleteHistoryItem(self: *ShellState, idx: usize) void {
        bookmarks_history_mod.deleteHistoryItem(self, idx);
    }

    pub fn matchesBookmarkFilter(self: *const ShellState, item: BookmarkEntry) bool {
        return bookmarks_history_mod.matchesBookmarkFilter(self, item);
    }

    pub fn refreshBookmarkStatus(self: *ShellState) void {
        bookmarks_history_mod.refreshBookmarkStatus(self);
    }

    pub fn loadBookmarks(self: *ShellState) void {
        bookmarks_history_mod.loadBookmarks(self);
    }

    pub fn toggleBookmark(self: *ShellState) void {
        bookmarks_history_mod.toggleBookmark(self);
    }

    pub fn deleteBookmarkByUrl(self: *ShellState, url: []const u8) void {
        bookmarks_history_mod.deleteBookmarkByUrl(self, url);
    }

    pub fn clearAutocomplete(self: *ShellState) void {
        bookmarks_history_mod.clearAutocomplete(self);
    }

    pub fn updateAutocomplete(self: *ShellState) void {
        bookmarks_history_mod.updateAutocomplete(self);
    }

    // ── Downloads ────────────────────────────────────────────────────────────

    pub fn saveDownloads(self: *ShellState) void {
        downloads_mod.saveDownloads(self);
    }

    pub fn loadDownloads(self: *ShellState) void {
        downloads_mod.loadDownloads(self);
    }

    pub fn handleDownloadEvent(self: *ShellState, ev: wpe.DownloadEvent) void {
        downloads_mod.handleDownloadEvent(self, ev);
    }

    pub fn clearCompletedDownloads(self: *ShellState) void {
        downloads_mod.clearCompletedDownloads(self);
    }

    pub fn activeDownloadCount(self: *const ShellState) usize {
        return downloads_mod.activeDownloadCount(self);
    }

    // ── Navigation & Find Bar ────────────────────────────────────────────────

    pub fn navigateToUrl(self: *ShellState, input_url: []const u8) void {
        self.ui_dirty = true;
        var norm_buf: [MAX_URL_LEN]u8 = undefined;
        const url = url_nav.normaliseSearchOrUrl(&norm_buf, input_url, self.search_engine);
        if (url.len == 0) return;

        const is_internal = isNativeInternalPage(url);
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
            self.pending_internal_nav_t0_ns = types.getMonotonicNs();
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

                var c_url: [MAX_URL_LEN + 1:0]u8 = undefined;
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
                    const vp = tabs_mod.getViewportCoords(self);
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
        const elapsed_ms = @as(f64, @floatFromInt(@max(0, types.getMonotonicNs() - self.pending_internal_nav_t0_ns))) / 1_000_000.0;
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

    // ── Settings & Session ───────────────────────────────────────────────────

    pub fn getLastWebDomain(self: *const ShellState) []const u8 {
        return settings_mod.getLastWebDomain(self);
    }

    pub fn recordLastWebDomain(self: *ShellState, url: []const u8) void {
        settings_mod.recordLastWebDomain(self, url);
    }

    pub fn loadSettings(self: *ShellState) void {
        settings_mod.loadSettings(self);
    }

    pub fn saveSession(self: *const ShellState) void {
        settings_mod.saveSession(self);
    }

    pub fn restoreSession(self: *ShellState) void {
        settings_mod.restoreSession(self);
    }

    pub fn getCookieImportStatus(self: *const ShellState) []const u8 {
        return settings_mod.getCookieImportStatus(self);
    }

    pub fn importCookiesFromBrowser(self: *ShellState, browser_id: u32) void {
        settings_mod.importCookiesFromBrowser(self, browser_id);
    }

    pub fn refreshSettingsState(self: *ShellState) void {
        settings_mod.refreshSettingsState(self);
    }

    pub fn toggleSieveForLastDomain(self: *ShellState) void {
        settings_mod.toggleSieveForLastDomain(self);
    }

    pub fn toggleDarkMode(self: *ShellState) void {
        settings_mod.toggleDarkMode(self);
    }

    pub fn setSearchEngine(self: *ShellState, engine: SearchEngine) void {
        settings_mod.setSearchEngine(self, engine);
    }

    pub fn cycleSearchEngine(self: *ShellState) void {
        settings_mod.cycleSearchEngine(self);
    }

    // ── Find in Page ─────────────────────────────────────────────────────────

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

    // ── Input & Layout ───────────────────────────────────────────────────────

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

test {
    _ = @import("state/storage_ffi.zig");
    _ = @import("state/layout.zig");
    _ = @import("state/input.zig");
    _ = @import("state/types.zig");
    _ = @import("state/url_nav.zig");
    _ = @import("state/downloads.zig");
    _ = @import("state/settings.zig");
    _ = @import("state/bookmarks_history.zig");
    _ = @import("state/tabs.zig");
    _ = @import("tests/state_tests.zig");
}
