//! Parse expression precedence from defaults and logic through arithmetic.

const std = @import("std");
const ast = @import("../ast.zig");
const lexer = @import("../lexer.zig");
const Token = lexer.Token;
const Tag = lexer.Tag;
const Expr = ast.Expr;
const BinOp = ast.BinOp;
const Error = @import("../parser.zig").Error;
const Into = @import("../parser.zig").Parser.Into;
const Parser = @import("../parser.zig").Parser;
const isRange = @import("loops.zig").isRange;
const isCall = @import("postfix.zig").isCall;
const startsValue = @import("primary.zig").startsValue;
const assignOp = @import("statements.zig").assignOp;

/// An expression where a value is expected. An assignment there, as in `a = b = c` or
/// `let x = (y = 1)`, is reported: assignment is a statement, never a value.
pub fn parseValue(p: *Parser) Error!*Expr {
    const e = try p.parseExpr();
    const op_tok = p.peek();
    if (assignOp(op_tok) == null) return p.noElse(e, .value);
    _ = p.advance();
    const rhs = try p.parseExpr();
    const symbol = p.text(op_tok);
    try p.report(op_tok.start, "assignment-value", "an assignment is a statement, never a value", try p.diags.print("write `{s} {s} {s}` on a line of its own{s}", .{
        p.source(e),                                                  symbol, p.source(rhs),
        if (op_tok.tag == .equal) "; to compare, write `==`" else "",
    }));
    return p.newExpr(e.start, rhs.end, .bad);
}

/// Reports an `else` after `value`, if one comes next, on this line or the next:
/// `else` belongs to `if` alone. What follows it is read, with the `|e|` of an error
/// union and any `else` after it, and the whole is a value with an error. The fix is
/// `??` for a value and a test for null for a block that leaves.
pub fn noElse(p: *Parser, value: *Expr, at: GuardAt) Error!*Expr {
    var i = p.pos;
    while (p.tokens[i].tag == .newline) i += 1;
    if (p.tokens[i].tag != .kw_else) return value;
    p.pos = i;
    const kw = p.advance();
    if (p.peek().tag == .pipe) {
        _ = p.advance();
        _ = try p.expect(.ident, "a name after `|`");
        _ = try p.expect(.pipe, "`|` after the name");
    }
    const body, const braced = try p.parseElseBody();
    // A chain, `a else b else c`, gets the one error.
    while (p.peek().tag == .kw_else) {
        _ = p.advance();
        _ = try p.parseElseBody();
    }
    try p.noUnwrapWord(value, kw, "value-else", "there is no `else` after a value", body, braced, at);
    return p.newExpr(value.start, p.tokens[p.pos - 1].end, .bad);
}

/// What follows `else` after a value, or `orelse` (and `|e|`): a block, a statement
/// that leaves, or a value, which is read as a block of one statement. It is read only
/// for the fix, which shows it in its new place.
pub fn parseElseBody(p: *Parser) Error!struct { ast.Block, bool } {
    const first = p.peek();
    if (first.tag == .l_brace) return .{ try p.parseBlock(first, "block", "`{`"), true };
    const parsed: Error!ast.Stmt = switch (first.tag) {
        .kw_return, .kw_break, .kw_continue, .kw_panic => p.innerStmt(),
        else => if (p.zigPanic(first)) p.innerStmt() else if (p.parseExpr()) |e| .{ .expr = e } else |err| err,
    };
    // What can't be read has had its error. It is read as a value with an error, up to
    // the end of the line, so the value before `else` is still bound.
    const stmt = parsed catch |err| switch (err) {
        error.Syntax => blk: {
            p.skipRestOfLine();
            break :blk ast.Stmt{ .expr = try p.newExpr(first.start, first.end, .bad) };
        },
        else => |e| return e,
    };
    const stmts = try p.arena.alloc(ast.Stmt, 1);
    stmts[0] = stmt;
    return .{ .{ .stmts = stmts, .start = first.start, .end = p.tokens[p.pos - 1].end }, false };
}

/// `lhs op rhs`. A bitwise operator beside a different binary operator, with no
/// parentheses between them, is reported (see `mixedBitwise`), and the whole is read as
/// neither grouping: each would give errors of its own. `??` reports its own.
pub fn binary(p: *Parser, op: ast.BinOp, op_tok: Token, lhs: *Expr, rhs: *Expr) !*Expr {
    // A reported chain, as `a | b & c`, extended by `| x`: one error, whose fix grows.
    if (p.chain) |ch| if (ch.node == lhs and op.isBitwise() and rhs.kind != .binary) {
        const node = try p.newExpr(lhs.start, rhs.end, .bad);
        const operands = try std.mem.concat(p.arena, *const Expr, &.{ ch.operands, &.{rhs} });
        const ops = try std.mem.concat(p.arena, ast.BinOp, &.{ ch.ops, &.{op} });
        p.diags.items.items[ch.diag].fix = try chainFix(p, operands, ops);
        p.chain = .{ .diag = ch.diag, .node = node, .operands = operands, .ops = ops };
        return node;
    };
    if (op != .default and op.isBitwise()) if (try mixedChain(p, op, op_tok, lhs, rhs)) |node| return node;
    if (op != .default and try mixedBitwise(p, op, op_tok, lhs, rhs)) return p.newExpr(lhs.start, rhs.end, .bad);
    return p.newExpr(lhs.start, rhs.end, .{ .binary = .{ .op = op, .op_start = op_tok.start, .lhs = lhs, .rhs = rhs } });
}

/// Reports `l op r` where a bitwise operator meets a different binary operator with no
/// parentheses between them, and returns whether it did. Beside a comparison, `&&` or
/// `||`, only the bitwise side in parentheses gives what the other operator takes, so
/// the fix names that grouping. Beside arithmetic or another bitwise operator either
/// grouping may be meant, so the fix names both.
fn mixedBitwise(p: *Parser, op: ast.BinOp, op_tok: Token, l: *const Expr, r: *const Expr) !bool {
    if (!op.isBitwise()) {
        var first: ?*const Expr = null;
        for ([_]*const Expr{ l, r }) |side| {
            if (isBitwise(side) and first == null) first = side;
        }
        const side = first orelse return false;
        const code = try p.diags.print("{s} {s} {s}", .{ try grouped(p, l, isBitwise(l)), op.symbol(), try grouped(p, r, isBitwise(r)) });
        try p.reportEdit(side.kind.binary.op_start, "mixed-bitwise", try p.diags.print("`{s}` beside `{s}` needs parentheses", .{ side.kind.binary.op.symbol(), op.symbol() }), .{ l.start, r.end }, code, "");
        return true;
    }
    const l_mixed = l.kind == .binary and l.kind.binary.op != op;
    const r_mixed = r.kind == .binary and r.kind.binary.op != op;
    if (!l_mixed and !r_mixed) return false;
    const g = try groupings(p, op.symbol(), l, r, l_mixed, r_mixed);
    try p.report(op_tok.start, "mixed-bitwise", try p.diags.print("`{s}` beside {s} needs parentheses", .{ op.symbol(), g.beside }), try p.diags.print("write `{s}` or `{s}`", .{ g.whole, g.near }));
    return true;
}

/// Reports `l op r`, a bitwise operator beside another of a different kind with no
/// parentheses between them, as `a | b & c`, when each operand is no binary operator of
/// another kind; returns the expression with an error then, else null. The chain is
/// kept, for an operator after it to extend (see `binary`).
fn mixedChain(p: *Parser, op: ast.BinOp, op_tok: Token, l: *Expr, r: *Expr) !?*Expr {
    // Each operator of a run of one, as a long `a | b | c`, asks again: no lists for it.
    if (!(mixes(l, op) orelse return null) and !(mixes(r, op) orelse return null)) return null;
    var operands: std.ArrayList(*const Expr) = .empty;
    var ops: std.ArrayList(ast.BinOp) = .empty;
    if (!try p.flatten(l, &operands, &ops)) return null;
    try ops.append(p.arena, op);
    if (!try p.flatten(r, &operands, &ops)) return null;
    const mixed = for (ops.items) |o| {
        if (o != op) break true;
    } else false;
    if (!mixed) return null;
    // The operator nearest to this one that differs names what it meets.
    const near_l = isBitwise(l) and l.kind.binary.op != op;
    const other = if (near_l) l.kind.binary.op else r.kind.binary.op;
    const at = if (near_l) op_tok.start else r.kind.binary.op_start;
    const k = p.diags.items.items.len;
    try p.report(at, "mixed-bitwise", try p.diags.print("`{s}` beside `{s}` needs parentheses", .{ (if (near_l) op else other).symbol(), (if (near_l) other else op).symbol() }), try chainFix(p, operands.items, ops.items));
    const node = try p.newExpr(l.start, r.end, .bad);
    p.chain = .{ .diag = k, .node = node, .operands = operands.items, .ops = ops.items };
    return node;
}

/// Whether `e`, a chain of bitwise operators or an operand, holds one other than `op`; null
/// where it isn't such a chain (see `flatten`). A loop down its left side.
fn mixes(e: *const Expr, op: ast.BinOp) ?bool {
    var mixed = false;
    var x = e;
    while (x.kind == .binary) : (x = x.kind.binary.lhs) {
        const b = x.kind.binary;
        if (!b.op.isBitwise()) return null;
        mixed = (mixes(b.rhs, op) orelse return null) or mixed or b.op != op;
    }
    return mixed;
}

/// Adds the operands and the operators of `e`, a chain of bitwise operators, in order.
/// False when an operand is a binary operator of another kind, which the caller leaves
/// to `mixedBitwise`.
pub fn flatten(p: *Parser, e: *const Expr, operands: *std.ArrayList(*const Expr), ops: *std.ArrayList(ast.BinOp)) !bool {
    if (e.kind != .binary) {
        try operands.append(p.arena, e);
        return true;
    }
    const b = e.kind.binary;
    if (!b.op.isBitwise()) return false;
    if (!try p.flatten(b.lhs, operands, ops)) return false;
    try ops.append(p.arena, b.op);
    return p.flatten(b.rhs, operands, ops);
}

/// The fix for a chain of bitwise operators of different kinds: each grouping in
/// parentheses, read from the left, or as C groups it, `&` before `^` before `|`.
fn chainFix(p: *Parser, operands: []const *const Expr, ops: []const ast.BinOp) ![]const u8 {
    var left: []const u8 = p.source(operands[0]);
    for (ops, operands[1..], 0..) |o, x, k| {
        if (k > 0 and ops[k - 1] != o) left = try p.diags.print("({s})", .{left});
        left = try p.diags.print("{s} {s} {s}", .{ left, o.symbol(), p.source(x) });
    }
    // Read from the right, as the other grouping when C's is the one from the left.
    var right: []const u8 = p.source(operands[operands.len - 1]);
    var k = ops.len;
    while (k > 0) {
        k -= 1;
        if (k + 1 < ops.len and ops[k + 1] != ops[k]) right = try p.diags.print("({s})", .{right});
        right = try p.diags.print("{s} {s} {s}", .{ p.source(operands[k]), ops[k].symbol(), right });
    }
    const c_way = try cGrouped(p, operands, ops, 3) orelse right;
    const other = if (std.mem.eql(u8, c_way, left)) right else c_way;
    return p.diags.print("write `{s}` or `{s}`", .{ left, other });
}

/// `operands` joined by `ops` as C groups them, from `level` down: `|` is 3, `^` 2, `&`
/// 1, a shift 0. Null when one level mixes `<<` and `>>`, which still needs a choice.
fn cGrouped(p: *Parser, operands: []const *const Expr, ops: []const ast.BinOp, level: u8) !?[]const u8 {
    if (ops.len == 0) return p.source(operands[0]);
    const lv = struct {
        fn of(o: ast.BinOp) u8 {
            return switch (o) {
                .bit_or => 3,
                .bit_xor => 2,
                .bit_and => 1,
                else => 0,
            };
        }
    };
    var splits = false;
    for (ops) |o| splits = splits or lv.of(o) == level;
    if (!splits) return cGrouped(p, operands, ops, level - 1);
    var out: std.ArrayList(u8) = .empty;
    var from: usize = 0;
    var joined: ?ast.BinOp = null;
    for (0..ops.len + 1) |k| {
        if (k < ops.len and lv.of(ops[k]) != level) continue;
        const part = try cGrouped(p, operands[from .. k + 1], ops[from..k], level -| 1) orelse return null;
        try out.appendSlice(p.arena, if (k > from) try p.diags.print("({s})", .{part}) else part);
        if (k < ops.len) {
            if (joined != null and joined.? != ops[k]) return null;
            joined = ops[k];
            try out.print(p.arena, " {s} ", .{ops[k].symbol()});
        }
        from = k + 1;
    }
    return out.items;
}

/// `e` as a fix writes it, in parentheses when `paren`.
fn grouped(p: *Parser, e: *const Expr, paren: bool) ![]const u8 {
    return if (paren) p.diags.print("({s})", .{p.source(e)}) else p.source(e);
}

pub fn isBitwise(e: *const Expr) bool {
    return e.kind == .binary and e.kind.binary.op.isBitwise();
}

/// An expression. A range after it, as in `let r = 0..<4`, is reported: a range is
/// written only after `in`.
pub fn parseExpr(p: *Parser) Error!*Expr {
    const e = try p.parseDefault();
    if (p.peek().tag == .question and p.ternaryAhead()) return p.ternary(e);
    const op = p.peek();
    if (!isRange(op.tag)) return e;
    // Go's spread, `sum(xs...)`: read as `xs`, and reported with the call.
    if (op.tag == .dot_dot and p.text(op).len == 3 and (p.peekAt(1).tag == .r_paren or p.peekAt(1).tag == .comma)) {
        if (p.spreads) |list| {
            try list.append(p.arena, .{ .arg = e, .dots = p.advance() });
            return e;
        }
    }
    _ = p.advance();
    const end = try p.parseDefault();
    if (try p.rangeDraw(e, op, end)) return p.newExpr(e.start, end.end, .bad);
    const close = p.peek();
    const dot = p.tokenAfter(p.pos);
    const reversed = close.tag == .r_paren and p.tokens[dot].tag == .dot and p.isWord(p.tokens[p.tokenAfter(dot)], "reversed");
    try p.report(e.start, "range-value", "a range is not a value: it is written only after `in`, in a `for`", try p.diags.print("to count, write `for i in {s}{s}{s}{s}{s} {{`", .{
        if (reversed) "(" else "", try p.boundText(e), if (op.tag == .dot_dot) "..<" else p.text(op), try p.boundText(end), if (reversed) ").reversed()" else "",
    }));
    try p.patternRange(e, op, end);
    return p.newExpr(e.start, end.end, .bad);
}

/// Whether `??` comes next: two `?`s with no space between them.
pub fn atDefault(p: *Parser) bool {
    return atPair(p, p.peek(), .default);
}

fn atPair(p: *Parser, first: Token, comptime op: BinOp) bool {
    const tags = comptime op.syntax().tokens;
    if (first.tag != tags[0]) return false;
    const next = p.peekNext();
    return next.tag == tags[1] and next.start == first.end;
}

/// `a ?? b`, the loosest operator. Beside any other binary operator, or another `??`,
/// it needs parentheses. `a ?? b ?? c` is reported, and read as `a ?? (b ?? c)`.
pub fn parseDefault(p: *Parser) Error!*Expr {
    const lhs = try parseOr(p);
    if (p.isWord(p.peek(), "catch")) return p.catchDefault(lhs);
    if (!p.atDefault()) return lhs;
    const op = p.advance();
    _ = p.advance();
    if (p.peek().tag == .equal) return defaultAssign(p, lhs, op);
    if (try defaultLeaves(p, lhs, op)) |bad| return bad;
    var operands: std.ArrayList(*Expr) = .empty;
    var ops: std.ArrayList(Token) = .empty;
    try operands.append(p.arena, lhs);
    try ops.append(p.arena, op);
    try operands.append(p.arena, try parseOr(p));
    while (p.atDefault()) {
        try ops.append(p.arena, p.advance());
        _ = p.advance();
        // The left side of a `??` that leaves is the chain before it.
        const left = try p.newExpr(lhs.start, operands.items[operands.items.len - 1].end, .bad);
        if (try defaultLeaves(p, left, ops.items[ops.items.len - 1])) |bad| return bad;
        try operands.append(p.arena, try parseOr(p));
    }
    const n = operands.items.len;
    if (n == 2) {
        const e = try p.binary(.default, op, lhs, operands.items[1]);
        // Read as neither reading: each would give errors of its own.
        if (try mixedDefault(p, op, lhs, operands.items[1])) return p.newExpr(e.start, e.end, .bad);
        return e;
    }
    // A chain: each `??` after the first gives a default for the value before it.
    var e = operands.items[n - 1];
    var fix: []const u8 = p.source(e);
    var k = n - 1;
    while (k > 0) {
        k -= 1;
        const x = operands.items[k];
        fix = try p.diags.print("{s} ?? {s}{s}{s}", .{ p.source(x), if (k + 2 < n) "(" else "", fix, if (k + 2 < n) ")" else "" });
        e = try p.binary(.default, ops.items[k], x, e);
    }
    try p.reportEdit(ops.items[1].start, "mixed-default", "`??` beside `??` needs parentheses", .{ operands.items[0].start, operands.items[n - 1].end }, fix, "");
    return e;
}

/// Reports `l ?? r` when either side is another binary operator, written without
/// parentheses, and returns whether it did. The fix shows both readings: `??` on the
/// operands next to it, and on each side whole.
fn mixedDefault(p: *Parser, op: Token, l: *const Expr, r: *const Expr) !bool {
    if (l.kind != .binary and r.kind != .binary) return false;
    const g = try groupings(p, "??", l, r, l.kind == .binary, r.kind == .binary);
    try p.report(op.start, "mixed-default", try p.diags.print("`??` beside {s} needs parentheses", .{g.beside}), try p.diags.print("write `{s}` or `{s}`", .{ g.near, g.whole }));
    return true;
}

/// The two readings of `l symbol r`, where the sides marked mixed are binary operators
/// written without parentheses: `near`, the operator on the operands next to it, and
/// `whole`, on each side whole. `beside` names the operators it meets.
fn groupings(p: *Parser, symbol: []const u8, l: *const Expr, r: *const Expr, l_mixed: bool, r_mixed: bool) !struct { near: []const u8, whole: []const u8, beside: []const u8 } {
    // Each side's operator nearest to this one names what it meets.
    var near_l = l;
    var l_op: ?ast.BinOp = null;
    if (l_mixed) while (near_l.kind == .binary) : (near_l = near_l.kind.binary.rhs) {
        l_op = near_l.kind.binary.op;
    };
    var near_r = r;
    var r_op: ?ast.BinOp = null;
    if (r_mixed) while (near_r.kind == .binary) : (near_r = near_r.kind.binary.lhs) {
        r_op = near_r.kind.binary.op;
    };
    const text_ = p.src.text;
    return .{
        .near = try p.diags.print("{s}({s} {s} {s}){s}", .{ text_[l.start..near_l.start], p.source(near_l), symbol, p.source(near_r), text_[near_r.end..r.end] }),
        .whole = try p.diags.print("{s} {s} {s}", .{ try grouped(p, l, l_mixed), symbol, try grouped(p, r, r_mixed) }),
        .beside = if (l_op != null and r_op != null and l_op.? != r_op.?)
            try p.diags.print("`{s}` and `{s}`", .{ l_op.?.symbol(), r_op.?.symbol() })
        else
            try p.diags.print("`{s}`", .{(l_op orelse r_op.?).symbol()}),
    };
}

/// Whether `x` is a call of `fs::Lock.open` or `fs::Lock.open_mode`, by its text: the
/// parser knows no types, and a type of another's named `Lock` isn't one.
fn isLockOpen(x: []const u8) bool {
    const paren = std.mem.indexOfScalar(u8, x, '(') orelse return false;
    const callee = x[0..paren];
    inline for (.{ "fs::Lock.open", "fs::Lock.open_mode" }) |name| {
        if (std.mem.eql(u8, callee, name) or std.mem.endsWith(u8, callee, "::" ++ name)) return true;
    }
    return false;
}

/// Zig's `lhs catch y`, from the `catch`. A value after it is read as `lhs ?? y`, at the
/// level of `??`, which the checker reports by the type of `lhs`: a result's default
/// would throw its error away (`result-default`), and an optional's is `??`. Any other
/// form, as `catch |e| …` or `catch return`, is reported here.
pub fn catchDefault(p: *Parser, lhs: *Expr) Error!*Expr {
    const op = p.advance();
    if (!startsValue(p.peek().tag)) {
        // The writer's own `let` and name when `lhs` is the whole of its value.
        const into: ?Into = if (p.into) |i| (if (i.value_start == lhs.start and i.keyword != null) i else null) else null;
        const kw = if (into) |i| i.keyword.? else "let";
        const name = if (into) |i| i.name else "r";
        const x = p.source(lhs);
        // An `fs::Lock`, held by a block: a try of it, through `io.within(0s)`, fails with
        // `TimedOut` while another holds it.
        if (isLockOpen(x)) {
            try p.report(op.start, "catch", "there is no `catch`: a result's error is passed up with `try`, or tested where the result is bound", try p.diags.print("hold the lock by a block around the lines that need it, `hold try {s} {{ … }}`, which passes its error up, as `std::IoError.TimedOut` while another holds it through `io.within(0s)`; or, to choose what runs then, bind it and test its error, `{s} {s} = {s}`, `if {s}.error != null {{ … }}`, whose block leaves, then hold it on the line after the test, `hold own {s} {{ … }}`", .{ x, kw, name, x, name, name }));
            return error.Syntax;
        }
        try p.report(op.start, "catch", "there is no `catch`: a result's error is passed up with `try`, or tested where the result is bound", try p.diags.print("pass it up, as in `{s} {s} = try {s}`; or bind the result and test its error, as in `{s} {s} = {s}`, then `if {s}.error != null {{ … }}`", .{ kw, name, x, kw, name, x, name }));
        return error.Syntax;
    }
    const e = try p.binary(.default, op, lhs, try parseOr(p));
    if (e.kind == .binary) e.kind.binary.@"catch" = true;
    return e;
}

/// Kotlin's `a ?: return`, C#'s `a ?? throw`: after `a ??`, the `??` at `op`, a `return`, `break`,
/// `continue` or `panic`. Reports it, reads the statement, and returns the whole as an
/// expression with an error; returns null when a value follows. The fix binds `a` and
/// leaves in an `if`, after which the name is never null.
fn defaultLeaves(p: *Parser, lhs: *const Expr, op: Token) Error!?*Expr {
    const kw = p.peek();
    switch (kw.tag) {
        .kw_return, .kw_break, .kw_continue, .kw_panic => {},
        else => return null,
    }
    _ = try p.innerStmt();
    const end = p.tokens[p.pos - 1].end;
    const message = try p.diags.print("`??` gives a value to use when the left side is null, and can't leave: `{s}` is a statement", .{p.text(kw)});
    const lines = try p.diags.print("        {s}\n", .{try p.diags.quote(p.src.text[kw.start..end])});
    try p.reportGuard(op.start, "default-leave", message, lhs, lines, .value, "");
    return try p.newExpr(lhs.start, end, .bad);
}

/// Where a value that a fix tests for null stands: on a line of its own; where a value
/// is read, which may be the whole value of a `let`, a `var` or an assignment; or
/// inside a value.
const GuardAt = enum { statement, value, inner };

/// Reports `value` with `word`, an `else` or Zig's `orelse` at `kw`, and `body` after
/// it. A value alone after it is a default, which `??` gives. A block that leaves is a
/// test for null in an `if`, after which the optional is narrowed. On a line of its
/// own, what follows runs when the value is null, which is the block of such an `if`.
pub fn noUnwrapWord(p: *Parser, value: *const Expr, kw: Token, code: []const u8, head: []const u8, body: ast.Block, braced: bool, at: GuardAt) !void {
    const stmts = body.stmts;
    const statement = at == .statement;
    const call = isCall(value);
    // A call in braces, or on a line of its own, is run for what it does.
    if (stmts.len == 1 and stmts[0] == .expr and !(isCall(stmts[0].expr) and (braced or statement))) {
        const default = try p.diags.print("{s} ?? {s}", .{ try p.defaultSide(value), try p.defaultSide(stmts[0].expr) });
        const message = try p.diags.print("{s}: `??` gives what to use when an optional is null", .{head});
        const fix = if (statement)
            try p.diags.print("to keep the value, bind it: `let y = {s}`", .{default})
        else
            try p.diags.print("write `{s}`", .{default});
        return p.report(kw.start, code, message, fix);
    }
    if (statement and stmts.len == 0) {
        const message = try p.diags.print("{s}, and the empty block after it does nothing", .{head});
        const fix = if (call) try p.diags.print("write `{s}` on a line of its own: a result may be dropped without a word", .{p.source(value)}) else "remove the line";
        return p.report(kw.start, code, message, fix);
    }
    const leaves = stmts.len > 0 and switch (stmts[stmts.len - 1]) {
        .ret, .@"break", .@"continue", .panic => true,
        else => false,
    };
    const lines = try guardLines(p, body, braced);
    if (leaves) {
        const message = try p.diags.print("{s}: an optional is unwrapped by a test for null, in an `if` whose block leaves", .{head});
        return p.reportGuard(kw.start, code, message, value, lines, at, "");
    }
    if (statement) {
        const message = try p.diags.print("{s}: an `if` tests an optional for null", .{head});
        return p.reportGuard(kw.start, code, message, value, lines, at, "");
    }
    // A block that neither leaves nor is a value alone: the fix leaves at its end.
    const message = try p.diags.print("{s}: `??` gives a value to use when an optional is null, and a test for null in an `if` whose block leaves unwraps it", .{head});
    const lead = try p.diags.print("give a default, as in `{s} ?? …`; or ", .{try p.defaultSide(value)});
    try p.reportGuard(kw.start, code, message, value, try p.diags.print("{s}        return …\n", .{lines}), at, lead);
}

/// A side of `??` as a fix's words write it: in parentheses when it is another binary
/// operator, and cut as shown (`List.quote`), as each `else` of a nested value quotes the
/// ones inside it.
pub fn defaultSide(p: *Parser, e: *const Expr) ![]const u8 {
    const x = try p.diags.quote(p.source(e));
    return if (e.kind == .binary) p.diags.print("({s})", .{x}) else x;
}

/// Reports, at `offset`, a way to unwrap `value` that the language doesn't have. The
/// fix tests it for null in an `if` whose block holds `lines`, which leave: on the value
/// itself on a line of its own, or after binding it. A value that is the whole value of
/// a `let` or `var` binds its name; one assigned is bound, then assigned. `lead` comes
/// before the fix.
pub fn reportGuard(p: *Parser, offset: u32, code: []const u8, message: []const u8, value: *const Expr, lines: []const u8, at: GuardAt, lead: []const u8) !void {
    const g = try guardWords(p, message, value, lines, at, lead);
    try p.diags.addDetail(p.src, offset, code, g.message, g.fix, g.detail);
}

/// The words `reportGuard` reports, for a report the checker makes (`ast.Unwrap`).
pub fn guardWords(p: *Parser, message: []const u8, value: *const Expr, lines: []const u8, at: GuardAt, lead: []const u8) !ast.Unwrap {
    const x = try p.diags.quote(p.source(value));
    const into: ?Into = if (at == .value) (if (p.into) |i| (if (i.value_start == value.start) i else null) else null) else null;
    var fix: []const u8 = "bind it with `let` first, and test the name in an `if` on lines of their own, as in:";
    var detail = try p.diags.print("    let y = {s}\n    if y == null {{\n{s}    }}\n", .{ x, lines });
    if (at == .statement) {
        fix = "test it in an `if` on lines of their own:";
        detail = try p.diags.print("    if {s} == null {{\n{s}    }}\n", .{ x, lines });
    } else if (into) |i| {
        if (i.keyword) |keyword| {
            fix = try p.diags.print("bind the optional, and leave in an `if` on lines of their own; after it, `{s}` is never null:", .{i.name});
            // No optional holds a `T!E`, so the optional of one is left for the checker to name.
            const typed = if (i.type_text) |t| (if (std.mem.indexOfScalar(u8, t, '!') != null) "" else try p.diags.print(": ?{s}", .{t})) else "";
            detail = try p.diags.print("    {s} {s}{s} = {s}\n    if {s} == null {{\n{s}    }}\n", .{ keyword, i.name, typed, x, i.name, lines });
        } else {
            fix = "bind the optional, leave in an `if` on lines of their own, then assign what it holds:";
            detail = try p.diags.print("    let y = {s}\n    if y == null {{\n{s}    }}\n    {s} {s} y\n", .{ x, lines, i.name, i.symbol });
        }
    }
    return .{ .message = message, .fix = try p.diags.print("{s}{s}", .{ lead, fix }), .detail = detail };
}

/// The lines of `body`, what followed an `else` after a value, as a fix writes them in
/// the block of an `if`: each indented twice, with nested lines kept deeper.
fn guardLines(p: *Parser, body: ast.Block, braced: bool) ![]const u8 {
    const inside = try p.diags.quote(if (braced) p.src.text[body.start + 1 .. body.end] else p.src.text[body.start..body.end]);
    // The least indent of the lines after the first, which may follow the `{`.
    var base: usize = std.math.maxInt(usize);
    var it = std.mem.splitScalar(u8, inside, '\n');
    _ = it.next();
    while (it.next()) |line| {
        const rest = std.mem.trimStart(u8, line, " ");
        if (std.mem.trim(u8, rest, " \t\r").len > 0) base = @min(base, line.len - rest.len);
    }
    var out: std.ArrayList(u8) = .empty;
    it.reset();
    var first = true;
    while (it.next()) |line| : (first = false) {
        const t = std.mem.trimEnd(u8, line, " \t\r");
        const rest = std.mem.trimStart(u8, t, " ");
        if (rest.len == 0) continue;
        const indent = t.len - rest.len;
        try out.appendSlice(p.arena, "        ");
        try out.appendSlice(p.arena, t[if (first) indent else @min(indent, base)..]);
        try out.append(p.arena, '\n');
    }
    return out.items;
}

/// Reports a `??` that is a bound of a range in a `for` without parentheses, as in
/// `a ?? 0..<n`: beside `..<` it needs them, as beside any other operator. A bound of a
/// pattern is a literal, so a `??` there is left to that error.
pub fn defaultBound(p: *Parser, start: *const Expr, op: Token, end: *const Expr) !void {
    const at = if (isDefault(start)) start else if (isDefault(end)) end else return;
    const symbol = if (op.tag == .dot_dot) "..<" else p.text(op);
    try p.reportEdit(at.kind.binary.op_start, "mixed-default", try p.diags.print("`??` beside `{s}` needs parentheses", .{symbol}), .{ start.start, end.end }, try p.diags.print("{s}{s}{s}", .{
        try p.boundText(start), symbol, try p.boundText(end),
    }), "");
}

pub fn boundText(p: *Parser, e: *const Expr) ![]const u8 {
    return @import("../format.zig").rangeBoundText(p.arena, p.src.text, e);
}

fn isDefault(e: *const Expr) bool {
    return e.kind == .binary and e.kind.binary.op == .default;
}

/// Reports `a ??= b`, after the `??` at `op`, and reads the rest of it.
fn defaultAssign(p: *Parser, target: *Expr, op: Token) Error!*Expr {
    _ = p.advance();
    const value = try p.parseDefault();
    const x = p.source(target);
    const detail = try p.diags.print("    if {s} == null {{\n        {s} = {s}\n    }}\n", .{ x, x, p.source(value) });
    try p.diags.addDetail(p.src, op.start, "default-assign", "there is no `??=`: an `if` assigns a value where it is null", "write the test and the assignment on lines of their own:", detail);
    return p.newExpr(target.start, value.end, .bad);
}

fn isAnd(e: *const Expr) bool {
    return e.kind == .binary and e.kind.binary.op == .@"and";
}

fn parseOr(p: *Parser) Error!*Expr {
    var lhs = try parseAnd(p);
    while (true) {
        const t = p.peek();
        const op = BinOp.fromToken(.@"or", t.tag) orelse habit: {
            if (!p.isWord(t, "or")) break;
            try p.reportEdit(t.start, "word-operator", "`or` is not an operator", .{ t.start, t.end }, BinOp.@"or".symbol(), "");
            break :habit .@"or";
        };
        _ = p.advance();
        const rhs = try parseAnd(p);
        if (isAnd(lhs) or isAnd(rhs)) {
            const l = p.source(lhs);
            const r = p.source(rhs);
            try p.reportEdit(t.start, "mixed-and-or", "`&&` beside `||` needs parentheses", .{ lhs.start, rhs.end }, try p.diags.print("{s}{s}{s} || {s}{s}{s}", .{
                if (isAnd(lhs)) "(" else "", l, if (isAnd(lhs)) ")" else "",
                if (isAnd(rhs)) "(" else "", r, if (isAnd(rhs)) ")" else "",
            }), "");
        }
        lhs = try p.binary(op, t, lhs, rhs);
    }
    return lhs;
}

fn parseAnd(p: *Parser) Error!*Expr {
    var lhs = try parseComparison(p);
    while (true) {
        const t = p.peek();
        const op = BinOp.fromToken(.@"and", t.tag) orelse habit: {
            if (!p.isWord(t, "and")) break;
            try p.reportEdit(t.start, "word-operator", "`and` is not an operator", .{ t.start, t.end }, BinOp.@"and".symbol(), "");
            break :habit .@"and";
        };
        _ = p.advance();
        lhs = try p.binary(op, t, lhs, try parseComparison(p));
    }
    return lhs;
}

fn parseComparison(p: *Parser) Error!*Expr {
    const lhs = try parseBitwise(p);
    const op_tok = p.peek();
    const op = BinOp.fromToken(.comparison, op_tok.tag) orelse return lhs;
    _ = p.advance();
    // JavaScript's `===` and `!==`: `==` and `!=` here, which never convert either side.
    if ((op == .eq or op == .ne) and p.peek().tag == .equal and p.peek().start == op_tok.end) {
        const extra = p.advance();
        const symbol = op.symbol();
        try p.reportEdit(op_tok.start, "strict-equal", try p.diags.print("there is no `{s}=`: `{s}` compares two values of one type, and never converts either", .{ symbol, symbol }), .{ op_tok.start, extra.end }, symbol, "");
    }
    // Go's `ch <- x`, read as `ch < -x`: reported, and checked no further.
    if (op_tok.tag == .less and p.peek().tag == .minus and p.peek().start == op_tok.end) {
        _ = p.advance();
        const value = try parseBitwise(p);
        try p.report(op_tok.start, "channel-arrow", "there is no `<-`: a value is sent with `send(x, io)` on a channel's sender, which waits while the channel is full", try p.diags.print("write `if {s}.send({s}, io).error != null {{ … }}`, where `{s}` is a `std::Sender`, as the `sender` of a `std::Channel`, and the block handles a channel no task receives from", .{ p.source(lhs), p.source(value), p.source(lhs) }));
        return p.newExpr(lhs.start, value.end, .bad);
    }
    const rhs = try parseBitwise(p);
    if (BinOp.fromToken(.comparison, p.peek().tag) == null) return p.binary(op, op_tok, lhs, rhs);

    // A chain such as `a < b < c`: report it once and check none of it.
    const second = p.peek();
    var fix = try p.diags.print("{s} {s} {s}", .{ p.source(lhs), op.symbol(), p.source(rhs) });
    var prev = rhs;
    while (BinOp.fromToken(.comparison, p.peek().tag)) |next_op| {
        _ = p.advance();
        const next = try parseBitwise(p);
        fix = try p.diags.print("{s} && {s} {s} {s}", .{ fix, p.source(prev), next_op.symbol(), p.source(next) });
        prev = next;
    }
    try p.reportEdit(second.start, "chained-comparison", "comparisons don't chain", .{ lhs.start, prev.end }, fix, "");
    return p.newExpr(lhs.start, prev.end, .bad);
}

/// `&`, `|`, `^`, `<<` and `>>`, which have no level in the table. They are read here,
/// between the comparisons and `+`, so a run of one operator reads left to right, and
/// beside any other binary operator they are reported (see `mixedBitwise`).
fn parseBitwise(p: *Parser) Error!*Expr {
    var lhs = try parseAdditive(p);
    while (true) {
        const t = p.peek();
        // `>>` is two adjacent `>` so that `List<List<T>>` closes with two tokens.
        const op = BinOp.fromToken(.bitwise, t.tag) orelse if (atPair(p, t, .shr)) BinOp.shr else break;
        // In a pattern the arm reports `|` as Rust's separator of alternatives.
        if (op == .bit_or and p.in_pattern) break;
        _ = p.advance();
        if (op == .shr) _ = p.advance();
        lhs = try p.binary(op, t, lhs, try parseAdditive(p));
    }
    return lhs;
}

fn parseAdditive(p: *Parser) Error!*Expr {
    var lhs = try parseMultiplicative(p);
    while (true) {
        const t = p.peek();
        const op = BinOp.fromToken(.additive, t.tag) orelse return lhs;
        _ = p.advance();
        lhs = try p.binary(op, t, lhs, try parseMultiplicative(p));
    }
}

fn parseMultiplicative(p: *Parser) Error!*Expr {
    var lhs = try p.parseUnary();
    while (true) {
        const t = p.peek();
        const op = BinOp.fromToken(.multiplicative, t.tag) orelse return lhs;
        _ = p.advance();
        lhs = try p.binary(op, t, lhs, try p.parseUnary());
    }
}

/// Tokens that can get the line-continuation hint in place of an operand.
pub fn isBinaryOperator(tag: Tag) bool {
    return switch (tag) {
        .minus, .pipe => false, // These can start an operand.
        .star_star => true, // A foreign operator gets the same hint.
        else => BinOp.fromToken(null, tag) != null,
    };
}

pub fn startsOperand(t: Token) bool {
    return switch (t.tag) {
        .ident, .int, .float, .string, .foreign_string, .char, .kw_true, .kw_false, .kw_null, .kw_if, .kw_match, .kw_try, .l_paren, .bang, .tilde, .minus, .dot, .ellipsis => true,
        else => false,
    };
}
