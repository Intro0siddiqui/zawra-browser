//! Recursive-descent parser for the ZUI (Zawra UI) language.
//! Allocates all AST nodes from a single caller-provided arena allocator.

const std = @import("std");
const lexer = @import("lexer.zig");
const ast = @import("ast.zig");

pub const ParseError = error{
    SyntaxError,
    OutOfMemory,
};

pub const Diagnostic = struct {
    line: u32,
    col: u32,
    message: []const u8,
};

pub const Parser = struct {
    allocator: std.mem.Allocator,
    tokens: []const lexer.Token,
    pos: usize = 0,
    diagnostic: ?Diagnostic = null,

    pub fn init(allocator: std.mem.Allocator, source: []const u8) ParseError!Parser {
        const tokens = try lexer.Lexer.tokenizeAll(allocator, source);
        return .{
            .allocator = allocator,
            .tokens = tokens,
        };
    }

    pub fn parseFile(self: *Parser) ParseError!ast.SourceFile {
        var themes: std.ArrayListUnmanaged(ast.ThemeDef) = .empty;
        var components: std.ArrayListUnmanaged(ast.ComponentDef) = .empty;

        while (self.peek().tag != .eof) {
            switch (self.peek().tag) {
                .kw_theme => try themes.append(self.allocator, try self.parseThemeDef()),
                .kw_component => try components.append(self.allocator, try self.parseComponentDef()),
                else => return self.failAt(self.peek(), "expected 'theme' or 'component' declaration"),
            }
        }

        return .{
            .themes = try themes.toOwnedSlice(self.allocator),
            .components = try components.toOwnedSlice(self.allocator),
        };
    }

    fn parseThemeDef(self: *Parser) ParseError!ast.ThemeDef {
        const kw = self.advance();
        const name_tok = try self.expect(.ident, "expected theme name");
        _ = try self.expect(.l_brace, "expected '{' after theme name");

        var entries: std.ArrayListUnmanaged(ast.ThemeEntry) = .empty;
        while (self.peek().tag != .r_brace and self.peek().tag != .eof) {
            const key_tok = try self.expect(.ident, "expected theme color key");
            _ = try self.expect(.colon, "expected ':' after theme color key");
            const val = try self.parseExpr();
            try entries.append(self.allocator, .{
                .name = key_tok.lexeme,
                .value = val,
                .line = key_tok.line,
                .col = key_tok.col,
            });
            _ = self.match(.comma);
        }

        _ = try self.expect(.r_brace, "expected '}' to close theme block");
        return .{
            .name = name_tok.lexeme,
            .entries = try entries.toOwnedSlice(self.allocator),
            .line = kw.line,
            .col = kw.col,
        };
    }

    fn parseComponentDef(self: *Parser) ParseError!ast.ComponentDef {
        const kw = self.advance();
        const name_tok = try self.expect(.ident, "expected component name");

        var params: std.ArrayListUnmanaged(ast.Param) = .empty;
        if (self.match(.l_paren)) {
            while (self.peek().tag != .r_paren and self.peek().tag != .eof) {
                const pname = try self.expect(.ident, "expected parameter name");
                var type_name: []const u8 = "anytype";
                if (self.match(.colon)) {
                    const ptype = try self.parseTypeName();
                    type_name = ptype;
                }
                try params.append(self.allocator, .{
                    .name = pname.lexeme,
                    .type_name = type_name,
                    .line = pname.line,
                    .col = pname.col,
                });
                if (!self.match(.comma)) break;
            }
            _ = try self.expect(.r_paren, "expected ')' after component parameters");
        }

        _ = try self.expect(.l_brace, "expected '{' before component body");
        const body = try self.parseStmtBlock();
        _ = try self.expect(.r_brace, "expected '}' to close component body");

        return .{
            .name = name_tok.lexeme,
            .params = try params.toOwnedSlice(self.allocator),
            .body = body,
            .line = kw.line,
            .col = kw.col,
        };
    }

    fn parseTypeName(self: *Parser) ParseError![]const u8 {
        const tok = self.peek();
        if (tok.tag == .ident) {
            _ = self.advance();
            return tok.lexeme;
        }
        return self.failAt(tok, "expected parameter type name");
    }

    fn parseStmtBlock(self: *Parser) ParseError![]const ast.Stmt {
        var stmts: std.ArrayListUnmanaged(ast.Stmt) = .empty;
        while (self.peek().tag != .r_brace and self.peek().tag != .eof) {
            try stmts.append(self.allocator, try self.parseStmt());
            _ = self.match(.comma);
        }
        return stmts.toOwnedSlice(self.allocator);
    }

    fn parseStmt(self: *Parser) ParseError!ast.Stmt {
        const tok = self.peek();
        if (tok.tag == .kw_if) return .{ .if_stmt = try self.parseIfStmt() };
        if (tok.tag == .kw_for) return .{ .for_stmt = try self.parseForStmt() };
        if (lexer.isNodeKeyword(tok.tag)) return .{ .node = try self.parseNodeStmt() };
        return self.failAt(tok, "expected node statement, 'if', or 'for'");
    }

    fn parseIfStmt(self: *Parser) ParseError!ast.IfStmt {
        const kw = self.advance();
        const cond = try self.parseExpr();
        _ = try self.expect(.l_brace, "expected '{' after if condition");
        const then_body = try self.parseStmtBlock();
        _ = try self.expect(.r_brace, "expected '}' after if body");

        var else_body: []const ast.Stmt = &.{};
        if (self.match(.kw_else)) {
            if (self.peek().tag == .kw_if) {
                const nested = try self.parseIfStmt();
                const slice = try self.allocator.alloc(ast.Stmt, 1);
                slice[0] = .{ .if_stmt = nested };
                else_body = slice;
            } else {
                _ = try self.expect(.l_brace, "expected '{' after else");
                else_body = try self.parseStmtBlock();
                _ = try self.expect(.r_brace, "expected '}' after else body");
            }
        }

        return .{
            .cond = cond,
            .then_body = then_body,
            .else_body = else_body,
            .line = kw.line,
            .col = kw.col,
        };
    }

    fn parseForStmt(self: *Parser) ParseError!ast.ForStmt {
        const kw = self.advance();
        const item_tok = try self.expect(.ident, "expected loop item identifier");
        var index_name: ?[]const u8 = null;
        if (self.match(.comma)) {
            const idx_tok = try self.expect(.ident, "expected loop index identifier");
            index_name = idx_tok.lexeme;
        }
        _ = try self.expect(.kw_in, "expected 'in' in for loop");
        const iterable = try self.parseExpr();
        _ = try self.expect(.l_brace, "expected '{' after for loop header");
        const body = try self.parseStmtBlock();
        _ = try self.expect(.r_brace, "expected '}' after for loop body");

        return .{
            .item_name = item_tok.lexeme,
            .index_name = index_name,
            .iterable = iterable,
            .body = body,
            .line = kw.line,
            .col = kw.col,
        };
    }

    fn parseNodeStmt(self: *Parser) ParseError!ast.NodeStmt {
        const tok = self.advance();
        const kind = tokenToNodeKind(tok.tag);

        var arg: ?*const ast.Expr = null;
        var props: std.ArrayListUnmanaged(ast.Prop) = .empty;
        var events: std.ArrayListUnmanaged(ast.EventHandler) = .empty;
        var children: std.ArrayListUnmanaged(ast.Stmt) = .empty;

        if (self.match(.l_paren)) {
            while (self.peek().tag != .r_paren and self.peek().tag != .eof) {
                const cur = self.peek();
                if (isEventTag(cur.tag)) {
                    try events.append(self.allocator, try self.parseEventHandler());
                } else if (isPropNameTag(cur.tag) and self.peekAt(1).tag == .colon) {
                    try props.append(self.allocator, try self.parseProp());
                } else if (arg == null) {
                    const expr = try self.parseExpr();
                    arg = try self.boxExpr(expr);
                } else {
                    return self.failAt(cur, "expected property 'name: value', event handler, or closing ')'");
                }
                if (!self.match(.comma)) break;
            }
            _ = try self.expect(.r_paren, "expected ')' after node arguments");
        }

        if (self.match(.l_brace)) {
            while (self.peek().tag != .r_brace and self.peek().tag != .eof) {
                const cur = self.peek();
                if (isEventTag(cur.tag)) {
                    try events.append(self.allocator, try self.parseEventHandler());
                } else if (isPropNameTag(cur.tag) and self.peekAt(1).tag == .colon) {
                    try props.append(self.allocator, try self.parseProp());
                } else {
                    try children.append(self.allocator, try self.parseStmt());
                }
                _ = self.match(.comma);
            }
            _ = try self.expect(.r_brace, "expected '}' to close node block");
        }

        return .{
            .kind = kind,
            .arg = arg,
            .props = try props.toOwnedSlice(self.allocator),
            .events = try events.toOwnedSlice(self.allocator),
            .children = try children.toOwnedSlice(self.allocator),
            .line = tok.line,
            .col = tok.col,
        };
    }

    fn parseProp(self: *Parser) ParseError!ast.Prop {
        const name_tok = self.advance();
        _ = try self.expect(.colon, "expected ':' after property name");
        const val = try self.parseExpr();
        return .{
            .name = name_tok.lexeme,
            .value = val,
            .line = name_tok.line,
            .col = name_tok.col,
        };
    }

    fn parseEventHandler(self: *Parser) ParseError!ast.EventHandler {
        const ev_tok = self.advance();
        const kind: ast.EventKind = switch (ev_tok.tag) {
            .ev_click => .click,
            .ev_change => .change,
            .ev_submit => .submit,
            else => return self.failAt(ev_tok, "expected @click, @change, or @submit"),
        };

        var action: ast.Expr = undefined;
        if (self.match(.colon) or self.match(.eq)) {
            action = try self.parseExpr();
        } else if (self.match(.l_paren)) {
            action = try self.parseExpr();
            _ = try self.expect(.r_paren, "expected ')' after event action");
        } else {
            return self.failAt(self.peek(), "expected ':', '=', or '(' after event annotation");
        }

        return .{
            .kind = kind,
            .action = action,
            .line = ev_tok.line,
            .col = ev_tok.col,
        };
    }

    fn parseExpr(self: *Parser) ParseError!ast.Expr {
        return self.parseTernary();
    }

    fn parseTernary(self: *Parser) ParseError!ast.Expr {
        const cond = try self.parseOr();
        if (self.match(.question)) {
            const then_expr = try self.parseExpr();
            _ = try self.expect(.colon, "expected ':' in ternary expression");
            const else_expr = try self.parseExpr();
            return .{ .ternary = .{
                .cond = try self.boxExpr(cond),
                .then_expr = try self.boxExpr(then_expr),
                .else_expr = try self.boxExpr(else_expr),
            } };
        }
        return cond;
    }

    fn parseOr(self: *Parser) ParseError!ast.Expr {
        var lhs = try self.parseAnd();
        while (self.match(.pipe_pipe)) {
            const rhs = try self.parseAnd();
            const lhs_ptr = try self.boxExpr(lhs);
            const rhs_ptr = try self.boxExpr(rhs);
            lhs = .{ .binary = .{ .op = .or_op, .lhs = lhs_ptr, .rhs = rhs_ptr } };
        }
        return lhs;
    }

    fn parseAnd(self: *Parser) ParseError!ast.Expr {
        var lhs = try self.parseEquality();
        while (self.match(.amp_amp)) {
            const rhs = try self.parseEquality();
            const lhs_ptr = try self.boxExpr(lhs);
            const rhs_ptr = try self.boxExpr(rhs);
            lhs = .{ .binary = .{ .op = .and_op, .lhs = lhs_ptr, .rhs = rhs_ptr } };
        }
        return lhs;
    }

    fn parseEquality(self: *Parser) ParseError!ast.Expr {
        var lhs = try self.parseComparison();
        while (true) {
            if (self.match(.eq_eq)) {
                const rhs = try self.parseComparison();
                const lhs_ptr = try self.boxExpr(lhs);
                const rhs_ptr = try self.boxExpr(rhs);
                lhs = .{ .binary = .{ .op = .eq, .lhs = lhs_ptr, .rhs = rhs_ptr } };
            } else if (self.match(.bang_eq)) {
                const rhs = try self.parseComparison();
                const lhs_ptr = try self.boxExpr(lhs);
                const rhs_ptr = try self.boxExpr(rhs);
                lhs = .{ .binary = .{ .op = .neq, .lhs = lhs_ptr, .rhs = rhs_ptr } };
            } else {
                break;
            }
        }
        return lhs;
    }

    fn parseComparison(self: *Parser) ParseError!ast.Expr {
        var lhs = try self.parseAdditive();
        while (true) {
            const op: ?ast.BinaryOp = if (self.match(.lt))
                .lt
            else if (self.match(.lt_eq))
                .lte
            else if (self.match(.gt))
                .gt
            else if (self.match(.gt_eq))
                .gte
            else
                null;
            if (op) |bop| {
                const rhs = try self.parseAdditive();
                const lhs_ptr = try self.boxExpr(lhs);
                const rhs_ptr = try self.boxExpr(rhs);
                lhs = .{ .binary = .{ .op = bop, .lhs = lhs_ptr, .rhs = rhs_ptr } };
            } else {
                break;
            }
        }
        return lhs;
    }

    fn parseAdditive(self: *Parser) ParseError!ast.Expr {
        var lhs = try self.parseMultiplicative();
        while (true) {
            if (self.match(.plus)) {
                const rhs = try self.parseMultiplicative();
                const lhs_ptr = try self.boxExpr(lhs);
                const rhs_ptr = try self.boxExpr(rhs);
                lhs = .{ .binary = .{ .op = .add, .lhs = lhs_ptr, .rhs = rhs_ptr } };
            } else if (self.match(.minus)) {
                const rhs = try self.parseMultiplicative();
                const lhs_ptr = try self.boxExpr(lhs);
                const rhs_ptr = try self.boxExpr(rhs);
                lhs = .{ .binary = .{ .op = .sub, .lhs = lhs_ptr, .rhs = rhs_ptr } };
            } else {
                break;
            }
        }
        return lhs;
    }

    fn parseMultiplicative(self: *Parser) ParseError!ast.Expr {
        var lhs = try self.parseUnary();
        while (true) {
            if (self.match(.star)) {
                const rhs = try self.parseUnary();
                const lhs_ptr = try self.boxExpr(lhs);
                const rhs_ptr = try self.boxExpr(rhs);
                lhs = .{ .binary = .{ .op = .mul, .lhs = lhs_ptr, .rhs = rhs_ptr } };
            } else if (self.match(.slash)) {
                const rhs = try self.parseUnary();
                const lhs_ptr = try self.boxExpr(lhs);
                const rhs_ptr = try self.boxExpr(rhs);
                lhs = .{ .binary = .{ .op = .div, .lhs = lhs_ptr, .rhs = rhs_ptr } };
            } else {
                break;
            }
        }
        return lhs;
    }

    fn parseUnary(self: *Parser) ParseError!ast.Expr {
        if (self.match(.bang)) {
            const operand = try self.parseUnary();
            const operand_ptr = try self.boxExpr(operand);
            return .{ .unary = .{ .op = .not, .operand = operand_ptr } };
        }
        if (self.match(.minus)) {
            const operand = try self.parseUnary();
            const operand_ptr = try self.boxExpr(operand);
            return .{ .unary = .{ .op = .neg, .operand = operand_ptr } };
        }
        return self.parsePostfix();
    }

    fn parsePostfix(self: *Parser) ParseError!ast.Expr {
        var expr = try self.parsePrimary();
        while (true) {
            if (self.match(.dot)) {
                const field_tok = try self.expect(.ident, "expected field name after '.'");
                const obj_ptr = try self.boxExpr(expr);
                expr = .{ .field = .{
                    .object = obj_ptr,
                    .name = field_tok.lexeme,
                } };
            } else if (self.match(.l_paren)) {
                var args: std.ArrayListUnmanaged(ast.Expr) = .empty;
                while (self.peek().tag != .r_paren and self.peek().tag != .eof) {
                    try args.append(self.allocator, try self.parseExpr());
                    if (!self.match(.comma)) break;
                }
                _ = try self.expect(.r_paren, "expected ')' after call arguments");
                const callee_ptr = try self.boxExpr(expr);
                expr = .{ .call = .{
                    .callee = callee_ptr,
                    .args = try args.toOwnedSlice(self.allocator),
                } };
            } else {
                break;
            }
        }
        return expr;
    }

    fn parsePrimary(self: *Parser) ParseError!ast.Expr {
        const tok = self.peek();
        switch (tok.tag) {
            .ident, .kw_theme => {
                _ = self.advance();
                return .{ .ident = tok.lexeme };
            },
            .string => {
                _ = self.advance();
                return .{ .string = tok.lexeme };
            },
            .int_lit => {
                _ = self.advance();
                const val = std.fmt.parseInt(i64, tok.lexeme, 10) catch {
                    return self.failAt(tok, "invalid integer literal");
                };
                return .{ .int_lit = val };
            },
            .float_lit => {
                _ = self.advance();
                const val = std.fmt.parseFloat(f64, tok.lexeme) catch {
                    return self.failAt(tok, "invalid float literal");
                };
                return .{ .float_lit = val };
            },
            .color => {
                _ = self.advance();
                const c = lexer.parseHexColor(tok.lexeme) catch {
                    return self.failAt(tok, "invalid hex color literal");
                };
                return .{ .color = c };
            },
            .kw_true => {
                _ = self.advance();
                return .{ .bool_lit = true };
            },
            .kw_false => {
                _ = self.advance();
                return .{ .bool_lit = false };
            },
            .l_bracket => {
                _ = self.advance();
                const dark_tok = try self.expect(.color, "expected dark theme hex color in palette pair");
                _ = try self.expect(.comma, "expected ',' between dark and light hex colors");
                const light_tok = try self.expect(.color, "expected light theme hex color in palette pair");
                _ = try self.expect(.r_bracket, "expected ']' after palette color pair");
                const dark = lexer.parseHexColor(dark_tok.lexeme) catch return self.failAt(dark_tok, "invalid hex color");
                const light = lexer.parseHexColor(light_tok.lexeme) catch return self.failAt(light_tok, "invalid hex color");
                return .{ .color_pair = .{ dark, light } };
            },
            .l_paren => {
                _ = self.advance();
                const inner = try self.parseExpr();
                _ = try self.expect(.r_paren, "expected ')' after expression");
                return inner;
            },
            .invalid => return self.failAt(tok, "unexpected invalid token"),
            else => return self.failAt(tok, "expected expression"),
        }
    }

    fn boxExpr(self: *Parser, expr: ast.Expr) ParseError!*const ast.Expr {
        const ptr = try self.allocator.create(ast.Expr);
        ptr.* = expr;
        return ptr;
    }

    fn peek(self: *const Parser) lexer.Token {
        return self.tokens[self.pos];
    }

    fn peekAt(self: *const Parser, offset: usize) lexer.Token {
        const idx = self.pos + offset;
        if (idx >= self.tokens.len) return self.tokens[self.tokens.len - 1];
        return self.tokens[idx];
    }

    fn advance(self: *Parser) lexer.Token {
        const tok = self.tokens[self.pos];
        if (self.pos + 1 < self.tokens.len) {
            self.pos += 1;
        }
        return tok;
    }

    fn match(self: *Parser, tag: lexer.Tag) bool {
        if (self.peek().tag == tag) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    fn expect(self: *Parser, tag: lexer.Tag, msg: []const u8) ParseError!lexer.Token {
        if (self.peek().tag == tag) {
            return self.advance();
        }
        return self.failAt(self.peek(), msg);
    }

    fn failAt(self: *Parser, tok: lexer.Token, msg: []const u8) ParseError {
        self.diagnostic = .{ .line = tok.line, .col = tok.col, .message = msg };
        return error.SyntaxError;
    }
};

fn isPropNameTag(tag: lexer.Tag) bool {
    return tag == .ident or lexer.isNodeKeyword(tag);
}

fn isEventTag(tag: lexer.Tag) bool {
    return switch (tag) {
        .ev_click, .ev_change, .ev_submit => true,
        else => false,
    };
}

fn tokenToNodeKind(tag: lexer.Tag) ast.NodeKindTag {
    return switch (tag) {
        .kw_row => .row,
        .kw_col => .col,
        .kw_stack => .stack,
        .kw_scroll => .scroll,
        .kw_spacer => .spacer,
        .kw_rect => .rect,
        .kw_text => .text,
        .kw_icon => .icon,
        .kw_image => .image,
        .kw_input => .input,
        else => unreachable,
    };
}
