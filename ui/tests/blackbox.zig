//! Independent black-box, specification-driven test suite for Zawra UI state and WPE portal helpers.
//!
//! Derived strictly from behavioral invariants and public API contracts of `ui/state.zig` and `ui/webview.zig`.

const std = @import("std");
const testing = std.testing;
const state_mod = @import("state");
const wpe = state_mod.wpe;

const ShellState = state_mod.ShellState;
const SearchEngine = state_mod.SearchEngine;
const Rect = state_mod.Rect;

// Linux evdev keycodes (input-event-codes.h)
const KEY_1: u32 = 2;
const KEY_2: u32 = 3;
const KEY_3: u32 = 4;
const KEY_4: u32 = 5;
const KEY_5: u32 = 6;
const KEY_6: u32 = 7;
const KEY_7: u32 = 8;
const KEY_8: u32 = 9;
const KEY_9: u32 = 10;
const KEY_T: u32 = 20;
const KEY_L: u32 = 38;
const KEY_LEFTSHIFT: u32 = 42;
const KEY_N: u32 = 49;

const Point = struct {
    x: f32,
    y: f32,
};

fn rectCenter(r: Rect) Point {
    return .{
        .x = r.x + r.w * 0.5,
        .y = r.y + r.h * 0.5,
    };
}

fn clickRect(s: *ShellState, r: Rect) void {
    const c = rectCenter(r);
    s.handleMouseMove(c.x, c.y);
    s.handleMouseDown(c.x, c.y);
    s.handleMouseUp(c.x, c.y);
}

fn initCleanState() !ShellState {
    state_mod.resetMockTier1Storage();
    wpe.resetMockSieveState();
    return try ShellState.init(testing.allocator, 1280, 800);
}

fn pressCtrlKey(s: *ShellState, key: u32) void {
    s.handleKey(key, true, true);
    s.handleKey(key, false, true);
}

fn pressCtrlShiftKey(s: *ShellState, key: u32) void {
    s.handleKey(KEY_LEFTSHIFT, true, false);
    s.handleKey(key, true, true);
    s.handleKey(key, false, true);
    s.handleKey(KEY_LEFTSHIFT, false, false);
}

fn findActiveTabIndex(s: *const ShellState) ?usize {
    for (s.tabs.items, 0..) |tab, i| {
        if (tab.active) return i;
    }
    return null;
}

fn countActiveTabs(s: *const ShellState) usize {
    var count: usize = 0;
    for (s.tabs.items) |tab| {
        if (tab.active) count += 1;
    }
    return count;
}

fn hasTabWithUrl(s: *const ShellState, url: []const u8) bool {
    for (s.tabs.items) |*tab| {
        if (std.mem.eql(u8, tab.getUrl(), url)) return true;
    }
    return false;
}

// ============================================================================
// 1. Collapsed Sidebar Focus & Input Invariants
// ============================================================================

test "blackbox: collapsing sidebar clears omnibar focus, autocomplete, and find bar" {
    var s = try initCleanState();
    defer s.deinit();

    try testing.expect(!s.sidebar_collapsed);

    // Scenario A: omnibar focused with active autocomplete suggestions
    s.focus = .omnibar;
    s.omnibar.focused = true;
    s.omnibar.setText("https://example.com");
    s.autocomplete_items[0].setTitle("Example");
    s.autocomplete_items[0].setUrl("https://example.com");
    s.autocomplete_count = 1;
    s.autocomplete_selected = 0;
    s.autocomplete_hovered = 0;

    s.toggleSidebar();

    try testing.expect(s.sidebar_collapsed);
    try testing.expect(s.focus != .omnibar);
    try testing.expect(!s.omnibar.focused);
    try testing.expectEqual(@as(usize, 0), s.autocomplete_count);
    try testing.expectEqual(@as(?usize, null), s.autocomplete_selected);

    // Scenario B: find bar open when collapsing sidebar
    s.toggleSidebar(); // expand back
    try testing.expect(!s.sidebar_collapsed);

    s.openFindBar();
    try testing.expect(s.find_open);

    s.toggleSidebar(); // collapse again

    try testing.expect(s.sidebar_collapsed);
    try testing.expect(!s.find_open);
    try testing.expect(s.focus != .find_bar);
    try testing.expect(s.focus != .omnibar);
    try testing.expect(!s.omnibar.focused);
}

test "blackbox: Ctrl+T and Ctrl+Shift+N while collapsed stay collapsed and focus search_hud" {
    var s = try initCleanState();
    defer s.deinit();

    s.toggleSidebar();
    try testing.expect(s.sidebar_collapsed);

    const tabs_before = s.tabs.items.len;

    // Ctrl+T opens a normal tab, stays collapsed, focuses search_hud
    pressCtrlKey(&s, KEY_T);
    try testing.expect(s.sidebar_collapsed);
    try testing.expectEqual(tabs_before + 1, s.tabs.items.len);
    try testing.expectEqual(state_mod.FocusTarget.search_hud, s.focus);
    try testing.expect(!s.omnibar.focused);
    const normal_tab = s.getActiveTabConst() orelse return error.TestUnexpectedResult;
    try testing.expect(!normal_tab.is_private);

    // Ctrl+Shift+N opens a private tab, stays collapsed, focuses search_hud
    pressCtrlShiftKey(&s, KEY_N);
    try testing.expect(s.sidebar_collapsed);
    try testing.expectEqual(tabs_before + 2, s.tabs.items.len);
    try testing.expectEqual(state_mod.FocusTarget.search_hud, s.focus);
    try testing.expect(!s.omnibar.focused);
    const private_tab = s.getActiveTabConst() orelse return error.TestUnexpectedResult;
    try testing.expect(private_tab.is_private);
}

test "blackbox: Ctrl+L while collapsed auto-expands sidebar and focuses omnibar" {
    var s = try initCleanState();
    defer s.deinit();

    s.toggleSidebar();
    try testing.expect(s.sidebar_collapsed);

    pressCtrlKey(&s, KEY_L);

    try testing.expect(!s.sidebar_collapsed);
    try testing.expectEqual(state_mod.FocusTarget.omnibar, s.focus);
    try testing.expect(s.omnibar.focused);
}

test "blackbox: hovering expanded-only control coordinates while collapsed sets no hidden hover flags" {
    var s = try initCleanState();
    defer s.deinit();

    s.recomputeLayout();

    // Capture coordinates of expanded-only sidebar controls before collapsing
    const expanded_only_rects = [_]Rect{
        s.layout.nav_back_rect,
        s.layout.nav_fwd_rect,
        s.layout.nav_reload_rect,
        s.layout.tab_new_btn_rect,
        s.layout.omnibar_star_rect,
    };

    s.toggleSidebar();
    try testing.expect(s.sidebar_collapsed);

    for (expanded_only_rects) |rect| {
        const c = rectCenter(rect);
        s.handleMouseMove(c.x, c.y);

        try testing.expect(!s.nav_back_hovered);
        try testing.expect(!s.nav_fwd_hovered);
        try testing.expect(!s.nav_reload_hovered);
        try testing.expect(!s.tab_new_btn_hovered);
        try testing.expect(!s.omnibar_star_hovered);
    }
}

test "blackbox: collapsed tab-rail click switches tabs and Start Page controls remain clickable" {
    var s = try initCleanState();
    defer s.deinit();

    // Tab 0 is zawra://start; add a second web tab and activate it
    try s.addTab("Example", "https://example.org");
    s.setActiveTab(1);
    try testing.expect(s.tabs.items.len >= 2);
    try testing.expectEqual(@as(?usize, 1), findActiveTabIndex(&s));

    s.toggleSidebar();
    try testing.expect(s.sidebar_collapsed);
    try testing.expect(s.layout.tab_count >= 2);
    try testing.expect(s.layout.tab_rects[0].w > 0 and s.layout.tab_rects[0].h > 0);

    // Clicking collapsed tab-rail icon 0 must switch back to tab 0 (Start Page)
    clickRect(&s, s.layout.tab_rects[0]);
    try testing.expectEqual(@as(?usize, 0), findActiveTabIndex(&s));
    try testing.expect(s.sidebar_collapsed);

    const active_start = s.getActiveTabConst() orelse return error.TestUnexpectedResult;
    try testing.expect(state_mod.isStartPage(active_start.getUrl()));

    // Start Page search bar must still be clickable while collapsed
    try testing.expect(s.layout.start_search_rect.w > 0 and s.layout.start_search_rect.h > 0);
    clickRect(&s, s.layout.start_search_rect);
    try testing.expectEqual(state_mod.FocusTarget.search_hud, s.focus);
    try testing.expect(s.sidebar_collapsed);

    // Start Page shortcut card must still navigate while collapsed
    try testing.expect(s.layout.shortcut_rects[0].w > 0 and s.layout.shortcut_rects[0].h > 0);
    clickRect(&s, s.layout.shortcut_rects[0]);
    try testing.expect(s.sidebar_collapsed);
    const after_shortcut = s.getActiveTabConst() orelse return error.TestUnexpectedResult;
    try testing.expect(!state_mod.isStartPage(after_shortcut.getUrl()));
}

// ============================================================================
// 2. Private Tab & Session Restore Invariants
// ============================================================================

test "blackbox: session restore recovers normal tabs and never persists private or start tabs" {
    {
        var s = try initCleanState();
        defer s.deinit();

        // Tab 0 is zawra://start; add normal web tabs + another start tab + a private tab
        try s.addTab("Alpha", "https://alpha.example.com");
        try s.addTab("Beta", "https://beta.example.org/docs");
        try s.addNewTab(); // additional zawra://start tab

        pressCtrlShiftKey(&s, KEY_N);
        const priv = s.getActiveTabConst() orelse return error.TestUnexpectedResult;
        try testing.expect(priv.is_private);
        s.navigateToUrl("https://secret.private.invalid/vault");

        s.saveSession();
    }

    // Fresh ShellState against the same mock storage
    var restored = try ShellState.init(testing.allocator, 1280, 800);
    defer restored.deinit();

    if (restored.tabs.items.len == 1 and state_mod.isStartPage(restored.tabs.items[0].getUrl())) {
        restored.restoreSession();
    }

    try testing.expect(hasTabWithUrl(&restored, "https://alpha.example.com"));
    try testing.expect(hasTabWithUrl(&restored, "https://beta.example.org/docs"));
    try testing.expect(!hasTabWithUrl(&restored, "https://secret.private.invalid/vault"));
    try testing.expect(!hasTabWithUrl(&restored, "zawra://start"));
    try testing.expectEqual(@as(usize, 2), restored.tabs.items.len);

    for (restored.tabs.items) |tab| {
        try testing.expect(!tab.is_private);
    }
}

test "blackbox: closing all non-private tabs and saving does not resurrect stale tabs" {
    {
        var s = try initCleanState();
        defer s.deinit();

        // First persist a normal tab into session storage
        try s.addTab("Stale", "https://stale.example.com");
        s.saveSession();

        // Open a private tab, then close all non-private tabs
        pressCtrlShiftKey(&s, KEY_N);
        s.navigateToUrl("https://private-only.invalid/session");

        var i: usize = s.tabs.items.len;
        while (i > 0) {
            i -= 1;
            if (!s.tabs.items[i].is_private) {
                try s.closeTab(i);
            }
        }

        s.saveSession();
    }

    // Fresh ShellState must not resurrect the closed normal tab or the private tab
    var restored = try ShellState.init(testing.allocator, 1280, 800);
    defer restored.deinit();

    if (restored.tabs.items.len == 1 and state_mod.isStartPage(restored.tabs.items[0].getUrl())) {
        restored.restoreSession();
    }

    try testing.expect(!hasTabWithUrl(&restored, "https://stale.example.com"));
    try testing.expect(!hasTabWithUrl(&restored, "https://private-only.invalid/session"));
    for (restored.tabs.items) |tab| {
        try testing.expect(!tab.is_private);
    }
}

// ============================================================================
// 3. Persistent Settings Invariants
// ============================================================================

test "blackbox: dark mode, search engine, and Sieve toggle persist across ShellState.init" {
    var expected_dark: bool = false;
    var expected_sieve: bool = false;

    {
        var s = try initCleanState();
        defer s.deinit();

        const initial_dark = s.web_dark_mode;
        const initial_sieve = s.sieve_enabled;

        // Toggle dark mode
        s.toggleDarkMode();
        expected_dark = !initial_dark;
        try testing.expectEqual(expected_dark, s.web_dark_mode);

        // Change search engine
        s.setSearchEngine(.duckduckgo);
        try testing.expectEqual(SearchEngine.duckduckgo, s.search_engine);

        // Visit a web page first so last_web_domain is populated, then toggle Sieve via Settings
        s.navigateToUrl("https://example.com");
        s.navigateToUrl("zawra://settings");
        s.recomputeLayout();
        try testing.expect(s.layout.settings_sieve_toggle_rect.w > 0 and s.layout.settings_sieve_toggle_rect.h > 0);
        clickRect(&s, s.layout.settings_sieve_toggle_rect);
        expected_sieve = !initial_sieve;
        try testing.expectEqual(expected_sieve, s.sieve_enabled);
    }

    // Verify persistence in a fresh ShellState.init cycle
    {
        var s2 = try ShellState.init(testing.allocator, 1280, 800);
        defer s2.deinit();

        try testing.expectEqual(expected_dark, s2.web_dark_mode);
        try testing.expectEqual(SearchEngine.duckduckgo, s2.search_engine);
        try testing.expectEqual(expected_sieve, s2.sieve_enabled);

        // Update search engine to Brave and verify a second persistence cycle
        s2.setSearchEngine(.brave);
        try testing.expectEqual(SearchEngine.brave, s2.search_engine);
    }

    {
        var s3 = try ShellState.init(testing.allocator, 1280, 800);
        defer s3.deinit();

        try testing.expectEqual(expected_dark, s3.web_dark_mode);
        try testing.expectEqual(SearchEngine.brave, s3.search_engine);
        try testing.expectEqual(expected_sieve, s3.sieve_enabled);
    }
}

// ============================================================================
// 4. Tab Lifecycle Edge Cases
// ============================================================================

test "blackbox: closing active tab selects valid neighbor across last, middle, and first positions" {
    var s = try initCleanState();
    defer s.deinit();

    try s.addTab("One", "https://one.example.com");
    try s.addTab("Two", "https://two.example.com");
    try s.addTab("Three", "https://three.example.com");
    try testing.expectEqual(@as(usize, 4), s.tabs.items.len);

    // Activate and close last tab (index 3)
    s.setActiveTab(3);
    try testing.expectEqual(@as(?usize, 3), findActiveTabIndex(&s));
    try s.closeTab(3);
    try testing.expectEqual(@as(usize, 3), s.tabs.items.len);
    try testing.expectEqual(@as(usize, 1), countActiveTabs(&s));
    try testing.expect(findActiveTabIndex(&s).? < s.tabs.items.len);

    // Switch to middle tab (index 1) and close it
    s.switchToTab(1);
    try testing.expectEqual(@as(?usize, 1), findActiveTabIndex(&s));
    try s.closeTab(1);
    try testing.expectEqual(@as(usize, 2), s.tabs.items.len);
    try testing.expectEqual(@as(usize, 1), countActiveTabs(&s));
    try testing.expect(findActiveTabIndex(&s).? < s.tabs.items.len);

    // Switch to first tab (index 0) and close it
    s.switchToTab(0);
    try testing.expectEqual(@as(?usize, 0), findActiveTabIndex(&s));
    try s.closeTab(0);
    try testing.expectEqual(@as(usize, 1), s.tabs.items.len);
    try testing.expectEqual(@as(usize, 1), countActiveTabs(&s));
    try testing.expectEqual(@as(?usize, 0), findActiveTabIndex(&s));
}

test "blackbox: closing the very last tab leaves a valid fallback state without crashing" {
    var s = try initCleanState();
    defer s.deinit();

    try testing.expectEqual(@as(usize, 1), s.tabs.items.len);

    try s.closeTab(0);

    // Either a fallback tab is created (with exactly 1 active tab) or 0 tabs cleanly without panic
    if (s.tabs.items.len > 0) {
        try testing.expectEqual(@as(usize, 1), countActiveTabs(&s));
        try testing.expect(s.getActiveTabConst() != null);
    } else {
        try testing.expect(s.getActiveTabConst() == null);
    }

    // Subsequent layout and input calls must remain safe
    s.recomputeLayout();
    s.handleMouseMove(100.0, 100.0);

    // Out-of-bounds closeTab index must also be safely ignored
    const len_before = s.tabs.items.len;
    try s.closeTab(99);
    try testing.expectEqual(len_before, s.tabs.items.len);
}

test "blackbox: Ctrl+1..9 switches valid tabs and safely ignores out-of-range indices" {
    var s = try initCleanState();
    defer s.deinit();

    try s.addTab("Second", "https://second.example.com");
    s.setActiveTab(1);
    try testing.expectEqual(@as(usize, 2), s.tabs.items.len);
    try testing.expectEqual(@as(?usize, 1), findActiveTabIndex(&s));

    // Valid tab switches
    pressCtrlKey(&s, KEY_1);
    try testing.expectEqual(@as(?usize, 0), findActiveTabIndex(&s));
    try testing.expectEqual(@as(usize, 1), countActiveTabs(&s));

    pressCtrlKey(&s, KEY_2);
    try testing.expectEqual(@as(?usize, 1), findActiveTabIndex(&s));
    try testing.expectEqual(@as(usize, 1), countActiveTabs(&s));

    // Out-of-range Ctrl+3..Ctrl+9 must be safely ignored without crashing or corrupting active tab
    const out_of_range_keys = [_]u32{ KEY_3, KEY_4, KEY_5, KEY_6, KEY_7, KEY_8, KEY_9 };
    for (out_of_range_keys) |k| {
        pressCtrlKey(&s, k);
        try testing.expectEqual(@as(usize, 2), s.tabs.items.len);
        try testing.expectEqual(@as(usize, 1), countActiveTabs(&s));
        try testing.expectEqual(@as(?usize, 1), findActiveTabIndex(&s));
    }
}

// ============================================================================
// 5. URL / Search Normalization Invariants
// ============================================================================

test "blackbox: normaliseSearchOrUrl preserves full https, http, and zawra URLs" {
    var buf: [512]u8 = undefined;
    const engines = [_]SearchEngine{ .google, .duckduckgo, .brave };
    const full_urls = [_][]const u8{
        "https://example.com/path?q=1#section",
        "http://localhost:8080/health",
        "file:///tmp/index.html",
        "data:text/html,<h1>Hello</h1>",
        "data:text/plain;charset=utf-8,hello world",
        "about:blank",
        "blob:https://example.com/550e8400-e29b-41d4-a716-446655440000",
        "view-source:https://example.com",
        "zawra:start",
        "zawra://start",
        "zawra://settings",
        "zawra://history",
        "zawra://bookmarks",
        "zawra://downloads",
    };

    for (engines) |engine| {
        for (full_urls) |url| {
            const out = ShellState.normaliseSearchOrUrl(&buf, url, engine);
            try testing.expectEqualStrings(url, out);
        }
    }
}

test "blackbox: normaliseSearchOrUrl normalizes bare domains to https" {
    var buf: [512]u8 = undefined;

    try testing.expectEqualStrings(
        "https://example.com",
        ShellState.normaliseSearchOrUrl(&buf, "example.com", .google),
    );
    try testing.expectEqualStrings(
        "https://sub.domain.org/path",
        ShellState.normaliseSearchOrUrl(&buf, "sub.domain.org/path", .duckduckgo),
    );
    try testing.expectEqualStrings(
        "https://ziglang.org/documentation",
        ShellState.normaliseSearchOrUrl(&buf, "ziglang.org/documentation", .brave),
    );
}

test "blackbox: normaliseSearchOrUrl routes plain queries and source filenames to active search engine" {
    var buf: [512]u8 = undefined;

    const search_inputs = [_][]const u8{
        "hello world",
        "foo.zig",
        "main.rs",
        "notes.txt",
        "config.json",
    };

    for (search_inputs) |query| {
        const g_out = ShellState.normaliseSearchOrUrl(&buf, query, .google);
        try testing.expect(std.mem.indexOf(u8, g_out, "google.com") != null);
        try testing.expect(!std.mem.eql(u8, g_out, query));

        const d_out = ShellState.normaliseSearchOrUrl(&buf, query, .duckduckgo);
        try testing.expect(std.mem.indexOf(u8, d_out, "duckduckgo.com") != null);
        try testing.expect(!std.mem.eql(u8, d_out, query));

        const b_out = ShellState.normaliseSearchOrUrl(&buf, query, .brave);
        try testing.expect(std.mem.indexOf(u8, b_out, "brave.com") != null);
        try testing.expect(!std.mem.eql(u8, b_out, query));
    }
}

// ============================================================================
// 6. XDG Portal Helpers (ui/webview.zig)
// ============================================================================

test "blackbox: sanitizeDbusUniqueName converts D-Bus unique names and edge inputs" {
    var buf: [64]u8 = undefined;

    try testing.expectEqualStrings("1_42", wpe.sanitizeDbusUniqueName(":1.42", &buf));
    try testing.expectEqualStrings("1_23_456", wpe.sanitizeDbusUniqueName(":1.23.456", &buf));
    try testing.expectEqualStrings("1_2_3", wpe.sanitizeDbusUniqueName("1.2.3", &buf));
    try testing.expectEqualStrings("", wpe.sanitizeDbusUniqueName("", &buf));
    try testing.expectEqualStrings("", wpe.sanitizeDbusUniqueName(":", &buf));

    // Tight output buffer must never overflow
    var tiny: [4]u8 = undefined;
    const truncated = wpe.sanitizeDbusUniqueName(":1.23.456", &tiny);
    try testing.expect(truncated.len <= tiny.len);
}

test "blackbox: percentDecodeFileUri decodes valid file URIs with spaces and encoded symbols" {
    const decoded = try wpe.percentDecodeFileUri(
        testing.allocator,
        "file:///home/user/My%20Pictures/a%2Bb.png",
    );
    defer testing.allocator.free(decoded);

    try testing.expectEqualStrings("/home/user/My Pictures/a+b.png", decoded);
    try testing.expectEqual(@as(u8, 0), decoded[decoded.len]);

    const plain = try wpe.percentDecodeFileUri(testing.allocator, "file:///tmp/simple.txt");
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("/tmp/simple.txt", plain);

    const mixed_case = try wpe.percentDecodeFileUri(testing.allocator, "file:///tmp/a%2fb%3Ac%20d");
    defer testing.allocator.free(mixed_case);
    try testing.expectEqualStrings("/tmp/a/b:c d", mixed_case);
}

test "blackbox: percentDecodeFileUri handles malformed percent escapes and non-file URIs safely" {
    // Literal non-hex escape (%ZZ) must not crash or leak
    if (wpe.percentDecodeFileUri(testing.allocator, "file:///tmp/bad%ZZname.txt")) |res| {
        defer testing.allocator.free(res);
        try testing.expectEqualStrings("/tmp/bad%ZZname.txt", res);
    } else |_| {}

    // Truncated percent escapes at end of string (%2, %) must not crash or leak
    if (wpe.percentDecodeFileUri(testing.allocator, "file:///tmp/trunc%2")) |res| {
        defer testing.allocator.free(res);
        try testing.expectEqualStrings("/tmp/trunc%2", res);
    } else |_| {}

    if (wpe.percentDecodeFileUri(testing.allocator, "file:///tmp/trailing%")) |res| {
        defer testing.allocator.free(res);
        try testing.expectEqualStrings("/tmp/trailing%", res);
    } else |_| {}

    // Non-file:// inputs must be handled safely without crashing or leaking
    const non_file_inputs = [_][]const u8{
        "https://example.com/a%20b",
        "",
        "file://",
        "/already/local/path",
    };
    for (non_file_inputs) |input| {
        if (wpe.percentDecodeFileUri(testing.allocator, input)) |res| {
            defer testing.allocator.free(res);
        } else |_| {}
    }
}
