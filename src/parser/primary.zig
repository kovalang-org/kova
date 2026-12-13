//! Parse expression atoms, including aggregate and numeric literals.

const std = @import("std");
const binaryRangeBound = @import("../format.zig").binaryRangeBound;
const ast = @import("../ast.zig");
const lexer = @import("../lexer.zig");
const diag = @import("../diag.zig");
const Type = @import("../checked.zig").Type;
const isOneOf = @import("../checker/helpers.zig").isOneOf;
const mathName = @import("../checker/habits/math.zig").mathName;
const Token = lexer.Token;
const Tag = lexer.Tag;
const Expr = ast.Expr;
const Error = @import("../parser.zig").Error;
const Parser = @import("../parser.zig").Parser;
const isBinaryOperator = @import("binary.zig").isBinaryOperator;
const types = @import("types.zig");
const TypeNode = types.TypeNode;

const copy_advice = "write `dst[..] = src`, or name a run, as `buf[at..<" ++ binaryRangeBound("at + src.len()") ++ "] = src`";

/// The fix of an integer literal that is malformed: the forms it may take.
const int_forms = "write it in decimal (`255`), hex (`0xFF`), octal (`0o644`) or binary (`0b1010`); `_` may group digits, as in `1_000_000`";

/// The conversion `e` is, in parentheses or not, of a number or array literal to a number or
/// array type, as `u32(5)` or `[_]u32([1, 2])`: the literal given a type (design/tooling.md).
pub fn typedLiteral(e: *const Expr) ?@FieldType(Expr.Kind, "call") {
    const x = e.stripParens();
    // `u32<u8>(5)` is no conversion's spelling: the checker refuses its type arguments.
    if (x.kind != .call or x.kind.call.args.len != 1 or x.kind.call.type_args != null) return null;
    const call = x.kind.call;
    const arg = call.args[0].stripParens();
    const number = if (Type.fromName(call.callee.text)) |t| t.isNumber() else false;
    const fits = switch (arg.kind) {
        .int, .float => number,
        .array_lit => std.mem.startsWith(u8, call.callee.text, "["),
        else => false,
    };
    return if (fits) call else null;
}

/// Whether `e` is a field or an item of a place, as `m.slots[i]`: what Rust's
/// `let mut x = …` copies, and a writable `let` names.
pub fn isPlacePath(e: *const Expr) bool {
    var at = e.stripParens();
    if (at.kind != .field and at.kind != .index and at.kind != .slice) return false;
    while (true) at = switch (at.kind) {
        .field => |f| f.object.stripParens(),
        .index => |x| x.object.stripParens(),
        .slice => |x| x.object.stripParens(),
        .name => return true,
        else => return false,
    };
}

/// Whether a token of tag `tag` may start a value, as a condition after `while` does.
pub fn startsValue(tag: Tag) bool {
    return switch (tag) {
        .ident, .int, .float, .string, .foreign_string, .char, .kw_true, .kw_false, .kw_null, .l_paren, .bang, .minus => true,
        else => false,
    };
}

const LiteralAhead = enum { no, yes, empty_in_header, positional };

/// Whether the `{` after a capitalised name starts a struct literal: when a field name
/// and `:` follow it, `..`, or `}` outside the header of an `if` or a
/// `for`. A field name followed by `,` or `}` is a literal too, written with shorthand,
/// which the literal reports. A pattern can also have these forms, for the pattern
/// diagnostic to reject. In a value header, `Name{}` followed by more of the expression
/// is an empty literal that needs parentheses. Anything else after the `{` outside a header
/// and a pattern, where no block follows a name, is Go's literal of values with no field
/// names, `Point{1, 2}` (`parsePositional`).
fn literalAhead(p: *Parser, brace: usize) LiteralAhead {
    const ahead = namedLiteralForm(p, brace);
    if (ahead != .no or p.in_header or p.in_pattern) return ahead;
    return .positional;
}

fn namedLiteralForm(p: *Parser, brace: usize) LiteralAhead {
    var i = brace + 1;
    while (p.tokens[i].tag == .newline) i += 1;
    const first = p.tokens[i];
    const in_value_header = p.in_header and !p.in_pattern;
    if (first.tag == .dot_dot) return .yes;
    if (first.tag == .ident) {
        var j = i + 1;
        while (p.tokens[j].tag == .newline) j += 1;
        const after = p.tokens[j].tag;
        if (after == .colon) return .yes;
        if (!in_value_header and (after == .comma or after == .r_brace)) return .yes;
        return .no;
    }
    if (first.tag != .r_brace) return .no;
    if (!in_value_header) return .yes;
    // `if x == Limit {}`, with the block empty, is followed by the end of the line or `else`.
    if (i != brace + 1) return .no;
    return switch (p.tokens[i + 1].tag) {
        .newline, .eof, .kw_else, .r_brace, .r_paren, .comma => .no,
        else => .empty_in_header,
    };
}

/// Whether `name` names a type: it is capitalised after its module, if it has one, as
/// `Token` and `scan::Token`.
fn isTypeName(name: []const u8) bool {
    const last = if (std.mem.lastIndexOf(u8, name, "::")) |k| name[k + 2 ..] else name;
    return ast.isTypeShaped(last);
}

/// A dotted type starts a literal or qualifies a variant pattern. Elsewhere, leave
/// the dots to ordinary member parsing, which can tell a value from a module.
fn dottedLiteralOrVariant(p: *Parser) Error!?*Expr {
    const end = types.dottedPathEnd(p, p.pos) orelse return null;
    var after = nextInExpr(p, end);
    const generic = p.tokens[after].tag == .less;
    if (generic) after = nextInExpr(p, @import("postfix.zig").typeArgsEnd(p, after) orelse return null);
    const literal = if (p.tokens[after].tag == .l_brace) literalAhead(p, after) else .no;
    if (literal == .no) {
        if (p.tokens[after].tag != .dot) return null;
        const variant = nextInExpr(p, after);
        if (p.tokens[variant].tag != .ident or !ast.isTypeShaped(p.text(p.tokens[variant]))) return null;
        if (!p.in_pattern) {
            const brace = nextInExpr(p, variant);
            if (p.tokens[brace].tag != .l_brace or literalAhead(p, brace) == .no) return null;
        }
    }
    // Keep Go's migration advice for `sync.WaitGroup{}` unless `sync` is an import.
    const module = p.text(p.tokens[p.pos]);
    if (@import("concurrency.zig").goWaitGroupType(module, p.text(p.tokens[end])) and p.tokenAfter(p.tokenAfter(p.pos)) == end) {
        for (p.imports.items) |imp| {
            if (std.mem.eql(u8, imp.binds(), module)) break;
        } else return null;
    }
    const path = try types.typePath(p, "a type name", .type_name);
    var name: ast.Name = .{ .text = path.text, .start = path.start };
    if (generic) {
        const node: TypeNode = .{ .depth = 0, .kind = .{ .name = name.text }, .args = try p.parseTypeArgs() };
        name.text = try node.text(p.arena);
    }
    switch (literal) {
        .no => return try p.newExpr(name.start, p.lastEnd(), .{ .name = name.text }),
        .empty_in_header => try emptyInHeader(p, name.start, name.text),
        .positional => return try parsePositional(p, name, null),
        .yes => {},
    }
    return try parseStructLit(p, name, null);
}

fn nextInExpr(p: *Parser, at: usize) usize {
    return if (p.paren_depth > 0) p.tokenAfter(at) else at + 1;
}

/// Confirm that a constant-shaped member is a literal before reading type arguments.
fn namedLiteralAhead(p: *Parser) bool {
    const brace = if (p.peek().tag == .less) nextInExpr(p, p.typeArgsAhead() orelse return false) else p.pos;
    return p.tokens[brace].tag == .l_brace and literalAhead(p, brace) == .yes;
}

/// The literal `Type.Variant{ … }` when the `{` after `Type.Variant` starts one, as
/// after a capitalised name. `object` is what stands before the dot.
pub fn literalAfter(p: *Parser, object: *const Expr, variant: ast.Name) Error!?*Expr {
    if (p.peek().tag != .l_brace or object.kind != .name or !std.ascii.isUpper(variant.text[0])) return null;
    if (!isTypeName(object.kind.name)) return null;
    const type_name: ast.Name = .{ .text = object.kind.name, .start = object.start };
    switch (literalAhead(p, p.pos)) {
        .no => return null,
        .positional => return try parsePositional(p, type_name, variant),
        .yes => {},
        .empty_in_header => try emptyInHeader(p, object.start, try p.diags.print("{s}.{s}", .{ type_name.text, variant.text })),
    }
    return try parseStructLit(p, type_name, variant);
}

/// `List<T>{ a, b }`, from the `{`, reported: a list is made by `from`.
fn listBraces(p: *Parser, name: ast.Name) Error!*Expr {
    _ = p.advance();
    p.paren_depth += 1;
    var items: std.ArrayList(u8) = .empty;
    while (p.peek().tag != .r_brace) {
        const v = p.parseValue() catch |err| switch (err) {
            error.Syntax => {
                p.skipPastClose();
                return error.Syntax;
            },
            else => |x| return x,
        };
        try items.print(p.arena, "{s}{s}", .{ if (items.items.len == 0) "" else ", ", p.source(v) });
        if (p.peek().tag != .comma) break;
        _ = p.advance();
    }
    const close = try p.expect(.r_brace, "`}` after the items");
    p.paren_depth -= 1;
    try p.report(name.start, "list-literal", try p.diags.print("`{s}{{ … }}` is no literal: a list of items is made by `from`, which moves the items of an array in", .{name.text}), try p.diags.print("write `{s}.from([{s}])`", .{ if (std.mem.startsWith(u8, name.text, "std::")) name.text["std::".len..] else name.text, items.items }));
    return p.newExpr(name.start, close.end, .bad);
}

/// Reports `Name{}` in the header of an `if` or a `for`, at `at`.
fn emptyInHeader(p: *Parser, at: u32, name: []const u8) !void {
    try p.report(at, "syntax", try p.diags.print("in the header of an `if`, a `for` or a `match`, `{s}{{}}` reads as `{s}` and an empty block", .{ name, name }), try p.diags.print("put the literal in parentheses: `({s}{{}})`", .{name}));
}

/// `Name{ field: value, … }`, or a variant's `Name.Variant{ … }`, from the `{`. Inside
/// the braces a newline is layout, as in `( )`. A field written without its value, as
/// in `Point{ x, y }`, is reported once.
fn parseStructLit(p: *Parser, name: ast.Name, variant: ?ast.Name) Error!*Expr {
    return parseStructLitInner(p, name, variant) catch |err| switch (err) {
        // The statement is skipped from past the literal's `}`, so its braces balance.
        error.Syntax => {
            p.skipPastClose();
            return error.Syntax;
        },
        else => |e| return e,
    };
}

fn parseStructLitInner(p: *Parser, name: ast.Name, variant: ?ast.Name) Error!*Expr {
    const open = p.advance();
    p.paren_depth += 1;
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = false;
    var fields: std.ArrayList(ast.FieldInit) = .empty;
    var shorthand = false;
    var rest: ?u32 = null;
    var rest_comma: u32 = 0;
    while (p.peek().tag != .r_brace) {
        if (p.peek().tag == .dot_dot) {
            const dots = p.advance();
            rest = dots.start;
            if (!p.in_pattern) {
                if (dots.end - dots.start != 2) try p.reportEdit(dots.start, "struct-defaults", "a struct literal takes declared defaults with `..`, not `...`", .{ dots.start, dots.end }, "..", "");
                if (p.peek().tag != .r_brace and p.peek().tag != .comma) {
                    const first = p.peek();
                    const rust = std.mem.eql(u8, p.text(first), "Default") and p.peekAt(1).tag == .colon_colon and
                        std.mem.eql(u8, p.text(p.peekAt(2)), "default") and p.peekAt(3).tag == .l_paren and p.peekAt(4).tag == .r_paren;
                    const count: usize = if (rust) 5 else if (std.mem.eql(u8, p.text(first), "default") and
                        (p.peekAt(1).tag == .r_brace or p.peekAt(1).tag == .comma)) 1 else 0;
                    if (count > 0) {
                        for (0..count) |_| _ = p.advance();
                        try p.reportEdit(dots.start, "struct-defaults", "`..` by itself takes the defaults declared on the struct's fields", .{ dots.start, p.lastEnd() }, "..", "");
                    } else {
                        _ = try p.parseValue();
                        try p.report(dots.start, "struct-update", "a struct literal cannot take fields from another value with `..`", "name the fields and their values; use bare `..` only for declared defaults");
                    }
                }
                if (p.peek().tag == .comma) rest_comma = p.advance().start;
            }
            break;
        }
        const f = try p.expect(.ident, "a field name");
        const field_name: ast.Name = .{ .text = p.text(f), .start = f.start };
        const sep = p.peek();
        var value: *Expr = undefined;
        if (sep.tag == .colon) {
            _ = p.advance();
            value = try p.parseValue();
        } else if (sep.tag == .comma or sep.tag == .r_brace) {
            shorthand = true;
            value = try p.newExpr(f.start, f.end, .{ .name = field_name.text });
        } else {
            return p.fail(sep.start, try p.diags.print("expected `:` after the field name `{s}`, found {s}", .{ field_name.text, try p.describe(sep) }), try p.diags.print("write `{s}: ` and its value", .{field_name.text}));
        }
        try fields.append(p.arena, .{ .name = field_name, .value = value });
        if (p.peek().tag != .comma) break;
        _ = p.advance();
    }
    const close = p.peek();
    if (close.tag != .r_brace) {
        if (p.src.lineCol(close.start).line != p.src.lineCol(open.start).line) return p.fail(open.start, "this `{` is not closed", "add the `}` after the literal's last field");
        return p.fail(close.start, try p.diags.print("expected `,` or `}}` after a field's value, found {s}", .{try p.describe(close)}), "separate the fields with `,`");
    }
    _ = p.advance();
    p.paren_depth -= 1;
    const e = try p.newExpr(name.start, close.end, .{ .struct_lit = .{ .type_name = name, .variant = variant, .fields = fields.items, .rest = rest, .rest_comma = rest_comma, .open = open.start } });
    // Pattern diagnostics handle the whole brace form, not just its shorthand fields.
    if (!shorthand or p.in_pattern) return e;
    var fix: std.ArrayList(u8) = .empty;
    if (variant) |v| try fix.print(p.arena, "write `{s}.{s}{{ ", .{ name.text, v.text }) else try fix.print(p.arena, "write `{s}{{ ", .{name.text});
    for (fields.items, 0..) |f, k| try fix.print(p.arena, "{s}{s}: {s}", .{ if (k > 0) ", " else "", f.name.text, p.source(f.value) });
    if (rest != null) try fix.appendSlice(p.arena, ", ..");
    try fix.appendSlice(p.arena, " }`");
    try p.report(name.start, "syntax", if (variant == null) "a struct literal gives each field as `name: value`; there is no shorthand" else "a variant's literal gives each field as `name: value`; there is no shorthand", fix.items);
    e.kind = .bad;
    return e;
}

/// Go's `Point{1, 2}` or `Shape.Rect{3, 4}`, from the `{`, or C's `{1, 2}` where a value
/// is expected, with no `name`: values with no field names, which the checker reports with
/// the literal they make (see `ast.Expr.Kind.positional`). An item `x = 1` or `.x = 1`
/// names its field.
fn parsePositional(p: *Parser, name: ?ast.Name, variant: ?ast.Name) Error!*Expr {
    return parsePositionalInner(p, name, variant) catch |err| switch (err) {
        // The statement is skipped from past the `}`, so its braces balance.
        error.Syntax => {
            p.skipPastClose();
            return error.Syntax;
        },
        else => |e| return e,
    };
}

fn parsePositionalInner(p: *Parser, name: ?ast.Name, variant: ?ast.Name) Error!*Expr {
    const open = p.advance();
    p.paren_depth += 1;
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = false;
    var items: std.ArrayList(*Expr) = .empty;
    while (p.peek().tag != .r_brace) {
        // TypeScript's `{ x: 1 }` names its field as a literal does.
        const field = p.peek().tag == .ident and p.peekNext().tag == .colon;
        try items.append(p.arena, if (field or namedArgAhead(p)) try namedArg(p) else try p.parseValue());
        if (p.peek().tag != .comma) break;
        _ = p.advance();
    }
    const close = p.peek();
    if (close.tag != .r_brace) {
        if (p.src.lineCol(close.start).line != p.src.lineCol(open.start).line) return p.fail(open.start, "this `{` is not closed", "add the `}` after the literal's last value");
        // Python's and JavaScript's `{"a": 1}`.
        if (close.tag == .colon and name == null) return p.fail(close.start, "there is no map literal: a `{` where a value goes starts no literal of its own", "make the map with `Map<K, V>.new()`, then add each entry with `m->put(key, value)`");
        return p.fail(close.start, try p.diags.print("expected `,` or `}}` after a value, found {s}", .{try p.describe(close)}), "separate the values with `,`");
    }
    _ = p.advance();
    p.paren_depth -= 1;
    const start = if (name) |n| n.start else open.start;
    return p.newExpr(start, close.end, .{ .positional = .{ .type_name = name, .variant = variant, .items = items.items } });
}

/// Whether `name = value` or `.name = value` comes next: a keyword argument, or a
/// field named in C's braces (see `ast.Expr.Kind.named_arg`).
pub fn namedArgAhead(p: *Parser) bool {
    const at: usize = @intFromBool(p.peek().tag == .dot);
    return p.peekAt(at).tag == .ident and p.peekAt(at + 1).tag == .equal;
}

/// `name = value` or `.name = value`, after `namedArgAhead`; or `name: value` in braces.
pub fn namedArg(p: *Parser) Error!*Expr {
    const first = p.peek();
    if (first.tag == .dot) _ = p.advance();
    const n = p.advance();
    _ = p.advance();
    const value = try p.parseValue();
    return p.newExpr(first.start, value.end, .{ .named_arg = .{ .name = .{ .text = p.text(n), .start = n.start }, .value = value } });
}

/// `.{a, b}`, Zig's anonymous list, which the checker reports (see `ast.Expr.Kind.tuple`);
/// or a struct literal without its type, as Zig's `.{ .x = 1 }` or `.{ x: 1 }`, reported
/// here.
pub fn tuple(p: *Parser) Error!*Expr {
    return tupleInner(p) catch |err| switch (err) {
        // The statement is skipped from past the `}`, so its braces balance.
        error.Syntax => {
            p.skipPastClose();
            return error.Syntax;
        },
        else => |e| return e,
    };
}

fn tupleInner(p: *Parser) Error!*Expr {
    const dot = p.advance();
    const open = p.advance();
    p.paren_depth += 1;
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = false;
    var items: std.ArrayList(*Expr) = .empty;
    // The fields of a struct literal without its type, as the fix writes them.
    var fields: std.ArrayList(u8) = .empty;
    while (p.peek().tag != .r_brace) {
        const zig_field = p.peek().tag == .dot and p.peekAt(1).tag == .ident and p.peekAt(2).tag == .equal;
        if (zig_field or (p.peek().tag == .ident and p.peekAt(1).tag == .colon)) {
            if (zig_field) _ = p.advance();
            const name = p.text(p.advance());
            _ = p.advance();
            const value = try p.parseValue();
            try fields.print(p.arena, "{s}{s}: {s}", .{ if (fields.items.len > 0) ", " else "", name, p.source(value) });
        } else try items.append(p.arena, try p.parseValue());
        if (p.peek().tag != .comma) break;
        _ = p.advance();
    }
    const close = p.peek();
    if (close.tag != .r_brace) {
        if (p.src.lineCol(close.start).line != p.src.lineCol(open.start).line) return p.fail(open.start, "this `{` is not closed", "add the `}` after the list's last item");
        return p.fail(close.start, try p.diags.print("expected `,` or `}}` after an item, found {s}", .{try p.describe(close)}), "separate the items with `,`");
    }
    _ = p.advance();
    p.paren_depth -= 1;
    if (fields.items.len > 0) {
        try p.report(dot.start, "tuple", "there is no `.{…}`: a struct literal names its type before the `{`, and gives each field as `name: value`", try p.diags.print("write `T{{ {s} }}`, with the struct's name for `T`", .{fields.items}));
        return p.newExpr(dot.start, close.end, .bad);
    }
    return p.newExpr(dot.start, close.end, .{ .tuple = items.items });
}

/// `[a, b, c]`, an array literal (design/memory.md), whose items may go on lines of
/// their own; or an array type before a function of it, as `[256]u8` in
/// `[256]u8.filled(0)`: a name, as `List<u32>` is before `.new()`; or a
/// conversion to one, as `[_]u32([5, 1, 4])`, a call, as `u32(5)` is.
pub fn arrayLiteral(p: *Parser) Error!*Expr {
    const open = p.peek();
    if (try goListLiteral(p)) |e| return e;
    if (arrayTypeAhead(p)) {
        const node = try p.typeNode("a type");
        const name: ast.Name = .{ .text = try node.text(p.arena), .start = open.start };
        if (p.peek().tag == .l_paren) {
            const args = try p.parseArgs(open.start);
            return p.newExpr(open.start, p.tokens[p.pos - 1].end, .{ .call = .{ .callee = name, .args = args } });
        }
        return p.newExpr(open.start, p.tokens[p.pos - 1].end, .{ .name = name.text });
    }
    _ = p.advance();
    p.paren_depth += 1;
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = false;
    var items: std.ArrayList(*Expr) = .empty;
    while (p.peek().tag != .r_bracket) {
        try items.append(p.arena, try p.parseValue());
        if (p.peek().tag != .comma) break;
        _ = p.advance();
    }
    // Rust's `[0; 16]`: read for the checker, which names the type's `filled`.
    if (items.items.len == 1 and p.peek().tag == .semicolon) {
        _ = p.advance();
        const count = try p.parseValue();
        const end = try p.expect(.r_bracket, "`]` after the count");
        p.paren_depth -= 1;
        return p.newExpr(open.start, end.end, .{ .repeat = .{ .item = items.items[0], .count = count } });
    }
    const close = p.peek();
    if (close.tag != .r_bracket) {
        if (p.src.lineCol(close.start).line != p.src.lineCol(open.start).line) return p.fail(open.start, "this `[` is not closed", "add the `]` after the literal's last item");
        return p.fail(close.start, try p.diags.print("expected `,` or `]` after an item, found {s}", .{try p.describe(close)}), "separate the items with `,`");
    }
    _ = p.advance();
    p.paren_depth -= 1;
    return p.newExpr(open.start, close.end, .{ .array_lit = items.items });
}

/// Go's `make([]u32, n)` and `make(map[string]u32)`, from `make`: reported, with the
/// `List` or the `Map` its fix makes, and read as nothing more.
fn goMake(p: *Parser) Error!*Expr {
    const kw = p.advance();
    const open = p.advance();
    const paren_depth = p.paren_depth;
    defer p.paren_depth = paren_depth;
    p.paren_depth += 1;
    var made: []const u8 = undefined;
    var list_item: ?*TypeNode = null;
    if (p.isWord(p.peek(), "map")) {
        _ = p.advance();
        _ = try p.expect(.l_bracket, "`[` and the type of the keys after `map`");
        const key = try p.typeNode("the type of the keys");
        _ = try p.expect(.r_bracket, "`]` after the type of the keys");
        const value = try p.typeNode("the type of the values");
        made = try p.diags.print("Map<{s}, {s}>", .{ try key.text(p.arena), try value.text(p.arena) });
    } else {
        const node = try p.typeNode("a type");
        if (node.kind != .slice) return p.fail(kw.start, "there is no function `make`: a list is made by `List<T>.new()`, and an array is written `[a, b, c]`", null);
        list_item = node.kind.slice;
        made = try p.diags.print("List<{s}>", .{try node.kind.slice.text(p.arena)});
    }
    var args: std.ArrayList(*Expr) = .empty;
    while (p.peek().tag == .comma) {
        _ = p.advance();
        try args.append(p.arena, try p.parseValue());
    }
    const close = try p.closeParen(open);
    const message = "there is no function `make`: a list or a map is made by a function of its type, `new` for an empty one, and grows as items go in";
    // A list's length, its items each the type's zero, which `filled` gives where it has
    // one; a map's size hint, which `new` has no need of.
    const len: ?*Expr = if (list_item != null and args.items.len > 0 and !isZero(args.items[0])) args.items[0] else null;
    const capacity: ?*Expr = if (list_item != null and args.items.len > 1) args.items[1] else null;
    const zero: ?[]const u8 = if (list_item) |item| try item.startValue(p.arena) else null;
    if (len) |n| {
        if (zero) |z| {
            try p.reportEdit(kw.start, "unknown-function", message, .{ kw.start, close.end }, try p.diags.print("{s}.filled({s}, {s})", .{ made, p.source(n), z }), ", which holds that many, each the same");
        } else try p.report(kw.start, "unknown-function", message, try p.diags.print("write `{s}.new()`, and `->push(x)` each item; or `{s}.filled({s}, x)` for that many of one `x`", .{ made, made, p.source(n) }));
    } else if (capacity) |cap| {
        // Go's capacity: room the list keeps, which `->reserve` makes on a line of its own.
        const name = if (p.into) |i| i.name else "xs";
        try p.report(kw.start, "unknown-function", message, try p.diags.print("write `{s}.new()`, and `{s}->reserve({s})` on the next line, which makes room for that many", .{ made, name, p.source(cap) }));
    } else try p.reportEdit(kw.start, "unknown-function", message, .{ kw.start, close.end }, try p.diags.print("{s}.new()", .{made}), "");
    return p.newExpr(kw.start, close.end, .bad);
}

/// Whether Go's `make([]T…` or `make(map[K]V…` is next: a type after the `[]` or the
/// `map[K]`, so a function `make` given `[]` or `map[k..]` is called as any other.
fn goMakeAhead(p: *Parser) bool {
    if (!p.isWord(p.peek(), "make") or p.peekNext().tag != .l_paren) return false;
    var i = p.pos + 2;
    if (p.isWord(p.tokens[i], "map")) {
        i += 1;
        if (p.tokens[i].tag != .l_bracket) return false;
        var depth: u32 = 0;
        while (true) : (i += 1) switch (p.tokens[i].tag) {
            .l_bracket => depth += 1,
            .r_bracket => {
                depth -= 1;
                if (depth == 0) break;
            },
            .newline, .eof, .r_paren, .l_brace => return false,
            else => {},
        };
    } else if (p.tokens[i].tag == .l_bracket and p.tokens[i + 1].tag == .r_bracket) {
        i += 1;
    } else return false;
    return switch (p.tokens[i + 1].tag) {
        .ident, .l_bracket, .question => true,
        else => false,
    };
}

/// Whether `e` is the literal `0`.
fn isZero(e: *const Expr) bool {
    return e.kind == .int and e.kind.int.magnitude == 0;
}

/// Go's `[]u32{1, 2, 3}`, and `[3]u32{…}`, from the `[`: reported, with the array
/// literal its fix writes, and read as nothing more. Null where no `{` follows the type.
fn goListLiteral(p: *Parser) Error!?*Expr {
    const open = p.peek();
    if (p.tokens[p.pos + 1].tag != .r_bracket and p.arrayLengthAt(p.pos) == null) return null;
    const pos = p.pos;
    const reported = p.diags.items.items.len;
    const node = p.typeNode("a type") catch |err| switch (err) {
        error.Syntax => null,
        else => |x| return x,
    };
    if (node == null or p.peek().tag != .l_brace or (node.?.kind != .slice and node.?.kind != .array)) {
        p.pos = pos;
        p.diags.items.shrinkRetainingCapacity(reported);
        return null;
    }
    const item = try (if (node.?.kind == .slice) node.?.kind.slice else node.?.kind.array.item).text(p.arena);
    const written = std.mem.trimEnd(u8, p.src.text[open.start..p.advance().start], " \t");
    const paren_depth = p.paren_depth;
    defer p.paren_depth = paren_depth;
    p.paren_depth += 1;
    var items: std.ArrayList(u8) = .empty;
    while (p.peek().tag != .r_brace) {
        const v = p.parseValue() catch |err| switch (err) {
            error.Syntax => {
                p.skipPastClose();
                return error.Syntax;
            },
            else => |x| return x,
        };
        try items.print(p.arena, "{s}{s}", .{ if (items.items.len == 0) "" else ", ", p.source(v) });
        if (p.peek().tag != .comma) break;
        _ = p.advance();
    }
    const close = try p.expect(.r_brace, "`}` after the items");
    p.paren_depth = paren_depth;
    const literal = try p.diags.print("[{s}]", .{items.items});
    const message = try p.diags.print("`{s}{{ … }}` is no literal: an array's items are written in `[ ]`, and take their type from where they go", .{written});
    const grows = try p.diags.print("; for a list that grows, `List<{s}>.from({s})`", .{ item, literal });
    // The whole value of a `let` or a `var` with no type: the type goes on the name.
    const into = if (p.into) |i| if (i.keyword != null and i.type_text == null and i.value_start == open.start and Parser.endsStatement(p.peek().tag)) i else null else null;
    if (into) |i| {
        const eq = std.mem.lastIndexOfScalar(u8, p.src.text[0..open.start], '=').?;
        const name_end: u32 = @intCast(std.mem.trimEnd(u8, p.src.text[0..eq], " \t").len);
        const typed = try p.diags.print(": [_]{s}", .{item});
        const pieces = try p.arena.dupe(diag.Piece, &.{ .{ .start = name_end, .end = name_end, .text = typed }, .{ .start = open.start, .end = close.end, .text = literal } });
        try p.diags.addEdit(p.src, open.start, "list-literal", message, try p.diags.print("write `{s} {s}{s} = {s}`{s}", .{ i.keyword.?, i.name, typed, literal, grows }), pieces);
    } else try p.reportEdit(open.start, "list-literal", message, .{ open.start, close.end }, literal, grows);
    return p.newExpr(open.start, close.end, .bad);
}

/// Whether an array type starts at the `[` next, as `[4]u8` or `[2][n]u8`: a length in
/// brackets, once or more, then the type of the items.
fn arrayTypeAhead(p: *Parser) bool {
    var i = p.pos;
    while (p.arrayLengthAt(i)) |close| i = close + 1;
    if (i == p.pos) return false;
    const item = p.tokens[i];
    return switch (item.tag) {
        .ident, .question, .l_paren, .kw_fn => true,
        .keyword => p.isKeyword(item, "export"), // `arrayLengthAt` saw the following `fn`.
        else => false,
    };
}

/// Reports a word other languages stop the program with, `what`, at the next token, and
/// reads it with a `!` and an argument list after it, if there are. The fix is `panic`.
fn noPanicWord(p: *Parser, what: []const u8) Error!*Expr {
    const t = p.advance();
    const bang = p.tokens[p.pos].tag == .bang;
    if (bang) p.pos += 1;
    if (p.tokens[p.pos].tag == .l_paren) _ = try p.takeParens("add the `)`");
    const shown = if (bang and !std.mem.endsWith(u8, what, "()`")) try p.diags.print("`{s}!()`", .{p.text(t)}) else what;
    try p.report(t.start, "panic", try p.diags.print("there is no {s}: `panic` stops the program, with a reason that says why", .{shown}), "write `panic(\"…\")`, with what went wrong, as in `panic(\"a remainder of 3 is 0, 1 or 2\")`");
    return p.newExpr(t.start, p.tokens[p.pos - 1].end, .bad);
}

/// What `return`, `break`, `continue` or `panic` does, for a message that says why it
/// gives no value.
pub fn exitDoes(tag: Tag) []const u8 {
    return switch (tag) {
        .kw_return => "it leaves the function",
        .kw_break => "it leaves the loop",
        .kw_continue => "it starts the loop's next pass",
        else => "it stops the program",
    };
}

/// `return`, `break`, `continue` or `panic`, at `t`, where a value is expected. It is
/// reported, the statement it starts is read, and the whole is an expression with an
/// error, so the line gets this one error.
fn exitValue(p: *Parser, t: Token) Error!*Expr {
    const read = readExit(p, t);
    const end = p.tokens[p.pos - 1].end;
    // The fix shows the statement as written, if it reads; a `panic` that doesn't, or
    // `panic` alone, as a name, with a reason to write.
    const read_ok = if (read) |_| true else |_| false;
    const shown = if (read_ok and end != t.end) p.src.text[t.start..end] else if (t.tag == .kw_panic) "panic(\"…\")" else p.text(t);
    try p.report(t.start, "exit-value", try p.diags.print("`{s}` is a statement, not a value: {s}, so it gives none", .{ p.text(t), exitDoes(t.tag) }), try p.diags.print("write `{s}` on a line of its own, in a block or in the body of an arm of a `match`; when it depends on a condition, put it in the block of an `if`", .{shown}));
    try read;
    return p.newExpr(t.start, end, .bad);
}

/// Reads the exit statement that starts at `t`, inside a value: a `return` and its value
/// up to whatever ends the value, a `panic` and its reason. A `break` marks its loop, as
/// the statement would, so the loop isn't taken to run forever.
fn readExit(p: *Parser, t: Token) Error!void {
    switch (t.tag) {
        .kw_panic => {
            const after = p.tokens[p.pos + 1].tag;
            if (after == .l_paren or after == .bang) _ = try p.parsePanic() else _ = p.advance();
        },
        .kw_return => {
            _ = p.advance();
            switch (p.peek().tag) {
                .newline, .r_brace, .eof, .comma, .r_paren, .l_brace, .semicolon => {},
                else => _ = try p.parseValue(),
            }
        },
        else => {
            _ = p.advance();
            if (t.tag == .kw_break) {
                if (p.loop_has_break) |b| b.* = true;
            }
        },
    }
}

/// `c::name` or `c::name(args)`, after `c`, `module`: a name of the package's `c.h`, as C
/// spells it (design/c-abi.md). The capitalisation rules stop at `c::`, and C has no type
/// arguments, so `<` after one is less-than.
fn cPath(p: *Parser, module: ast.Name) Error!*Expr {
    _ = p.advance();
    p.found.uses_c = true;
    const n = try p.cWord();
    const name: ast.Name = .{ .text = p.text(n), .start = n.start };
    // `c::struct_point{ x: 1 }`, which the checker reports: a C struct has no literal.
    if (p.peek().tag == .l_brace and literalAhead(p, p.pos) == .yes) return parseStructLit(p, .{ .text = p.src.text[module.start..n.end], .start = module.start }, null);
    if (p.peek().tag != .l_paren) return p.newExpr(module.start, n.end, .{ .path_call = .{ .module = module, .name = name, .args = &.{}, .value = true } });
    const args = try p.parseArgs(module.start);
    return p.newExpr(module.start, p.tokens[p.pos - 1].end, .{ .path_call = .{ .module = module, .name = name, .args = args } });
}

/// The name after `c::`, a reserved word here included: `c::lock(…)`.
pub fn cWord(p: *Parser) Error!Token {
    const t = p.peek();
    if (t.tag == .ident or t.tag == .keyword or std.mem.startsWith(u8, @tagName(t.tag), "kw_")) return p.advance();
    return p.fail(t.start, try p.diags.print("expected a name of `c.h` after `c::`, found {s}", .{try p.describe(t)}), null);
}

/// Reports `lit`, the text of the `int` token `t`, which is neither an integer literal nor
/// a span literal: a leading zero, as `0644`, gets both readings; a span habit, as `5sec`,
/// the span; an uppercase prefix, as `0O17`, the edit to its lowercase; else what is wrong
/// is named: a prefix alone, as `0o`, a digit its base hasn't, as the `8` of `0o8`, or a `_`
/// not between two digits.
pub fn badInt(p: *Parser, t: Token, lit: []const u8) Error!void {
    if (lexer.parseInt(lit) == .leading_zero) {
        const trimmed = std.mem.trimStart(u8, lit, "0_");
        const decimal = if (trimmed.len == 0) "0" else trimmed;
        const message = try p.diags.print("`{s}` starts with `0`: a decimal literal has no leading zero, and an octal one starts with `0o`", .{lit});
        // C's reading of it, where it differs: `0644` is 420 there.
        const octal = std.fmt.parseInt(u64, lit, 8) catch null;
        const decimal_value = std.fmt.parseInt(u64, decimal, 10) catch null;
        if (octal != null and octal != decimal_value)
            return p.report(t.start, "bad-literal", message, try p.diags.print("write `{s}` for the decimal number, or `0o{s}` for C's octal {s}", .{ decimal, decimal, lit }));
        return p.reportEdit(t.start, "bad-literal", message, .{ t.start, t.end }, decimal, "");
    }
    if (try lexer.spanFix(p.arena, lit)) |fix| return p.spanHabit(t, lit, fix);
    const message = try p.diags.print("`{s}` is not an integer literal", .{lit});
    const upper = lit.len >= 2 and lit[0] == '0' and std.mem.indexOfScalar(u8, "XOB", lit[1]) != null;
    const lowered = if (upper) try p.diags.print("0{c}{s}", .{ std.ascii.toLower(lit[1]), lit[2..] }) else lit;
    if (upper and lexer.parseInt(lowered) != .malformed)
        return p.reportEdit(t.start, "bad-literal", try p.diags.print("{s}: its prefix is lowercase", .{message}), .{ t.start, t.end }, lowered, "");
    const base = lexer.intBase(lowered);
    const digits = if (base == 10) lowered else lowered[2..];
    const why = why: {
        if (digits.len == 0) break :why "no digit follows its prefix";
        for (digits) |c| {
            if (c == '_' or (std.fmt.charToDigit(c, base) catch null) != null) continue;
            const name = switch (base) {
                16 => "a hex digit, 0 to 9 and A to F",
                10 => "a decimal digit",
                8 => "an octal digit, 0 to 7",
                else => "a binary digit, 0 or 1",
            };
            break :why try p.diags.print("`{c}` is not {s}", .{ c, name });
        }
        break :why "a `_` sits between two digits";
    };
    try p.report(t.start, "bad-literal", try p.diags.print("{s}: {s}{s}", .{ message, if (upper) "its prefix is lowercase, and " else "", why }), int_forms);
}

pub fn parsePrimary(p: *Parser) Error!*Expr {
    const t = p.peek();
    // A reserved word a field of a pattern would bind, as in Rust's `Shape.Circle{ r: test }`:
    // read as a name, as any other there, so the pattern's one error is that it binds.
    const binds = p.in_pattern and lexer.isReserved(t.tag) and t.tag != .kw_true and t.tag != .kw_false and t.tag != .kw_null and (p.peekNext().tag == .comma or p.peekNext().tag == .r_brace);
    if (binds) try p.refused.append(p.arena, p.text(t));
    if (binds or p.refusedNext()) {
        // Recovery reads a reserved token as a name. The ordinary identifier
        // scan won't see it, but the body key needs its resolution too.
        if (@import("../parser.zig").collect_identifiers) try p.found.identifiers.append(p.arena, .{ t.start, t.end });
        _ = p.advance();
        // A refused function's call, as `test()` after `fn test()`, is a call by name.
        if (p.peek().tag == .l_paren) {
            const args = try p.parseArgs(t.start);
            return p.newExpr(t.start, p.tokens[p.pos - 1].end, .{ .call = .{ .callee = .{ .text = p.text(t), .start = t.start }, .args = args } });
        }
        return p.newExpr(t.start, t.end, .{ .name = p.text(t) });
    }
    switch (t.tag) {
        .question => {
            const name = p.peekNext();
            if (name.tag == .ident and p.peekAt(2).tag == .l_paren) {
                if (Type.fromName(p.text(name))) |ty| if (ty.isNumber()) {
                    _ = p.advance();
                    _ = p.advance();
                    const args = try p.parseArgs(name.start);
                    const end = p.lastEnd();
                    const message = "there is no optional constructor: a value is wrapped where an optional is expected";
                    if (args.len == 1) {
                        // Keep the written numeric type: the value's use may not supply it.
                        const code = p.src.text[name.start..end];
                        try p.reportPiece(t.start, "optional-value", message, try p.diags.print("write `{s}` to keep the numeric type; use `?{s}` at the binding, parameter, or result if the value can be absent", .{ code, p.text(name) }), .{ t.start, name.start }, "");
                        return p.newExpr(t.start, end, .{ .call = .{ .callee = .{ .text = p.text(name), .start = name.start }, .args = args } });
                    }
                    try p.report(t.start, "optional-value", message, "pass one value, or write `null` for no value");
                    return p.newExpr(t.start, end, .bad);
                };
            }
            return p.fail(t.start, "expected an expression, found `?`", null);
        },
        // Python's `struct.pack(…)` and `struct.unpack(…)`: read as calls of a module
        // `struct`, which the checker reports with the byte-order conversion.
        .kw_struct => if (p.peekNext().tag == .dot and p.peekAt(2).tag == .ident and p.peekAt(3).tag == .l_paren) {
            _ = p.advance();
            return p.newExpr(t.start, t.end, .{ .name = "struct" });
        } else return p.fail(t.start, try p.diags.print("expected an expression, found {s}", .{try p.describe(t)}), null),
        .int => {
            _ = p.advance();
            const lit = p.text(t);
            switch (lexer.parseInt(lit)) {
                .value => |v| {
                    // `5 s`: a number, then a name, never a span.
                    const unit = p.peek();
                    if (unit.tag == .ident and lexer.spanLiteral(try std.mem.concat(p.arena, u8, &.{ lit, p.text(unit) })) != .none) {
                        _ = p.advance();
                        try p.reportEdit(t.start, "bad-literal", try p.diags.print("`{s}` is a number, then a name: a span literal has no space between the number and its unit", .{p.src.text[t.start..unit.end]}), .{ t.start, unit.end }, try p.diags.print("{s}{s}", .{ lit, p.text(unit) }), "");
                        return p.newExpr(t.start, unit.end, .bad);
                    }
                    return p.newExpr(t.start, t.end, .{ .int = .{ .magnitude = v, .negative = false } });
                },
                .too_large => try p.report(t.start, "literal-range", try p.diags.print("`{s}` is too large for any integer type", .{lit}), "the largest type is `u64`, which holds up to 18446744073709551615"),
                .leading_zero => try p.badInt(t, lit),
                .malformed => switch (lexer.spanLiteral(lit)) {
                    .nanos => |ns| return p.newExpr(t.start, t.end, .{ .span = .{ .nanos = ns, .negative = false } }),
                    .too_long => try p.report(t.start, "literal-range", try p.diags.print("`{s}` is longer than any span of time: a `std::Duration` holds up to about 292 years", .{lit}), "a span that long is a mistake upstream, as a count in the wrong unit: write a shorter one"),
                    .none => try p.badInt(t, lit),
                },
            }
            return p.newExpr(t.start, t.end, .bad);
        },
        .float => {
            _ = p.advance();
            const lit = p.text(t);
            switch (try lexer.parseFloat(p.arena, lit)) {
                .digits => |d| return p.newExpr(t.start, t.end, .{ .float = .{ .digits = d, .negative = false } }),
                .prefixed => try p.report(t.start, "bad-literal", try p.diags.print("`{s}` is not a number literal: there are no hex, octal or binary floats", .{lit}), "write the float in decimal, as in `1.5` or `2e9`"),
                .leading_zero => {
                    const trimmed = std.mem.trimStart(u8, lit, "0_");
                    try p.reportEdit(t.start, "bad-literal", try p.diags.print("`{s}` starts with `0`, and a number literal has no leading zero", .{lit}), .{ t.start, t.end }, try p.diags.print("{s}{s}", .{ if (trimmed.len == 0 or !std.ascii.isDigit(trimmed[0])) "0" else "", trimmed }), "");
                },
                .upper_e => {
                    const lower = try p.arena.dupe(u8, lit);
                    std.mem.replaceScalar(u8, lower, 'E', 'e');
                    try p.reportEdit(t.start, "bad-literal", try p.diags.print("`{s}` is not a float literal: the exponent is written with a lowercase `e`", .{lit}), .{ t.start, t.end }, lower, "");
                },
                .suffix => |rest| {
                    const ty = if (std.mem.endsWith(u8, lit, "64")) "f64" else "f32";
                    try p.reportEdit(t.start, "bad-literal", try p.diags.print("`{s}` is not a float literal: a number literal has no type suffix, and takes its type from its context", .{lit}), .{ t.start, t.end }, rest, try p.diags.print(", as in `let x: {s} = {s}`, or `{s}({s})`", .{ ty, rest, ty, rest }));
                },
                .malformed => if (try lexer.spanFix(p.arena, lit)) |fix|
                    try p.spanHabit(t, lit, fix)
                else
                    try p.report(t.start, "bad-literal", try p.diags.print("`{s}` is not a float literal", .{lit}), "write digits on each side of the `.`, as in `1.5`, and an exponent with `e`, as in `2e9` or `1.5e-3`; `_` may group digits, as in `1_000.5`"),
            }
            return p.newExpr(t.start, t.end, .bad);
        },
        .kw_if => return p.parseIf(),
        .kw_match => return p.parseMatch(),
        .pipe, .pipe_pipe => return p.parsePipes(),
        .kw_fn => return p.parseAnon(),
        // Swift's `.Rect(w, h)`, a variant called: read as `Rect(w, h)` from the `.`, as
        // a variant written without its enum and called, which the checker reports.
        .dot => if (p.peekNext().tag == .ident and ast.isTypeShaped(p.text(p.peekNext())) and p.tokens[p.pos + 2].tag == .l_paren) {
            _ = p.advance();
            const made = try parsePrimary(p);
            made.start = t.start;
            return made;
        } else if (p.peekNext().tag == .ident) {
            // `.Add`, a variant without its enum, which the checker reports with the fix.
            _ = p.advance();
            const n = p.advance();
            return p.newExpr(t.start, n.end, .{ .dot_variant = .{ .text = p.text(n), .start = n.start } });
        } else if ((p.peekNext().tag == .int or p.peekNext().tag == .float) and p.peekNext().start == t.end) {
            // `.5`, which C reads as a float.
            _ = p.advance();
            const n = p.advance();
            const lit = p.src.text[t.start..n.end];
            try p.reportEdit(t.start, "bad-literal", try p.diags.print("`{s}` is not a float literal: a float has a digit on each side of its `.`", .{lit}), .{ t.start, n.end }, try p.diags.print("0{s}", .{lit}), "");
            return p.newExpr(t.start, n.end, .bad);
        } else if (p.peekNext().tag == .l_brace) {
            return p.tuple();
        } else return p.fail(t.start, "expected an expression, found `.`", null),
        .kw_true, .kw_false => {
            _ = p.advance();
            return p.newExpr(t.start, t.end, .{ .bool = t.tag == .kw_true });
        },
        .kw_null => {
            _ = p.advance();
            return p.newExpr(t.start, t.end, .null);
        },
        .ident => {
            // `var wg = waitgroup using io {`, the word the block had before.
            // Not in a header, as `if waitgroup {`, where the `{` is the body's.
            if (std.mem.eql(u8, p.text(t), "waitgroup") and !p.in_header and p.startsGroupHeader()) return p.taskGroupValue(t);
            // Go's `func(x int) int { … }` and JavaScript's `function(x) { … }`, where a
            // value goes, as an argument is read. Not in a header, as `if func(n) > 3 {`,
            // where a value named `func` is called and the `{` is the body's.
            if (!p.in_header) if (p.habitAnonAhead()) |form| return p.parseHabitAnon(form);
            if (goMakeAhead(p)) return goMake(p);
            // Rust's `todo!()` and `unimplemented!()`.
            if (p.peekNext().tag == .bang and (std.mem.eql(u8, p.text(t), "todo") or std.mem.eql(u8, p.text(t), "unimplemented"))) {
                return noPanicWord(p, try p.diags.print("`{s}!()`", .{p.text(t)}));
            }
            // JavaScript's `new X(…)`: read as `X(…)` from the `new`, which a habit of
            // `X` names with its fix, as `new DataView(b).getUint32(at, true)`; any other
            // has the error of `X(…)`, whose fix makes no `new`.
            if (std.mem.eql(u8, p.text(t), "new") and p.peekNext().tag == .ident and ast.isTypeShaped(p.text(p.peekNext())) and p.tokens[p.pos + 2].tag == .l_paren) {
                _ = p.advance();
                const made = try parsePrimary(p);
                made.start = t.start;
                return made;
            }
            var name: ast.Name = .{ .text = p.text(t), .start = t.start };
            if (try dottedLiteralOrVariant(p)) |expr| return expr;
            _ = p.advance();
            if (std.mem.eql(u8, name.text, "c") and p.peek().tag == .colon_colon) return cPath(p, name);
            // `Pair<u32, String>`: `<` after a type's name starts type arguments, and
            // after a constant's, as `MAX < n`, is less-than.
            var name_end = t.end;
            const shaped = ast.isTypeShaped(name.text);
            const constant = ast.isConstantName(name.text);
            if (if ((shaped or constant) and p.peek().tag == .less) p.typeArgsAhead() else null) |close| {
                const after = nextInExpr(p, close);
                if (shaped or (p.tokens[after].tag == .l_brace and literalAhead(p, after) == .yes)) {
                    const node: TypeNode = .{ .depth = 0, .kind = .{ .name = name.text }, .args = try p.parseTypeArgs() };
                    name.text = try node.text(p.arena);
                    name_end = p.lastEnd();
                }
            }
            // `make<Order>(…)`, `make<Order>` and Rust's `max::<u32>(a, b)`.
            if (try p.callTypeArgs(name)) |type_args| return p.typeArgsUse(t.start, name, name_end, type_args, null, null);
            // A module is lowercase, so `Op::Add` is Rust's habit for `Op.Add`. It is
            // read as written with `.`, so the rest is still checked.
            if (p.peek().tag == .colon_colon and ast.isTypeShaped(name.text)) {
                // Rust's `File::open(path)` and `File::create(path)`, and its
                // `TcpStream::connect(address)` and `TcpListener::bind(address)`: read as a
                // call of a module `File`, or `TcpStream`, which the checker reports with
                // the fix for files, or for the network, or as this, where the module
                // declares a type `File`. Its `Path::new(p)` and `Path::join(a, b)` too,
                // of any name, which get the fix for paths.
                // Rust's `Instant::now()` and `SystemTime::now()` too, a read of a clock
                // the checker names, and chrono's `DateTime::parse_from_rfc3339(s)`, a read of
                // text (`checker/habits/time.zig`). Rust's `Command::new(…)` and
                // `Stdio::inherit()`, a child's (`checker/habits/process.zig`), and
                // `WalkDir::new(root)`, a directory walk (`checker/habits/paths.zig`).
                // `String::from_utf8(bytes)` gets the UTF-8 check and string conversion together.
                // Any other `T::name(…)`, as `Sha256::new()` or a program's own `Point::new(1, 2)`,
                // likewise: a habit that names it has its fix alone, and any other call gets
                // the error that `.` follows a type (`calls.pathModule`).
                if (!p.in_pattern and p.peekNext().tag == .ident and p.pos + 2 < p.tokens.len and p.tokens[p.pos + 2].tag == .l_paren) {
                    _ = p.advance();
                    const fn_tok = p.advance();
                    const args = try p.parseArgs(t.start);
                    return p.newExpr(t.start, p.tokens[p.pos - 1].end, .{ .path_call = .{ .module = name, .name = .{ .text = p.text(fn_tok), .start = fn_tok.start }, .args = args } });
                }
                const sep = p.advance();
                const n = try p.expect(.ident, "a name after `::`");
                const suffix = if (p.in_pattern) "" else switch (p.peek().tag) {
                    .l_paren => "(…)",
                    .l_brace => "{ … }",
                    else => "",
                };
                try p.report(sep.start, "type-path", try p.diags.print("`::` follows a module, and `{s}` is a type: `.` follows a type", .{name.text}), try p.diags.print("write `{s}.{s}{s}`", .{ name.text, p.text(n), suffix }));
                const object = try p.newExpr(t.start, t.end, .{ .name = name.text });
                const member: ast.Name = .{ .text = p.text(n), .start = n.start };
                if (p.peek().tag == .l_paren) {
                    const args = try p.parseArgs(t.start);
                    return p.newExpr(t.start, p.tokens[p.pos - 1].end, .{ .method_call = .{ .object = object, .name = member, .args = args } });
                }
                if (try p.literalAfter(object, member)) |lit| return lit;
                return p.newExpr(t.start, n.end, .{ .field = .{ .object = object, .name = member } });
            }
            if (p.peek().tag == .colon_colon) {
                _ = p.advance();
                // A reserved word called after a module, as Rust's `env::var("HOME")`, names
                // no function, so it is read as one, which the checker reports with the fix.
                // After a type, as `u32::try(…)`, it stays an error here: `.` can't take it.
                var fn_tok = if (lexer.isReserved(p.peek().tag) and p.peekNext().tag == .l_paren and Type.fromName(name.text) == null) p.advance() else try p.expect(.ident, "a name after `::`");
                // A path of three parts, as Rust's `std::mem::swap(…)`: read as a call of
                // the function of the module `std::mem`, which the checker reports with
                // the fix.
                var module = name;
                const third_called = lexer.isReserved(p.peekNext().tag) and p.pos + 2 < p.tokens.len and p.tokens[p.pos + 2].tag == .l_paren;
                if (p.peek().tag == .colon_colon and ((p.peekNext().tag == .ident and std.ascii.isLower(p.text(p.peekNext())[0])) or third_called)) {
                    _ = p.advance();
                    module = .{ .text = p.src.text[t.start..fn_tok.end], .start = t.start };
                    fn_tok = p.advance();
                }
                // Rust's `std::f64::consts::PI` and `f64::consts::PI`: a name, which the
                // checker reports with `math::PI`, its fix.
                if (std.mem.eql(u8, p.text(fn_tok), "consts") and p.peek().tag == .colon_colon and p.peekNext().tag == .ident) {
                    _ = p.advance();
                    const last = p.advance();
                    return p.newExpr(t.start, last.end, .{ .name = p.src.text[t.start..last.end] });
                }
                // `json::deserialize<Order>(…)`, its value `json::deserialize<Order>`, and
                // Rust's `str::parse::<u32>(s)`.
                if (try p.callTypeArgs(.{ .text = p.text(fn_tok), .start = fn_tok.start })) |type_args| {
                    const fn_name: ast.Name = .{ .text = p.text(fn_tok), .start = fn_tok.start };
                    if (p.peek().tag == .l_paren) {
                        const args = try p.parseArgs(t.start);
                        return p.newExpr(t.start, p.tokens[p.pos - 1].end, .{ .path_call = .{ .module = module, .name = fn_name, .args = args, .type_args = type_args } });
                    }
                    const value = try p.newExpr(t.start, fn_tok.end, .{ .path_call = .{ .module = module, .name = fn_name, .args = &.{}, .value = true } });
                    return p.newExpr(t.start, type_args.end, .{ .typed_value = .{ .value = value, .type_args = type_args } });
                }
                // Rust's `u32::MAX` and `f64::NAN`: read as `u32.MAX` with its colons marked,
                // which the checker reports, with `u32.MAX` its fix.
                if (p.peek().tag != .l_paren and Type.fromName(name.text) != null) {
                    const object = try p.newExpr(t.start, t.end, .{ .name = name.text });
                    const member: ast.Name = .{ .text = p.text(fn_tok), .start = fn_tok.start };
                    return p.newExpr(t.start, fn_tok.end, .{ .field = .{ .object = object, .name = member, .colons = true } });
                }
                // A type of `std` written in Kova, as `std::HandleMap<Node>` in
                // `std::HandleMap<Node>.new()`: a name, as a type of the module is, which
                // the call or the literal after it takes.
                const leaf = p.text(fn_tok);
                if (p.peek().tag != .l_paren and (ast.isTypeShaped(leaf) or
                    (ast.isConstantName(leaf) and namedLiteralAhead(p))) and module.start == t.start)
                {
                    var type_name: ast.Name = .{ .text = p.src.text[t.start..fn_tok.end], .start = t.start };
                    var type_end = fn_tok.end;
                    if (p.peek().tag == .less and p.typeArgsAhead() != null) {
                        const node: TypeNode = .{ .depth = 0, .kind = .{ .name = type_name.text }, .args = try p.parseTypeArgs() };
                        type_name.text = try node.text(p.arena);
                        type_end = p.tokens[p.pos - 1].end;
                        // `std::Mutex<u64>(0)`: a call of the type, which the checker
                        // reports as it reports `List<u32>()`.
                        if (p.peek().tag == .l_paren) {
                            const args = try p.parseArgs(t.start);
                            return p.newExpr(t.start, p.tokens[p.pos - 1].end, .{ .call = .{ .callee = type_name, .args = args } });
                        }
                    }
                    if (p.peek().tag == .l_brace) switch (literalAhead(p, p.pos)) {
                        // `std::List<T>{ 1, 2 }`: the fix writes `List` bare.
                        .no => if (!p.in_header and std.mem.startsWith(u8, type_name.text, "std::List<")) return listBraces(p, type_name),
                        .positional => return if (std.mem.startsWith(u8, type_name.text, "std::List<")) listBraces(p, type_name) else parsePositional(p, type_name, null),
                        .yes => return parseStructLit(p, type_name, null),
                        .empty_in_header => {
                            try emptyInHeader(p, t.start, type_name.text);
                            return parseStructLit(p, type_name, null);
                        },
                    };
                    return p.newExpr(t.start, type_end, .{ .name = type_name.text });
                }
                // `ascii::is_digit` without parentheses: the function's value.
                if (p.peek().tag != .l_paren) return p.newExpr(t.start, fn_tok.end, .{ .path_call = .{
                    .module = module,
                    .name = .{ .text = p.text(fn_tok), .start = fn_tok.start },
                    .args = &.{},
                    .value = true,
                } });
                const args = try p.parseArgs(t.start);
                return p.newExpr(t.start, p.tokens[p.pos - 1].end, .{ .path_call = .{
                    .module = module,
                    .name = .{ .text = p.text(fn_tok), .start = fn_tok.start },
                    .args = args,
                } });
            }
            if (p.peek().tag == .l_paren) {
                const args = try p.parseArgs(t.start);
                return p.newExpr(t.start, p.tokens[p.pos - 1].end, .{ .call = .{ .callee = name, .args = args } });
            }
            if (p.peek().tag == .l_brace and (shaped or constant)) switch (literalAhead(p, p.pos)) {
                // C++'s and C#'s `List<T>{ 1, 2 }`.
                .no => if (!p.in_header and std.mem.startsWith(u8, name.text, "List<")) return listBraces(p, name),
                .positional => if (std.mem.startsWith(u8, name.text, "List<")) return listBraces(p, name) else if (shaped) return parsePositional(p, name, null),
                .yes => {
                    // The declaration already diagnoses the spelling. Keep the literal
                    // and record this reference for the declaration's rename.
                    if (constant) try p.found.constant_shaped_types.append(p.arena, t.start);
                    return parseStructLit(p, name, null);
                },
                .empty_in_header => if (shaped) {
                    try emptyInHeader(p, t.start, name.text);
                    return parseStructLit(p, name, null);
                },
            };
            return p.newExpr(t.start, name_end, .{ .name = name.text });
        },
        .l_paren => {
            _ = p.advance();
            p.paren_depth += 1;
            const in_header = p.in_header;
            defer p.in_header = in_header;
            p.in_header = false;
            const before = p.diags.items.items.len;
            const inner = try p.parseValue();
            const close = try p.closeParen(t);
            p.paren_depth -= 1;
            // A conversion call already groups its argument. Include redundant
            // parentheses in a whole-cast edit unless doing so would lose comments.
            if (before != p.diags.items.items.len and
                std.mem.trim(u8, p.src.text[t.end..inner.start], " \t\r\n").len == 0 and
                std.mem.trim(u8, p.src.text[inner.end..close.start], " \t\r\n").len == 0)
            {
                for (p.diags.items.items[before..]) |*d| {
                    if (d.verify_edit != .numeric_cast or d.edit.len == 0) continue;
                    const last = d.edit[d.edit.len - 1];
                    if (last.start != inner.start or last.end != inner.end) continue;
                    const pieces = try p.arena.dupe(diag.Piece, d.edit);
                    pieces[pieces.len - 1] = .{ .start = t.start, .end = close.end, .text = last.text };
                    d.edit = pieces;
                }
            }
            return p.newExpr(t.start, close.end, .{ .paren = inner });
        },
        .kw_return, .kw_break, .kw_continue, .kw_panic => return exitValue(p, t),
        .l_bracket => return p.arrayLiteral(),
        // The reserved `unreachable`, Zig's statement and the start of Rust's `unreachable!()`.
        .keyword => if (std.mem.eql(u8, p.text(t), "unreachable"))
            return noPanicWord(p, "`unreachable`")
        else if (std.mem.eql(u8, p.text(t), "debug_print"))
            return p.debugPrintValue(t)
        else if (std.mem.eql(u8, p.text(t), "lock"))
            return p.lockValue(t)
        else if (std.mem.eql(u8, p.text(t), "hold"))
            return p.holdValue(t)
        else if (std.mem.eql(u8, p.text(t), "taskgroup"))
            return p.taskGroupValue(t)
        else
            return p.fail(t.start, try p.diags.print("expected an expression, found {s}", .{try p.describe(t)}), null),
        .invalid => {
            if (p.zigPanic(t)) {
                try p.noAtPanic(t);
                return p.parsePrimary();
            }
            // Zig's `@cImport({ @cInclude("stdio.h"); })`.
            if (std.mem.eql(u8, p.text(t), "@") and p.isWord(p.peekNext(), "cImport")) {
                try p.report(t.start, "c-habit", "there is no `@cImport`: a package's C headers are included in its `c.h`, beside `kova.toml`, and `import c` binds what they declare", "write each `#include` line in `c.h`, then `import c` at the top of this file, and `c::name` for a name of the header");
                return error.Syntax;
            }
            // Zig's `@ptrCast(p)` and `@as(T, x)`.
            if (std.mem.eql(u8, p.text(t), "@") and (p.isWord(p.peekNext(), "ptrCast") or p.isWord(p.peekNext(), "alignCast"))) {
                try p.report(t.start, "c-habit", "changing a raw pointer type uses `ptr::cast` on a typed binding", "write `let typed: ?Ptr<Buf> = ptr::cast(p)`");
                return error.Syntax;
            }
            // Zig's `@memcpy(dst, src)` and `@memmove`: lengths that must be equal, as `=`
            // over a run needs them.
            if (std.mem.eql(u8, p.text(t), "@") and (p.isWord(p.peekNext(), "memcpy") or p.isWord(p.peekNext(), "memmove"))) {
                _ = p.advance();
                const name = p.advance();
                const message = try p.diags.print("there is no `@{s}`: the items of a list, an array or a slice are copied over a run of another's with `=`, for plain data", .{p.text(name)});
                if (p.peek().tag != .l_paren) {
                    try p.report(t.start, "unknown-function", message, copy_advice);
                    return error.Syntax;
                }
                const args = try p.parseArgs(t.start);
                const end = p.tokens[p.pos - 1].end;
                if (args.len == 2) {
                    const dst = args[0].stripParens();
                    const code = try p.diags.print("{s}{s} = {s}", .{ p.source(dst), if (dst.kind == .slice) "" else "[..]", p.source(args[1]) });
                    try p.reportEdit(t.start, "unknown-function", message, .{ t.start, end }, code, "");
                } else try p.report(t.start, "unknown-function", message, copy_advice);
                return p.newExpr(t.start, end, .bad);
            }
            // Zig's `@sqrt(x)`, `@max(a, b)` and `@mod(a, b)`: `std::math`'s, and `%`. The
            // fix is in words: the call's types, which choose it, are the checker's.
            if (std.mem.eql(u8, p.text(t), "@") and p.peekNext().tag == .ident) {
                const written = p.text(p.peekNext());
                const remainder = isOneOf(written, &.{ "mod", "rem" });
                if (remainder or mathName(written) != null) {
                    _ = p.advance();
                    _ = p.advance();
                    const message = if (remainder)
                        try p.diags.print("there is no `@{s}`: a remainder is `x % y`, with the sign of `x`", .{written})
                    else
                        try p.diags.print("there is no `@{s}`: a function on numbers is `std::math`'s, `math::{s}`", .{ written, mathName(written).? });
                    const fix = if (remainder) "write `x % y`" else try p.diags.print("write `math::{s}(…)` with the same arguments, and `import std::math` at the top of the file", .{mathName(written).?});
                    if (p.peek().tag != .l_paren) {
                        try p.report(t.start, "unknown-function", message, fix);
                        return error.Syntax;
                    }
                    _ = try p.parseArgs(t.start);
                    try p.report(t.start, "unknown-function", message, fix);
                    return p.newExpr(t.start, p.tokens[p.pos - 1].end, .bad);
                }
            }
            if (std.mem.eql(u8, p.text(t), "@") and p.isKeyword(p.peekNext(), "as")) {
                try p.report(t.start, "c-habit", "there is no `@as`: a number takes its type from where it stands, or converts by its type's name", "write the value where its type is named, as `let x: i32 = c::FOO`, or convert it, `i32(x)`");
                return error.Syntax;
            }
            return p.fail(t.start, try p.diags.print("unexpected character `{s}`", .{p.text(t)}), null);
        },
        .unterminated_string => return p.openString(t),
        .string => return p.stringLiteral(t),
        .foreign_string => {
            _ = p.advance();
            try p.foreignString(t);
            return p.newExpr(t.start, t.end, .bad);
        },
        .char => return p.charLiteral(t),
        .unterminated_char => return p.unterminatedChar(t),
        .newline => {
            // The line ends in an operator. Read on into the next line, so the rest of
            // the expression gives no errors of its own.
            try p.report(t.start, "syntax", "expected an expression, found the end of the line", "a statement ends at the end of its line; to continue an expression on the next line, put it in parentheses");
            p.skipNewlines();
            if (p.peek().tag == .eof or p.peek().tag == .r_brace) return error.Syntax;
            return p.parseUnary();
        },
        else => {
            // C's `{1, 2}` for a struct, where a value goes: after `=`, `return`, `(`, `,`
            // or a field's `:`. Elsewhere a `{` is a block's.
            // A `{` before a statement, as Rust's block value `let x = { let a = f() … }`,
            // is a block's.
            if (t.tag == .l_brace and p.pos > 0) switch (p.tokens[p.pos - 1].tag) {
                .equal, .kw_return, .l_paren, .comma, .colon => {
                    var i = p.pos + 1;
                    while (p.tokens[i].tag == .newline) i += 1;
                    const next = p.tokens[i].tag;
                    if (startsValue(next) or next == .dot or next == .r_brace or next == .l_bracket) return parsePositional(p, null, null);
                },
                else => {},
            };
            const starts_line = p.pos > 0 and p.tokens[p.pos - 1].tag == .newline;
            if (!starts_line) if (ast.BinOp.fromToken(null, t.tag)) |op| if (op.isComparison()) {
                return p.fail(t.start, try p.diags.print("`{s}` is an operator, not a function value", .{op.symbol()}), try p.diags.print("write it between its operands, `a {s} b`; to pass a comparison, use a named or anonymous function that does so", .{op.symbol()}));
            };
            const fix: ?[]const u8 = if (starts_line and isBinaryOperator(t.tag)) "a statement ends at the end of its line; to continue an expression from the line above, put it in parentheses" else null;
            return p.fail(t.start, try p.diags.print("expected an expression, found {s}", .{try p.describe(t)}), fix);
        },
    }
}
