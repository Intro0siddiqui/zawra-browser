//! Zero-allocation UTF-8 decoding and codepoint boundary helpers for ZUI.
//! Invalid byte sequences never panic and are replaced with U+FFFD.

const std = @import("std");

/// Unicode replacement character emitted for malformed UTF-8 sequences.
pub const REPLACEMENT_CHAR: u21 = 0xFFFD;

/// Result of decoding a single UTF-8 sequence.
pub const Decoded = struct {
    codepoint: u21,
    len: usize,
};

/// Decode one UTF-8 codepoint starting at `bytes[0]`.
/// `bytes` must be non-empty. Invalid or truncated sequences consume at least
/// 1 byte and return `REPLACEMENT_CHAR` (U+FFFD).
pub fn decodeOne(bytes: []const u8) Decoded {
    std.debug.assert(bytes.len > 0);
    const b0 = bytes[0];

    // 1-byte ASCII: 0xxxxxxx
    if (b0 < 0x80) {
        return .{ .codepoint = b0, .len = 1 };
    }

    // Stray continuation byte or impossible lead byte (0xC0, 0xC1, 0xF5..0xFF)
    if (b0 < 0xC2 or b0 > 0xF4) {
        return .{ .codepoint = REPLACEMENT_CHAR, .len = 1 };
    }

    // 2-byte sequence: 110xxxxx 10xxxxxx
    if (b0 < 0xE0) {
        if (bytes.len < 2 or !isCont(bytes[1])) {
            return .{ .codepoint = REPLACEMENT_CHAR, .len = 1 };
        }
        const cp: u21 = (@as(u21, b0 & 0x1F) << 6) | @as(u21, bytes[1] & 0x3F);
        return .{ .codepoint = cp, .len = 2 };
    }

    // 3-byte sequence: 1110xxxx 10xxxxxx 10xxxxxx
    if (b0 < 0xF0) {
        if (bytes.len < 3 or !isCont(bytes[1]) or !isCont(bytes[2])) {
            return .{ .codepoint = REPLACEMENT_CHAR, .len = 1 };
        }
        const cp: u21 = (@as(u21, b0 & 0x0F) << 12) |
            (@as(u21, bytes[1] & 0x3F) << 6) |
            @as(u21, bytes[2] & 0x3F);
        // Reject overlong encodings (< U+0800) and UTF-16 surrogates (U+D800..U+DFFF)
        if (cp < 0x0800 or (cp >= 0xD800 and cp <= 0xDFFF)) {
            return .{ .codepoint = REPLACEMENT_CHAR, .len = 1 };
        }
        return .{ .codepoint = cp, .len = 3 };
    }

    // 4-byte sequence: 11110xxx 10xxxxxx 10xxxxxx 10xxxxxx
    if (bytes.len < 4 or !isCont(bytes[1]) or !isCont(bytes[2]) or !isCont(bytes[3])) {
        return .{ .codepoint = REPLACEMENT_CHAR, .len = 1 };
    }
    const cp: u21 = (@as(u21, b0 & 0x07) << 18) |
        (@as(u21, bytes[1] & 0x3F) << 12) |
        (@as(u21, bytes[2] & 0x3F) << 6) |
        @as(u21, bytes[3] & 0x3F);
    // Reject overlong encodings (< U+10000) and codepoints above U+10FFFF
    if (cp < 0x10000 or cp > 0x10FFFF) {
        return .{ .codepoint = REPLACEMENT_CHAR, .len = 1 };
    }
    return .{ .codepoint = cp, .len = 4 };
}

inline fn isCont(b: u8) bool {
    return (b & 0xC0) == 0x80;
}

/// Zero-allocation forward UTF-8 codepoint iterator.
pub const Iterator = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn init(bytes: []const u8) Iterator {
        return .{ .bytes = bytes, .pos = 0 };
    }

    pub fn next(self: *Iterator) ?u21 {
        if (self.pos >= self.bytes.len) return null;
        const decoded = decodeOne(self.bytes[self.pos..]);
        self.pos += decoded.len;
        return decoded.codepoint;
    }

    pub fn nextWithLen(self: *Iterator) ?Decoded {
        if (self.pos >= self.bytes.len) return null;
        const decoded = decodeOne(self.bytes[self.pos..]);
        self.pos += decoded.len;
        return decoded;
    }

    pub fn reset(self: *Iterator) void {
        self.pos = 0;
    }
};

/// Return true if `index` lies on a valid UTF-8 codepoint boundary in `bytes`.
pub fn isCodepointBoundary(bytes: []const u8, index: usize) bool {
    if (index == 0 or index >= bytes.len) return true;
    return !isCont(bytes[index]);
}

/// Return the largest byte offset `<= max_bytes` that does not split a valid
/// UTF-8 codepoint sequence. Never exceeds `bytes.len`.
pub fn truncationBoundary(bytes: []const u8, max_bytes: usize) usize {
    const limit = @min(max_bytes, bytes.len);
    if (limit == bytes.len) return limit;

    var pos: usize = 0;
    var last_good: usize = 0;
    while (pos < bytes.len) {
        const decoded = decodeOne(bytes[pos..]);
        if (pos + decoded.len > limit) break;
        pos += decoded.len;
        last_good = pos;
    }
    return last_good;
}

/// Encode a single Unicode scalar value as UTF-8 into `out`.
/// Returns the number of bytes written (1..4), or 0 if `out` is too small.
pub fn encode(codepoint: u21, out: []u8) usize {
    if (codepoint < 0x80) {
        if (out.len < 1) return 0;
        out[0] = @intCast(codepoint);
        return 1;
    } else if (codepoint < 0x800) {
        if (out.len < 2) return 0;
        out[0] = @intCast(0xC0 | (codepoint >> 6));
        out[1] = @intCast(0x80 | (codepoint & 0x3F));
        return 2;
    } else if (codepoint < 0x10000) {
        if (out.len < 3) return 0;
        out[0] = @intCast(0xE0 | (codepoint >> 12));
        out[1] = @intCast(0x80 | ((codepoint >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (codepoint & 0x3F));
        return 3;
    } else if (codepoint <= 0x10FFFF) {
        if (out.len < 4) return 0;
        out[0] = @intCast(0xF0 | (codepoint >> 18));
        out[1] = @intCast(0x80 | ((codepoint >> 12) & 0x3F));
        out[2] = @intCast(0x80 | ((codepoint >> 6) & 0x3F));
        out[3] = @intCast(0x80 | (codepoint & 0x3F));
        return 4;
    }
    return 0;
}
