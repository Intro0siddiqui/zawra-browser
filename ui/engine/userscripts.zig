//! Zawra Browser — Lightweight Userscript / UserCSS Loader
//!
//! Scans `<profile>/userscripts/` for `.user.js` and `.user.css` files,
//! parses `==UserScript==` metadata blocks with zero heap allocation, and
//! evaluates URL match/exclude patterns with pure Zig glob matching.

const std = @import("std");
const builtin = @import("builtin");
const engine_ctrl = if (builtin.is_test) struct {} else struct {
    pub const NS_OK: i32 = 0;

    pub const ControllerBridgeError = error{
        FfiFailure,
    };

    pub extern "c" fn Z_Ctrl_MatchUserscriptPattern(
        pattern: ?[*:0]const u8,
        url: ?[*:0]const u8,
        out_matched: ?*bool,
    ) i32;

    pub fn matchUserscriptPattern(
        pattern: [*:0]const u8,
        url: [*:0]const u8,
    ) ControllerBridgeError!bool {
        var out_matched: bool = false;
        const rc = Z_Ctrl_MatchUserscriptPattern(pattern, url, &out_matched);
        if (rc != NS_OK) {
            std.log.err(
                "[ZAWRA-CTRL] Z_Ctrl_MatchUserscriptPattern failed: rc=0x{x}",
                .{@as(u32, @bitCast(rc))},
            );
            return ControllerBridgeError.FfiFailure;
        }
        return out_matched;
    }
};

pub const MAX_SCRIPTS: usize = 32;
pub const MAX_SCRIPT_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_NAME_LEN: usize = 128;
pub const MAX_PATTERN_LEN: usize = 256;
pub const MAX_MATCH_PATTERNS: usize = 8;
pub const MAX_EXCLUDE_PATTERNS: usize = 4;

pub const ScriptKind = enum {
    js,
    css,
};

pub const RunAt = enum {
    document_start,
    document_end,
};

pub const PatternBuf = struct {
    buf: [MAX_PATTERN_LEN]u8 = @splat(0),
    len: usize = 0,

    pub fn slice(self: *const PatternBuf) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *PatternBuf, value: []const u8) void {
        const n = @min(value.len, MAX_PATTERN_LEN);
        @memcpy(self.buf[0..n], value[0..n]);
        self.len = n;
    }
};

pub const UserScriptMeta = struct {
    name_buf: [MAX_NAME_LEN]u8 = @splat(0),
    name_len: usize = 0,
    match_patterns: [MAX_MATCH_PATTERNS]PatternBuf = @splat(.{}),
    match_count: usize = 0,
    exclude_patterns: [MAX_EXCLUDE_PATTERNS]PatternBuf = @splat(.{}),
    exclude_count: usize = 0,
    run_at: RunAt = .document_end,

    pub fn name(self: *const UserScriptMeta) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn matchPatterns(self: *const UserScriptMeta) []const PatternBuf {
        return self.match_patterns[0..self.match_count];
    }

    pub fn excludePatterns(self: *const UserScriptMeta) []const PatternBuf {
        return self.exclude_patterns[0..self.exclude_count];
    }

    fn setName(self: *UserScriptMeta, value: []const u8) void {
        const n = @min(value.len, MAX_NAME_LEN);
        @memcpy(self.name_buf[0..n], value[0..n]);
        self.name_len = n;
    }

    fn addMatch(self: *UserScriptMeta, pattern: []const u8) void {
        if (pattern.len == 0 or self.match_count >= MAX_MATCH_PATTERNS) return;
        self.match_patterns[self.match_count].set(pattern);
        self.match_count += 1;
    }

    fn addExclude(self: *UserScriptMeta, pattern: []const u8) void {
        if (pattern.len == 0 or self.exclude_count >= MAX_EXCLUDE_PATTERNS) return;
        self.exclude_patterns[self.exclude_count].set(pattern);
        self.exclude_count += 1;
    }
};

pub const LoadedScript = struct {
    kind: ScriptKind,
    filename: []u8,
    source: []u8,
    meta: UserScriptMeta,

    pub fn deinit(self: *LoadedScript, allocator: std.mem.Allocator) void {
        allocator.free(self.filename);
        allocator.free(self.source);
    }
};

pub fn deinitScripts(allocator: std.mem.Allocator, scripts: []LoadedScript) void {
    for (scripts) |*script| {
        script.deinit(allocator);
    }
    allocator.free(scripts);
}

pub fn classifyFilename(filename: []const u8) ?ScriptKind {
    if (std.mem.endsWith(u8, filename, ".user.js")) return .js;
    if (std.mem.endsWith(u8, filename, ".user.css")) return .css;
    return null;
}

fn trimCommentPrefix(line: []const u8) []const u8 {
    var s = std.mem.trim(u8, line, " \t\r");
    if (std.mem.startsWith(u8, s, "//")) {
        s = s[2..];
    } else if (std.mem.startsWith(u8, s, "/*")) {
        s = s[2..];
    } else if (std.mem.startsWith(u8, s, "*")) {
        s = s[1..];
    }
    s = std.mem.trimStart(u8, s, " \t");
    if (std.mem.endsWith(u8, s, "*/")) {
        s = std.mem.trimEnd(u8, s[0 .. s.len - 2], " \t");
    }
    return s;
}

/// Parses a `==UserScript==` ... `==/UserScript==` metadata block without
/// heap allocation. Unknown directives are ignored; excess patterns beyond
/// `MAX_MATCH_PATTERNS` / `MAX_EXCLUDE_PATTERNS` are skipped; overly long
/// values are clamped to fixed buffer capacities.
pub fn parseMetadata(source: []const u8) UserScriptMeta {
    var meta: UserScriptMeta = .{};
    const start_marker = "==UserScript==";
    const end_marker = "==/UserScript==";

    const start_idx = std.mem.indexOf(u8, source, start_marker) orelse return meta;
    const after_start = source[start_idx + start_marker.len ..];
    const end_idx = std.mem.indexOf(u8, after_start, end_marker) orelse return meta;
    const block = after_start[0..end_idx];

    var lines = std.mem.splitScalar(u8, block, '\n');
    while (lines.next()) |raw_line| {
        const line = trimCommentPrefix(raw_line);
        if (line.len == 0 or line[0] != '@') continue;

        const sep_idx = std.mem.indexOfAny(u8, line, " \t") orelse continue;
        const directive = line[0..sep_idx];
        const value = std.mem.trim(u8, line[sep_idx + 1 ..], " \t\r");
        if (value.len == 0) continue;

        if (std.mem.eql(u8, directive, "@name")) {
            meta.setName(value);
        } else if (std.mem.eql(u8, directive, "@match") or std.mem.eql(u8, directive, "@include")) {
            meta.addMatch(value);
        } else if (std.mem.eql(u8, directive, "@exclude")) {
            meta.addExclude(value);
        } else if (std.mem.eql(u8, directive, "@run-at")) {
            if (std.mem.eql(u8, value, "document-start")) {
                meta.run_at = .document_start;
            } else if (std.mem.eql(u8, value, "document-end")) {
                meta.run_at = .document_end;
            }
        }
    }

    return meta;
}

fn asciiLower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + ('a' - 'A') else c;
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (asciiLower(ca) != asciiLower(cb)) return false;
    }
    return true;
}

fn endsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    return eqlIgnoreCase(haystack[haystack.len - needle.len ..], needle);
}

/// Iterative linear-space wildcard matcher supporting `*` (zero or more chars).
fn wildcardMatch(pattern: []const u8, text: []const u8, case_insensitive: bool) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < text.len) {
        if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            star_ti = ti;
            pi += 1;
        } else if (pi < pattern.len and (if (case_insensitive) asciiLower(pattern[pi]) == asciiLower(text[ti]) else pattern[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }

    while (pi < pattern.len and pattern[pi] == '*') : (pi += 1) {}
    return pi == pattern.len;
}

const ParsedUrl = struct {
    scheme: []const u8,
    host: []const u8,
    path: []const u8,
};

fn splitUrl(url: []const u8) ?ParsedUrl {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return null;
    const scheme = url[0..scheme_end];
    if (scheme.len == 0) return null;

    const rest = url[scheme_end + 3 ..];
    const path_start = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const host = rest[0..path_start];
    const path = if (path_start < rest.len) rest[path_start..] else "/";
    return .{
        .scheme = scheme,
        .host = host,
        .path = path,
    };
}

fn hostMatches(pattern_host: []const u8, url_host: []const u8) bool {
    if (std.mem.eql(u8, pattern_host, "*")) return true;
    if (std.mem.startsWith(u8, pattern_host, "*.")) {
        const suffix = pattern_host[2..];
        if (suffix.len == 0) return false;
        if (eqlIgnoreCase(url_host, suffix)) return true;
        if (url_host.len > suffix.len + 1 and
            url_host[url_host.len - suffix.len - 1] == '.' and
            endsWithIgnoreCase(url_host, suffix))
        {
            return true;
        }
        return false;
    }
    if (std.mem.indexOfScalar(u8, pattern_host, '*') != null) {
        return wildcardMatch(pattern_host, url_host, true);
    }
    return eqlIgnoreCase(pattern_host, url_host);
}

fn schemeMatches(pattern_scheme: []const u8, url_scheme: []const u8) bool {
    if (std.mem.eql(u8, pattern_scheme, "*")) {
        return eqlIgnoreCase(url_scheme, "http") or eqlIgnoreCase(url_scheme, "https");
    }
    if (std.mem.indexOfScalar(u8, pattern_scheme, '*') != null) {
        return wildcardMatch(pattern_scheme, url_scheme, true);
    }
    return eqlIgnoreCase(pattern_scheme, url_scheme);
}

fn bufPrintZ(buf: []u8, src: []const u8) error{NoSpaceLeft}![:0]u8 {
    if (src.len >= buf.len) return error.NoSpaceLeft;
    @memcpy(buf[0..src.len], src);
    buf[src.len] = 0;
    return buf[0..src.len :0];
}

fn matchesPatternZig(pattern: []const u8, url: []const u8) bool {
    if (std.mem.eql(u8, pattern, "<all_urls>")) {
        const parsed = splitUrl(url) orelse return false;
        return eqlIgnoreCase(parsed.scheme, "http") or
            eqlIgnoreCase(parsed.scheme, "https") or
            eqlIgnoreCase(parsed.scheme, "ws") or
            eqlIgnoreCase(parsed.scheme, "wss") or
            eqlIgnoreCase(parsed.scheme, "ftp") or
            eqlIgnoreCase(parsed.scheme, "file");
    }

    if (splitUrl(pattern)) |pat| {
        const target = splitUrl(url) orelse return false;
        if (!schemeMatches(pat.scheme, target.scheme)) return false;
        if (!eqlIgnoreCase(pat.scheme, "file") and !hostMatches(pat.host, target.host)) return false;
        return wildcardMatch(pat.path, target.path, false);
    }

    return wildcardMatch(pattern, url, false);
}

/// Evaluates whether `pattern` matches `url`.
/// Supports:
/// - `<all_urls>` (http, https, ws, wss, ftp, file)
/// - Chrome/Userscript match patterns (`*://*.example.com/*`, scheme/host/path wildcards)
/// - Glob fallback for `@include` patterns without `://`
pub fn matchesPattern(pattern: []const u8, url: []const u8) bool {
    if (pattern.len == 0 or url.len == 0) return false;

    if (comptime builtin.is_test) {
        return matchesPatternZig(pattern, url);
    }

    if (std.mem.indexOfScalar(u8, pattern, 0) != null or std.mem.indexOfScalar(u8, url, 0) != null) {
        std.log.err(
            "[ZAWRA-USERSCRIPTS] matchesPattern: pattern or URL contains interior NUL byte; falling back to pure-Zig matcher",
            .{},
        );
        return matchesPatternZig(pattern, url);
    }

    var pattern_z_buf: [MAX_PATTERN_LEN + 1]u8 = undefined;
    const pattern_z = bufPrintZ(&pattern_z_buf, pattern) catch |err| {
        std.log.err(
            "[ZAWRA-USERSCRIPTS] matchesPattern: failed to NUL-terminate pattern (len={d}): {}; falling back to pure-Zig matcher",
            .{ pattern.len, err },
        );
        return matchesPatternZig(pattern, url);
    };

    var url_z_buf: [4096]u8 = undefined;
    const url_z = bufPrintZ(&url_z_buf, url) catch |err| {
        std.log.err(
            "[ZAWRA-USERSCRIPTS] matchesPattern: failed to NUL-terminate url (len={d}): {}; falling back to pure-Zig matcher",
            .{ url.len, err },
        );
        return matchesPatternZig(pattern, url);
    };

    return engine_ctrl.matchUserscriptPattern(pattern_z.ptr, url_z.ptr) catch |err| {
        std.log.err(
            "[ZAWRA-USERSCRIPTS] engine_ctrl.matchUserscriptPattern failed (pattern_len={d}, url_len={d}): {}; falling back to pure-Zig matcher",
            .{ pattern.len, url.len, err },
        );
        return matchesPatternZig(pattern, url);
    };
}

/// Returns `true` if `meta` should be injected into `url`.
/// `@exclude` always takes precedence over `@match` / `@include`.
pub fn shouldInject(meta: *const UserScriptMeta, url: []const u8) bool {
    for (meta.excludePatterns()) |*excl| {
        if (matchesPattern(excl.slice(), url)) return false;
    }
    for (meta.matchPatterns()) |*inc| {
        if (matchesPattern(inc.slice(), url)) return true;
    }
    return false;
}

fn scriptLessThan(_: void, a: LoadedScript, b: LoadedScript) bool {
    return std.mem.lessThan(u8, a.filename, b.filename);
}

/// Loads up to `MAX_SCRIPTS` `.user.js` and `.user.css` files from `dir_path`,
/// skipping files larger than `MAX_SCRIPT_BYTES` or unreadable entries.
/// Returns an empty owned slice if `dir_path` does not exist.
pub fn loadFromDir(allocator: std.mem.Allocator, dir_path: []const u8) ![]LoadedScript {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();

    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return allocator.alloc(LoadedScript, 0),
        else => return err,
    };
    defer dir.close(io);

    var scripts: std.ArrayList(LoadedScript) = .empty;
    errdefer {
        for (scripts.items) |*s| s.deinit(allocator);
        scripts.deinit(allocator);
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (scripts.items.len >= MAX_SCRIPTS) break;
        if (entry.kind != .file) continue;

        const kind = classifyFilename(entry.name) orelse continue;

        const source = dir.readFileAlloc(
            io,
            entry.name,
            allocator,
            std.Io.Limit.limited(MAX_SCRIPT_BYTES),
        ) catch |err| switch (err) {
            error.StreamTooLong, error.FileNotFound, error.AccessDenied => {
                if (!builtin.is_test) {
                    std.debug.print("[ZAWRA-USERSCRIPTS] skipping '{s}': {} (max={d} bytes)\n", .{ entry.name, err, MAX_SCRIPT_BYTES });
                }
                continue;
            },
            else => return err,
        };
        errdefer allocator.free(source);

        const filename = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(filename);

        const meta = parseMetadata(source);
        try scripts.append(allocator, .{
            .kind = kind,
            .filename = filename,
            .source = source,
            .meta = meta,
        });
    }

    std.mem.sort(LoadedScript, scripts.items, {}, scriptLessThan);
    return scripts.toOwnedSlice(allocator);
}

test "parseMetadata parses JS header with name, match, include, exclude, run-at" {
    const src =
        \\// ==UserScript==
        \\// @name        Example Enhancer
        \\// @match       *://*.example.com/*
        \\// @include     https://docs.example.org/*
        \\// @exclude     https://admin.example.com/*
        \\// @run-at      document-start
        \\// ==/UserScript==
        \\console.log("hi");
    ;
    const meta = parseMetadata(src);
    try std.testing.expectEqualStrings("Example Enhancer", meta.name());
    try std.testing.expectEqual(@as(usize, 2), meta.match_count);
    try std.testing.expectEqualStrings("*://*.example.com/*", meta.match_patterns[0].slice());
    try std.testing.expectEqualStrings("https://docs.example.org/*", meta.match_patterns[1].slice());
    try std.testing.expectEqual(@as(usize, 1), meta.exclude_count);
    try std.testing.expectEqualStrings("https://admin.example.com/*", meta.exclude_patterns[0].slice());
    try std.testing.expectEqual(RunAt.document_start, meta.run_at);
}

test "parseMetadata parses CSS block comment header" {
    const src =
        \\/* ==UserScript==
        \\ * @name Dark Scrollbar
        \\ * @match https://example.com/*
        \\ * @run-at document-end
        \\ * ==/UserScript== */
        \\body { background: #111; }
    ;
    const meta = parseMetadata(src);
    try std.testing.expectEqualStrings("Dark Scrollbar", meta.name());
    try std.testing.expectEqual(@as(usize, 1), meta.match_count);
    try std.testing.expectEqualStrings("https://example.com/*", meta.match_patterns[0].slice());
    try std.testing.expectEqual(RunAt.document_end, meta.run_at);
}

test "parseMetadata enforces bounded buffers and pattern limits" {
    const src =
        \\// ==UserScript==
        \\// @name  aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
        \\// @match https://1.example.com/*
        \\// @match https://2.example.com/*
        \\// @match https://3.example.com/*
        \\// @match https://4.example.com/*
        \\// @match https://5.example.com/*
        \\// @match https://6.example.com/*
        \\// @match https://7.example.com/*
        \\// @match https://8.example.com/*
        \\// @match https://9.example.com/*
        \\// @exclude https://e1.example.com/*
        \\// @exclude https://e2.example.com/*
        \\// @exclude https://e3.example.com/*
        \\// @exclude https://e4.example.com/*
        \\// @exclude https://e5.example.com/*
        \\// ==/UserScript==
    ;
    const meta = parseMetadata(src);
    try std.testing.expectEqual(MAX_NAME_LEN, meta.name().len);
    try std.testing.expectEqual(MAX_MATCH_PATTERNS, meta.match_count);
    try std.testing.expectEqual(MAX_EXCLUDE_PATTERNS, meta.exclude_count);
    try std.testing.expectEqualStrings("https://8.example.com/*", meta.match_patterns[7].slice());
    try std.testing.expectEqualStrings("https://e4.example.com/*", meta.exclude_patterns[3].slice());
}

test "matchesPattern handles <all_urls>, subdomains, schemes, and path wildcards" {
    try std.testing.expect(matchesPattern("<all_urls>", "https://example.com/a"));
    try std.testing.expect(matchesPattern("<all_urls>", "http://localhost:8080/"));
    try std.testing.expect(matchesPattern("<all_urls>", "file:///tmp/test.html"));
    try std.testing.expect(!matchesPattern("<all_urls>", "about:blank"));
    try std.testing.expect(!matchesPattern("<all_urls>", "zawra://settings"));

    try std.testing.expect(matchesPattern("*://*.example.com/*", "https://example.com/"));
    try std.testing.expect(matchesPattern("*://*.example.com/*", "http://sub.example.com/foo/bar"));
    try std.testing.expect(matchesPattern("*://*.example.com/*", "https://a.b.EXAMPLE.COM/x?y=1"));
    try std.testing.expect(!matchesPattern("*://*.example.com/*", "https://notexample.com/"));
    try std.testing.expect(!matchesPattern("*://*.example.com/*", "ftp://example.com/"));

    try std.testing.expect(matchesPattern("https://example.com/docs/*", "https://example.com/docs/intro"));
    try std.testing.expect(!matchesPattern("https://example.com/docs/*", "https://example.com/blog/intro"));
    try std.testing.expect(!matchesPattern("https://example.com/docs/*", "http://example.com/docs/intro"));

    try std.testing.expect(matchesPattern("*example.org*", "https://www.example.org/page"));
    try std.testing.expect(!matchesPattern("", "https://example.com/"));
    try std.testing.expect(!matchesPattern("<all_urls>", ""));
}

test "shouldInject respects exclude precedence and requires at least one match" {
    const src =
        \\// ==UserScript==
        \\// @name Scoped
        \\// @match *://*.example.com/*
        \\// @exclude https://admin.example.com/*
        \\// ==/UserScript==
    ;
    const meta = parseMetadata(src);
    try std.testing.expect(shouldInject(&meta, "https://www.example.com/home"));
    try std.testing.expect(!shouldInject(&meta, "https://admin.example.com/panel"));
    try std.testing.expect(!shouldInject(&meta, "https://other.org/"));

    const empty_meta = parseMetadata("console.log('no header');");
    try std.testing.expect(!shouldInject(&empty_meta, "https://example.com/"));
}

test "loadFromDir loads .user.js and .user.css and ignores non-matching or missing dirs" {
    const allocator = std.testing.allocator;
    const missing = try loadFromDir(allocator, "/tmp/zawra-userscripts-nonexistent-dir-99999");
    defer deinitScripts(allocator, missing);
    try std.testing.expectEqual(@as(usize, 0), missing.len);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try tmp.dir.writeFile(io, .{
        .sub_path = "a.user.js",
        .data = "// ==UserScript==\n// @name A\n// @match https://a.test/*\n// ==/UserScript==\n1;",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "b.user.css",
        .data = "/* ==UserScript==\n * @name B\n * @match *://*.b.test/*\n * ==/UserScript== */\nbody{}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "ignore.txt",
        .data = "nope",
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buf);
    const dir_path = path_buf[0..len];

    const scripts = try loadFromDir(allocator, dir_path);
    defer deinitScripts(allocator, scripts);

    try std.testing.expectEqual(@as(usize, 2), scripts.len);
    try std.testing.expectEqual(ScriptKind.js, scripts[0].kind);
    try std.testing.expectEqualStrings("a.user.js", scripts[0].filename);
    try std.testing.expectEqualStrings("A", scripts[0].meta.name());

    try std.testing.expectEqual(ScriptKind.css, scripts[1].kind);
    try std.testing.expectEqualStrings("b.user.css", scripts[1].filename);
    try std.testing.expectEqualStrings("B", scripts[1].meta.name());
}
