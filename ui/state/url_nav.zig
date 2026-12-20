const std = @import("std");
const url_util = @import("../url_util.zig");
const types = @import("types.zig");

const SearchEngine = types.SearchEngine;
const warnUrlTruncation = types.warnUrlTruncation;

pub fn isStartPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    return std.mem.eql(u8, trimmed, "zawra://start") or
        std.mem.eql(u8, trimmed, "about:blank") or
        trimmed.len == 0;
}

pub fn isHistoryPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    return std.mem.eql(u8, trimmed, "zawra://history");
}

pub fn isBookmarksPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    return std.mem.eql(u8, trimmed, "zawra://bookmarks");
}

pub fn isDownloadsPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    return std.mem.eql(u8, trimmed, "zawra://downloads");
}

pub fn isSettingsPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    return std.mem.eql(u8, trimmed, "zawra://settings");
}

pub fn extractHost(url: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    if (isInternalPage(trimmed)) return "";
    var rest = trimmed;
    if (std.mem.startsWith(u8, rest, "https://")) {
        rest = rest[8..];
    } else if (std.mem.startsWith(u8, rest, "http://")) {
        rest = rest[7..];
    } else {
        return "";
    }
    var end: usize = rest.len;
    for (rest, 0..) |ch, idx| {
        if (ch == '/' or ch == '?' or ch == '#' or ch == ':') {
            end = idx;
            break;
        }
    }
    return rest[0..end];
}

pub fn isPdfViewerPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    return std.mem.startsWith(u8, trimmed, "zawra://pdf");
}

pub fn isInternalPage(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    if (trimmed.len == 0) return true;
    if (std.mem.eql(u8, trimmed, "about:blank")) return true;
    if (std.mem.startsWith(u8, trimmed, "zawra://")) return true;
    return false;
}

/// True for native Vulkan-rendered shell pages (hides WPE subsurface).
/// False for WebKit-backed internal schemes such as `zawra://pdf`.
pub fn isNativeInternalPage(url: []const u8) bool {
    return isInternalPage(url) and !isPdfViewerPage(url);
}

/// Return the byte offset of the '@' that terminates the RFC 3986 userinfo
/// component of `url`, or null when it has none.
pub const findUrlUserinfoEnd = url_util.findUrlUserinfoEnd;

/// Strip the RFC 3986 userinfo component (credentials) from `url`.
pub const stripUrlUserinfo = url_util.stripUrlUserinfo;

pub fn hasCommonFileExtension(token: []const u8) bool {
    const dot_idx = std.mem.lastIndexOfScalar(u8, token, '.') orelse return false;
    const ext = token[dot_idx..];
    const file_exts = [_][]const u8{
        ".png",  ".jpg",  ".jpeg", ".gif", ".webp", ".svg", ".ico",
        ".pdf",  ".zip",  ".tar",  ".gz",  ".txt",  ".md",  ".rs",
        ".zig",  ".c",    ".cpp",  ".h",   ".py",   ".js",  ".ts",
        ".json", ".toml", ".html", ".css", ".mp3",  ".mp4", ".wav",
    };
    for (file_exts) |candidate| {
        if (std.ascii.eqlIgnoreCase(ext, candidate)) return true;
    }
    return false;
}

pub fn hasPreservedUrlScheme(input: []const u8) bool {
    const schemes = [_][]const u8{
        "http://",
        "https://",
        "file://",
        "data:",
        "about:",
        "blob:",
        "view-source:",
        "zawra:",
    };
    for (schemes) |scheme| {
        if (input.len >= scheme.len and std.ascii.eqlIgnoreCase(input[0..scheme.len], scheme)) {
            return true;
        }
    }
    return false;
}

pub fn normaliseSearchOrUrl(buf: []u8, input: []const u8, engine: SearchEngine) []const u8 {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len == 0) return "";

    if (hasPreservedUrlScheme(trimmed)) {
        warnUrlTruncation("normaliseSearchOrUrl (preserved scheme)", trimmed.len, buf.len);
        const copy_len = @min(trimmed.len, buf.len);
        @memcpy(buf[0..copy_len], trimmed[0..copy_len]);
        return buf[0..copy_len];
    }

    const has_space = std.mem.indexOfScalar(u8, trimmed, ' ') != null;
    const has_dot = std.mem.indexOfScalar(u8, trimmed, '.') != null;
    const has_slash = std.mem.indexOfScalar(u8, trimmed, '/') != null;
    const is_bare_file = !has_slash and hasCommonFileExtension(trimmed);

    if (!has_space and has_dot and !is_bare_file) {
        const prefix = "https://";
        warnUrlTruncation("normaliseSearchOrUrl (bare domain)", prefix.len + trimmed.len, buf.len);
        if (buf.len < prefix.len) {
            const n = @min(prefix.len, buf.len);
            @memcpy(buf[0..n], prefix[0..n]);
            return buf[0..n];
        }
        const copy_len = @min(trimmed.len, buf.len - prefix.len);
        @memcpy(buf[0..prefix.len], prefix);
        @memcpy(buf[prefix.len .. prefix.len + copy_len], trimmed[0..copy_len]);
        return buf[0 .. prefix.len + copy_len];
    }

    const prefix = switch (engine) {
        .google => "https://www.google.com/search?q=",
        .duckduckgo => "https://duckduckgo.com/?q=",
        .brave => "https://search.brave.com/search?q=",
    };
    warnUrlTruncation("normaliseSearchOrUrl (search query)", prefix.len + trimmed.len, buf.len);
    if (buf.len < prefix.len) {
        const n = @min(prefix.len, buf.len);
        @memcpy(buf[0..n], prefix[0..n]);
        return buf[0..n];
    }
    var out_idx: usize = 0;
    @memcpy(buf[0..prefix.len], prefix);
    out_idx += prefix.len;

    for (trimmed) |ch| {
        if (out_idx >= buf.len) break;
        if (ch == ' ') {
            buf[out_idx] = '+';
            out_idx += 1;
        } else {
            buf[out_idx] = ch;
            out_idx += 1;
        }
    }
    return buf[0..out_idx];
}

pub fn normaliseUrlBuf(buf: []u8, input: []const u8) []const u8 {
    return normaliseSearchOrUrl(buf, input, .duckduckgo);
}
