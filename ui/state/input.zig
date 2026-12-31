const std = @import("std");
const wpe = @import("../engine.zig");
const types = @import("types.zig");
const clipboard = @import("clipboard.zig");

const MAX_URL_LEN: usize = types.MAX_URL_LEN;

pub const HoverBinding = struct {
    hover_field: []const u8,
    rect_field: []const u8,
    require_expanded: bool = false,
};

/// Updates boolean hover fields on `self` from corresponding rect fields on `self.layout`,
/// setting `self.ui_dirty = true` only when at least one hover state transitions.
pub fn syncHoverRects(self: anytype, mx: f32, my: f32, comptime bindings: anytype) void {
    var changed = false;
    inline for (bindings) |binding| {
        const require_expanded = if (@hasField(@TypeOf(binding), "require_expanded"))
            binding.require_expanded
        else
            false;
        const active = if (require_expanded) !self.sidebar_collapsed else true;
        const hovered = active and @field(self.layout, binding.rect_field).contains(mx, my);
        if (@field(self.*, binding.hover_field) != hovered) {
            @field(self.*, binding.hover_field) = hovered;
            changed = true;
        }
    }
    if (changed) {
        self.ui_dirty = true;
    }
}

fn appendTextToInput(input: anytype, text: []const u8) void {
    const avail = if (input.len < input.buffer.len) input.buffer.len - input.len else 0;
    const n = @min(text.len, avail);
    if (n == 0) return;
    @memcpy(input.buffer[input.len .. input.len + n], text[0..n]);
    input.len += n;
    if (@hasField(@TypeOf(input.*), "cursor_pos")) {
        input.cursor_pos = input.len;
    }
}

fn updateHover(slot: *bool, next: bool, changed: *bool) void {
    if (slot.* != next) {
        slot.* = next;
        changed.* = true;
    }
}

fn isPage(url: []const u8, target: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, url, " \t\r\n"), target);
}

fn isStartPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    return std.mem.eql(u8, trimmed, "zawra://start") or
        std.mem.eql(u8, trimmed, "about:blank") or
        trimmed.len == 0;
}

pub fn evdevToAscii(code: u32, shift: bool) ?u8 {
    if (!shift) {
        return switch (code) {
            16 => 'q',
            17 => 'w',
            18 => 'e',
            19 => 'r',
            20 => 't',
            21 => 'y',
            22 => 'u',
            23 => 'i',
            24 => 'o',
            25 => 'p',
            26 => '[',
            27 => ']',
            30 => 'a',
            31 => 's',
            32 => 'd',
            33 => 'f',
            34 => 'g',
            35 => 'h',
            36 => 'j',
            37 => 'k',
            38 => 'l',
            39 => ';',
            40 => '\'',
            41 => '`',
            43 => '\\',
            44 => 'z',
            45 => 'x',
            46 => 'c',
            47 => 'v',
            48 => 'b',
            49 => 'n',
            50 => 'm',
            2 => '1',
            3 => '2',
            4 => '3',
            5 => '4',
            6 => '5',
            7 => '6',
            8 => '7',
            9 => '8',
            10 => '9',
            11 => '0',
            12 => '-',
            13 => '=',
            51 => ',',
            52 => '.',
            53 => '/',
            57 => ' ',
            else => null,
        };
    } else {
        return switch (code) {
            16 => 'Q',
            17 => 'W',
            18 => 'E',
            19 => 'R',
            20 => 'T',
            21 => 'Y',
            22 => 'U',
            23 => 'I',
            24 => 'O',
            25 => 'P',
            26 => '{',
            27 => '}',
            30 => 'A',
            31 => 'S',
            32 => 'D',
            33 => 'F',
            34 => 'G',
            35 => 'H',
            36 => 'J',
            37 => 'K',
            38 => 'L',
            39 => ':',
            40 => '"',
            41 => '~',
            43 => '|',
            44 => 'Z',
            45 => 'X',
            46 => 'C',
            47 => 'V',
            48 => 'B',
            49 => 'N',
            50 => 'M',
            2 => '!',
            3 => '@',
            4 => '#',
            5 => '$',
            6 => '%',
            7 => '^',
            8 => '&',
            9 => '*',
            10 => '(',
            11 => ')',
            12 => '_',
            13 => '+',
            51 => '<',
            52 => '>',
            53 => '?',
            57 => ' ',
            else => null,
        };
    }
}

fn resolvePrintableByte(key: u32, shift: bool) ?u8 {
    if (evdevToAscii(key, shift)) |c| return c;
    if (key >= 32 and key <= 126) return @intCast(key);
    return null;
}

fn handleTextInputEdit(input: anytype, key: u32, shift: bool) bool {
    // Backspace (Linux keycode 14 or ASCII 8)
    if (key == 14 or key == 8) {
        if (input.len > 0) {
            input.len -= 1;
            while (input.len > 0 and (input.buffer[input.len] & 0xC0) == 0x80) {
                input.len -= 1;
            }
            input.cursor_pos = input.len;
            return true;
        }
        return false;
    }

    if (resolvePrintableByte(key, shift)) |c| {
        if (input.len < input.buffer.len) {
            input.buffer[input.len] = c;
            input.len += 1;
            input.cursor_pos = input.len;
            return true;
        }
    }
    return false;
}

pub fn handleKey(self: anytype, key: u32, is_down: bool, is_ctrl: bool) void {
    const StateT = @TypeOf(self.*);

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

    // Dev Console toggle: F12 (evdev KEY_F12 = 88) or Ctrl+Shift+I (evdev KEY_I = 23)
    if ((key == 88 and !is_ctrl and !self.alt_pressed and !self.shift_pressed) or
        (is_ctrl and self.shift_pressed and key == 23))
    {
        self.dev_console.toggle();
        self.ui_dirty = true;
        return;
    }

    // Escape dismisses open context menu, pending permission/auth/TLS prompt, or Dev Console
    if (key == 1 or key == 27) {
        if (self.context_menu.open) {
            self.dismissContextMenu();
            return;
        }
        if (self.hasPendingPrompt()) {
            self.resolveActivePrompt(false);
            return;
        }
        if (self.focus == .none and !self.find_open and self.dev_console.open) {
            self.dev_console.setOpen(false);
            self.ui_dirty = true;
            return;
        }
    }

    // Route keyboard input into HTTP auth credential prompt when active
    if (self.pending_auth.in_use) {
        // Tab (evdev KEY_TAB = 15) switches between username and password
        if (key == 15 or key == '\t') {
            self.auth_input.toggleField();
            self.ui_dirty = true;
            return;
        }
        // Enter (evdev KEY_ENTER = 28) submits credentials
        if (key == 28 or key == '\r' or key == '\n') {
            self.resolveActivePrompt(true);
            return;
        }
        // Backspace (evdev KEY_BACKSPACE = 14)
        if (key == 14 or key == 8 or key == 127) {
            self.auth_input.backspace();
            self.ui_dirty = true;
            return;
        }
        if (!is_ctrl) {
            if (evdevToAscii(key, self.shift_pressed)) |ch| {
                self.auth_input.appendChar(ch);
                self.ui_dirty = true;
            }
        }
        return;
    }

    // Reload shortcut: Ctrl+R (evdev KEY_R 19) or F5 (evdev 63)
    // Shift modifier triggers reloadBypassCache()
    if ((is_ctrl and key == 19) or key == 63) {
        self.is_loading = true;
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

    // Ctrl+H toggles history drawer (Linux evdev KEY_H = 35)
    if (is_ctrl and key == 35) {
        self.ui_dirty = true;
        self.toggleHistory();
        return;
    }

    // Ctrl+D toggles bookmark for the current page (Linux evdev KEY_D = 32)
    if (is_ctrl and key == 32) {
        self.toggleBookmark();
        return;
    }

    // Ctrl+M toggles mute on the active tab (Linux evdev KEY_M = 50)
    if (is_ctrl and key == 50) {
        _ = self.toggleActiveTabMute();
        return;
    }

    // Ctrl+U opens view-source:<url> in a new tab (Linux evdev KEY_U = 22)
    if (is_ctrl and key == 22) {
        self.openViewSourceForActiveTab();
        return;
    }

    // Ctrl+P prints active web page via window.print() (Linux evdev KEY_P = 25)
    if (is_ctrl and key == 25) {
        _ = wpe.printActivePage();
        return;
    }

    // Ctrl+V pastes sanitized clipboard text into focused shell text input (Linux evdev KEY_V = 47)
    if (is_ctrl and key == 47 and self.focus != .none) {
        var raw_buf: [2048]u8 = undefined;
        if (clipboard.readClipboardText(&raw_buf)) |raw| {
            var clean_buf: [2048]u8 = undefined;
            const clean = clipboard.sanitizeSingleLinePaste(raw, &clean_buf);
            if (clean.len > 0) {
                switch (self.focus) {
                    .omnibar => {
                        appendTextToInput(&self.omnibar, clean);
                        self.updateAutocomplete();
                    },
                    .search_hud => {
                        appendTextToInput(&self.search_hud_input, clean);
                    },
                    .find_bar => {
                        const avail = if (self.find_len < self.find_buf.len) self.find_buf.len - self.find_len else 0;
                        const n = @min(clean.len, avail);
                        if (n > 0) {
                            @memcpy(self.find_buf[self.find_len .. self.find_len + n], clean[0..n]);
                            self.find_len += n;
                        }
                        wpe.findText(self.getFindText());
                    },
                    .history_search => {
                        appendTextToInput(&self.history_search_input, clean);
                        self.recomputeLayout();
                    },
                    .bookmarks_search => {
                        appendTextToInput(&self.bookmarks_search_input, clean);
                        self.recomputeLayout();
                    },
                    .none => {},
                }
                self.ui_dirty = true;
            }
        }
        return;
    }

    // Ctrl+B toggles sidebar collapse (Linux evdev KEY_B = 48)
    if (is_ctrl and key == 48) {
        self.toggleSidebar();
        return;
    }

    // Ctrl+Shift+N opens new Private / Ephemeral tab and focuses omnibar (or search HUD if collapsed)
    // Match strictly on evdev KEY_N (49) so ASCII 'N' (78) does not hijack Ctrl+Shift+KP+ (KEY_KPPLUS=78).
    if (is_ctrl and self.shift_pressed and key == 49) {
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

    // Ctrl+F opens and focuses Find in Page bar (Linux evdev KEY_F = 33)
    if (is_ctrl and key == 33) {
        self.openFindBar();
        return;
    }

    // Ctrl+Shift+T reopens most recently closed tab (Linux evdev KEY_T = 20)
    if (is_ctrl and self.shift_pressed and key == 20) {
        self.reopenClosedTab() catch |err| {
            std.debug.print("[ZAWRA-STATE] Ctrl+Shift+T reopenClosedTab failed: {}\n", .{err});
        };
        return;
    }

    // Ctrl+T opens new tab (zawra://start) and focuses omnibar (or search HUD if collapsed)
    if (is_ctrl and key == 20) {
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

    // Ctrl+W closes active tab (Linux evdev KEY_W = 17)
    if (is_ctrl and key == 17) {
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
    if (is_ctrl and key == 15) {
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

    // Page zoom (persisted per origin): Ctrl++ / Ctrl+- / Ctrl+0
    if (is_ctrl and (key == 13 or key == 78)) {
        self.zoomInActiveOrigin();
        return;
    }
    if (is_ctrl and (key == 12 or key == 74)) {
        self.zoomOutActiveOrigin();
        return;
    }
    if (is_ctrl and (key == 11 or key == 82)) {
        self.zoomResetActiveOrigin();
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
        if (self.getActiveTabConst()) |tab| {
            const tab_url = tab.getUrl();
            if (isStartPage(tab_url)) {
                self.focus = .search_hud;
                self.ui_dirty = true;
            } else if (isPage(tab_url, "zawra://history")) {
                self.focus = .history_search;
                self.ui_dirty = true;
            } else if (isPage(tab_url, "zawra://bookmarks")) {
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
                var norm_buf: [MAX_URL_LEN]u8 = undefined;
                const url = StateT.normaliseSearchOrUrl(&norm_buf, raw_text, self.search_engine);
                self.search_hud_input.setText("");
                self.navigateToUrl(url);
            }
            self.ui_dirty = true;
            return;
        }
        // Escape to unfocus
        if (key == 1 or key == 27) {
            self.focus = .none;
            self.ui_dirty = true;
            return;
        }
        if (handleTextInputEdit(&self.search_hud_input, key, self.shift_pressed)) {
            self.ui_dirty = true;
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
                    var selected_buf: [MAX_URL_LEN]u8 = undefined;
                    const sel_url = self.autocomplete_items[sel].getUrl();
                    if (sel_url.len > selected_buf.len) std.debug.print("[ZAWRA-URL] autocomplete selected URL: input {d} bytes exceeds capacity {d} bytes; truncating\n", .{ sel_url.len, selected_buf.len });
                    const copy_len = @min(sel_url.len, selected_buf.len);
                    @memcpy(selected_buf[0..copy_len], sel_url[0..copy_len]);
                    self.clearAutocomplete();
                    self.navigateToUrl(selected_buf[0..copy_len]);
                    return;
                }
            }
            const raw_text = self.omnibar.getText();
            if (raw_text.len > 0) {
                var norm_buf: [MAX_URL_LEN]u8 = undefined;
                const url = StateT.normaliseSearchOrUrl(&norm_buf, raw_text, self.search_engine);
                self.clearAutocomplete();
                self.navigateToUrl(url);
            }
            self.focus = .none;
            self.omnibar.focused = false;
            self.clearAutocomplete();
            self.ui_dirty = true;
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
        if (handleTextInputEdit(&self.omnibar, key, self.shift_pressed)) {
            self.updateAutocomplete();
            self.ui_dirty = true;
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
                while (self.find_len > 0 and (self.find_buf[self.find_len] & 0xC0) == 0x80) {
                    self.find_len -= 1;
                }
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
        if (resolvePrintableByte(key, self.shift_pressed)) |c| {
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
                var norm_buf: [MAX_URL_LEN]u8 = undefined;
                const url = StateT.normaliseSearchOrUrl(&norm_buf, raw_text, self.search_engine);
                self.history_search_input.setText("");
                self.navigateToUrl(url);
            }
            self.ui_dirty = true;
            return;
        }
        // Escape
        if (key == 1 or key == 27) {
            self.focus = .none;
            self.ui_dirty = true;
            return;
        }
        if (handleTextInputEdit(&self.history_search_input, key, self.shift_pressed)) {
            self.ui_dirty = true;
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
        // Escape
        if (key == 1 or key == 27) {
            self.focus = .none;
            self.ui_dirty = true;
            return;
        }
        if (handleTextInputEdit(&self.bookmarks_search_input, key, self.shift_pressed)) {
            self.recomputeLayout();
            self.ui_dirty = true;
        }
    }
}

pub fn handleMouseMove(self: anytype, mx: f32, my: f32) void {
    self.mouse_x = mx;
    self.mouse_y = my;
    var hover_changed: bool = false;

    // Sync scalar hover booleans in a single comptime-generated pass
    syncHoverRects(self, mx, my, [_]HoverBinding{
        .{ .hover_field = "tab_new_btn_hovered", .rect_field = "tab_new_btn_rect", .require_expanded = true },
        .{ .hover_field = "nav_back_hovered", .rect_field = "nav_back_rect", .require_expanded = true },
        .{ .hover_field = "nav_fwd_hovered", .rect_field = "nav_fwd_rect", .require_expanded = true },
        .{ .hover_field = "nav_reload_hovered", .rect_field = "nav_reload_rect", .require_expanded = true },
        .{ .hover_field = "history_btn_hovered", .rect_field = "history_btn_rect", .require_expanded = true },
        .{ .hover_field = "collapse_btn_hovered", .rect_field = "collapse_btn_rect" },
        .{ .hover_field = "start_search_hovered", .rect_field = "start_search_rect" },
        .{ .hover_field = "omnibar_star_hovered", .rect_field = "omnibar_star_rect", .require_expanded = true },
        .{ .hover_field = "settings_btn_hovered", .rect_field = "settings_btn_rect", .require_expanded = true },
    });

    // Check window control dots hover
    const expanded = !self.sidebar_collapsed;
    updateHover(&self.control_dots[0].hovered, expanded and self.layout.dot_close_rect.contains(mx, my), &hover_changed);
    updateHover(&self.control_dots[1].hovered, expanded and self.layout.dot_minimize_rect.contains(mx, my), &hover_changed);
    updateHover(&self.control_dots[2].hovered, expanded and self.layout.dot_maximize_rect.contains(mx, my), &hover_changed);

    // Check search engine pills hover
    updateHover(&self.pills[0].hovered, self.layout.pill_google_rect.contains(mx, my), &hover_changed);
    updateHover(&self.pills[1].hovered, self.layout.pill_duck_rect.contains(mx, my), &hover_changed);

    // Check explore items hover
    for (&self.explore_items, 0..) |*item, i| {
        if (i < 4) {
            updateHover(&item.hovered, expanded and self.layout.explore_item_rects[i].contains(mx, my), &hover_changed);
        }
    }

    // Tab drag-to-reorder when dragging a sidebar tab card
    if (self.dragging_tab_idx) |from_idx| {
        for (self.tabs.items, 0..) |_, i| {
            if (i < self.layout.tab_count and i != from_idx and self.layout.tab_rects[i].contains(mx, my)) {
                self.dragging_tab_idx = self.moveTab(from_idx, i);
                hover_changed = true;
                break;
            }
        }
    }

    // Check tab cards and [x] close button hover
    for (self.tabs.items, 0..) |*tab, i| {
        if (i < self.layout.tab_count) {
            const close_hov = self.layout.tab_close_rects[i].contains(mx, my);
            updateHover(&tab.close_hovered, close_hov, &hover_changed);
            updateHover(&tab.hovered, self.layout.tab_rects[i].contains(mx, my) and !close_hov, &hover_changed);
        }
    }

    // Check history drawer hover
    if (self.history_open) {
        syncHoverRects(self, mx, my, [_]HoverBinding{
            .{ .hover_field = "history_close_hovered", .rect_field = "history_close_btn_rect" },
        });
        for (self.history_items.items, 0..) |*item, i| {
            if (i < self.layout.history_item_count) {
                updateHover(&item.hovered, self.layout.history_item_rects[i].contains(mx, my), &hover_changed);
            }
        }
    }

    // Start page shortcuts hover
    for (&self.shortcuts, 0..) |*item, i| {
        updateHover(&item.hovered, self.layout.shortcut_rects[i].contains(mx, my), &hover_changed);
    }

    // Check omnibar autocomplete hover
    var new_ac_hov: ?usize = null;
    if (expanded and self.omnibar.focused and self.autocomplete_count > 0) {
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

    // Check History / Bookmarks / Downloads / Settings internal page hover
    if (self.getActiveTabConst()) |tab| {
        const tab_url = tab.getUrl();
        if (isPage(tab_url, "zawra://history")) {
            syncHoverRects(self, mx, my, [_]HoverBinding{
                .{ .hover_field = "history_clear_hovered", .rect_field = "history_page_clear_btn_rect" },
            });
            for (self.history_items.items, 0..) |*item, i| {
                if (i < self.layout.history_page_item_count) {
                    updateHover(&item.hovered, self.layout.history_page_item_rects[i].contains(mx, my), &hover_changed);
                }
            }
        } else if (isPage(tab_url, "zawra://bookmarks")) {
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
        } else if (isPage(tab_url, "zawra://downloads")) {
            syncHoverRects(self, mx, my, [_]HoverBinding{
                .{ .hover_field = "downloads_clear_hovered", .rect_field = "downloads_page_clear_btn_rect" },
            });
            for (self.downloads.items, 0..) |*item, i| {
                if (i < self.layout.downloads_page_item_count) {
                    updateHover(&item.hovered, self.layout.downloads_page_item_rects[i].contains(mx, my), &hover_changed);
                }
            }
        } else if (isPage(tab_url, "zawra://settings")) {
            syncHoverRects(self, mx, my, [_]HoverBinding{
                .{ .hover_field = "settings_sieve_toggle_hovered", .rect_field = "settings_sieve_toggle_rect" },
                .{ .hover_field = "settings_dark_mode_hovered", .rect_field = "settings_dark_mode_toggle_rect" },
                .{ .hover_field = "settings_import_brave_hovered", .rect_field = "settings_import_brave_rect" },
                .{ .hover_field = "settings_import_firefox_hovered", .rect_field = "settings_import_firefox_rect" },
            });
            for (0..3) |i| {
                updateHover(&self.settings_engine_hovered[i], self.layout.settings_engine_rects[i].contains(mx, my), &hover_changed);
            }
        }
    }

    if (self.context_menu.open) {
        const items = self.context_menu.activeItems();
        var next_idx: ?usize = null;
        if (mx >= self.context_menu.x and mx < self.context_menu.x + 216.0 and my >= self.context_menu.y) {
            const rel_y = my - self.context_menu.y;
            const total_h = @as(f32, @floatFromInt(items.len)) * 28.0;
            if (rel_y < total_h) {
                const idx: usize = @intFromFloat(@floor(rel_y / 28.0));
                if (idx < items.len and items[idx].enabled) next_idx = idx;
            }
        }
        if (next_idx != self.context_menu_hovered_idx) {
            self.context_menu_hovered_idx = next_idx;
            hover_changed = true;
        }
    }
    if (self.hasPendingPrompt()) {
        const pr = @import("../state.zig").computePromptRects(self.layout.viewport_rect);
        const allow_h = pr.allow_rect.contains(mx, my);
        const deny_h = pr.deny_rect.contains(mx, my);
        if (allow_h != self.prompt_allow_hovered or deny_h != self.prompt_deny_hovered) {
            self.prompt_allow_hovered = allow_h;
            self.prompt_deny_hovered = deny_h;
            hover_changed = true;
        }
    }

    if (hover_changed) {
        self.ui_dirty = true;
    }
}

pub fn handleMouseDown(self: anytype, mx: f32, my: f32) void {
    const SearchEngineT = @TypeOf(self.search_engine);
    self.ui_dirty = true;

    // Context menu intercepts clicks when open (execute hit item or dismiss on outside click)
    if (self.context_menu.open) {
        const state_ns = @import("../state.zig");
        if (self.context_menu.hitTestItem(mx, my, state_ns.CONTEXT_MENU_WIDTH, state_ns.CONTEXT_MENU_ROW_HEIGHT)) |action| {
            self.executeContextAction(action);
        } else {
            self.dismissContextMenu();
        }
        return;
    }

    // Permission / HTTP Auth / TLS error prompt intercepts Allow/Deny clicks
    if (self.hasPendingPrompt()) {
        const pr = @import("../state.zig").computePromptRects(self.layout.viewport_rect);
        if (pr.allow_rect.contains(mx, my)) {
            self.resolveActivePrompt(true);
            return;
        }
        if (pr.deny_rect.contains(mx, my)) {
            self.resolveActivePrompt(false);
            return;
        }
        if (pr.card_rect.contains(mx, my)) {
            return;
        }
    }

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
            if (self.is_loading) {
                std.log.info("[ZAWRA-UI] stop button clicked at ({d:.1}, {d:.1})", .{ mx, my });
                self.is_loading = false;
                wpe.stopLoading();
            } else {
                std.log.info("[ZAWRA-UI] reload button clicked at ({d:.1}, {d:.1})", .{ mx, my });
                self.is_loading = true;
                wpe.reload();
            }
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

        // History & Settings button click in footer
        if (self.layout.history_btn_rect.contains(mx, my)) {
            self.toggleHistory();
            return;
        }
        if (self.layout.settings_btn_rect.contains(mx, my)) {
            self.history_open = false;
            self.openUrlInNewTab("zawra://settings", false) catch {
                self.navigateToUrl("zawra://settings");
            };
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
                    var selected_buf: [MAX_URL_LEN]u8 = undefined;
                    const sel_url = self.autocomplete_items[i].getUrl();
                    if (sel_url.len > selected_buf.len) std.debug.print("[ZAWRA-URL] autocomplete clicked URL: input {d} bytes exceeds capacity {d} bytes; truncating\n", .{ sel_url.len, selected_buf.len });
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
                    self.dragging_tab_idx = i;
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
                    self.openUrlInNewTab("zawra://settings", false) catch {
                        self.navigateToUrl("zawra://settings");
                    };
                }
                return;
            }
        }
    }

    // Viewport elements: internal pages vs Start Page
    if (self.getActiveTab()) |tab| {
        const tab_url = tab.getUrl();
        if (isPage(tab_url, "zawra://history")) {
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
        } else if (isPage(tab_url, "zawra://bookmarks")) {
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
        } else if (isPage(tab_url, "zawra://downloads")) {
            if (self.layout.downloads_page_clear_btn_rect.contains(mx, my)) {
                self.clearCompletedDownloads();
                return;
            }
        } else if (isPage(tab_url, "zawra://settings")) {
            if (self.layout.settings_sieve_toggle_rect.contains(mx, my)) {
                self.toggleSieveForLastDomain();
                return;
            }
            if (self.layout.settings_dark_mode_toggle_rect.contains(mx, my)) {
                self.toggleDarkMode();
                return;
            }
            const engines = [_]SearchEngineT{ .google, .duckduckgo, .brave };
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
        } else if (isStartPage(tab_url)) {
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

pub fn handleMouseUp(self: anytype, mx: f32, my: f32) void {
    self.dragging_tab_idx = null;
    self.ui_dirty = true;
    _ = mx;
    _ = my;
}

test "syncHoverRects updates hover flags and dirties ui only on transition" {
    const TestRect = struct {
        x: f32,
        y: f32,
        w: f32,
        h: f32,

        pub fn contains(self: @This(), px: f32, py: f32) bool {
            return px >= self.x and px <= (self.x + self.w) and py >= self.y and py <= (self.y + self.h);
        }
    };
    const MockLayout = struct {
        btn_a: TestRect = .{ .x = 10, .y = 10, .w = 20, .h = 20 },
        btn_b: TestRect = .{ .x = 50, .y = 10, .w = 20, .h = 20 },
    };
    const MockState = struct {
        ui_dirty: bool = false,
        sidebar_collapsed: bool = false,
        a_hovered: bool = false,
        b_hovered: bool = false,
        layout: MockLayout = .{},
    };

    const bindings = [_]HoverBinding{
        .{ .hover_field = "a_hovered", .rect_field = "btn_a", .require_expanded = true },
        .{ .hover_field = "b_hovered", .rect_field = "btn_b" },
    };

    var st = MockState{};

    // Move outside both rects -> no state change, ui_dirty stays false
    syncHoverRects(&st, 0.0, 0.0, bindings);
    try std.testing.expect(!st.a_hovered);
    try std.testing.expect(!st.b_hovered);
    try std.testing.expect(!st.ui_dirty);

    // Hover btn_a -> transitions to true and sets ui_dirty
    syncHoverRects(&st, 15.0, 15.0, bindings);
    try std.testing.expect(st.a_hovered);
    try std.testing.expect(!st.b_hovered);
    try std.testing.expect(st.ui_dirty);

    // Move slightly inside btn_a -> no transition, ui_dirty stays false
    st.ui_dirty = false;
    syncHoverRects(&st, 16.0, 16.0, bindings);
    try std.testing.expect(st.a_hovered);
    try std.testing.expect(!st.ui_dirty);

    // Collapse sidebar -> require_expanded gates btn_a off and dirties ui
    st.sidebar_collapsed = true;
    syncHoverRects(&st, 15.0, 15.0, bindings);
    try std.testing.expect(!st.a_hovered);
    try std.testing.expect(st.ui_dirty);

    // Ungated btn_b still hovers while collapsed
    st.ui_dirty = false;
    syncHoverRects(&st, 55.0, 15.0, bindings);
    try std.testing.expect(st.b_hovered);
    try std.testing.expect(st.ui_dirty);
}
