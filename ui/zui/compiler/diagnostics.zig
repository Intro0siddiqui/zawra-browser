//! Diagnostics and error formatting utilities for the ZUI (Zawra UI) compiler.

const std = @import("std");

pub const Severity = enum {
    err,
    warning,
};

pub const Diagnostic = struct {
    severity: Severity = .err,
    line: u32 = 1,
    col: u32 = 1,
    len: u32 = 1,
    message: []const u8,
    hint: ?[]const u8 = null,
};

/// Stack-buffered Levenshtein edit distance (zero heap allocations for strings <= 64 bytes).
pub fn levenshtein(a: []const u8, b: []const u8) usize {
    if (a.len == 0) return b.len;
    if (b.len == 0) return a.len;

    // Ensure `s2` is the shorter string so it fits in the stack row buffer whenever possible.
    const s1 = if (a.len >= b.len) a else b;
    const s2 = if (a.len >= b.len) b else a;

    if (s2.len > 64) {
        return @max(s1.len, s2.len);
    }

    var prev: [65]usize = undefined;
    var curr: [65]usize = undefined;

    for (0..s2.len + 1) |j| {
        prev[j] = j;
    }

    for (s1, 0..) |c1, i| {
        curr[0] = i + 1;
        for (s2, 0..) |c2, j| {
            const cost: usize = if (c1 == c2) 0 else 1;
            const del = prev[j + 1] + 1;
            const ins = curr[j] + 1;
            const sub = prev[j] + cost;
            curr[j + 1] = @min(@min(del, ins), sub);
        }
        @memcpy(prev[0 .. s2.len + 1], curr[0 .. s2.len + 1]);
    }

    return prev[s2.len];
}

/// Returns the candidate closest to `needle` within `max_dist` edit distance, or `null`.
pub fn closestMatch(needle: []const u8, candidates: []const []const u8, max_dist: usize) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_dist: usize = max_dist + 1;

    for (candidates) |cand| {
        const d = levenshtein(needle, cand);
        if (d < best_dist) {
            best_dist = d;
            best = cand;
        }
    }

    return best;
}

/// Formats a diagnostic with source snippet, caret underline, and optional hint:
///
///   <file>:<line>:<col>: error: <message>
///     <line> | <exact source line>
///            | <spaces>^~~~
///     hint: <hint>
pub fn formatDiagnostic(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    source: []const u8,
    diag: Diagnostic,
) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    const sev_str: []const u8 = switch (diag.severity) {
        .err => "error",
        .warning => "warning",
    };

    var num_buf: [32]u8 = undefined;
    const line_str = std.fmt.bufPrint(&num_buf, "{d}", .{diag.line}) catch "1";

    var col_buf: [32]u8 = undefined;
    const col_str = std.fmt.bufPrint(&col_buf, "{d}", .{diag.col}) catch "1";

    // Header: <file>:<line>:<col>: <severity>: <message>
    try out.appendSlice(allocator, file_path);
    try out.append(allocator, ':');
    try out.appendSlice(allocator, line_str);
    try out.append(allocator, ':');
    try out.appendSlice(allocator, col_str);
    try out.appendSlice(allocator, ": ");
    try out.appendSlice(allocator, sev_str);
    try out.appendSlice(allocator, ": ");
    try out.appendSlice(allocator, diag.message);
    try out.append(allocator, '\n');

    // Source line snippet
    const src_line = getSourceLine(source, diag.line);
    try out.appendSlice(allocator, "  ");
    try out.appendSlice(allocator, line_str);
    try out.appendSlice(allocator, " | ");
    try out.appendSlice(allocator, src_line);
    try out.append(allocator, '\n');

    // Caret underline line
    try out.appendNTimes(allocator, ' ', 2 + line_str.len);
    try out.appendSlice(allocator, " | ");
    const indent_spaces: usize = if (diag.col > 1) @intCast(diag.col - 1) else 0;
    try out.appendNTimes(allocator, ' ', indent_spaces);
    try out.append(allocator, '^');
    if (diag.len > 1) {
        try out.appendNTimes(allocator, '~', @intCast(diag.len - 1));
    }

    if (diag.hint) |hint| {
        try out.append(allocator, '\n');
        try out.appendSlice(allocator, "  hint: ");
        try out.appendSlice(allocator, hint);
    }

    return out.toOwnedSlice(allocator);
}

fn getSourceLine(source: []const u8, target_line: u32) []const u8 {
    if (source.len == 0 or target_line == 0) return "";
    var current_line: u32 = 1;
    var start: usize = 0;

    for (source, 0..) |ch, i| {
        if (ch == '\n') {
            if (current_line == target_line) {
                const end = if (i > start and source[i - 1] == '\r') i - 1 else i;
                return source[start..end];
            }
            current_line += 1;
            start = i + 1;
        }
    }

    if (current_line == target_line) {
        const end = if (source.len > start and source[source.len - 1] == '\r') source.len - 1 else source.len;
        return source[start..end];
    }

    return "";
}
