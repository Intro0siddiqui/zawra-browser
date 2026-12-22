//! Zawra Browser — Adblock C-ABI Bridge
//!
//! Connects Zawra to `z-net`'s pure-Rust adblock C ABI for enabling/disabling
//! blocking, loading filter lists from memory or a profile directory, and
//! querying whether a request URL should be blocked for a given page host.
//! In unit tests (`builtin.is_test`), deterministic in-process mock state is
//! used so the bridge can be tested standalone without linking `z-net`.

const std = @import("std");
const builtin = @import("builtin");

pub const MAX_LIST_BYTES: usize = 4 * 1024 * 1024;
const MAX_URL_BYTES: usize = 16384;
const MAX_HOST_BYTES: usize = 4096;

pub const LoadSummary = struct {
    files_loaded: usize = 0,
    rules_loaded: usize = 0,
};

extern "c" fn net_adblock_set_enabled(enabled: i32) callconv(.c) void;
extern "c" fn net_adblock_is_enabled() callconv(.c) i32;
extern "c" fn net_adblock_load_rules(data: [*]const u8, len: usize) callconv(.c) usize;
extern "c" fn net_adblock_clear() callconv(.c) void;
extern "c" fn net_adblock_should_block(
    url: [*]const u8,
    url_len: usize,
    page_host: [*]const u8,
    page_host_len: usize,
) callconv(.c) i32;

const MAX_MOCK_PATTERNS: usize = 64;
const MAX_MOCK_PATTERN_LEN: usize = 128;

var mock_enabled: bool = true;
var mock_rules_loaded: usize = 0;
var mock_patterns: [MAX_MOCK_PATTERNS][MAX_MOCK_PATTERN_LEN]u8 = @splat(@splat(0));
var mock_pattern_lens: [MAX_MOCK_PATTERNS]usize = @splat(0);
var mock_pattern_count: usize = 0;

pub fn resetMockAdblockState() void {
    mock_enabled = true;
    mock_rules_loaded = 0;
    mock_pattern_lens = @splat(0);
    mock_pattern_count = 0;
}

fn mock_net_adblock_set_enabled(enabled: i32) callconv(.c) void {
    mock_enabled = enabled != 0;
}

fn mock_net_adblock_is_enabled() callconv(.c) i32 {
    return if (mock_enabled) 1 else 0;
}

fn mock_net_adblock_clear() callconv(.c) void {
    mock_rules_loaded = 0;
    mock_pattern_lens = @splat(0);
    mock_pattern_count = 0;
}

fn normalizeMockPattern(line: []const u8) []const u8 {
    var pat = line;
    if (std.mem.startsWith(u8, pat, "||")) {
        pat = pat[2..];
    }
    if (std.mem.endsWith(u8, pat, "^")) {
        pat = pat[0 .. pat.len - 1];
    }
    return pat;
}

fn mock_net_adblock_load_rules(data: [*]const u8, len: usize) callconv(.c) usize {
    if (len == 0) return 0;
    const bounded_len = @min(len, MAX_LIST_BYTES);
    const rules = data[0..bounded_len];
    var loaded: usize = 0;
    var lines = std.mem.splitScalar(u8, rules, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '!' or line[0] == '[') continue;

        loaded += 1;
        const pat = normalizeMockPattern(line);
        if (pat.len > 0 and mock_pattern_count < MAX_MOCK_PATTERNS) {
            const copy_len = @min(pat.len, MAX_MOCK_PATTERN_LEN);
            @memcpy(mock_patterns[mock_pattern_count][0..copy_len], pat[0..copy_len]);
            mock_pattern_lens[mock_pattern_count] = copy_len;
            mock_pattern_count += 1;
        }
    }
    mock_rules_loaded += loaded;
    return loaded;
}

fn mock_net_adblock_should_block(
    url: [*]const u8,
    url_len: usize,
    page_host: [*]const u8,
    page_host_len: usize,
) callconv(.c) i32 {
    if (!mock_enabled or url_len == 0) return 0;
    const bounded_url_len = @min(url_len, MAX_URL_BYTES);
    const url_slice = url[0..bounded_url_len];
    const bounded_host_len = @min(page_host_len, MAX_HOST_BYTES);
    _ = page_host[0..bounded_host_len];

    var i: usize = 0;
    while (i < mock_pattern_count) : (i += 1) {
        const pat_len = mock_pattern_lens[i];
        if (pat_len == 0) continue;
        const pat = mock_patterns[i][0..pat_len];
        if (std.mem.indexOf(u8, url_slice, pat) != null) {
            return 1;
        }
    }
    return 0;
}

const set_enabled_fn = if (builtin.is_test) mock_net_adblock_set_enabled else net_adblock_set_enabled;
const is_enabled_fn = if (builtin.is_test) mock_net_adblock_is_enabled else net_adblock_is_enabled;
const load_rules_fn = if (builtin.is_test) mock_net_adblock_load_rules else net_adblock_load_rules;
const clear_fn = if (builtin.is_test) mock_net_adblock_clear else net_adblock_clear;
const should_block_fn = if (builtin.is_test) mock_net_adblock_should_block else net_adblock_should_block;

pub fn setEnabled(enabled: bool) void {
    set_enabled_fn(if (enabled) 1 else 0);
}

pub fn isEnabled() bool {
    return is_enabled_fn() != 0;
}

pub fn clearRules() void {
    clear_fn();
}

pub fn loadRulesText(rules: []const u8) usize {
    if (rules.len == 0) return 0;
    return load_rules_fn(rules.ptr, rules.len);
}

pub fn shouldBlock(url: []const u8, page_host: []const u8) bool {
    if (url.len == 0) return false;
    return should_block_fn(url.ptr, url.len, page_host.ptr, page_host.len) != 0;
}

/// Loads all non-hidden `.txt` filter lists up to `MAX_LIST_BYTES` from
/// `dir_path` into the adblock engine. Returns a zero summary if `dir_path`
/// does not exist or cannot be opened.
pub fn loadFilterListsFromDir(allocator: std.mem.Allocator, dir_path: []const u8) LoadSummary {
    var summary: LoadSummary = .{};
    if (dir_path.len == 0) return summary;

    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();

    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return summary;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch return summary) |entry| {
        if (entry.kind != .file) continue;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (!std.mem.endsWith(u8, entry.name, ".txt")) continue;

        const contents = dir.readFileAlloc(
            io,
            entry.name,
            allocator,
            std.Io.Limit.limited(MAX_LIST_BYTES),
        ) catch continue;
        defer allocator.free(contents);

        const loaded = loadRulesText(contents);
        summary.files_loaded += 1;
        summary.rules_loaded += loaded;
    }

    return summary;
}

test "setEnabled and isEnabled toggle state" {
    resetMockAdblockState();
    try std.testing.expect(isEnabled());

    setEnabled(false);
    try std.testing.expect(!isEnabled());

    setEnabled(true);
    try std.testing.expect(isEnabled());
}

test "loadRulesText, shouldBlock, and clearRules mock behavior" {
    resetMockAdblockState();
    const rules =
        \\[Adblock Plus 2.0]
        \\! Comment line
        \\||doubleclick.net^
        \\||ads.example.org^
        \\
    ;

    const count = loadRulesText(rules);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expect(shouldBlock("https://stats.doubleclick.net/pixel.gif", "news.example.com"));
    try std.testing.expect(shouldBlock("https://ads.example.org/banner.js", "news.example.com"));
    try std.testing.expect(!shouldBlock("https://cdn.example.com/app.js", "news.example.com"));

    setEnabled(false);
    try std.testing.expect(!shouldBlock("https://stats.doubleclick.net/pixel.gif", "news.example.com"));

    setEnabled(true);
    try std.testing.expect(shouldBlock("https://stats.doubleclick.net/pixel.gif", "news.example.com"));

    clearRules();
    try std.testing.expect(!shouldBlock("https://stats.doubleclick.net/pixel.gif", "news.example.com"));
    try std.testing.expectEqual(@as(usize, 0), loadRulesText(""));
    try std.testing.expect(!shouldBlock("", "news.example.com"));
}

test "loadFilterListsFromDir loads .txt files and ignores dotfiles and non-.txt files" {
    resetMockAdblockState();
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try tmp.dir.writeFile(io, .{
        .sub_path = "easylist.txt",
        .data = "! EasyList\n||tracker.example.net^\n||adserver.test^\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "privacy.txt",
        .data = "||telemetry.example.org^\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".hidden.txt",
        .data = "||should-be-ignored.test^\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.md",
        .data = "||also-ignored.test^\n",
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const dir_path = path_buf[0..path_len];

    const summary = loadFilterListsFromDir(allocator, dir_path);
    try std.testing.expectEqual(@as(usize, 2), summary.files_loaded);
    try std.testing.expectEqual(@as(usize, 3), summary.rules_loaded);
    try std.testing.expect(shouldBlock("https://tracker.example.net/beacon", "example.com"));
    try std.testing.expect(shouldBlock("https://telemetry.example.org/v1", "example.com"));
    try std.testing.expect(!shouldBlock("https://should-be-ignored.test/x", "example.com"));
    try std.testing.expect(!shouldBlock("https://also-ignored.test/x", "example.com"));
}

test "loadFilterListsFromDir handles missing directory gracefully" {
    resetMockAdblockState();
    const summary = loadFilterListsFromDir(
        std.testing.allocator,
        "/tmp/zawra-adblock-nonexistent-dir-99999",
    );
    try std.testing.expectEqual(@as(usize, 0), summary.files_loaded);
    try std.testing.expectEqual(@as(usize, 0), summary.rules_loaded);
}
