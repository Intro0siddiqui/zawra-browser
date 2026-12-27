//! Zero-dependency lexer for the ZUI (Zawra UI) language.
//! Tracks 1-based line and column numbers for clear diagnostics.

const std = @import("std");
const diagnostics = @import("diagnostics.zig");

pub const Tag = enum {
    // Keywords
    kw_theme,
    kw_component,
    kw_row,
    kw_col,
    kw_stack,
    kw_scroll,
    kw_spacer,
    kw_rect,
    kw_text,
    kw_icon,
    kw_image,
    kw_input,
    kw_if,
    kw_else,
    kw_for,
    kw_in,
    kw_true,
    kw_false,

    // Identifiers & literals
    ident,
    string,
    color,
    int_lit,
    float_lit,

    // Event annotations
    ev_click,
    ev_change,
    ev_submit,

    // Punctuation & operators
    l_paren,
    r_paren,
    l_brace,
    r_brace,
    l_bracket,
    r_bracket,
    comma,
    colon,
    dot,
    eq,
    eq_eq,
    bang_eq,
    lt,
    lt_eq,
    gt,
    gt_eq,
    amp_amp,
    pipe_pipe,
    question,
    bang,
    plus,
    minus,
    star,
    slash,

    // Special
    eof,
    invalid,
};

pub const Token = struct {
    tag: Tag,
    lexeme: []const u8,
    line: u32,
    col: u32,
    err_msg: ?[]const u8 = null,
};

pub const Lexer = struct {
    source: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    col: u32 = 1,

    pub fn init(source: []const u8) Lexer {
        return .{ .source = source };
    }

    pub fn next(self: *Lexer) Token {
        self.skipWhitespaceAndComments();

        const start_line = self.line;
        const start_col = self.col;
        if (self.pos >= self.source.len) {
            return .{ .tag = .eof, .lexeme = "", .line = start_line, .col = start_col };
        }

        const start = self.pos;
        const c = self.advance();

        switch (c) {
            '(' => return self.makeToken(.l_paren, start, start_line, start_col),
            ')' => return self.makeToken(.r_paren, start, start_line, start_col),
            '{' => return self.makeToken(.l_brace, start, start_line, start_col),
            '}' => return self.makeToken(.r_brace, start, start_line, start_col),
            '[' => return self.makeToken(.l_bracket, start, start_line, start_col),
            ']' => return self.makeToken(.r_bracket, start, start_line, start_col),
            ',' => return self.makeToken(.comma, start, start_line, start_col),
            ':' => return self.makeToken(.colon, start, start_line, start_col),
            '.' => return self.makeToken(.dot, start, start_line, start_col),
            '?' => return self.makeToken(.question, start, start_line, start_col),
            '+' => return self.makeToken(.plus, start, start_line, start_col),
            '-' => return self.makeToken(.minus, start, start_line, start_col),
            '*' => return self.makeToken(.star, start, start_line, start_col),
            '/' => return self.makeToken(.slash, start, start_line, start_col),
            '=' => {
                if (self.match('=')) {
                    return self.makeToken(.eq_eq, start, start_line, start_col);
                }
                return self.makeToken(.eq, start, start_line, start_col);
            },
            '!' => {
                if (self.match('=')) {
                    return self.makeToken(.bang_eq, start, start_line, start_col);
                }
                return self.makeToken(.bang, start, start_line, start_col);
            },
            '<' => {
                if (self.match('=')) {
                    return self.makeToken(.lt_eq, start, start_line, start_col);
                }
                return self.makeToken(.lt, start, start_line, start_col);
            },
            '>' => {
                if (self.match('=')) {
                    return self.makeToken(.gt_eq, start, start_line, start_col);
                }
                return self.makeToken(.gt, start, start_line, start_col);
            },
            '&' => {
                if (self.match('&')) {
                    return self.makeToken(.amp_amp, start, start_line, start_col);
                }
                return self.makeInvalid(start, start_line, start_col, "unexpected character '&' (did you mean '&&'?)");
            },
            '|' => {
                if (self.match('|')) {
                    return self.makeToken(.pipe_pipe, start, start_line, start_col);
                }
                return self.makeInvalid(start, start_line, start_col, "unexpected character '|' (did you mean '||'?)");
            },
            '"' => return self.lexString(start, start_line, start_col),
            '#' => return self.lexColor(start, start_line, start_col),
            '@' => return self.lexEvent(start, start_line, start_col),
            else => {
                if (isIdentStart(c)) {
                    return self.lexIdentOrKeyword(start, start_line, start_col);
                }
                if (isDigit(c)) {
                    return self.lexNumber(start, start_line, start_col);
                }
                return self.makeInvalid(start, start_line, start_col, "unexpected character");
            },
        }
    }

    pub fn tokenizeAll(allocator: std.mem.Allocator, source: []const u8) std.mem.Allocator.Error![]Token {
        var lexer = Lexer.init(source);
        var list: std.ArrayListUnmanaged(Token) = .empty;
        errdefer list.deinit(allocator);
        try list.ensureTotalCapacity(allocator, @max(64, source.len / 4));
        while (true) {
            const tok = lexer.next();
            try list.append(allocator, tok);
            if (tok.tag == .eof) break;
        }
        return list.toOwnedSlice(allocator);
    }

    fn lexString(self: *Lexer, start: usize, line: u32, col: u32) Token {
        while (self.pos < self.source.len) {
            const c = self.peek();
            if (c == '\\') {
                _ = self.advance();
                if (self.pos < self.source.len) {
                    _ = self.advance();
                }
                continue;
            }
            if (c == '"') {
                _ = self.advance();
                return .{
                    .tag = .string,
                    .lexeme = self.source[start + 1 .. self.pos - 1],
                    .line = line,
                    .col = col,
                };
            }
            if (c == '\n') {
                return self.makeInvalid(start, line, col, "newline in string literal");
            }
            _ = self.advance();
        }
        return self.makeInvalid(start, line, col, "unterminated string literal");
    }

    fn lexColor(self: *Lexer, start: usize, line: u32, col: u32) Token {
        while (self.pos < self.source.len and isHexDigit(self.peek())) {
            _ = self.advance();
        }
        const digits_len = self.pos - (start + 1);
        if (digits_len == 6 or digits_len == 8) {
            return self.makeToken(.color, start, line, col);
        }
        return self.makeInvalid(start, line, col, "invalid hex color length (expected #RRGGBB or #RRGGBBAA)");
    }

    fn lexEvent(self: *Lexer, start: usize, line: u32, col: u32) Token {
        while (self.pos < self.source.len and isIdentCont(self.peek())) {
            _ = self.advance();
        }
        const lexeme = self.source[start..self.pos];
        if (std.mem.eql(u8, lexeme, "@click")) {
            return .{ .tag = .ev_click, .lexeme = lexeme, .line = line, .col = col };
        } else if (std.mem.eql(u8, lexeme, "@change")) {
            return .{ .tag = .ev_change, .lexeme = lexeme, .line = line, .col = col };
        } else if (std.mem.eql(u8, lexeme, "@submit")) {
            return .{ .tag = .ev_submit, .lexeme = lexeme, .line = line, .col = col };
        }

        const err_msg = suggestEventError(lexeme);
        return .{ .tag = .invalid, .lexeme = lexeme, .line = line, .col = col, .err_msg = err_msg };
    }

    fn lexIdentOrKeyword(self: *Lexer, start: usize, line: u32, col: u32) Token {
        while (self.pos < self.source.len and isIdentCont(self.peek())) {
            _ = self.advance();
        }
        const lexeme = self.source[start..self.pos];
        const tag = keywordTag(lexeme) orelse .ident;
        return .{ .tag = tag, .lexeme = lexeme, .line = line, .col = col };
    }

    fn lexNumber(self: *Lexer, start: usize, line: u32, col: u32) Token {
        while (self.pos < self.source.len and isDigit(self.peek())) {
            _ = self.advance();
        }
        var is_float = false;
        if (self.pos + 1 < self.source.len and self.peek() == '.' and isDigit(self.source[self.pos + 1])) {
            is_float = true;
            _ = self.advance();
            while (self.pos < self.source.len and isDigit(self.peek())) {
                _ = self.advance();
            }
        }
        return self.makeToken(if (is_float) .float_lit else .int_lit, start, line, col);
    }

    fn skipWhitespaceAndComments(self: *Lexer) void {
        while (self.pos < self.source.len) {
            const c = self.peek();
            switch (c) {
                ' ', '\t', '\r', '\n' => _ = self.advance(),
                '/' => {
                    if (self.pos + 1 < self.source.len and self.source[self.pos + 1] == '/') {
                        while (self.pos < self.source.len and self.peek() != '\n') {
                            _ = self.advance();
                        }
                    } else {
                        return;
                    }
                },
                else => return,
            }
        }
    }

    fn advance(self: *Lexer) u8 {
        const c = self.source[self.pos];
        self.pos += 1;
        if (c == '\n') {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        return c;
    }

    fn peek(self: *const Lexer) u8 {
        return self.source[self.pos];
    }

    fn match(self: *Lexer, expected: u8) bool {
        if (self.pos < self.source.len and self.source[self.pos] == expected) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    fn makeToken(self: *const Lexer, tag: Tag, start: usize, line: u32, col: u32) Token {
        return .{
            .tag = tag,
            .lexeme = self.source[start..self.pos],
            .line = line,
            .col = col,
        };
    }

    fn makeInvalid(self: *const Lexer, start: usize, line: u32, col: u32, err_msg: []const u8) Token {
        return .{
            .tag = .invalid,
            .lexeme = self.source[start..self.pos],
            .line = line,
            .col = col,
            .err_msg = err_msg,
        };
    }
};

const keyword_map = std.StaticStringMap(Tag).initComptime(.{
    .{ "theme", .kw_theme },
    .{ "component", .kw_component },
    .{ "row", .kw_row },
    .{ "col", .kw_col },
    .{ "stack", .kw_stack },
    .{ "scroll", .kw_scroll },
    .{ "spacer", .kw_spacer },
    .{ "rect", .kw_rect },
    .{ "text", .kw_text },
    .{ "icon", .kw_icon },
    .{ "image", .kw_image },
    .{ "input", .kw_input },
    .{ "if", .kw_if },
    .{ "else", .kw_else },
    .{ "for", .kw_for },
    .{ "in", .kw_in },
    .{ "true", .kw_true },
    .{ "false", .kw_false },
});

const known_events = [_][]const u8{ "@click", "@change", "@submit" };

fn suggestEventError(lexeme: []const u8) []const u8 {
    if (std.mem.eql(u8, lexeme, "@onclick")) {
        return "unknown event '@onclick'; did you mean '@click'?";
    }
    if (std.mem.eql(u8, lexeme, "@onchange")) {
        return "unknown event '@onchange'; did you mean '@change'?";
    }
    if (std.mem.eql(u8, lexeme, "@onsubmit")) {
        return "unknown event '@onsubmit'; did you mean '@submit'?";
    }
    if (diagnostics.closestMatch(lexeme, &known_events, 3)) |match| {
        if (std.mem.eql(u8, match, "@click")) {
            return "unknown event annotation; did you mean '@click'?";
        }
        if (std.mem.eql(u8, match, "@change")) {
            return "unknown event annotation; did you mean '@change'?";
        }
        if (std.mem.eql(u8, match, "@submit")) {
            return "unknown event annotation; did you mean '@submit'?";
        }
    }
    return "unknown event annotation (expected @click, @change, or @submit)";
}

pub fn keywordTag(s: []const u8) ?Tag {
    return keyword_map.get(s);
}

pub fn isNodeKeyword(tag: Tag) bool {
    return switch (tag) {
        .kw_row,
        .kw_col,
        .kw_stack,
        .kw_scroll,
        .kw_spacer,
        .kw_rect,
        .kw_text,
        .kw_icon,
        .kw_image,
        .kw_input,
        => true,
        else => false,
    };
}

/// Parses `#RRGGBB` or `#RRGGBBAA` into packed `0xRRGGBBAA` (`types.Color`).
pub fn parseHexColor(lexeme: []const u8) error{InvalidColor}!u32 {
    if (lexeme.len != 7 and lexeme.len != 9) return error.InvalidColor;
    if (lexeme[0] != '#') return error.InvalidColor;
    var val: u32 = 0;
    for (lexeme[1..]) |ch| {
        const nibble: u32 = if (ch >= '0' and ch <= '9')
            ch - '0'
        else if (ch >= 'a' and ch <= 'f')
            ch - 'a' + 10
        else if (ch >= 'A' and ch <= 'F')
            ch - 'A' + 10
        else
            return error.InvalidColor;
        val = (val << 4) | nibble;
    }
    if (lexeme.len == 7) {
        return (val << 8) | 0xFF;
    }
    return val;
}

inline fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

inline fn isIdentCont(c: u8) bool {
    return isIdentStart(c) or isDigit(c);
}

inline fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

inline fn isHexDigit(c: u8) bool {
    return isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}
