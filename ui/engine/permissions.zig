//! Zawra Browser — Permissions, HTTP Auth, and TLS Error Prompt State
//!
//! Manages a fixed-capacity origin permission cache with tab-separated
//! serialization, plus bounded pending prompt slots for WebKit permission,
//! HTTP authentication, and TLS certificate error requests.
//! All `resolve`/`cancel` helpers accept optional C-ABI callback hooks and
//! degrade safely in headless unit tests when hooks or request pointers are null.

const std = @import("std");

pub const MAX_PERMISSION_ENTRIES: usize = 128;
pub const MAX_ORIGIN_LEN: usize = 256;
pub const MAX_HOST_LEN: usize = 256;
pub const MAX_REALM_LEN: usize = 256;
pub const MAX_URI_LEN: usize = 1024;

pub const UnrefFn = *const fn (?*anyopaque) callconv(.c) void;
pub const PermissionResolveFn = *const fn (?*anyopaque, bool) callconv(.c) void;
pub const AuthCancelFn = *const fn (?*anyopaque) callconv(.c) void;

const SpinLock = struct {
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    fn lock(self: *SpinLock) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
    fn unlock(self: *SpinLock) void {
        self.locked.store(false, .release);
    }
};

pub const PermissionKind = enum {
    geolocation,
    notifications,
    microphone,
    camera,
    clipboard,
    media_key_system,
    device_info,

    pub fn toString(self: PermissionKind) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(s: []const u8) ?PermissionKind {
        return std.meta.stringToEnum(PermissionKind, s);
    }
};

/// Classify a WebKit permission request GType name into a `PermissionKind`.
/// Defaults to `.geolocation` for unknown or unrecognized type names.
pub fn classifyPermissionTypeName(type_name: []const u8) PermissionKind {
    if (std.mem.eql(u8, type_name, "WebKitGeolocationPermissionRequest")) return .geolocation;
    if (std.mem.eql(u8, type_name, "WebKitNotificationPermissionRequest")) return .notifications;
    if (std.mem.eql(u8, type_name, "WebKitUserMediaPermissionRequest")) return .camera;
    if (std.mem.eql(u8, type_name, "WebKitClipboardPermissionRequest")) return .clipboard;
    if (std.mem.eql(u8, type_name, "WebKitMediaKeySystemPermissionRequest")) return .media_key_system;
    if (std.mem.eql(u8, type_name, "WebKitDeviceInfoPermissionRequest")) return .device_info;
    return .geolocation;
}

pub const PermissionDecision = enum {
    prompt,
    allow,
    deny,

    pub fn toString(self: PermissionDecision) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(s: []const u8) ?PermissionDecision {
        return std.meta.stringToEnum(PermissionDecision, s);
    }
};

const PermissionEntry = struct {
    in_use: bool = false,
    origin_len: usize = 0,
    origin: [MAX_ORIGIN_LEN]u8 = @splat(0),
    kind: PermissionKind = .geolocation,
    decision: PermissionDecision = .prompt,

    fn originSlice(self: *const PermissionEntry) []const u8 {
        return self.origin[0..@min(self.origin_len, self.origin.len)];
    }
};

fn hasControlOrTab(s: []const u8) bool {
    for (s) |ch| {
        if (ch == '\t' or ch == '\n' or ch == '\r' or ch == 0) return true;
    }
    return false;
}

fn copyBounded(dest: []u8, src: []const u8) usize {
    const len = @min(src.len, dest.len);
    if (len > 0) @memcpy(dest[0..len], src[0..len]);
    return len;
}

/// Fixed 128-entry `(origin, kind) -> decision` cache protected by a SpinLock.
pub const PermissionStore = struct {
    lock: SpinLock = .{},
    entries: [MAX_PERMISSION_ENTRIES]PermissionEntry = @splat(.{}),
    evict_cursor: usize = 0,

    pub fn lookup(self: *PermissionStore, origin: []const u8, kind: PermissionKind) PermissionDecision {
        if (origin.len == 0 or origin.len > MAX_ORIGIN_LEN) return .prompt;
        self.lock.lock();
        defer self.lock.unlock();

        for (&self.entries) |*entry| {
            if (entry.in_use and entry.kind == kind and std.mem.eql(u8, entry.originSlice(), origin)) {
                return entry.decision;
            }
        }
        return .prompt;
    }

    /// Store or update a decision for `(origin, kind)`.
    /// Setting `.prompt` clears the stored entry. Returns `false` for invalid origins.
    pub fn set(self: *PermissionStore, origin: []const u8, kind: PermissionKind, decision: PermissionDecision) bool {
        if (origin.len == 0 or origin.len > MAX_ORIGIN_LEN or hasControlOrTab(origin)) return false;
        self.lock.lock();
        defer self.lock.unlock();

        for (&self.entries) |*entry| {
            if (entry.in_use and entry.kind == kind and std.mem.eql(u8, entry.originSlice(), origin)) {
                if (decision == .prompt) {
                    entry.* = .{};
                } else {
                    entry.decision = decision;
                }
                return true;
            }
        }

        if (decision == .prompt) return true;

        for (&self.entries) |*entry| {
            if (!entry.in_use) {
                entry.* = .{};
                entry.in_use = true;
                entry.origin_len = copyBounded(&entry.origin, origin);
                entry.kind = kind;
                entry.decision = decision;
                return true;
            }
        }

        // Round-robin eviction when the 128-entry cache is full.
        const idx = self.evict_cursor % MAX_PERMISSION_ENTRIES;
        self.evict_cursor = (idx + 1) % MAX_PERMISSION_ENTRIES;
        var slot = &self.entries[idx];
        slot.* = .{};
        slot.in_use = true;
        slot.origin_len = copyBounded(&slot.origin, origin);
        slot.kind = kind;
        slot.decision = decision;
        return true;
    }

    /// Remove all stored decisions for `origin` and return how many were cleared.
    pub fn clearOrigin(self: *PermissionStore, origin: []const u8) usize {
        if (origin.len == 0 or origin.len > MAX_ORIGIN_LEN) return 0;
        self.lock.lock();
        defer self.lock.unlock();

        var cleared: usize = 0;
        for (&self.entries) |*entry| {
            if (entry.in_use and std.mem.eql(u8, entry.originSlice(), origin)) {
                entry.* = .{};
                cleared += 1;
            }
        }
        return cleared;
    }

    pub fn count(self: *PermissionStore) usize {
        self.lock.lock();
        defer self.lock.unlock();

        var total: usize = 0;
        for (&self.entries) |*entry| {
            if (entry.in_use) total += 1;
        }
        return total;
    }

    /// Serialize stored entries into `out_buf` as `<origin>\t<kind>\t<decision>\n`.
    /// Truncates gracefully at the last complete line that fits in `out_buf`.
    pub fn serialize(self: *PermissionStore, out_buf: []u8) []const u8 {
        self.lock.lock();
        defer self.lock.unlock();

        var pos: usize = 0;
        for (&self.entries) |*entry| {
            if (!entry.in_use) continue;
            const origin = entry.originSlice();
            const kind_s = entry.kind.toString();
            const dec_s = entry.decision.toString();
            const line_len = origin.len + 1 + kind_s.len + 1 + dec_s.len + 1;
            if (pos + line_len > out_buf.len) break;

            @memcpy(out_buf[pos .. pos + origin.len], origin);
            pos += origin.len;
            out_buf[pos] = '\t';
            pos += 1;
            @memcpy(out_buf[pos .. pos + kind_s.len], kind_s);
            pos += kind_s.len;
            out_buf[pos] = '\t';
            pos += 1;
            @memcpy(out_buf[pos .. pos + dec_s.len], dec_s);
            pos += dec_s.len;
            out_buf[pos] = '\n';
            pos += 1;
        }
        return out_buf[0..pos];
    }

    /// Replace store contents from serialized tab-separated lines.
    /// Malformed lines are safely skipped. Returns the number of valid entries loaded.
    pub fn deserialize(self: *PermissionStore, data: []const u8) usize {
        self.lock.lock();
        defer self.lock.unlock();

        self.entries = @splat(.{});
        self.evict_cursor = 0;

        var loaded: usize = 0;
        var skipped: usize = 0;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;

            var fields = std.mem.splitScalar(u8, line, '\t');
            const origin = fields.next() orelse {
                skipped += 1;
                continue;
            };
            const kind_s = fields.next() orelse {
                skipped += 1;
                continue;
            };
            const dec_s = fields.next() orelse {
                skipped += 1;
                continue;
            };
            if (fields.next() != null) {
                skipped += 1;
                continue;
            }

            if (origin.len == 0 or origin.len > MAX_ORIGIN_LEN or hasControlOrTab(origin)) {
                skipped += 1;
                continue;
            }
            const kind = PermissionKind.fromString(kind_s) orelse {
                skipped += 1;
                continue;
            };
            const decision = PermissionDecision.fromString(dec_s) orelse {
                skipped += 1;
                continue;
            };
            if (decision == .prompt) {
                skipped += 1;
                continue;
            }

            var updated = false;
            for (&self.entries) |*entry| {
                if (entry.in_use and entry.kind == kind and std.mem.eql(u8, entry.originSlice(), origin)) {
                    entry.decision = decision;
                    updated = true;
                    break;
                }
            }
            if (updated) continue;

            if (loaded >= MAX_PERMISSION_ENTRIES) break;
            for (&self.entries) |*entry| {
                if (!entry.in_use) {
                    entry.* = .{};
                    entry.in_use = true;
                    entry.origin_len = copyBounded(&entry.origin, origin);
                    entry.kind = kind;
                    entry.decision = decision;
                    loaded += 1;
                    break;
                }
            }
        }
        if (skipped > 0 and !@import("builtin").is_test) {
            std.debug.print("[ZAWRA-PERMS] Skipped {d} malformed/invalid line(s) while loading permissions\n", .{skipped});
        }
        return loaded;
    }
};

pub const PendingPermission = struct {
    in_use: bool = false,
    tab_id: u32 = 0,
    kind: PermissionKind = .geolocation,
    origin_len: usize = 0,
    origin: [MAX_ORIGIN_LEN]u8 = @splat(0),
    request_ptr: ?*anyopaque = null,

    pub fn originSlice(self: *const PendingPermission) []const u8 {
        return self.origin[0..@min(self.origin_len, self.origin.len)];
    }

    pub fn begin(
        self: *PendingPermission,
        tab_id: u32,
        kind: PermissionKind,
        origin: []const u8,
        request_ptr: ?*anyopaque,
    ) void {
        self.* = .{};
        self.in_use = true;
        self.tab_id = tab_id;
        self.kind = kind;
        self.origin_len = copyBounded(&self.origin, origin);
        self.request_ptr = request_ptr;
    }

    pub fn resolve(
        self: *PendingPermission,
        allow: bool,
        resolve_fn: ?PermissionResolveFn,
        unref_fn: ?UnrefFn,
    ) bool {
        if (!self.in_use) return false;
        const req = self.request_ptr;
        self.* = .{};

        if (req) |ptr| {
            if (resolve_fn) |cb| cb(ptr, allow);
            if (unref_fn) |unref| unref(ptr);
        }
        return true;
    }

    pub fn cancel(
        self: *PendingPermission,
        resolve_fn: ?PermissionResolveFn,
        unref_fn: ?UnrefFn,
    ) bool {
        return self.resolve(false, resolve_fn, unref_fn);
    }
};

pub const PendingAuth = struct {
    in_use: bool = false,
    tab_id: u32 = 0,
    host_len: usize = 0,
    host: [MAX_HOST_LEN]u8 = @splat(0),
    realm_len: usize = 0,
    realm: [MAX_REALM_LEN]u8 = @splat(0),
    port: u16 = 0,
    is_proxy: bool = false,
    request_ptr: ?*anyopaque = null,

    pub fn hostSlice(self: *const PendingAuth) []const u8 {
        return self.host[0..@min(self.host_len, self.host.len)];
    }

    pub fn realmSlice(self: *const PendingAuth) []const u8 {
        return self.realm[0..@min(self.realm_len, self.realm.len)];
    }

    pub fn begin(
        self: *PendingAuth,
        tab_id: u32,
        host: []const u8,
        realm: []const u8,
        port: u16,
        is_proxy: bool,
        request_ptr: ?*anyopaque,
    ) void {
        self.* = .{};
        self.in_use = true;
        self.tab_id = tab_id;
        self.host_len = copyBounded(&self.host, host);
        self.realm_len = copyBounded(&self.realm, realm);
        self.port = port;
        self.is_proxy = is_proxy;
        self.request_ptr = request_ptr;
    }

    pub fn resolve(self: *PendingAuth, unref_fn: ?UnrefFn) bool {
        if (!self.in_use) return false;
        const req = self.request_ptr;
        self.* = .{};

        if (req) |ptr| {
            if (unref_fn) |unref| unref(ptr);
        }
        return true;
    }

    pub fn cancel(
        self: *PendingAuth,
        cancel_fn: ?AuthCancelFn,
        unref_fn: ?UnrefFn,
    ) bool {
        if (!self.in_use) return false;
        const req = self.request_ptr;
        self.* = .{};

        if (req) |ptr| {
            if (cancel_fn) |cb| cb(ptr);
            if (unref_fn) |unref| unref(ptr);
        }
        return true;
    }
};

pub const PendingTlsError = struct {
    in_use: bool = false,
    tab_id: u32 = 0,
    host_len: usize = 0,
    host: [MAX_HOST_LEN]u8 = @splat(0),
    uri_len: usize = 0,
    uri: [MAX_URI_LEN]u8 = @splat(0),
    tls_errors: u32 = 0,
    certificate_ptr: ?*anyopaque = null,

    pub fn hostSlice(self: *const PendingTlsError) []const u8 {
        return self.host[0..@min(self.host_len, self.host.len)];
    }

    pub fn uriSlice(self: *const PendingTlsError) []const u8 {
        return self.uri[0..@min(self.uri_len, self.uri.len)];
    }

    pub fn beginWithCert(
        self: *PendingTlsError,
        tab_id: u32,
        host: []const u8,
        uri: []const u8,
        tls_errors: u32,
        cert_ptr: ?*anyopaque,
    ) void {
        self.* = .{};
        self.in_use = true;
        self.tab_id = tab_id;
        self.host_len = copyBounded(&self.host, host);
        self.uri_len = copyBounded(&self.uri, uri);
        self.tls_errors = tls_errors;
        self.certificate_ptr = cert_ptr;
    }

    pub fn begin(
        self: *PendingTlsError,
        tab_id: u32,
        host: []const u8,
        uri: []const u8,
        tls_errors: u32,
    ) void {
        self.beginWithCert(tab_id, host, uri, tls_errors, null);
    }

    pub fn resolveWithUnref(self: *PendingTlsError, unref_fn: ?UnrefFn) bool {
        if (!self.in_use) return false;
        const cert = self.certificate_ptr;
        self.* = .{};
        if (cert) |ptr| {
            if (unref_fn) |unref| unref(ptr);
        }
        return true;
    }

    pub fn resolve(self: *PendingTlsError) bool {
        return self.resolveWithUnref(null);
    }

    pub fn cancel(self: *PendingTlsError) bool {
        return self.resolve();
    }
};

test "permissions: lookup, set, update, and prompt removal" {
    var store: PermissionStore = .{};
    try std.testing.expectEqual(PermissionDecision.prompt, store.lookup("https://example.com", .geolocation));

    try std.testing.expect(store.set("https://example.com", .geolocation, .allow));
    try std.testing.expect(store.set("https://example.com", .camera, .deny));
    try std.testing.expectEqual(PermissionDecision.allow, store.lookup("https://example.com", .geolocation));
    try std.testing.expectEqual(PermissionDecision.deny, store.lookup("https://example.com", .camera));
    try std.testing.expectEqual(PermissionDecision.prompt, store.lookup("https://example.com", .microphone));
    try std.testing.expectEqual(@as(usize, 2), store.count());

    // Update existing decision
    try std.testing.expect(store.set("https://example.com", .geolocation, .deny));
    try std.testing.expectEqual(PermissionDecision.deny, store.lookup("https://example.com", .geolocation));
    try std.testing.expectEqual(@as(usize, 2), store.count());

    // Resetting to .prompt removes the entry
    try std.testing.expect(store.set("https://example.com", .geolocation, .prompt));
    try std.testing.expectEqual(PermissionDecision.prompt, store.lookup("https://example.com", .geolocation));
    try std.testing.expectEqual(@as(usize, 1), store.count());

    // Invalid origins are rejected
    try std.testing.expect(!store.set("", .clipboard, .allow));
    try std.testing.expect(!store.set("https://bad\torigin.example", .clipboard, .allow));
}

test "permissions: serialize/deserialize roundtrip and origin clearing" {
    var store: PermissionStore = .{};
    try std.testing.expect(store.set("https://a.example", .notifications, .allow));
    try std.testing.expect(store.set("https://a.example", .microphone, .deny));
    try std.testing.expect(store.set("https://b.example", .device_info, .allow));

    var buf: [4096]u8 = undefined;
    const serialized = store.serialize(&buf);
    try std.testing.expect(serialized.len > 0);

    var restored: PermissionStore = .{};
    const loaded = restored.deserialize(serialized);
    try std.testing.expectEqual(@as(usize, 3), loaded);
    try std.testing.expectEqual(PermissionDecision.allow, restored.lookup("https://a.example", .notifications));
    try std.testing.expectEqual(PermissionDecision.deny, restored.lookup("https://a.example", .microphone));
    try std.testing.expectEqual(PermissionDecision.allow, restored.lookup("https://b.example", .device_info));

    const cleared = restored.clearOrigin("https://a.example");
    try std.testing.expectEqual(@as(usize, 2), cleared);
    try std.testing.expectEqual(PermissionDecision.prompt, restored.lookup("https://a.example", .notifications));
    try std.testing.expectEqual(PermissionDecision.prompt, restored.lookup("https://a.example", .microphone));
    try std.testing.expectEqual(PermissionDecision.allow, restored.lookup("https://b.example", .device_info));
    try std.testing.expectEqual(@as(usize, 1), restored.count());
}

test "permissions: malformed deserialization skips bad lines safely" {
    var store: PermissionStore = .{};
    var overlong: [MAX_ORIGIN_LEN + 10]u8 = @splat('x');
    var input_buf: [1024]u8 = undefined;
    const payload = try std.fmt.bufPrint(
        &input_buf,
        "\n" ++
            "missing_tabs\n" ++
            "https://ok.example\tunknown_kind\tallow\n" ++
            "https://ok.example\tcamera\tmaybe\n" ++
            "https://ok.example\tcamera\tprompt\n" ++
            "https://ok.example\tcamera\tallow\textra\n" ++
            "{s}\tcamera\tallow\n" ++
            "\tcamera\tallow\n" ++
            "https://good.example\tmedia_key_system\tallow\r\n" ++
            "https://good2.example\tclipboard\tdeny\n",
        .{overlong[0..]},
    );

    const loaded = store.deserialize(payload);
    try std.testing.expectEqual(@as(usize, 2), loaded);
    try std.testing.expectEqual(PermissionDecision.allow, store.lookup("https://good.example", .media_key_system));
    try std.testing.expectEqual(PermissionDecision.deny, store.lookup("https://good2.example", .clipboard));
}

test "permissions: pending permission, auth, and TLS lifecycle" {
    const Hooks = struct {
        var perm_calls: usize = 0;
        var last_allow: bool = false;
        var auth_cancel_calls: usize = 0;
        var unref_calls: usize = 0;

        fn onPerm(_: ?*anyopaque, allow: bool) callconv(.c) void {
            perm_calls += 1;
            last_allow = allow;
        }
        fn onAuthCancel(_: ?*anyopaque) callconv(.c) void {
            auth_cancel_calls += 1;
        }
        fn onUnref(_: ?*anyopaque) callconv(.c) void {
            unref_calls += 1;
        }
    };

    var dummy: u8 = 0;

    // PendingPermission with hooks
    var perm: PendingPermission = .{};
    try std.testing.expect(!perm.resolve(true, Hooks.onPerm, Hooks.onUnref));
    perm.begin(3, .camera, "https://meet.example", @ptrCast(&dummy));
    try std.testing.expect(perm.in_use);
    try std.testing.expectEqual(@as(u32, 3), perm.tab_id);
    try std.testing.expectEqualStrings("https://meet.example", perm.originSlice());
    try std.testing.expect(perm.resolve(true, Hooks.onPerm, Hooks.onUnref));
    try std.testing.expect(!perm.in_use);
    try std.testing.expectEqual(@as(usize, 1), Hooks.perm_calls);
    try std.testing.expect(Hooks.last_allow);
    try std.testing.expectEqual(@as(usize, 1), Hooks.unref_calls);

    // PendingPermission headless (null request & callbacks)
    perm.begin(4, .microphone, "https://voice.example", null);
    try std.testing.expect(perm.cancel(null, null));
    try std.testing.expect(!perm.in_use);

    // PendingAuth cancel & resolve
    var auth: PendingAuth = .{};
    auth.begin(5, "proxy.example", "Corp", 8080, true, @ptrCast(&dummy));
    try std.testing.expect(auth.in_use);
    try std.testing.expectEqualStrings("proxy.example", auth.hostSlice());
    try std.testing.expectEqualStrings("Corp", auth.realmSlice());
    try std.testing.expectEqual(@as(u16, 8080), auth.port);
    try std.testing.expect(auth.is_proxy);
    try std.testing.expect(auth.cancel(Hooks.onAuthCancel, Hooks.onUnref));
    try std.testing.expect(!auth.in_use);
    try std.testing.expectEqual(@as(usize, 1), Hooks.auth_cancel_calls);
    try std.testing.expectEqual(@as(usize, 2), Hooks.unref_calls);

    auth.begin(5, "intranet.example", "Admin", 443, false, @ptrCast(&dummy));
    try std.testing.expect(auth.resolve(Hooks.onUnref));
    try std.testing.expect(!auth.in_use);
    try std.testing.expectEqual(@as(usize, 3), Hooks.unref_calls);

    // PendingTlsError lifecycle
    var tls: PendingTlsError = .{};
    try std.testing.expect(!tls.resolve());
    tls.begin(7, "expired.example", "https://expired.example/login", 0x02);
    try std.testing.expect(tls.in_use);
    try std.testing.expectEqual(@as(u32, 7), tls.tab_id);
    try std.testing.expectEqualStrings("expired.example", tls.hostSlice());
    try std.testing.expectEqualStrings("https://expired.example/login", tls.uriSlice());
    try std.testing.expectEqual(@as(u32, 0x02), tls.tls_errors);
    try std.testing.expect(tls.cancel());
    try std.testing.expect(!tls.in_use);
}

test "permissions: classifyPermissionTypeName maps known GType names and defaults unknown" {
    try std.testing.expectEqual(PermissionKind.geolocation, classifyPermissionTypeName("WebKitGeolocationPermissionRequest"));
    try std.testing.expectEqual(PermissionKind.notifications, classifyPermissionTypeName("WebKitNotificationPermissionRequest"));
    try std.testing.expectEqual(PermissionKind.camera, classifyPermissionTypeName("WebKitUserMediaPermissionRequest"));
    try std.testing.expectEqual(PermissionKind.clipboard, classifyPermissionTypeName("WebKitClipboardPermissionRequest"));
    try std.testing.expectEqual(PermissionKind.media_key_system, classifyPermissionTypeName("WebKitMediaKeySystemPermissionRequest"));
    try std.testing.expectEqual(PermissionKind.device_info, classifyPermissionTypeName("WebKitDeviceInfoPermissionRequest"));
    try std.testing.expectEqual(PermissionKind.geolocation, classifyPermissionTypeName("WebKitUnknownPermissionRequest"));
    try std.testing.expectEqual(PermissionKind.geolocation, classifyPermissionTypeName(""));
}

test "permissions: PendingTlsError beginWithCert and resolveWithUnref" {
    const Hooks = struct {
        var unref_calls: usize = 0;
        var last_ptr: ?*anyopaque = null;
        fn onUnref(ptr: ?*anyopaque) callconv(.c) void {
            unref_calls += 1;
            last_ptr = ptr;
        }
    };

    var dummy_cert: u8 = 0;
    const cert_ptr: ?*anyopaque = @ptrCast(&dummy_cert);

    var tls: PendingTlsError = .{};
    try std.testing.expect(!tls.resolveWithUnref(Hooks.onUnref));
    try std.testing.expectEqual(@as(usize, 0), Hooks.unref_calls);

    tls.beginWithCert(9, "selfsigned.example", "https://selfsigned.example/", 0x01, cert_ptr);
    try std.testing.expect(tls.in_use);
    try std.testing.expectEqual(@as(u32, 9), tls.tab_id);
    try std.testing.expectEqualStrings("selfsigned.example", tls.hostSlice());
    try std.testing.expectEqualStrings("https://selfsigned.example/", tls.uriSlice());
    try std.testing.expectEqual(@as(u32, 0x01), tls.tls_errors);
    try std.testing.expectEqual(cert_ptr, tls.certificate_ptr);

    try std.testing.expect(tls.resolveWithUnref(Hooks.onUnref));
    try std.testing.expect(!tls.in_use);
    try std.testing.expectEqual(@as(?*anyopaque, null), tls.certificate_ptr);
    try std.testing.expectEqual(@as(usize, 1), Hooks.unref_calls);
    try std.testing.expectEqual(cert_ptr, Hooks.last_ptr);

    // begin() delegates with null cert_ptr and does not invoke unref
    tls.begin(10, "expired2.example", "https://expired2.example/", 0x02);
    try std.testing.expectEqual(@as(?*anyopaque, null), tls.certificate_ptr);
    try std.testing.expect(tls.resolveWithUnref(Hooks.onUnref));
    try std.testing.expectEqual(@as(usize, 1), Hooks.unref_calls);
}
