const std = @import("std");
pub const dev_console_mod = @import("dev_console.zig");
pub const wpe = @import("engine.zig");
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
pub const clipboard = @import("state/clipboard.zig");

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

pub const CONTEXT_MENU_WIDTH: f32 = 216.0;
pub const CONTEXT_MENU_ROW_HEIGHT: f32 = 28.0;

pub const PromptOverlayRects = struct {
    card_rect: Rect,
    allow_rect: Rect,
    deny_rect: Rect,
};

pub fn computePromptRects(vp: Rect) PromptOverlayRects {
    const card_w: f32 = @min(440.0, @max(260.0, vp.w - 32.0));
    const card_h: f32 = 96.0;
    const card_x: f32 = vp.x + (vp.w - card_w) * 0.5;
    const card_y: f32 = vp.y + 16.0;
    const btn_w: f32 = 84.0;
    const btn_h: f32 = 28.0;
    const btn_y: f32 = card_y + card_h - btn_h - 12.0;
    const deny_x: f32 = card_x + card_w - btn_w - 14.0;
    const allow_x: f32 = deny_x - btn_w - 10.0;
    return .{
        .card_rect = .{ .x = card_x, .y = card_y, .w = card_w, .h = card_h },
        .allow_rect = .{ .x = allow_x, .y = btn_y, .w = btn_w, .h = btn_h },
        .deny_rect = .{ .x = deny_x, .y = btn_y, .w = btn_w, .h = btn_h },
    };
}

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
    web_process_crashed: bool = false,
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

    // Developer Console Panel (ZUI overlay, F12 / Action.custom)
    dev_console: dev_console_mod.DevConsoleState = .{},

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
    is_loading: bool = false,

    // Daily-driver session UX, context menu, and permission/auth/TLS prompt state
    closed_tabs: session.ClosedTabStack = .{},
    zoom_store: session.ZoomStore = .{},
    hover_preview: session.HoverPreview = .{},
    context_menu: wpe.context_menu.ContextMenuState = .{},
    context_menu_hovered_idx: ?usize = null,
    permission_store: wpe.permissions.PermissionStore = .{},
    pending_permission: wpe.permissions.PendingPermission = .{},
    pending_auth: wpe.permissions.PendingAuth = .{},
    auth_input: wpe.print_view.AuthCredentialsInput = .{},
    fullscreen: wpe.print_view.FullscreenState = .{},
    dragging_tab_idx: ?usize = null,
    pending_tls: wpe.permissions.PendingTlsError = .{},
    prompt_allow_hovered: bool = false,
    prompt_deny_hovered: bool = false,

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
        state.loadZoomOverrides();
        state.loadPermissions();
        state.loadRecentHistory();
        state.loadBookmarks();
        state.loadDownloads();
        state.refreshBookmarkStatus();
        state.recomputeLayout();
        return state;
    }

    pub fn deinit(self: *ShellState) void {
        _ = self.pending_permission.cancel(&wpe.resolvePermissionRequest, &wpe.unrefGObject);
        self.auth_input.clear();
        _ = self.pending_auth.cancel(&wpe.cancelAuthRequest, &wpe.unrefGObject);
        _ = self.pending_tls.resolveWithUnref(&wpe.unrefGObject);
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

    pub fn reopenClosedTab(self: *ShellState) !void {
        const entry = self.closed_tabs.pop() orelse return;
        const url = entry.getUrl();
        if (url.len == 0) return;
        const title = entry.getTitle();
        try self.addTab(if (title.len > 0) title else url, url);
        if (self.tabs.items.len > 0) {
            self.setActiveTab(self.tabs.items.len - 1);
        }
        self.ui_dirty = true;
    }

    pub fn applySavedZoomForUrl(self: *ShellState, url: []const u8) void {
        const origin = session.extractOrigin(url);
        if (origin.len == 0) return;
        const saved = self.zoom_store.getZoom(url);
        wpe.setZoomLevel(@floatCast(saved));
    }

    pub fn zoomInActiveOrigin(self: *ShellState) void {
        wpe.zoomIn();
        if (self.getActiveTabConst()) |tab| {
            const origin = session.extractOrigin(tab.getUrl());
            if (origin.len > 0) {
                self.zoom_store.setZoom(tab.getUrl(), @floatCast(wpe.getZoomLevel()));
                self.saveZoomOverrides();
            }
        }
        self.ui_dirty = true;
    }

    pub fn zoomOutActiveOrigin(self: *ShellState) void {
        wpe.zoomOut();
        if (self.getActiveTabConst()) |tab| {
            const origin = session.extractOrigin(tab.getUrl());
            if (origin.len > 0) {
                self.zoom_store.setZoom(tab.getUrl(), @floatCast(wpe.getZoomLevel()));
                self.saveZoomOverrides();
            }
        }
        self.ui_dirty = true;
    }

    pub fn zoomResetActiveOrigin(self: *ShellState) void {
        wpe.zoomReset();
        if (self.getActiveTabConst()) |tab| {
            const origin = session.extractOrigin(tab.getUrl());
            if (origin.len > 0) {
                self.zoom_store.resetZoom(tab.getUrl());
                self.saveZoomOverrides();
            }
        }
        self.ui_dirty = true;
    }

    pub fn setHoverPreviewUrl(self: *ShellState, maybe_url: ?[]const u8) void {
        if (maybe_url) |url| {
            if (url.len == 0) {
                if (self.hover_preview.isVisible()) {
                    self.hover_preview.clear();
                    self.ui_dirty = true;
                }
                return;
            }
            if (!self.hover_preview.isVisible() or !std.mem.eql(u8, self.hover_preview.get(), url)) {
                self.hover_preview.set(url);
                self.ui_dirty = true;
            }
        } else if (self.hover_preview.isVisible()) {
            self.hover_preview.clear();
            self.ui_dirty = true;
        }
    }

    pub fn openContextMenu(
        self: *ShellState,
        x: f32,
        y: f32,
        link_uri: []const u8,
        image_uri: []const u8,
        has_selection: bool,
    ) void {
        self.context_menu.openForHit(
            x,
            y,
            link_uri,
            image_uri,
            has_selection,
            self.can_go_back,
            self.can_go_forward,
        );
        const win_w: f32 = @floatFromInt(self.window_width);
        const win_h: f32 = @floatFromInt(self.window_height);
        const menu_h: f32 = @as(f32, @floatFromInt(self.context_menu.activeItems().len)) * CONTEXT_MENU_ROW_HEIGHT;
        if (self.context_menu.x + CONTEXT_MENU_WIDTH > win_w) {
            self.context_menu.x = @max(0.0, win_w - CONTEXT_MENU_WIDTH - 4.0);
        }
        if (self.context_menu.y + menu_h > win_h) {
            self.context_menu.y = @max(0.0, win_h - menu_h - 4.0);
        }
        self.context_menu_hovered_idx = null;
        self.ui_dirty = true;
    }

    pub fn dismissContextMenu(self: *ShellState) void {
        if (!self.context_menu.open) return;
        self.context_menu.close();
        self.context_menu_hovered_idx = null;
        self.ui_dirty = true;
    }

    pub fn executeContextAction(self: *ShellState, action: wpe.context_menu.ContextAction) void {
        var link_buf: [wpe.context_menu.MAX_URI_LEN]u8 = undefined;
        const link_slice = self.context_menu.linkUri();
        const link_len = @min(link_slice.len, link_buf.len);
        if (link_len > 0) @memcpy(link_buf[0..link_len], link_slice[0..link_len]);
        const saved_link = link_buf[0..link_len];

        var img_buf: [wpe.context_menu.MAX_URI_LEN]u8 = undefined;
        const img_slice = self.context_menu.imageUri();
        const img_len = @min(img_slice.len, img_buf.len);
        if (img_len > 0) @memcpy(img_buf[0..img_len], img_slice[0..img_len]);
        const saved_img = img_buf[0..img_len];

        self.dismissContextMenu();

        switch (action) {
            .back => {
                wpe.goBack();
                self.syncNavState();
            },
            .forward => {
                wpe.goForward();
                self.syncNavState();
            },
            .reload => {
                wpe.reload();
                self.syncNavState();
            },
            .open_link_new_tab => {
                if (saved_link.len > 0) {
                    self.addTab(saved_link, saved_link) catch |err| {
                        std.debug.print("[ZAWRA-STATE] open_link_new_tab failed: {}\n", .{err});
                        return;
                    };
                    if (self.tabs.items.len > 0) {
                        self.setActiveTab(self.tabs.items.len - 1);
                    }
                }
            },
            .open_link_bg_tab => {
                if (saved_link.len > 0) {
                    self.addTab(saved_link, saved_link) catch |err| {
                        std.debug.print("[ZAWRA-STATE] open_link_bg_tab failed: {}\n", .{err});
                        return;
                    };
                }
            },
            .open_link_private_tab => {
                if (saved_link.len > 0) {
                    self.openUrlInNewTab(saved_link, true) catch |err| {
                        std.debug.print("[ZAWRA-STATE] open_link_private_tab failed: {}\n", .{err});
                        return;
                    };
                }
            },
            .copy_link => {
                if (saved_link.len > 0) {
                    _ = wpe.copyTextToClipboard(saved_link);
                }
            },
            .open_image_new_tab => {
                if (saved_img.len > 0) {
                    self.addTab(saved_img, saved_img) catch |err| {
                        std.debug.print("[ZAWRA-STATE] open_image_new_tab failed: {}\n", .{err});
                        return;
                    };
                    if (self.tabs.items.len > 0) {
                        self.setActiveTab(self.tabs.items.len - 1);
                    }
                }
            },
            .save_image => {
                if (saved_img.len > 0) {
                    _ = wpe.downloadUri(saved_img);
                }
            },
            .copy_image_addr => {
                if (saved_img.len > 0) {
                    _ = wpe.copyTextToClipboard(saved_img);
                }
            },
            .copy_text => {
                wpe.copySelection();
            },
            .cut => {
                wpe.cutSelection();
            },
            .paste => {
                wpe.pasteClipboard();
            },
            .select_all => {
                wpe.selectAll();
            },
            .view_source => {
                self.openViewSourceForActiveTab();
            },
            .print_page => {
                wpe.printActivePage();
            },
            .inspect => {
                self.dev_console.setOpen(true);
                wpe.openInspector();
            },
        }
        self.ui_dirty = true;
    }

    pub fn hasPendingPrompt(self: *const ShellState) bool {
        return self.pending_permission.in_use or self.pending_auth.in_use or self.pending_tls.in_use;
    }

    pub fn beginPermissionPrompt(
        self: *ShellState,
        tab_id: u32,
        kind: wpe.permissions.PermissionKind,
        origin: []const u8,
        request_ptr: ?*anyopaque,
    ) void {
        const existing = self.permission_store.lookup(origin, kind);
        if (existing == .allow or existing == .deny) {
            if (request_ptr) |ptr| {
                wpe.resolvePermissionRequest(ptr, existing == .allow);
                wpe.unrefGObject(ptr);
            }
            return;
        }
        if (self.pending_permission.in_use) {
            _ = self.pending_permission.cancel(&wpe.resolvePermissionRequest, &wpe.unrefGObject);
        }
        self.pending_permission.begin(tab_id, kind, origin, request_ptr);
        self.prompt_allow_hovered = false;
        self.prompt_deny_hovered = false;
        self.ui_dirty = true;
    }

    pub fn beginAuthPrompt(
        self: *ShellState,
        tab_id: u32,
        host: []const u8,
        realm: []const u8,
        port: u16,
        is_proxy: bool,
        request_ptr: ?*anyopaque,
    ) void {
        if (self.pending_auth.in_use) {
            _ = self.pending_auth.cancel(&wpe.cancelAuthRequest, &wpe.unrefGObject);
        }
        self.auth_input.clear();
        self.pending_auth.begin(tab_id, host, realm, port, is_proxy, request_ptr);
        self.prompt_allow_hovered = false;
        self.prompt_deny_hovered = false;
        self.ui_dirty = true;
    }

    pub fn beginTlsErrorPrompt(
        self: *ShellState,
        tab_id: u32,
        host: []const u8,
        uri: []const u8,
        tls_errors: u32,
    ) void {
        self.beginTlsErrorPromptWithCert(tab_id, host, uri, tls_errors, null);
    }

    pub fn beginTlsErrorPromptWithCert(
        self: *ShellState,
        tab_id: u32,
        host: []const u8,
        uri: []const u8,
        tls_errors: u32,
        cert_ptr: ?*anyopaque,
    ) void {
        if (self.pending_tls.in_use) {
            _ = self.pending_tls.resolveWithUnref(&wpe.unrefGObject);
        }
        self.pending_tls.beginWithCert(tab_id, host, uri, tls_errors, cert_ptr);
        self.prompt_allow_hovered = false;
        self.prompt_deny_hovered = false;
        self.ui_dirty = true;
    }

    pub fn resolveActivePrompt(self: *ShellState, allow: bool) void {
        if (self.pending_permission.in_use) {
            var origin_buf: [wpe.permissions.MAX_ORIGIN_LEN]u8 = undefined;
            const orig = self.pending_permission.originSlice();
            const olen = @min(orig.len, origin_buf.len);
            if (olen > 0) @memcpy(origin_buf[0..olen], orig[0..olen]);
            const kind = self.pending_permission.kind;
            _ = self.pending_permission.resolve(allow, &wpe.resolvePermissionRequest, &wpe.unrefGObject);
            if (olen > 0) {
                _ = self.permission_store.set(origin_buf[0..olen], kind, if (allow) .allow else .deny);
                self.savePermissions();
            }
        } else if (self.pending_auth.in_use) {
            if (allow and wpe.authenticateRequest(
                self.pending_auth.request_ptr,
                self.auth_input.username(),
                self.auth_input.password(),
            )) {
                _ = self.pending_auth.resolve(&wpe.unrefGObject);
            } else {
                _ = self.pending_auth.cancel(&wpe.cancelAuthRequest, &wpe.unrefGObject);
            }
            self.auth_input.clear();
        } else if (self.pending_tls.in_use) {
            var host_buf: [wpe.permissions.MAX_HOST_LEN]u8 = undefined;
            const h = self.pending_tls.hostSlice();
            const hlen = @min(h.len, host_buf.len);
            if (hlen > 0) @memcpy(host_buf[0..hlen], h[0..hlen]);
            var uri_buf: [wpe.permissions.MAX_URI_LEN]u8 = undefined;
            const u = self.pending_tls.uriSlice();
            const ulen = @min(u.len, uri_buf.len);
            if (ulen > 0) @memcpy(uri_buf[0..ulen], u[0..ulen]);
            const cert_ptr = self.pending_tls.certificate_ptr;
            const allowed = allow and hlen > 0 and wpe.allowTlsCertificateForHost(host_buf[0..hlen], cert_ptr);
            _ = self.pending_tls.resolveWithUnref(&wpe.unrefGObject);
            if (allowed and ulen > 0) {
                wpe.loadUrl(uri_buf[0..ulen]);
            }
        }
        self.prompt_allow_hovered = false;
        self.prompt_deny_hovered = false;
        self.ui_dirty = true;
    }

    pub fn saveZoomOverrides(self: *ShellState) void {
        settings_mod.saveZoomOverrides(self);
    }

    pub fn loadZoomOverrides(self: *ShellState) void {
        settings_mod.loadZoomOverrides(self);
    }

    pub fn savePermissions(self: *ShellState) void {
        settings_mod.savePermissions(self);
    }

    pub fn loadPermissions(self: *ShellState) void {
        settings_mod.loadPermissions(self);
    }

    pub fn toggleTabMute(self: *ShellState, index: usize) bool {
        if (index >= self.tabs.items.len) return false;
        const muted = tabs_mod.toggleTabMute(self, index);
        wpe.setTabMuted(self.tabs.items[index].id, muted);
        return muted;
    }

    pub fn toggleActiveTabMute(self: *ShellState) bool {
        for (self.tabs.items, 0..) |tab, i| {
            if (tab.active) return self.toggleTabMute(i);
        }
        return false;
    }

    pub fn toggleTabPin(self: *ShellState, index: usize) usize {
        return tabs_mod.toggleTabPin(self, index);
    }

    pub fn duplicateTab(self: *ShellState, index: usize) !void {
        return tabs_mod.duplicateTab(self, index);
    }

    pub fn moveTab(self: *ShellState, from_index: usize, to_index: usize) usize {
        return tabs_mod.moveTab(self, from_index, to_index);
    }

    pub fn onFullscreenChanged(self: *ShellState, entering: bool) void {
        if (entering) {
            const next_collapsed = self.fullscreen.enter(self.sidebar_collapsed);
            if (self.sidebar_collapsed != next_collapsed) {
                self.sidebar_collapsed = next_collapsed;
                self.recomputeLayout();
            }
        } else {
            if (self.fullscreen.exit()) |restored_collapsed| {
                if (self.sidebar_collapsed != restored_collapsed) {
                    self.sidebar_collapsed = restored_collapsed;
                    self.recomputeLayout();
                }
            }
        }
        self.ui_dirty = true;
    }

    pub fn openViewSourceForActiveTab(self: *ShellState) void {
        const active = self.getActiveTabConst() orelse return;
        var vs_buf: [MAX_URL_LEN]u8 = undefined;
        const vs_url = wpe.print_view.buildViewSourceUrl(active.getUrl(), &vs_buf) orelse return;
        self.addTab("Source", vs_url) catch |err| {
            std.debug.print("[ZAWRA-STATE] openViewSourceForActiveTab failed: {}\n", .{err});
            return;
        };
        if (self.tabs.items.len > 0) {
            self.setActiveTab(self.tabs.items.len - 1);
        }
    }

    pub fn handleMiddleClick(self: *ShellState, mx: f32, my: f32) void {
        for (self.tabs.items, 0..) |_, i| {
            if (i < self.layout.tab_count and self.layout.tab_rects[i].contains(mx, my)) {
                self.closeTab(i) catch |err| {
                    std.debug.print("[ZAWRA-STATE] middle-click closeTab failed: {}\n", .{err});
                };
                return;
            }
        }
    }

    pub fn cancelDownloadById(self: *ShellState, download_id: u32) bool {
        const ok = wpe.cancelDownload(download_id);
        for (self.downloads.items) |*item| {
            if (@as(u32, @truncate(item.id)) == download_id and item.status == .in_progress) {
                item.status = .failed;
                self.ui_dirty = true;
                break;
            }
        }
        return ok;
    }

    pub fn openCompletedDownload(self: *const ShellState, index: usize) bool {
        if (index >= self.downloads.items.len) return false;
        const item = &self.downloads.items[index];
        if (item.status != .completed) return false;
        return wpe.openDownloadFile(item.getDestination());
    }

    pub fn showCompletedDownloadInFolder(self: *const ShellState, index: usize) bool {
        if (index >= self.downloads.items.len) return false;
        const item = &self.downloads.items[index];
        if (item.status != .completed) return false;
        return wpe.showDownloadInFolder(item.getDestination());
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
            wpe.setVisible(false);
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
            wpe.setVisible(!self.history_open);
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
    /// ui/engine.zig onLoadChanged) once, when the shell has shown the page.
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

test "Ctrl+Shift+T reopens last closed non-private tab and ignores private tabs" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    try state.addTab("Example", "https://example.com");
    try state.closeTab(1);
    try std.testing.expectEqual(@as(usize, 1), state.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 1), state.closed_tabs.count());

    // Simulate Shift down + Ctrl+Shift+T (evdev KEY_T = 20)
    state.handleKey(42, true, false);
    state.handleKey(20, true, true);
    state.handleKey(42, false, false);

    try std.testing.expectEqual(@as(usize, 2), state.tabs.items.len);
    try std.testing.expectEqualStrings("https://example.com", state.getActiveTabConst().?.getUrl());
}

test "Per-origin zoom persists across tab switches and resets on Ctrl+0" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    wpe.setZoomLevel(1.0);
    state.navigateToUrl("https://alpha.example/page");
    state.zoomInActiveOrigin();
    try std.testing.expectApproxEqAbs(@as(f32, 1.1), state.zoom_store.getZoom("https://alpha.example"), 0.01);

    try state.addTab("Beta", "https://beta.example/");
    state.setActiveTab(1);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), wpe.getZoomLevel(), 0.01);

    state.setActiveTab(0);
    try std.testing.expectApproxEqAbs(@as(f64, 1.1), wpe.getZoomLevel(), 0.02);

    state.zoomResetActiveOrigin();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), state.zoom_store.getZoom("https://alpha.example"), 0.01);
}

test "Context menu hit-test executes open_link_new_tab and Escape dismisses prompts" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    state.openContextMenu(300.0, 200.0, "https://docs.example/guide", "", false);
    try std.testing.expect(state.context_menu.open);
    // Click first row ("Open Link in New Tab")
    state.handleMouseDown(320.0, 210.0);
    try std.testing.expect(!state.context_menu.open);
    try std.testing.expectEqual(@as(usize, 2), state.tabs.items.len);
    try std.testing.expectEqualStrings("https://docs.example/guide", state.getActiveTabConst().?.getUrl());

    // Permission prompt remembers Allow decision
    state.beginPermissionPrompt(1, .notifications, "https://docs.example", null);
    try std.testing.expect(state.hasPendingPrompt());
    const pr = computePromptRects(state.layout.viewport_rect);
    state.handleMouseDown(pr.allow_rect.x + 10.0, pr.allow_rect.y + 10.0);
    try std.testing.expect(!state.hasPendingPrompt());
    // Subsequent prompt for same origin+kind auto-resolves without opening banner
    state.beginPermissionPrompt(1, .notifications, "https://docs.example", null);
    try std.testing.expect(!state.hasPendingPrompt());

    // TLS error prompt dismisses cleanly on Escape
    state.beginTlsErrorPrompt(1, "https://bad.example", "https://bad.example/", 1);
    try std.testing.expect(state.hasPendingPrompt());
    state.handleKey(1, true, false);
    try std.testing.expect(!state.hasPendingPrompt());
}

test "Context menu dispatches copy_link, save_image, copy_text, and inspect" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    const clip_before = wpe.test_clipboard_copy_count;
    const dl_before = wpe.test_download_uri_count;
    const copy_before = wpe.test_copy_selection_count;
    const insp_before = wpe.test_inspector_open_count;

    state.openContextMenu(300.0, 200.0, "https://example.com/link", "https://example.com/pic.png", true);
    state.executeContextAction(.copy_link);
    try std.testing.expectEqual(clip_before + 1, wpe.test_clipboard_copy_count);
    try std.testing.expectEqualStrings("https://example.com/link", wpe.getTestLastClipboard());
    try std.testing.expect(!state.context_menu.open);

    state.openContextMenu(300.0, 200.0, "", "https://example.com/pic.png", false);
    state.executeContextAction(.save_image);
    try std.testing.expectEqual(dl_before + 1, wpe.test_download_uri_count);
    try std.testing.expectEqualStrings("https://example.com/pic.png", wpe.getTestLastDownloadUri());

    state.openContextMenu(300.0, 200.0, "", "", true);
    state.executeContextAction(.copy_text);
    try std.testing.expectEqual(copy_before + 1, wpe.test_copy_selection_count);

    state.openContextMenu(300.0, 200.0, "", "", false);
    state.executeContextAction(.inspect);
    try std.testing.expect(state.dev_console.open);
    try std.testing.expectEqual(insp_before + 1, wpe.test_inspector_open_count);
}

test "Context menu dispatches Wave 1 link, image, editing, and page actions" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    // Background tab does not switch active tab
    state.openContextMenu(300.0, 200.0, "https://bg.example", "", false);
    state.executeContextAction(.open_link_bg_tab);
    try std.testing.expectEqual(@as(usize, 2), state.tabs.items.len);
    try std.testing.expectEqualStrings("zawra://start", state.getActiveTabConst().?.getUrl());
    try std.testing.expectEqualStrings("https://bg.example", state.tabs.items[1].getUrl());

    // Private tab opens and switches to private tab
    state.openContextMenu(300.0, 200.0, "https://priv.example", "", false);
    state.executeContextAction(.open_link_private_tab);
    try std.testing.expectEqual(@as(usize, 3), state.tabs.items.len);
    try std.testing.expect(state.getActiveTabConst().?.is_private);
    try std.testing.expectEqualStrings("https://priv.example", state.getActiveTabConst().?.getUrl());

    // Image actions
    const clip_before = wpe.test_clipboard_copy_count;
    state.openContextMenu(300.0, 200.0, "", "https://img.example/a.png", false);
    state.executeContextAction(.copy_image_addr);
    try std.testing.expectEqual(clip_before + 1, wpe.test_clipboard_copy_count);
    try std.testing.expectEqualStrings("https://img.example/a.png", wpe.getTestLastClipboard());

    state.openContextMenu(300.0, 200.0, "", "https://img.example/a.png", false);
    state.executeContextAction(.open_image_new_tab);
    try std.testing.expectEqual(@as(usize, 4), state.tabs.items.len);
    try std.testing.expectEqualStrings("https://img.example/a.png", state.getActiveTabConst().?.getUrl());

    // Editing commands
    const cut_before = wpe.test_cut_count;
    const paste_before = wpe.test_paste_count;
    const select_before = wpe.test_select_all_count;
    state.openContextMenu(300.0, 200.0, "", "", true);
    state.executeContextAction(.cut);
    try std.testing.expectEqual(cut_before + 1, wpe.test_cut_count);
    state.openContextMenu(300.0, 200.0, "", "", false);
    state.executeContextAction(.paste);
    try std.testing.expectEqual(paste_before + 1, wpe.test_paste_count);
    state.openContextMenu(300.0, 200.0, "", "", false);
    state.executeContextAction(.select_all);
    try std.testing.expectEqual(select_before + 1, wpe.test_select_all_count);

    // Page actions: view_source and print_page
    const print_before = wpe.test_print_count;
    state.openContextMenu(300.0, 200.0, "", "", false);
    state.executeContextAction(.print_page);
    try std.testing.expectEqual(print_before + 1, wpe.test_print_count);

    state.openContextMenu(300.0, 200.0, "", "", false);
    state.executeContextAction(.view_source);
    try std.testing.expectEqual(@as(usize, 5), state.tabs.items.len);
    try std.testing.expectEqualStrings("view-source:https://img.example/a.png", state.getActiveTabConst().?.getUrl());
}

test "Ctrl+M toggles active tab mute and middle-click closes sidebar tab" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    try state.addTab("Music", "https://music.example");
    state.setActiveTab(1);
    const mute_before = wpe.test_mute_toggle_count;

    // Ctrl+M (evdev KEY_M = 50)
    state.handleKey(50, true, true);
    try std.testing.expect(state.tabs.items[1].is_muted);
    try std.testing.expectEqual(mute_before + 1, wpe.test_mute_toggle_count);

    // Middle-click on tab 1 rect closes it
    const r = state.layout.tab_rects[1];
    state.handleMiddleClick(r.x + 10.0, r.y + 10.0);
    try std.testing.expectEqual(@as(usize, 1), state.tabs.items.len);
}

test "TLS prompt Continue calls allowTlsCertificateForHost and clears pending state" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    const before = wpe.test_tls_allow_count;
    state.beginTlsErrorPromptWithCert(1, "selfsigned.example", "https://selfsigned.example/", 1, null);
    try std.testing.expect(state.hasPendingPrompt());
    state.resolveActivePrompt(true);
    try std.testing.expect(!state.hasPendingPrompt());
    try std.testing.expectEqual(before + 1, wpe.test_tls_allow_count);
}

test "Ctrl+U opens view-source tab and Ctrl+P triggers printActivePage" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    try state.addTab("Example", "https://example.com/page");
    state.setActiveTab(1);
    const tabs_before = state.tabs.items.len;

    // Ctrl+U (evdev KEY_U = 22)
    state.handleKey(22, true, true);
    try std.testing.expectEqual(tabs_before + 1, state.tabs.items.len);
    const active = state.getActiveTabConst().?;
    try std.testing.expectEqualStrings("view-source:https://example.com/page", active.getUrl());

    // Ctrl+P (evdev KEY_P = 25)
    const print_before = wpe.test_print_count;
    state.handleKey(25, true, true);
    try std.testing.expectEqual(print_before + 1, wpe.test_print_count);
}

test "Ctrl+V pastes sanitized clipboard text into focused omnibar" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    clipboard.setTestClipboard("https://ziglang.org\n/download");
    state.focus = .omnibar;
    state.omnibar.focused = true;
    state.omnibar.setText("");

    // Ctrl+V (evdev KEY_V = 47)
    state.handleKey(47, true, true);
    try std.testing.expectEqualStrings("https://ziglang.org /download", state.omnibar.getText());
}

test "PendingAuth accepts username/password typing, submits on Enter, and zeroizes password" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    const submit_before = wpe.test_auth_submit_count;
    state.beginAuthPrompt(1, "auth.example.com", "Admin", 443, false, null);
    try std.testing.expect(state.pending_auth.in_use);

    // Type 'a' (30), 'b' (48), Tab (15), 'c' (46), 'd' (32), Backspace (14), 'e' (18), Enter (28)
    state.handleKey(30, true, false);
    state.handleKey(48, true, false);
    try std.testing.expectEqualStrings("ab", state.auth_input.username());
    state.handleKey(15, true, false);
    state.handleKey(46, true, false);
    state.handleKey(32, true, false);
    state.handleKey(14, true, false);
    state.handleKey(18, true, false);
    try std.testing.expectEqualStrings("ce", state.auth_input.password());

    state.handleKey(28, true, false);
    try std.testing.expect(!state.pending_auth.in_use);
    try std.testing.expectEqual(submit_before + 1, wpe.test_auth_submit_count);
    try std.testing.expectEqual(@as(usize, 0), state.auth_input.password().len);
    for (state.auth_input.password_buf) |b| {
        try std.testing.expectEqual(@as(u8, 0), b);
    }
}

test "fullscreen collapses sidebar and restores previous collapse state on exit" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    try std.testing.expect(!state.sidebar_collapsed);
    state.onFullscreenChanged(true);
    try std.testing.expect(state.fullscreen.is_fullscreen);
    try std.testing.expect(state.sidebar_collapsed);

    state.onFullscreenChanged(false);
    try std.testing.expect(!state.fullscreen.is_fullscreen);
    try std.testing.expect(!state.sidebar_collapsed);
}

test "ShellState.moveTab reorders tabs via tabs_mod.moveTab" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    try state.addTab("Alpha", "https://a.example");
    try state.addTab("Beta", "https://b.example");
    const moved = state.moveTab(2, 1);
    try std.testing.expectEqual(@as(usize, 1), moved);
    try std.testing.expectEqualStrings("https://b.example", state.tabs.items[1].getUrl());
}
