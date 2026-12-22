//! Zawra Browser — Print, View-Source, Auth Credentials & Fullscreen Primitives
//!
//! Standalone pure-Zig module (depends only on `std`) providing bounded,
//! allocation-free helpers for:
//! - Building safe `view-source:` URLs
//! - Managing HTTP authentication credential input buffers (with zeroization)
//! - Tracking fullscreen transitions and restoring sidebar collapse state
//! - Sanitizing PDF export filenames

const std = @import("std");

const view_source_prefix = "view-source:";
const pdf_extension = ".pdf";
const max_pdf_stem_len: usize = 120;
const default_pdf_stem = "page";

fn hasControlBytes(bytes: []const u8) bool {
    for (bytes) |b| {
        if (b < 0x20 or b == 0x7f) return true;
    }
    return false;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn isAllowedViewSourceUrl(url: []const u8) bool {
    if (url.len == 0) return false;
    if (hasControlBytes(url)) return false;

    if (startsWithIgnoreCase(url, "http://")) return url.len > "http://".len;
    if (startsWithIgnoreCase(url, "https://")) return url.len > "https://".len;
    if (startsWithIgnoreCase(url, "file://")) return url.len > "file://".len;

    return false;
}

/// Builds a `view-source:<url>` URL into `out_buf`.
///
/// Accepts `http://`, `https://`, and `file://` URLs (case-insensitive scheme).
/// Rejects empty strings, `view-source:`, `zawra://`, `about:`, other schemes,
/// and any ASCII control bytes (`< 0x20` or `0x7f`).
/// Returns `null` if the URL is rejected or `out_buf` is too small.
pub fn buildViewSourceUrl(url: []const u8, out_buf: []u8) ?[]const u8 {
    if (!isAllowedViewSourceUrl(url)) return null;

    const total_len = view_source_prefix.len + url.len;
    if (total_len > out_buf.len) return null;

    @memcpy(out_buf[0..view_source_prefix.len], view_source_prefix);
    @memcpy(out_buf[view_source_prefix.len..total_len], url);
    return out_buf[0..total_len];
}

pub const AuthField = enum {
    username,
    password,
};

pub const AuthCredentialsInput = struct {
    username_buf: [128]u8 = @splat(0),
    username_len: usize = 0,
    password_buf: [128]u8 = @splat(0),
    password_len: usize = 0,
    active_field: AuthField = .username,

    pub fn username(self: *const AuthCredentialsInput) []const u8 {
        return self.username_buf[0..self.username_len];
    }

    pub fn password(self: *const AuthCredentialsInput) []const u8 {
        return self.password_buf[0..self.password_len];
    }

    /// Appends a single non-control byte to the active credential field.
    /// Bytes are ignored if `ch` is an ASCII control byte or the buffer is full.
    pub fn appendChar(self: *AuthCredentialsInput, ch: u8) void {
        if (ch < 0x20 or ch == 0x7f) return;

        switch (self.active_field) {
            .username => {
                if (self.username_len >= self.username_buf.len) return;
                self.username_buf[self.username_len] = ch;
                self.username_len += 1;
            },
            .password => {
                if (self.password_len >= self.password_buf.len) return;
                self.password_buf[self.password_len] = ch;
                self.password_len += 1;
            },
        }
    }

    /// Removes the last UTF-8 codepoint (or single trailing byte) from the active field.
    /// Zeroes removed bytes in the password buffer.
    pub fn backspace(self: *AuthCredentialsInput) void {
        switch (self.active_field) {
            .username => {
                if (self.username_len == 0) return;
                var new_len = self.username_len - 1;
                while (new_len > 0 and (self.username_buf[new_len] & 0xc0) == 0x80) {
                    new_len -= 1;
                }
                @memset(self.username_buf[new_len..self.username_len], 0);
                self.username_len = new_len;
            },
            .password => {
                if (self.password_len == 0) return;
                var new_len = self.password_len - 1;
                while (new_len > 0 and (self.password_buf[new_len] & 0xc0) == 0x80) {
                    new_len -= 1;
                }
                @memset(self.password_buf[new_len..self.password_len], 0);
                self.password_len = new_len;
            },
        }
    }

    pub fn toggleField(self: *AuthCredentialsInput) void {
        self.active_field = switch (self.active_field) {
            .username => .password,
            .password => .username,
        };
    }

    /// Clears both credential fields and explicitly zeroes the password buffer.
    pub fn clear(self: *AuthCredentialsInput) void {
        @memset(&self.password_buf, 0);
        self.password_len = 0;
        @memset(&self.username_buf, 0);
        self.username_len = 0;
        self.active_field = .username;
    }
};

pub const FullscreenState = struct {
    is_fullscreen: bool = false,
    saved_sidebar_collapsed: bool = false,

    /// Enters fullscreen mode. Saves `current_sidebar_collapsed` only on the
    /// initial transition into fullscreen so repeated calls preserve the
    /// pre-fullscreen sidebar state. Returns `true` to indicate the sidebar
    /// should be collapsed.
    pub fn enter(self: *FullscreenState, current_sidebar_collapsed: bool) bool {
        if (!self.is_fullscreen) {
            self.saved_sidebar_collapsed = current_sidebar_collapsed;
            self.is_fullscreen = true;
        }
        return true;
    }

    /// Exits fullscreen mode and returns the saved sidebar collapsed state,
    /// or `null` if not currently in fullscreen.
    pub fn exit(self: *FullscreenState) ?bool {
        if (!self.is_fullscreen) return null;
        self.is_fullscreen = false;
        return self.saved_sidebar_collapsed;
    }
};

fn extractHost(url: []const u8) []const u8 {
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |scheme_end| {
        rest = rest[scheme_end + 3 ..];
    } else {
        return "";
    }

    // Strip userinfo if present.
    if (std.mem.indexOfAny(u8, rest, "/?#")) |authority_end| {
        rest = rest[0..authority_end];
    }
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at_idx| {
        rest = rest[at_idx + 1 ..];
    }

    // Strip port if not IPv6 bracketed literal.
    if (rest.len > 0 and rest[0] == '[') {
        if (std.mem.indexOfScalar(u8, rest, ']')) |close_idx| {
            return rest[1..close_idx];
        }
        return rest;
    }
    if (std.mem.indexOfScalar(u8, rest, ':')) |colon_idx| {
        rest = rest[0..colon_idx];
    }
    return rest;
}

fn isUnsafeFilenameChar(ch: u8) bool {
    if (ch < 0x20 or ch == 0x7f) return true;
    return switch (ch) {
        '/', '\\', ':', '*', '?', '"', '<', '>', '|', '$', '`', ';', '&', '(', ')', '\'', '!', '#', '%', '@', '=', '+', ',', '[', ']', '{', '}', '~', '^' => true,
        else => false,
    };
}

fn writeSanitizedStem(raw: []const u8, out_buf: []u8, max_len: usize) usize {
    var written: usize = 0;
    var pending_sep = false;

    for (raw) |ch| {
        if (written >= max_len) break;

        if (isUnsafeFilenameChar(ch)) {
            if (written > 0) pending_sep = true;
            continue;
        }

        if (ch == ' ' or ch == '\t') {
            if (written > 0) pending_sep = true;
            continue;
        }

        // Avoid leading dots or consecutive dots that could form `.` or `..`.
        if (ch == '.' and (written == 0 or out_buf[written - 1] == '.')) {
            continue;
        }

        if (ch == '-' or ch == '_') {
            if (written > 0) pending_sep = true;
            continue;
        }

        if (pending_sep) {
            if (written + 1 >= max_len) break;
            out_buf[written] = '_';
            written += 1;
            pending_sep = false;
        }

        if (written >= max_len) break;
        out_buf[written] = ch;
        written += 1;
    }

    // Trim trailing dots or underscores.
    while (written > 0 and (out_buf[written - 1] == '.' or out_buf[written - 1] == '_')) {
        written -= 1;
    }
    return written;
}

/// Builds a safe `<name>.pdf` filename into `out_buf` from `title` (falling
/// back to the URL host, then `"page"`). Strips path separators, ASCII control
/// bytes, and shell metacharacters, and clamps length to fit `out_buf`.
pub fn sanitizePdfExportName(title: []const u8, url: []const u8, out_buf: []u8) []const u8 {
    if (out_buf.len <= pdf_extension.len) {
        if (out_buf.len == 0) return "";
        const n = @min(out_buf.len, pdf_extension.len);
        @memcpy(out_buf[0..n], pdf_extension[0..n]);
        return out_buf[0..n];
    }

    const max_stem = @min(out_buf.len - pdf_extension.len, max_pdf_stem_len);

    var stem_len = writeSanitizedStem(title, out_buf, max_stem);
    if (stem_len == 0) {
        const host = extractHost(url);
        stem_len = writeSanitizedStem(host, out_buf, max_stem);
    }
    if (stem_len == 0) {
        const fallback_len = @min(default_pdf_stem.len, max_stem);
        @memcpy(out_buf[0..fallback_len], default_pdf_stem[0..fallback_len]);
        stem_len = fallback_len;
    }

    @memcpy(out_buf[stem_len .. stem_len + pdf_extension.len], pdf_extension);
    return out_buf[0 .. stem_len + pdf_extension.len];
}

test "buildViewSourceUrl accepts http, https, file case-insensitively" {
    var buf: [256]u8 = @splat(0);

    const http_res = buildViewSourceUrl("http://example.com/a?b=1", &buf);
    try std.testing.expectEqualStrings("view-source:http://example.com/a?b=1", http_res.?);

    const https_res = buildViewSourceUrl("HTTPS://Example.COM/page", &buf);
    try std.testing.expectEqualStrings("view-source:HTTPS://Example.COM/page", https_res.?);

    const file_res = buildViewSourceUrl("File:///tmp/index.html", &buf);
    try std.testing.expectEqualStrings("view-source:File:///tmp/index.html", file_res.?);
}

test "buildViewSourceUrl rejects disallowed schemes, empty, controls, and small buf" {
    var buf: [256]u8 = @splat(0);

    try std.testing.expect(buildViewSourceUrl("", &buf) == null);
    try std.testing.expect(buildViewSourceUrl("http://", &buf) == null);
    try std.testing.expect(buildViewSourceUrl("https://", &buf) == null);
    try std.testing.expect(buildViewSourceUrl("file://", &buf) == null);
    try std.testing.expect(buildViewSourceUrl("view-source:https://example.com", &buf) == null);
    try std.testing.expect(buildViewSourceUrl("VIEW-SOURCE:https://example.com", &buf) == null);
    try std.testing.expect(buildViewSourceUrl("zawra://settings", &buf) == null);
    try std.testing.expect(buildViewSourceUrl("about:blank", &buf) == null);
    try std.testing.expect(buildViewSourceUrl("javascript:alert(1)", &buf) == null);
    try std.testing.expect(buildViewSourceUrl("https://example.com/\nfoo", &buf) == null);
    try std.testing.expect(buildViewSourceUrl("https://example.com/\x00bar", &buf) == null);
    try std.testing.expect(buildViewSourceUrl("https://example.com/\x7fbaz", &buf) == null);

    var tiny: [16]u8 = @splat(0);
    try std.testing.expect(buildViewSourceUrl("https://example.com", &tiny) == null);
}

test "AuthCredentialsInput input, toggle, utf8 backspace, clamp, and clear zeroization" {
    var creds: AuthCredentialsInput = .{};
    try std.testing.expectEqual(AuthField.username, creds.active_field);
    try std.testing.expectEqualStrings("", creds.username());
    try std.testing.expectEqualStrings("", creds.password());

    // Append username including ignored control char.
    for ("alice\n\x7f") |ch| creds.appendChar(ch);
    try std.testing.expectEqualStrings("alice", creds.username());

    // UTF-8 multi-byte backspace ("é" = 0xC3 0xA9).
    creds.appendChar(0xC3);
    creds.appendChar(0xA9);
    try std.testing.expectEqual(@as(usize, 7), creds.username_len);
    creds.backspace();
    try std.testing.expectEqualStrings("alice", creds.username());

    // Toggle to password and append secret.
    creds.toggleField();
    try std.testing.expectEqual(AuthField.password, creds.active_field);
    for ("s3cr3t!") |ch| creds.appendChar(ch);
    try std.testing.expectEqualStrings("s3cr3t!", creds.password());

    // Backspace zeroes removed byte in password buffer.
    creds.backspace();
    try std.testing.expectEqualStrings("s3cr3t", creds.password());
    try std.testing.expectEqual(@as(u8, 0), creds.password_buf[6]);

    // Clear zeroes entire password buffer and resets fields.
    creds.clear();
    try std.testing.expectEqualStrings("", creds.username());
    try std.testing.expectEqualStrings("", creds.password());
    try std.testing.expectEqual(AuthField.username, creds.active_field);
    for (creds.password_buf) |b| {
        try std.testing.expectEqual(@as(u8, 0), b);
    }

    // Verify bounded capacity at 128 bytes.
    creds.toggleField();
    var i: usize = 0;
    while (i < 150) : (i += 1) {
        creds.appendChar('x');
    }
    try std.testing.expectEqual(@as(usize, 128), creds.password_len);
}

test "FullscreenState saves and restores sidebar collapsed state" {
    var fs: FullscreenState = .{};
    try std.testing.expect(!fs.is_fullscreen);
    try std.testing.expect(fs.exit() == null);

    // Enter from expanded sidebar (false).
    try std.testing.expect(fs.enter(false));
    try std.testing.expect(fs.is_fullscreen);
    try std.testing.expect(!fs.saved_sidebar_collapsed);

    // Re-entering while already fullscreen preserves original saved state.
    try std.testing.expect(fs.enter(true));
    try std.testing.expect(fs.is_fullscreen);
    try std.testing.expect(!fs.saved_sidebar_collapsed);

    // Exit restores false.
    try std.testing.expectEqual(@as(?bool, false), fs.exit());
    try std.testing.expect(!fs.is_fullscreen);
    try std.testing.expect(fs.exit() == null);

    // Enter from collapsed sidebar (true) and exit restores true.
    try std.testing.expect(fs.enter(true));
    try std.testing.expectEqual(@as(?bool, true), fs.exit());
}

test "sanitizePdfExportName strips unsafe chars, handles fallbacks, and clamps length" {
    var buf: [256]u8 = @splat(0);

    try std.testing.expectEqualStrings(
        "My_Report_2026.pdf",
        sanitizePdfExportName("My Report 2026", "https://example.com", &buf),
    );

    try std.testing.expectEqualStrings(
        "etc_passwd.pdf",
        sanitizePdfExportName("../../etc/passwd", "https://example.com", &buf),
    );

    try std.testing.expectEqualStrings(
        "hello_world_rm_rf.pdf",
        sanitizePdfExportName("hello;world$(rm -rf)/", "https://example.com", &buf),
    );

    // Empty title falls back to URL host.
    try std.testing.expectEqualStrings(
        "docs.example.org.pdf",
        sanitizePdfExportName("", "https://docs.example.org:8443/guide?a=1", &buf),
    );

    // Both empty/invalid fall back to page.pdf.
    try std.testing.expectEqualStrings(
        "page.pdf",
        sanitizePdfExportName("///;;;...", "about:blank", &buf),
    );

    // Long title clamped to max_pdf_stem_len + ".pdf".
    const long_title: [200]u8 = @splat('a');
    const clamped = sanitizePdfExportName(&long_title, "https://example.com", &buf);
    try std.testing.expectEqual(max_pdf_stem_len + pdf_extension.len, clamped.len);
    try std.testing.expect(std.mem.endsWith(u8, clamped, ".pdf"));

    // Small output buffer still returns valid clamped ".pdf".
    var small: [12]u8 = @splat(0);
    const small_res = sanitizePdfExportName("VeryLongTitleHere", "https://example.com", &small);
    try std.testing.expectEqualStrings("VeryLong.pdf", small_res);
}
