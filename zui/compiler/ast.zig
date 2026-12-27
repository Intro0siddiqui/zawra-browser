//! Compact arena-allocated AST for the ZUI (Zawra UI) language.

pub const SourceFile = struct {
    themes: []const ThemeDef,
    components: []const ComponentDef,
};

pub const ThemeDef = struct {
    name: []const u8,
    entries: []const ThemeEntry,
    line: u32 = 1,
    col: u32 = 1,
};

pub const ThemeEntry = struct {
    name: []const u8,
    value: Expr,
    line: u32 = 1,
    col: u32 = 1,
};

pub const ComponentDef = struct {
    name: []const u8,
    params: []const Param,
    body: []const Stmt,
    line: u32 = 1,
    col: u32 = 1,
};

pub const Param = struct {
    name: []const u8,
    type_name: []const u8,
    line: u32 = 1,
    col: u32 = 1,
};

pub const NodeKindTag = enum {
    row,
    col,
    stack,
    scroll,
    spacer,
    rect,
    text,
    icon,
    image,
    input,

    pub fn asString(self: NodeKindTag) []const u8 {
        return switch (self) {
            .row => "row",
            .col => "col",
            .stack => "stack",
            .scroll => "scroll",
            .spacer => "spacer",
            .rect => "rect",
            .text => "text",
            .icon => "icon",
            .image => "image",
            .input => "input",
        };
    }
};

pub const EventKind = enum {
    click,
    change,
    submit,
};

pub const EventHandler = struct {
    kind: EventKind,
    action: Expr,
    line: u32 = 1,
    col: u32 = 1,
};

pub const Prop = struct {
    name: []const u8,
    value: Expr,
    line: u32 = 1,
    col: u32 = 1,
};

pub const Stmt = union(enum) {
    node: NodeStmt,
    if_stmt: IfStmt,
    for_stmt: ForStmt,
};

pub const NodeStmt = struct {
    kind: NodeKindTag,
    arg: ?*const Expr = null,
    props: []const Prop,
    events: []const EventHandler,
    children: []const Stmt,
    line: u32 = 1,
    col: u32 = 1,
};

pub const IfStmt = struct {
    cond: Expr,
    then_body: []const Stmt,
    else_body: []const Stmt,
    line: u32 = 1,
    col: u32 = 1,
};

pub const ForStmt = struct {
    item_name: []const u8,
    index_name: ?[]const u8 = null,
    iterable: Expr,
    body: []const Stmt,
    line: u32 = 1,
    col: u32 = 1,
};

pub const UnaryOp = enum {
    not,
    neg,
};

pub const BinaryOp = enum {
    or_op,
    and_op,
    eq,
    neq,
    lt,
    lte,
    gt,
    gte,
    add,
    sub,
    mul,
    div,
};

pub const Expr = union(enum) {
    ident: []const u8,
    field: FieldExpr,
    string: []const u8,
    int_lit: i64,
    float_lit: f64,
    color: u32,
    color_pair: [2]u32,
    bool_lit: bool,
    ternary: TernaryExpr,
    unary: UnaryExpr,
    binary: BinaryExpr,
    call: CallExpr,
};

pub const FieldExpr = struct {
    object: *const Expr,
    name: []const u8,
};

pub const TernaryExpr = struct {
    cond: *const Expr,
    then_expr: *const Expr,
    else_expr: *const Expr,
};

pub const UnaryExpr = struct {
    op: UnaryOp,
    operand: *const Expr,
};

pub const BinaryExpr = struct {
    op: BinaryOp,
    lhs: *const Expr,
    rhs: *const Expr,
};

pub const CallExpr = struct {
    callee: *const Expr,
    args: []const Expr,
};
