//! Pure-Zig Dev Console state & fixed-capacity ring buffer for Zawra's ZUI Console panel.
//! Zero heap allocations, zero external dependencies, ready to be fed by
//! WebChromeClient::addMessageToConsole IPC or internal shell diagnostics.

const std = @import("std");

pub const MAX_ENTRIES: usize = 256;
pub const MAX_SOURCE_LEN: usize = 96;
pub const MAX_MESSAGE_LEN: usize = 256;
pub const MAX_INPUT_LEN: usize = 256;

/// Payload IDs for `zui.types.ActionKind.custom` so dev console actions do not
/// disturb existing `ActionKind` enum ordinals.
pub const ACTION_TOGGLE: u32 = 100;
pub const ACTION_CLOSE: u32 = 101;
pub const ACTION_CLEAR: u32 = 102;
pub const ACTION_FILTER_ALL: u32 = 103;
pub const ACTION_FILTER_ERR: u32 = 104;
pub const ACTION_FILTER_WARN: u32 = 105;
pub const ACTION_FILTER_LOG: u32 = 106;

pub const LogLevel = enum(u8) {
    log = 0,
    info = 1,
    warn = 2,
    err = 3,
    debug = 4,

    pub fn tag(self: LogLevel) []const u8 {
        return switch (self) {
            .log => "LOG",
            .info => "INFO",
            .warn => "WARN",
            .err => "ERR",
            .debug => "DBG",
        };
    }
};

pub const FilterMode = enum(u8) {
    all = 0,
    errors = 1,
    warnings = 2,
    logs = 3,

    pub fn matches(self: FilterMode, level: LogLevel) bool {
        return switch (self) {
            .all => true,
            .errors => level == .err,
            .warnings => level == .warn,
            .logs => level == .log or level == .info or level == .debug,
        };
    }
};

pub const ConsoleEntry = struct {
    level: LogLevel = .log,
    line: u32 = 0,
    source_len: u8 = 0,
    source_buf: [MAX_SOURCE_LEN]u8 = @splat(0),
    msg_len: u16 = 0,
    msg_buf: [MAX_MESSAGE_LEN]u8 = @splat(0),

    pub fn source(self: *const ConsoleEntry) []const u8 {
        return self.source_buf[0..self.source_len];
    }

    pub fn message(self: *const ConsoleEntry) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }
};

pub const ConsoleEntryView = struct {
    level_tag: []const u8,
    source: []const u8,
    message: []const u8,
    is_error: bool,
    is_warn: bool,
};

pub const DevConsoleState = struct {
    open: bool = false,
    filter: FilterMode = .all,
    entries: [MAX_ENTRIES]ConsoleEntry = @splat(.{}),
    /// Next write index into the ring buffer.
    write_idx: usize = 0,
    /// Number of valid entries stored (<= MAX_ENTRIES).
    count: usize = 0,
    total_errors: u32 = 0,
    total_warnings: u32 = 0,
    total_logs: u32 = 0,
    input_buf: [MAX_INPUT_LEN]u8 = @splat(0),
    input_len: usize = 0,

    pub fn toggle(self: *DevConsoleState) void {
        self.open = !self.open;
    }

    pub fn setOpen(self: *DevConsoleState, open: bool) void {
        self.open = open;
    }

    pub fn setFilter(self: *DevConsoleState, mode: FilterMode) void {
        self.filter = mode;
    }

    pub fn clear(self: *DevConsoleState) void {
        self.write_idx = 0;
        self.count = 0;
        self.total_errors = 0;
        self.total_warnings = 0;
        self.total_logs = 0;
    }

    pub fn getInputText(self: *const DevConsoleState) []const u8 {
        return self.input_buf[0..self.input_len];
    }

    pub fn setInputText(self: *DevConsoleState, text: []const u8) void {
        const n = @min(text.len, self.input_buf.len);
        if (n > 0) @memcpy(self.input_buf[0..n], text[0..n]);
        self.input_len = n;
    }

    pub fn push(
        self: *DevConsoleState,
        level: LogLevel,
        source_text: []const u8,
        line: u32,
        msg_text: []const u8,
    ) void {
        var entry = ConsoleEntry{
            .level = level,
            .line = line,
        };
        const src_n = @min(source_text.len, MAX_SOURCE_LEN);
        if (src_n > 0) @memcpy(entry.source_buf[0..src_n], source_text[0..src_n]);
        entry.source_len = @intCast(src_n);

        const msg_n = @min(msg_text.len, MAX_MESSAGE_LEN);
        if (msg_n > 0) @memcpy(entry.msg_buf[0..msg_n], msg_text[0..msg_n]);
        entry.msg_len = @intCast(msg_n);

        // Decrement evicted entry counter when overwriting full ring.
        if (self.count == MAX_ENTRIES) {
            const evicted = self.entries[self.write_idx].level;
            switch (evicted) {
                .err => self.total_errors -|= 1,
                .warn => self.total_warnings -|= 1,
                .log, .info, .debug => self.total_logs -|= 1,
            }
        } else {
            self.count += 1;
        }

        self.entries[self.write_idx] = entry;
        self.write_idx = (self.write_idx + 1) % MAX_ENTRIES;

        switch (level) {
            .err => self.total_errors += 1,
            .warn => self.total_warnings += 1,
            .log, .info, .debug => self.total_logs += 1,
        }
    }

    /// Collects the most recent visible entries (oldest -> newest within window)
    /// into `out`, respecting both `self.filter` and optional substring `input_buf`.
    pub fn collectVisible(self: *const DevConsoleState, out: []ConsoleEntryView) usize {
        if (self.count == 0 or out.len == 0) return 0;
        const needle = self.getInputText();

        var found: usize = 0;
        var offset: usize = 0;
        // Walk newest -> oldest to pick the most recent matching rows first.
        while (offset < self.count and found < out.len) : (offset += 1) {
            const idx = (self.write_idx + MAX_ENTRIES - 1 - offset) % MAX_ENTRIES;
            const e = &self.entries[idx];
            if (!self.filter.matches(e.level)) continue;
            if (needle.len > 0) {
                const msg_hit = containsIgnoreCase(e.message(), needle);
                const src_hit = containsIgnoreCase(e.source(), needle);
                if (!msg_hit and !src_hit) continue;
            }
            out[found] = .{
                .level_tag = e.level.tag(),
                .source = e.source(),
                .message = e.message(),
                .is_error = e.level == .err,
                .is_warn = e.level == .warn,
            };
            found += 1;
        }

        // Reverse in place so output renders oldest -> newest (top -> bottom).
        var i: usize = 0;
        while (i < found / 2) : (i += 1) {
            const tmp = out[i];
            out[i] = out[found - 1 - i];
            out[found - 1 - i] = tmp;
        }
        return found;
    }

    pub fn handleCustomAction(self: *DevConsoleState, payload: u32) bool {
        switch (payload) {
            ACTION_TOGGLE => self.toggle(),
            ACTION_CLOSE => self.setOpen(false),
            ACTION_CLEAR => self.clear(),
            ACTION_FILTER_ALL => self.setFilter(.all),
            ACTION_FILTER_ERR => self.setFilter(.errors),
            ACTION_FILTER_WARN => self.setFilter(.warnings),
            ACTION_FILTER_LOG => self.setFilter(.logs),
            else => return false,
        }
        return true;
    }
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var matched = true;
        var j: usize = 0;
        while (j < needle.len) : (j += 1) {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "DevConsoleState push, filter, substring search, and clear" {
    var cs = DevConsoleState{};
    try std.testing.expect(!cs.open);
    cs.toggle();
    try std.testing.expect(cs.open);

    cs.push(.log, "app.js", 12, "Player initialized");
    cs.push(.warn, "yt.js", 44, "Preload generate_204 unused");
    cs.push(.err, "sabr.js", 98, "Unexpected EOF on segment");

    try std.testing.expectEqual(@as(usize, 3), cs.count);
    try std.testing.expectEqual(@as(u32, 1), cs.total_errors);
    try std.testing.expectEqual(@as(u32, 1), cs.total_warnings);
    try std.testing.expectEqual(@as(u32, 1), cs.total_logs);

    var views: [8]ConsoleEntryView = undefined;
    const all_n = cs.collectVisible(&views);
    try std.testing.expectEqual(@as(usize, 3), all_n);
    try std.testing.expectEqualStrings("LOG", views[0].level_tag);
    try std.testing.expectEqualStrings("ERR", views[2].level_tag);

    try std.testing.expect(cs.handleCustomAction(ACTION_FILTER_ERR));
    const err_n = cs.collectVisible(&views);
    try std.testing.expectEqual(@as(usize, 1), err_n);
    try std.testing.expectEqualStrings("Unexpected EOF on segment", views[0].message);

    try std.testing.expect(cs.handleCustomAction(ACTION_FILTER_ALL));
    cs.setInputText("PRELOAD");
    const sub_n = cs.collectVisible(&views);
    try std.testing.expectEqual(@as(usize, 1), sub_n);
    try std.testing.expectEqualStrings("WARN", views[0].level_tag);

    try std.testing.expect(cs.handleCustomAction(ACTION_CLEAR));
    try std.testing.expectEqual(@as(usize, 0), cs.count);
    try std.testing.expectEqual(@as(u32, 0), cs.total_errors);
}

test "DevConsoleState ring buffer evicts oldest and keeps counts accurate" {
    var cs = DevConsoleState{};
    var i: usize = 0;
    while (i < MAX_ENTRIES + 5) : (i += 1) {
        cs.push(if (i < 5) .err else .log, "src.js", @intCast(i), "msg");
    }
    try std.testing.expectEqual(MAX_ENTRIES, cs.count);
    try std.testing.expectEqual(@as(u32, 0), cs.total_errors);
    try std.testing.expectEqual(@as(u32, MAX_ENTRIES), cs.total_logs);
}
