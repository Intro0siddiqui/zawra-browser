//! URL helpers shared by the shell state (state.zig) and the WPE bridge
//! (webview.zig): stripping RFC 3986 userinfo (credentials) before a URL is
//! logged, recorded in history, or persisted.

const std = @import("std");

/// Return the byte offset of the '@' that terminates the RFC 3986 userinfo
/// component of `url`, or null when it has none.
///
/// The authority starts after the first "://" and ends at the first '/',
/// '?' or '#'. Per RFC 3986 the userinfo is everything before the *last*
/// '@' in that authority (so `http://a@b@host/` drops `a@b`).
pub fn findUrlUserinfoEnd(url: []const u8) ?usize {
    const scheme_sep = std.mem.indexOf(u8, url, "://") orelse return null;
    const authority_start = scheme_sep + 3;
    if (authority_start >= url.len) return null;
    var authority_end = url.len;
    for (url[authority_start..], authority_start..) |ch, idx| {
        if (ch == '/' or ch == '?' or ch == '#') {
            authority_end = idx;
            break;
        }
    }
    if (authority_end <= authority_start) return null;
    const authority = url[authority_start..authority_end];
    const at = std.mem.lastIndexOfScalar(u8, authority, '@') orelse return null;
    return authority_start + at;
}

/// Strip the RFC 3986 userinfo component (credentials) from `url`.
///
/// Returns `url` unchanged when it carries no userinfo (no copy, no
/// allocation) and for non-URL strings (no "://"). Otherwise writes
/// `scheme://user:pass@rest` as `scheme://rest` into `out_buf` and returns the
/// written slice: only the userinfo and its '@' are dropped, the rest of the
/// URL is preserved byte for byte (no re-encoding or normalisation).
/// If `out_buf` cannot hold the stripped URL, returns "" (fail closed: the
/// raw URL is never returned as a fallback).
pub fn stripUrlUserinfo(url: []const u8, out_buf: []u8) []const u8 {
    const at = findUrlUserinfoEnd(url) orelse return url;
    const scheme_sep = std.mem.indexOf(u8, url, "://") orelse return url;
    const keep = scheme_sep + 3;
    const out_len = keep + (url.len - at - 1);
    if (out_len > out_buf.len) return "";
    @memcpy(out_buf[0..keep], url[0..keep]);
    @memcpy(out_buf[keep..out_len], url[at + 1 ..]);
    return out_buf[0..out_len];
}
