const std = @import("std");
const wpe = @import("../webview.zig");
const storage_ffi = @import("storage_ffi.zig");
const types = @import("types.zig");
const url_nav = @import("url_nav.zig");

const MAX_URL_LEN = types.MAX_URL_LEN;
const SearchEngine = types.SearchEngine;
const extractHost = url_nav.extractHost;
const isStartPage = url_nav.isStartPage;
const stripUrlUserinfo = url_nav.stripUrlUserinfo;
const settingSetStorage = storage_ffi.settingSetStorage;
const settingGetStorage = storage_ffi.settingGetStorage;
const sessionSaveStorage = storage_ffi.sessionSaveStorage;
const sessionLoadStorage = storage_ffi.sessionLoadStorage;
const importCookiesStorage = storage_ffi.importCookiesStorage;
const freeStorageBuffer = storage_ffi.freeStorageBuffer;

pub fn getLastWebDomain(self: anytype) []const u8 {
    return self.last_web_domain_buf[0..self.last_web_domain_len];
}

pub fn recordLastWebDomain(self: anytype, url: []const u8) void {
    const host = extractHost(url);
    if (host.len == 0) return;
    const copy_len = @min(host.len, self.last_web_domain_buf.len);
    @memcpy(self.last_web_domain_buf[0..copy_len], host[0..copy_len]);
    self.last_web_domain_len = copy_len;
    self.sieve_domain_enabled = wpe.sieveIsDomainEnabled(getLastWebDomain(self));
}

pub fn saveSetting(key: [*:0]const u8, value: [*:0]const u8) void {
    _ = settingSetStorage(key, value);
}

pub fn parseBoolSetting(raw: []const u8) ?bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.eql(u8, trimmed, "1") or std.mem.eql(u8, trimmed, "true")) return true;
    if (std.mem.eql(u8, trimmed, "0") or std.mem.eql(u8, trimmed, "false")) return false;
    return null;
}

pub fn loadSettings(self: anytype) void {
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

pub fn saveSession(self: anytype) void {
    if (self.restoring_session) return;
    var tsv_buf: [8192:0]u8 = undefined;
    var offset: usize = 0;
    var first: bool = true;

    for (self.tabs.items) |tab| {
        if (tab.is_private) continue;
        const raw_url_trimmed = std.mem.trim(u8, tab.getUrl(), " \t\r\n");
        var pdf_src_buf: [MAX_URL_LEN]u8 = undefined;
        const effective_raw = if (std.mem.startsWith(u8, raw_url_trimmed, "zawra://pdf")) blk: {
            if (wpe.resolvePdfSourceUrl(raw_url_trimmed, &pdf_src_buf)) |src| {
                break :blk src;
            }
            std.debug.print("[ZAWRA-SESSION] Skipping unresolvable ephemeral PDF URL: {s}\n", .{raw_url_trimmed});
            continue;
        } else raw_url_trimmed;
        // Never persist credentials embedded in the URL (session:open_tabs
        // lands in BrowserDB). Fail closed on overflow: strip returns "".
        var url_buf: [MAX_URL_LEN]u8 = undefined;
        const raw_url = stripUrlUserinfo(effective_raw, &url_buf);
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

pub fn restoreSession(self: anytype) void {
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
        if (std.mem.startsWith(u8, url, "zawra://pdf")) {
            std.debug.print("[ZAWRA-SESSION] Skipping stale ephemeral PDF URL on restore: {s}\n", .{url});
            continue;
        }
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

pub fn getCookieImportStatus(self: anytype) []const u8 {
    return self.cookie_import_status_buf[0..self.cookie_import_status_len];
}

pub fn importCookiesFromBrowser(self: anytype, browser_id: u32) void {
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

pub fn refreshSettingsState(self: anytype) void {
    self.sieve_blocked_count = wpe.sieveGetBlockedCount();
    self.sieve_total_requests = wpe.sieveGetTotalRequests();
    const domain = getLastWebDomain(self);
    self.sieve_domain_enabled = if (domain.len > 0) wpe.sieveIsDomainEnabled(domain) else self.sieve_enabled;
    self.ui_dirty = true;
}

pub fn toggleSieveForLastDomain(self: anytype) void {
    const domain = getLastWebDomain(self);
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

pub fn toggleDarkMode(self: anytype) void {
    self.web_dark_mode = !self.web_dark_mode;
    wpe.setDarkMode(self.web_dark_mode);
    saveSetting("dark_mode", if (self.web_dark_mode) "1" else "0");
    self.ui_dirty = true;
}

pub fn setSearchEngine(self: anytype, engine: SearchEngine) void {
    self.search_engine = engine;
    saveSetting("search_engine", switch (engine) {
        .google => "google",
        .duckduckgo => "duckduckgo",
        .brave => "brave",
    });
    self.ui_dirty = true;
}

pub fn cycleSearchEngine(self: anytype) void {
    const next: SearchEngine = switch (self.search_engine) {
        .google => .duckduckgo,
        .duckduckgo => .brave,
        .brave => .google,
    };
    setSearchEngine(self, next);
}

pub const ZOOM_STORAGE_KEY: [*:0]const u8 = "zoom_overrides";
pub const PERMISSIONS_STORAGE_KEY: [*:0]const u8 = "site_permissions";

pub fn saveZoomOverrides(self: anytype) void {
    var buf_z: [4096:0]u8 = undefined;
    const serialized = self.zoom_store.serialize(buf_z[0..buf_z.len]);
    buf_z[serialized.len] = 0;
    const value: [:0]const u8 = buf_z[0..serialized.len :0];
    _ = settingSetStorage(ZOOM_STORAGE_KEY, value.ptr);
}

pub fn loadZoomOverrides(self: anytype) void {
    var out_len: usize = 0;
    const ptr = settingGetStorage(ZOOM_STORAGE_KEY, &out_len) orelse return;
    defer freeStorageBuffer(ptr, out_len);
    if (out_len == 0) return;
    _ = self.zoom_store.deserialize(ptr[0..out_len]);
}

pub fn savePermissions(self: anytype) void {
    var buf_z: [8192:0]u8 = undefined;
    const serialized = self.permission_store.serialize(buf_z[0..buf_z.len]);
    buf_z[serialized.len] = 0;
    const value: [:0]const u8 = buf_z[0..serialized.len :0];
    _ = settingSetStorage(PERMISSIONS_STORAGE_KEY, value.ptr);
}

pub fn loadPermissions(self: anytype) void {
    var out_len: usize = 0;
    const ptr = settingGetStorage(PERMISSIONS_STORAGE_KEY, &out_len) orelse return;
    defer freeStorageBuffer(ptr, out_len);
    if (out_len == 0) return;
    _ = self.permission_store.deserialize(ptr[0..out_len]);
}

test "zoom overrides save and load round-trip" {
    const session = @import("session.zig");
    storage_ffi.resetMockTier1Storage();
    defer storage_ffi.resetMockTier1Storage();

    const DummyState = struct {
        zoom_store: session.ZoomStore = .{},
    };

    var src = DummyState{};
    src.zoom_store.setZoom("https://a.example/page", 1.25);
    src.zoom_store.setZoom("https://b.example/path", 0.8);
    saveZoomOverrides(&src);

    var dst = DummyState{};
    loadZoomOverrides(&dst);
    try std.testing.expectEqual(@as(usize, 2), dst.zoom_store.count());
    try std.testing.expectApproxEqAbs(@as(f32, 1.25), dst.zoom_store.getZoom("https://a.example/other"), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), dst.zoom_store.getZoom("https://b.example/"), 0.01);
}

test "site permissions save and load round-trip" {
    const permissions = @import("../webview/permissions.zig");
    storage_ffi.resetMockTier1Storage();
    defer storage_ffi.resetMockTier1Storage();

    const DummyState = struct {
        permission_store: permissions.PermissionStore = .{},
    };

    var src = DummyState{};
    try std.testing.expect(src.permission_store.set("https://a.example", .camera, .allow));
    try std.testing.expect(src.permission_store.set("https://b.example", .microphone, .deny));
    savePermissions(&src);

    var dst = DummyState{};
    loadPermissions(&dst);
    try std.testing.expectEqual(@as(usize, 2), dst.permission_store.count());
    try std.testing.expectEqual(permissions.PermissionDecision.allow, dst.permission_store.lookup("https://a.example", .camera));
    try std.testing.expectEqual(permissions.PermissionDecision.deny, dst.permission_store.lookup("https://b.example", .microphone));
    try std.testing.expectEqual(permissions.PermissionDecision.prompt, dst.permission_store.lookup("https://a.example", .geolocation));
}
