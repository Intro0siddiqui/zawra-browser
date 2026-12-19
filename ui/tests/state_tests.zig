const std = @import("std");
const state_mod = @import("../state.zig");
const wpe = state_mod.wpe;
const storage_ffi = state_mod.storage_ffi;
const input_mod = state_mod.input_mod;
const ShellState = state_mod.ShellState;
const TabItem = state_mod.TabItem;
const FocusTarget = state_mod.FocusTarget;
const SearchEngine = state_mod.SearchEngine;
const DownloadStatus = state_mod.DownloadStatus;
const AutocompleteSource = state_mod.AutocompleteSource;
const OmnibarInput = state_mod.OmnibarInput;
const MAX_URL_LEN = state_mod.MAX_URL_LEN;
const isInternalPage = state_mod.isInternalPage;
const isBookmarksPage = state_mod.isBookmarksPage;
const isDownloadsPage = state_mod.isDownloadsPage;
const isSettingsPage = state_mod.isSettingsPage;
const clearHistoryStorage = state_mod.clearHistoryStorage;
const resetMockTier1Storage = state_mod.resetMockTier1Storage;
const stripUrlUserinfo = state_mod.stripUrlUserinfo;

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
    state.handleKey(19, true, true); // evdev KEY_R with ctrl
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
    wpe.sieve_ffi.mock_sieve_blocked_count = 42;
    wpe.sieve_ffi.mock_sieve_total_requests = 310;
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

test "Ctrl+Shift+KP+ (evdev 78) zooms in instead of opening private tab" {
    const allocator = std.testing.allocator;
    var state = try ShellState.init(allocator, 1280, 800);
    defer state.deinit();

    const initial_tabs = state.tabs.items.len;
    state.handleKey(42, true, false); // Left Shift down
    state.handleKey(78, true, true); // Ctrl+Shift+KEY_KPPLUS (78 == ASCII 'N')
    state.handleKey(42, false, false); // Left Shift up
    try std.testing.expectEqual(initial_tabs, state.tabs.items.len);
}
