const std = @import("std");
const builtin = @import("builtin");

/// Maximum URL length stored in session and closed-tab fixed buffers.
pub const MAX_URL_LEN: usize = 2048;

/// Maximum title length stored in session and closed-tab fixed buffers.
pub const MAX_TITLE_LEN: usize = 256;

/// Fixed ring-buffer capacity for recently closed tabs (Ctrl+Shift+T).
pub const CLOSED_TAB_CAPACITY: usize = 16;

/// Fixed table capacity for per-origin zoom overrides.
pub const ZOOM_CAPACITY: usize = 64;

/// Maximum serialized origin length stored in ZoomStore.
pub const MAX_ORIGIN_LEN: usize = 256;

/// Default page zoom factor.
pub const DEFAULT_ZOOM: f32 = 1.0;

/// Minimum allowed page zoom factor.
pub const MIN_ZOOM: f32 = 0.25;

/// Maximum allowed page zoom factor.
pub const MAX_ZOOM: f32 = 4.0;

/// Fixed buffer capacity for link hover previews.
pub const HOVER_PREVIEW_CAPACITY: usize = 512;

/// Serializable snapshot of a single browser tab.
pub const SessionTab = struct {
    url_buf: [MAX_URL_LEN]u8 = @splat(0),
    url_len: usize = 0,
    title_buf: [MAX_TITLE_LEN]u8 = @splat(0),
    title_len: usize = 0,
    pinned: bool = false,
    active: bool = false,
    is_private: bool = false,

    pub fn init(url: []const u8, title: []const u8, pinned: bool, active: bool) SessionTab {
        var tab = SessionTab{
            .pinned = pinned,
            .active = active,
        };
        tab.setUrl(url);
        tab.setTitle(title);
        return tab;
    }

    pub fn getUrl(self: *const SessionTab) []const u8 {
        return self.url_buf[0..self.url_len];
    }

    pub fn getTitle(self: *const SessionTab) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn setUrl(self: *SessionTab, url: []const u8) void {
        const n = @min(url.len, self.url_buf.len);
        @memcpy(self.url_buf[0..n], url[0..n]);
        self.url_len = n;
    }

    pub fn setTitle(self: *SessionTab, title: []const u8) void {
        const n = @min(title.len, self.title_buf.len);
        @memcpy(self.title_buf[0..n], title[0..n]);
        self.title_len = n;
    }
};

fn escapeField(src: []const u8, dst: []u8) ?usize {
    var out: usize = 0;
    for (src) |c| {
        switch (c) {
            '\\' => {
                if (out + 2 > dst.len) return null;
                dst[out] = '\\';
                dst[out + 1] = '\\';
                out += 2;
            },
            '\t' => {
                if (out + 2 > dst.len) return null;
                dst[out] = '\\';
                dst[out + 1] = 't';
                out += 2;
            },
            '\n' => {
                if (out + 2 > dst.len) return null;
                dst[out] = '\\';
                dst[out + 1] = 'n';
                out += 2;
            },
            '\r' => {
                if (out + 2 > dst.len) return null;
                dst[out] = '\\';
                dst[out + 1] = 'r';
                out += 2;
            },
            else => {
                if (out + 1 > dst.len) return null;
                dst[out] = c;
                out += 1;
            },
        }
    }
    return out;
}

fn unescapeField(src: []const u8, dst: []u8) ?usize {
    var i: usize = 0;
    var out: usize = 0;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        const decoded: u8 = if (c == '\\') blk: {
            if (i + 1 >= src.len) return null;
            i += 1;
            break :blk switch (src[i]) {
                '\\' => '\\',
                't' => '\t',
                'n' => '\n',
                'r' => '\r',
                else => return null,
            };
        } else c;
        if (out < dst.len) {
            dst[out] = decoded;
            out += 1;
        }
    }
    return out;
}

/// Serialize non-private session tabs into a compact, escaped TSV format:
/// `<pinned>\t<active>\t<escaped_url>\t<escaped_title>\n`
/// Stops cleanly before overflowing `out_buf` so partial lines are never emitted.
pub fn serializeSession(tabs: []const SessionTab, out_buf: []u8) []const u8 {
    var offset: usize = 0;
    for (tabs) |*tab| {
        if (tab.is_private) continue;
        const url = tab.getUrl();
        if (url.len == 0) continue;

        // Require at least header flags + separators + newline: "0\t0\t" + "\t" + "\n" = 6 bytes.
        if (offset + 6 > out_buf.len) break;
        const line_start = offset;
        out_buf[offset] = if (tab.pinned) '1' else '0';
        out_buf[offset + 1] = '\t';
        out_buf[offset + 2] = if (tab.active) '1' else '0';
        out_buf[offset + 3] = '\t';
        offset += 4;

        const url_written = escapeField(url, out_buf[offset..]) orelse {
            offset = line_start;
            break;
        };
        offset += url_written;

        if (offset + 2 > out_buf.len) {
            offset = line_start;
            break;
        }
        out_buf[offset] = '\t';
        offset += 1;

        const title_written = escapeField(tab.getTitle(), out_buf[offset..]) orelse {
            offset = line_start;
            break;
        };
        offset += title_written;

        if (offset + 1 > out_buf.len) {
            offset = line_start;
            break;
        }
        out_buf[offset] = '\n';
        offset += 1;
    }
    return out_buf[0..offset];
}

/// Deserialize escaped TSV session data into `out_tabs`, skipping empty or malformed lines.
/// Returns the number of valid `SessionTab` entries written.
pub fn deserializeSession(data: []const u8, out_tabs: []SessionTab) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        if (count >= out_tabs.len) break;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;

        var fields = std.mem.splitScalar(u8, line, '\t');
        const pinned_tok = fields.next() orelse continue;
        const active_tok = fields.next() orelse continue;
        const url_tok = fields.next() orelse continue;
        const title_tok = fields.next() orelse continue;
        if (fields.next() != null) continue;

        const pinned: bool = if (std.mem.eql(u8, pinned_tok, "1"))
            true
        else if (std.mem.eql(u8, pinned_tok, "0"))
            false
        else
            continue;

        const active: bool = if (std.mem.eql(u8, active_tok, "1"))
            true
        else if (std.mem.eql(u8, active_tok, "0"))
            false
        else
            continue;

        if (url_tok.len == 0) continue;

        var tab = SessionTab{
            .pinned = pinned,
            .active = active,
            .is_private = false,
        };
        tab.url_len = unescapeField(url_tok, &tab.url_buf) orelse continue;
        if (tab.url_len == 0) continue;
        tab.title_len = unescapeField(title_tok, &tab.title_buf) orelse continue;

        out_tabs[count] = tab;
        count += 1;
    }
    return count;
}

/// Entry stored in `ClosedTabStack`.
pub const ClosedTabEntry = struct {
    url_buf: [MAX_URL_LEN]u8 = @splat(0),
    url_len: usize = 0,
    title_buf: [MAX_TITLE_LEN]u8 = @splat(0),
    title_len: usize = 0,

    pub fn getUrl(self: *const ClosedTabEntry) []const u8 {
        return self.url_buf[0..self.url_len];
    }

    pub fn getTitle(self: *const ClosedTabEntry) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn setUrl(self: *ClosedTabEntry, url: []const u8) void {
        const n = @min(url.len, self.url_buf.len);
        @memcpy(self.url_buf[0..n], url[0..n]);
        self.url_len = n;
    }

    pub fn setTitle(self: *ClosedTabEntry, title: []const u8) void {
        const n = @min(title.len, self.title_buf.len);
        @memcpy(self.title_buf[0..n], title[0..n]);
        self.title_len = n;
    }
};

/// Fixed-capacity LIFO ring buffer for recently closed tabs.
pub const ClosedTabStack = struct {
    entries: [CLOSED_TAB_CAPACITY]ClosedTabEntry = @splat(.{}),
    head: usize = 0,
    len: usize = 0,

    pub fn push(self: *ClosedTabStack, url: []const u8, title: []const u8) void {
        if (url.len == 0) return;
        var entry = ClosedTabEntry{};
        entry.setUrl(url);
        entry.setTitle(title);
        self.entries[self.head] = entry;
        self.head = (self.head + 1) % CLOSED_TAB_CAPACITY;
        if (self.len < CLOSED_TAB_CAPACITY) {
            self.len += 1;
        }
    }

    pub fn pop(self: *ClosedTabStack) ?ClosedTabEntry {
        if (self.len == 0) return null;
        self.head = (self.head + CLOSED_TAB_CAPACITY - 1) % CLOSED_TAB_CAPACITY;
        self.len -= 1;
        return self.entries[self.head];
    }

    pub fn count(self: *const ClosedTabStack) usize {
        return self.len;
    }

    pub fn clear(self: *ClosedTabStack) void {
        self.head = 0;
        self.len = 0;
    }
};

fn hasControlChars(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) return true;
    }
    return false;
}

/// Extract `<scheme>://<authority>` origin from a URL.
/// Returns an empty slice when the URL lacks a valid scheme/authority.
pub fn extractOrigin(url: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    if (trimmed.len == 0 or hasControlChars(trimmed)) return "";
    const sep = std.mem.indexOf(u8, trimmed, "://") orelse return "";
    if (sep == 0) return "";
    const after_scheme = sep + 3;
    if (after_scheme >= trimmed.len) return "";

    var end = after_scheme;
    while (end < trimmed.len) : (end += 1) {
        const c = trimmed[end];
        if (c == '/' or c == '?' or c == '#') break;
    }
    if (end == after_scheme) return "";
    return trimmed[0..end];
}

const ZoomEntry = struct {
    origin_buf: [MAX_ORIGIN_LEN]u8 = @splat(0),
    origin_len: usize = 0,
    level: f32 = DEFAULT_ZOOM,
    used: bool = false,

    fn getOrigin(self: *const ZoomEntry) []const u8 {
        return self.origin_buf[0..self.origin_len];
    }
};

/// Fixed-capacity table storing per-origin zoom overrides.
pub const ZoomStore = struct {
    entries: [ZOOM_CAPACITY]ZoomEntry = @splat(.{}),
    next_evict: usize = 0,

    fn findIndex(self: *const ZoomStore, origin: []const u8) ?usize {
        if (origin.len == 0 or origin.len > MAX_ORIGIN_LEN) return null;
        for (self.entries, 0..) |entry, i| {
            if (entry.used and std.ascii.eqlIgnoreCase(entry.getOrigin(), origin)) {
                return i;
            }
        }
        return null;
    }

    pub fn getZoom(self: *const ZoomStore, url: []const u8) f32 {
        const origin = extractOrigin(url);
        const idx = self.findIndex(origin) orelse return DEFAULT_ZOOM;
        return self.entries[idx].level;
    }

    pub fn setZoom(self: *ZoomStore, url: []const u8, level: f32) void {
        if (!std.math.isFinite(level)) return;
        const origin = extractOrigin(url);
        if (origin.len == 0 or origin.len > MAX_ORIGIN_LEN) return;
        const clamped = std.math.clamp(level, MIN_ZOOM, MAX_ZOOM);

        if (@abs(clamped - DEFAULT_ZOOM) < 0.0001) {
            self.resetZoom(url);
            return;
        }

        if (self.findIndex(origin)) |idx| {
            self.entries[idx].level = clamped;
            return;
        }

        for (&self.entries) |*entry| {
            if (!entry.used) {
                @memcpy(entry.origin_buf[0..origin.len], origin);
                entry.origin_len = origin.len;
                entry.level = clamped;
                entry.used = true;
                return;
            }
        }

        // Table full: overwrite in FIFO ring order.
        const idx = self.next_evict % ZOOM_CAPACITY;
        @memcpy(self.entries[idx].origin_buf[0..origin.len], origin);
        self.entries[idx].origin_len = origin.len;
        self.entries[idx].level = clamped;
        self.entries[idx].used = true;
        self.next_evict = (idx + 1) % ZOOM_CAPACITY;
    }

    pub fn stepZoom(self: *ZoomStore, url: []const u8, delta: f32) f32 {
        if (!std.math.isFinite(delta)) return self.getZoom(url);
        const next = self.getZoom(url) + delta;
        self.setZoom(url, next);
        return self.getZoom(url);
    }

    pub fn resetZoom(self: *ZoomStore, url: []const u8) void {
        const origin = extractOrigin(url);
        if (self.findIndex(origin)) |idx| {
            self.entries[idx] = .{};
        }
    }

    pub fn count(self: *const ZoomStore) usize {
        var n: usize = 0;
        for (self.entries) |entry| {
            if (entry.used) n += 1;
        }
        return n;
    }

    pub fn clear(self: *ZoomStore) void {
        self.entries = @splat(.{});
        self.next_evict = 0;
    }

    /// Serialize stored zoom overrides as `<origin>\t<level>\n`.
    pub fn serialize(self: *const ZoomStore, out_buf: []u8) []const u8 {
        var offset: usize = 0;
        for (self.entries) |entry| {
            if (!entry.used) continue;
            const origin = entry.getOrigin();
            const line = std.fmt.bufPrint(out_buf[offset..], "{s}\t{d:.2}\n", .{ origin, entry.level }) catch break;
            offset += line.len;
        }
        return out_buf[0..offset];
    }

    /// Deserialize `<origin>\t<level>\n` lines into this store.
    /// Returns the number of valid entries loaded.
    pub fn deserialize(self: *ZoomStore, data: []const u8) usize {
        var loaded: usize = 0;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;

            var fields = std.mem.splitScalar(u8, line, '\t');
            const origin_tok = fields.next() orelse continue;
            const level_tok = fields.next() orelse continue;
            if (fields.next() != null) continue;

            const origin = extractOrigin(origin_tok);
            if (origin.len == 0 or origin.len > MAX_ORIGIN_LEN) continue;

            const level = std.fmt.parseFloat(f32, std.mem.trim(u8, level_tok, " \t")) catch continue;
            if (!std.math.isFinite(level)) continue;

            self.setZoom(origin, level);
            loaded += 1;
        }
        return loaded;
    }
};

/// Bounded buffer for displaying hovered link URLs in the status overlay.
pub const HoverPreview = struct {
    buf: [HOVER_PREVIEW_CAPACITY]u8 = @splat(0),
    len: usize = 0,

    pub fn set(self: *HoverPreview, url: []const u8) void {
        const n = @min(url.len, self.buf.len);
        @memcpy(self.buf[0..n], url[0..n]);
        self.len = n;
    }

    pub fn clear(self: *HoverPreview) void {
        self.len = 0;
    }

    pub fn get(self: *const HoverPreview) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn isVisible(self: *const HoverPreview) bool {
        return self.len > 0;
    }
};

const ALLOWED_EXTERNAL_SCHEMES = [_][]const u8{
    "mailto:",
    "tel:",
    "sms:",
    "magnet:",
};

/// Strict allowlist check for external protocol URIs.
/// Permits only `mailto:`, `tel:`, `sms:`, and `magnet:` (case-insensitive)
/// and rejects empty strings or any ASCII control characters.
pub fn isExternalProtocol(uri: []const u8) bool {
    if (uri.len == 0 or hasControlChars(uri)) return false;
    for (ALLOWED_EXTERNAL_SCHEMES) |scheme| {
        if (uri.len > scheme.len and std.ascii.eqlIgnoreCase(uri[0..scheme.len], scheme)) {
            return true;
        }
    }
    return false;
}

/// Safely dispatch an allowlisted external URI via `fork`/`execvp("xdg-open", ...)`.
/// Always returns `false` during unit tests.
pub fn openExternalUri(uri: []const u8) bool {
    if (builtin.is_test) return false;
    if (!isExternalProtocol(uri)) return false;

    var uri_z: [MAX_URL_LEN:0]u8 = undefined;
    if (uri.len >= uri_z.len) return false;
    @memcpy(uri_z[0..uri.len], uri);
    uri_z[uri.len] = 0;

    const pid = std.c.fork();
    if (pid < 0) return false;
    if (pid == 0) {
        const C = struct {
            extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
        };
        const argv = [_:null]?[*:0]const u8{
            "xdg-open",
            @ptrCast(&uri_z),
            null,
        };
        _ = C.execvp("xdg-open", &argv);
        std.c._exit(127);
    }
    return true;
}

// =============================================================================
// Tests
// =============================================================================

test "serializeSession and deserializeSession round-trip with escaping" {
    const tabs = [_]SessionTab{
        SessionTab.init("https://example.com/a?b=1\t2", "Hello\nWorld\\Tab\r!", true, false),
        SessionTab.init("https://secret.example/private", "Private", false, false),
        SessionTab.init("https://ziglang.org/", "Zig Programming Language", false, true),
    };
    var mut_tabs = tabs;
    mut_tabs[1].is_private = true;

    var buf: [4096]u8 = undefined;
    const serialized = serializeSession(&mut_tabs, &buf);
    try std.testing.expect(serialized.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "secret.example") == null);

    var restored: [8]SessionTab = undefined;
    const n = deserializeSession(serialized, &restored);
    try std.testing.expectEqual(@as(usize, 2), n);

    try std.testing.expect(restored[0].pinned);
    try std.testing.expect(!restored[0].active);
    try std.testing.expectEqualStrings("https://example.com/a?b=1\t2", restored[0].getUrl());
    try std.testing.expectEqualStrings("Hello\nWorld\\Tab\r!", restored[0].getTitle());

    try std.testing.expect(!restored[1].pinned);
    try std.testing.expect(restored[1].active);
    try std.testing.expectEqualStrings("https://ziglang.org/", restored[1].getUrl());
    try std.testing.expectEqualStrings("Zig Programming Language", restored[1].getTitle());
}

test "serializeSession respects bounded output buffer" {
    const tabs = [_]SessionTab{
        SessionTab.init("https://one.example.com", "One", false, true),
        SessionTab.init("https://two.example.com", "Two", false, false),
    };
    var small: [36]u8 = undefined;
    const out = serializeSession(&tabs, &small);
    var restored: [4]SessionTab = undefined;
    const n = deserializeSession(out, &restored);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("https://one.example.com", restored[0].getUrl());
}

test "deserializeSession skips malformed lines" {
    const data =
        "\n" ++
        "bad-line\n" ++
        "2\t0\thttps://badflag.example\tTitle\n" ++
        "0\t9\thttps://badflag2.example\tTitle\n" ++
        "0\t0\t\tEmptyUrl\n" ++
        "0\t0\thttps://bad-escape\\x\tTitle\n" ++
        "0\t0\thttps://extra.example\tTitle\textra\n" ++
        "1\t1\thttps://ok.example\tOK\r\n";

    var restored: [8]SessionTab = undefined;
    const n = deserializeSession(data, &restored);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("https://ok.example", restored[0].getUrl());
    try std.testing.expectEqualStrings("OK", restored[0].getTitle());
    try std.testing.expect(restored[0].pinned);
    try std.testing.expect(restored[0].active);
}

test "ClosedTabStack LIFO push pop clear and ring wrap" {
    var stack = ClosedTabStack{};
    try std.testing.expectEqual(@as(usize, 0), stack.count());
    try std.testing.expect(stack.pop() == null);

    var i: usize = 0;
    while (i < CLOSED_TAB_CAPACITY + 4) : (i += 1) {
        var u_buf: [64]u8 = undefined;
        var t_buf: [64]u8 = undefined;
        const u = try std.fmt.bufPrint(&u_buf, "https://tab{d}.example", .{i});
        const t = try std.fmt.bufPrint(&t_buf, "Tab {d}", .{i});
        stack.push(u, t);
    }

    try std.testing.expectEqual(CLOSED_TAB_CAPACITY, stack.count());

    const top = stack.pop().?;
    try std.testing.expectEqualStrings("https://tab19.example", top.getUrl());
    try std.testing.expectEqualStrings("Tab 19", top.getTitle());
    try std.testing.expectEqual(CLOSED_TAB_CAPACITY - 1, stack.count());

    // Push empty URL should be ignored.
    stack.push("", "Ignored");
    try std.testing.expectEqual(CLOSED_TAB_CAPACITY - 1, stack.count());

    // Drain remaining 15 entries and verify oldest kept is tab4.
    var last: ClosedTabEntry = top;
    while (stack.pop()) |entry| {
        last = entry;
    }
    try std.testing.expectEqualStrings("https://tab4.example", last.getUrl());
    try std.testing.expectEqual(@as(usize, 0), stack.count());

    stack.push("https://a.example", "A");
    stack.clear();
    try std.testing.expectEqual(@as(usize, 0), stack.count());
    try std.testing.expect(stack.pop() == null);
}

test "extractOrigin parses scheme and authority" {
    try std.testing.expectEqualStrings("https://example.com", extractOrigin("https://example.com/path?q=1#frag"));
    try std.testing.expectEqualStrings("http://localhost:8080", extractOrigin("  http://localhost:8080/api  "));
    try std.testing.expectEqualStrings("https://sub.domain.org", extractOrigin("https://sub.domain.org?foo=bar"));
    try std.testing.expectEqualStrings("", extractOrigin("example.com/no-scheme"));
    try std.testing.expectEqualStrings("", extractOrigin("https:///empty-host"));
    try std.testing.expectEqualStrings("", extractOrigin("https://bad\nhost.com"));
    try std.testing.expectEqualStrings("", extractOrigin(""));
}

test "ZoomStore get set step reset clamp and non-finite handling" {
    var store = ZoomStore{};
    const url = "https://Example.COM/page/1";
    const same_origin = "https://example.com/other";

    try std.testing.expectEqual(DEFAULT_ZOOM, store.getZoom(url));

    store.setZoom(url, 1.5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), store.getZoom(same_origin), 0.001);
    try std.testing.expectEqual(@as(usize, 1), store.count());

    // Clamping bounds.
    store.setZoom(url, 10.0);
    try std.testing.expectApproxEqAbs(MAX_ZOOM, store.getZoom(url), 0.001);
    store.setZoom(url, 0.01);
    try std.testing.expectApproxEqAbs(MIN_ZOOM, store.getZoom(url), 0.001);

    // Non-finite values are ignored.
    store.setZoom(url, std.math.nan(f32));
    try std.testing.expectApproxEqAbs(MIN_ZOOM, store.getZoom(url), 0.001);
    store.setZoom(url, std.math.inf(f32));
    try std.testing.expectApproxEqAbs(MIN_ZOOM, store.getZoom(url), 0.001);
    store.setZoom(url, -std.math.inf(f32));
    try std.testing.expectApproxEqAbs(MIN_ZOOM, store.getZoom(url), 0.001);

    // stepZoom
    const stepped = store.stepZoom(url, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), stepped, 0.001);
    const ignored = store.stepZoom(url, std.math.nan(f32));
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), ignored, 0.001);

    // Setting back to default removes the entry.
    store.setZoom(url, 1.0);
    try std.testing.expectEqual(DEFAULT_ZOOM, store.getZoom(url));
    try std.testing.expectEqual(@as(usize, 0), store.count());

    store.setZoom(url, 2.0);
    store.resetZoom(same_origin);
    try std.testing.expectEqual(DEFAULT_ZOOM, store.getZoom(url));
    try std.testing.expectEqual(@as(usize, 0), store.count());
}

test "ZoomStore serialize and deserialize" {
    var store = ZoomStore{};
    store.setZoom("https://alpha.example/x", 1.25);
    store.setZoom("https://beta.example:8443/y", 0.8);

    var buf: [1024]u8 = undefined;
    const serialized = store.serialize(&buf);

    var restored = ZoomStore{};
    const loaded = restored.deserialize(serialized);
    try std.testing.expectEqual(@as(usize, 2), loaded);
    try std.testing.expectApproxEqAbs(@as(f32, 1.25), restored.getZoom("https://alpha.example/z"), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), restored.getZoom("https://beta.example:8443/"), 0.01);

    // Malformed lines are skipped safely.
    const bad = "bad\nhttps://x.example\tnan\nhttps://y.example\tinf\n\n";
    try std.testing.expectEqual(@as(usize, 0), restored.deserialize(bad));
    try std.testing.expectEqual(@as(usize, 2), restored.count());
}

test "HoverPreview set get clear and truncation" {
    var hp = HoverPreview{};
    try std.testing.expect(!hp.isVisible());
    try std.testing.expectEqualStrings("", hp.get());

    hp.set("https://example.com/link");
    try std.testing.expect(hp.isVisible());
    try std.testing.expectEqualStrings("https://example.com/link", hp.get());

    const long_url: [HOVER_PREVIEW_CAPACITY + 100]u8 = @splat('a');
    hp.set(&long_url);
    try std.testing.expectEqual(HOVER_PREVIEW_CAPACITY, hp.get().len);

    hp.clear();
    try std.testing.expect(!hp.isVisible());
    try std.testing.expectEqualStrings("", hp.get());
}

test "isExternalProtocol strict allowlist and openExternalUri test guard" {
    try std.testing.expect(isExternalProtocol("mailto:user@example.com"));
    try std.testing.expect(isExternalProtocol("MAILTO:user@example.com"));
    try std.testing.expect(isExternalProtocol("tel:+15551234567"));
    try std.testing.expect(isExternalProtocol("SMS:+15551234567"));
    try std.testing.expect(isExternalProtocol("magnet:?xt=urn:btih:0123456789abcdef"));

    // Rejected schemes & malformed URIs.
    try std.testing.expect(!isExternalProtocol(""));
    try std.testing.expect(!isExternalProtocol("mailto:"));
    try std.testing.expect(!isExternalProtocol("http://example.com"));
    try std.testing.expect(!isExternalProtocol("https://example.com"));
    try std.testing.expect(!isExternalProtocol("file:///etc/passwd"));
    try std.testing.expect(!isExternalProtocol("javascript:alert(1)"));
    try std.testing.expect(!isExternalProtocol("data:text/html,<script>"));
    try std.testing.expect(!isExternalProtocol("zawra://settings"));
    try std.testing.expect(!isExternalProtocol("mailto:a@b.com\nInjected"));
    try std.testing.expect(!isExternalProtocol("tel:123\x00456"));

    // Guarded in unit tests.
    try std.testing.expect(!openExternalUri("mailto:user@example.com"));
}
