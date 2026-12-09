//! Parse unary operators and their operands.

const std = @import("std");
const ast = @import("../ast.zig");
const lexer = @import("../lexer.zig");
const diag = @import("../diag.zig");
const Token = lexer.Token;
const Expr = ast.Expr;
const Error = @import("../parser.zig").Error;
const Parser = @import("../parser.zig").Parser;
const max_depth = @import("../parser.zig").max_depth;
const startsOperand = @import("binary.zig").startsOperand;
const isChoice = @import("statements.zig").isChoice;

pub fn parseUnary(p: *Parser) Error!*Expr {
    // Each operand inside another passes here (`parser.max_depth`).
    if (p.depth == max_depth) return p.tooDeepOperand();
    p.depth += 1;
    defer p.depth -= 1;
    const t = p.peek();
    // Go's `<-ch`: reported, and checked no further.
    if (t.tag == .less and p.peekNext().tag == .minus and p.peekNext().start == t.end) {
        _ = p.advance();
        _ = p.advance();
        const from = try p.parseUnary();
        try p.report(t.start, "channel-arrow", "there is no `<-`: a value is received with `receive(io)` on a channel's receiver, which gives null once every sender is gone", try p.diags.print("write `{s}.receive(io)`, where `{s}` is a `std::Receiver`, as the `receiver` of a `std::Channel`", .{ p.source(from), p.source(from) }));
        return p.newExpr(t.start, from.end, .bad);
    }
    if (t.tag == .plus_plus or t.tag == .minus_minus) {
        _ = p.advance();
        const operand = try p.parseUnary();
        try noIncrement(p, t, operand);
        return p.newExpr(t.start, operand.end, .bad);
    }
    if (t.tag == .minus) {
        _ = p.advance();
        const operand = try p.parseUnary();
        // `- -x` reads as `--x`. The operand of the inner `-` is what follows it.
        const inner: ?[]const u8 = switch (operand.kind) {
            .unary => |u| if (u.op == .neg) p.source(u.operand) else null,
            .int => |lit| if (lit.negative) std.mem.trimStart(u8, p.src.text[operand.start + 1 .. operand.end], " \t\r\n") else null,
            .float => |lit| if (lit.negative) std.mem.trimStart(u8, p.src.text[operand.start + 1 .. operand.end], " \t\r\n") else null,
            .span => |lit| if (lit.negative) std.mem.trimStart(u8, p.src.text[operand.start + 1 .. operand.end], " \t\r\n") else null,
            else => null,
        };
        if (inner) |x| {
            try p.report(t.start, "increment", "there is no `--`, and `- -` reads as one", try decrementFix(p, x, operand.kind == .int or operand.kind == .float or operand.kind == .span));
            return p.newExpr(t.start, operand.end, .bad);
        }
        // `-128` is one literal, so it can be an `i8`.
        if (operand.kind == .int and !operand.kind.int.negative) {
            return p.newExpr(t.start, operand.end, .{ .int = .{ .magnitude = operand.kind.int.magnitude, .negative = true } });
        }
        if (operand.kind == .float and !operand.kind.float.negative) {
            return p.newExpr(t.start, operand.end, .{ .float = .{ .digits = operand.kind.float.digits, .negative = true } });
        }
        if (operand.kind == .span and !operand.kind.span.negative) {
            return p.newExpr(t.start, operand.end, .{ .span = .{ .nanos = operand.kind.span.nanos, .negative = true } });
        }
        return p.newExpr(t.start, operand.end, .{ .unary = .{ .op = .neg, .op_start = t.start, .operand = operand } });
    }
    // JS's, Python's and C#'s `await f(x)`, and `await try f(x)`: reported, and read as
    // what follows it.
    if (p.isWord(t, "await") and (p.peekNext().tag == .ident or p.peekNext().tag == .kw_try)) {
        _ = p.advance();
        const operand = try p.parseUnary();
        try noAwait(p, t.start, operand, .{ t.start, operand.start });
        return operand;
    }
    // JS's `async function (x) { … }`, written `async fn(x: T) { … }`: reported, and read as
    // the function.
    if (p.isWord(t, "async") and p.peekNext().tag == .kw_fn) {
        try p.asyncPrefix();
        return p.parseUnary();
    }
    // Rust's `async { … }` and `async move { … }`, outside a header, whose `{` is the
    // body's.
    if (p.isWord(t, "async") and !p.in_header and (p.peekNext().tag == .l_brace or (p.isWord(p.peekNext(), "move") and p.peekAt(2).tag == .l_brace))) return asyncBlock(p);
    // `spawn` takes the call after it; the checker says where it may stand.
    if (t.tag == .keyword and std.mem.eql(u8, p.text(t), "spawn")) return p.parseSpawn();
    // `own x`, a place whose value is taken, takes what follows it as `try` does, so
    // `own draft.finish(io)` gives up the call's result: the checker says where it may
    // stand (design/memory.md, Names for places).
    if (t.tag == .keyword and std.mem.eql(u8, p.text(t), "own")) {
        _ = p.advance();
        const operand = try p.parseUnary();
        return p.newExpr(t.start, operand.end, .{ .give = operand });
    }
    // `try` is a prefix at unary precedence, so `-try a.eval()` negates the
    // successful value and `a + try f()` adds to it. The checker requires a call.
    if (t.tag == .kw_try) {
        _ = p.advance();
        const operand = try p.parseUnary();
        return p.newExpr(t.start, operand.end, .{ .@"try" = operand });
    }
    // `...args`, a pack's habit or JavaScript's spread, read for its error. Which one
    // it is, the parser can't tell, so the error says both.
    if (t.tag == .ellipsis) {
        _ = p.advance();
        const operand = try p.parseUnary();
        const x = p.source(operand);
        try p.report(t.start, "pack", try p.diags.print("there are no packs and no spread, as `...{s}`: a callback gets no arguments passed beside it, and a function takes many values of one type as one slice, `[]T`", .{x}), try p.diags.print("where the function takes a slice, pass `{s}` as it is; for a callback's arguments, {s}", .{ x, ast.pack_fix }));
        return p.newExpr(t.start, operand.end, .bad);
    }
    // C's and Rust's `&x` and `&mut x`, outside a call's arguments.
    if (t.tag == .amp) {
        _ = p.advance();
        const m = p.peek();
        const with_mut = m.tag == .keyword and std.mem.eql(u8, p.text(m), "mut");
        if (with_mut) _ = p.advance();
        const operand = try p.parseUnary();
        const x = p.source(operand);
        const word = if (with_mut) "mut " else "";
        try p.report(t.start, "address-of", "there is no `&`: a name is the value itself, which a call borrows with no sigil, and an address C keeps is `ptr::of(x)`", try p.diags.print("write `{s}`; for an address C keeps past a call, `ptr::of({s}{s})`", .{ x, word, x }));
        return p.newExpr(t.start, operand.end, .bad);
    }
    // C's `*p`, whose error is the checker's, and `**p`, one token.
    if (t.tag == .star or t.tag == .star_star) {
        _ = p.advance();
        const operand = try p.parseUnary();
        const once = if (t.tag == .star) operand else try p.newExpr(t.start + 1, operand.end, .{ .unary = .{ .op = .deref, .op_start = t.start + 1, .operand = operand } });
        return p.newExpr(t.start, operand.end, .{ .unary = .{ .op = .deref, .op_start = t.start, .operand = once } });
    }
    const word_not = p.isWord(t, "not") and startsOperand(p.peekNext());
    if (word_not) try p.reportPiece(t.start, "word-operator", "`not` is not an operator", "write `!`", .{ t.start, p.peekNext().start }, "!");
    if (t.tag == .bang or word_not or t.tag == .tilde) {
        _ = p.advance();
        const operand = try p.parseUnary();
        return p.newExpr(t.start, operand.end, .{ .unary = .{ .op = if (t.tag == .tilde) .bit_not else .not, .op_start = t.start, .operand = operand } });
    }
    const primary = try p.parsePrimary();
    const e = if (isChoice(primary)) primary else try p.parsePostfix(primary);
    const next = p.peek();
    if (next.tag == .plus_plus or next.tag == .minus_minus) {
        _ = p.advance();
        try noIncrement(p, next, e);
        return p.newExpr(e.start, next.end, .bad);
    }
    if (next.tag == .star_star) return noPower(p, e);
    return e;
}

/// Reports `base ** exponent`, the `**` next: there is no power operator. It binds
/// tighter than `-` before it and from the right, as in Python, so `-x ** 2` is
/// `-(x ** 2)`. The fix needs the types, so the checker writes it anew where it reaches
/// the expression (`File.powers`, `checker/habits/math.zig`); this one is for an
/// expression it doesn't reach.
fn noPower(p: *Parser, base: *Expr) Error!*Expr {
    const op = p.advance();
    // Python's `x **= 2`, an assignment: `x *= x` for a square.
    if (p.peek().tag == .equal and p.peek().start == op.end) {
        _ = p.advance();
        const exponent = try p.parseExpr();
        const x = p.source(base);
        const square = switch (exponent.kind) {
            .int => |lit| !lit.negative and lit.magnitude == 2,
            .float => |lit| !lit.negative and std.mem.eql(u8, lit.digits, "2.0"),
            else => false,
        };
        if (square) {
            try p.reportEdit(op.start, "power", ast.power_message, .{ base.start, exponent.end }, try p.diags.print("{s} *= {s}", .{ x, x }), "");
        } else {
            try p.report(op.start, "power", ast.power_message, try p.diags.print("write `{s} *= {s}` for a square, and a loop of `*=` for a larger power", .{ x, x }));
        }
        return p.newExpr(base.start, exponent.end, .bad);
    }
    const exponent = try p.parseUnary();
    try p.report(op.start, "power", ast.power_message, "write it with `*`: `x * x` for a square, and a loop for a larger power; an integer power of 2 is a shift, `T(1) << k`");
    try p.found.powers.append(p.arena, .{ .at = op.start, .base = base, .exponent = exponent });
    return p.newExpr(base.start, exponent.end, .bad);
}

/// Reports `await` at `at`, on `operand`: its fix removes `span`.
fn noAwait(p: *Parser, at: u32, operand: *const Expr, span: [2]u32) !void {
    const word = "await";
    const x = p.source(operand);
    const edit = try p.arena.dupe(diag.Piece, &.{.{ .start = span[0], .end = span[1], .text = "" }});
    try p.diags.addEdit(p.src, at, "await", try ast.noAwaitMessage(p.diags.arena, word, x), try p.diags.print("remove `{s}`; {s}", .{ word, try ast.atOnceFix(p.diags.arena, operand, x) }), edit);
}

/// Whether the name after `t`, the token just read, is read as a field: after `.`, with
/// no call. A field of any name the type has is read so, a reserved word's as C's
/// `ev.in` and another language's word as `j.await`; the checker reports the habit
/// only where the type has no member of the name, so no field is declared and unread.
pub fn afterDotIsField(p: *Parser, t: Token) bool {
    return t.tag == .dot and p.tokens[p.pos + 1].tag != .l_paren;
}

/// Reports Rust's `async { … }` or `async move { … }`, from the `async`: code runs where
/// it is written. A block of one expression is read as it, its fix that expression in
/// the block's place; another, as an error.
fn asyncBlock(p: *Parser) Error!*Expr {
    const kw = p.advance();
    if (p.isWord(p.peek(), "move")) _ = p.advance();
    const block = try p.parseBlock(kw, "`async` block", "`{`");
    const end = p.lastEnd();
    const message = "there is no `async` block: code is written in plain blocking style, and runs where it is written";
    if (block.stmts.len == 1 and block.stmts[0] == .expr) {
        const e = block.stmts[0].expr;
        const x = p.source(e);
        try p.reportPiece(kw.start, "async", message, try p.diags.print("write `{s}` in its place; {s}", .{ x, try ast.atOnceFix(p.diags.arena, e, x) }), .{ kw.start, end }, x);
        return e;
    }
    try p.report(kw.start, "async", message, "write its lines in its place, without the `async` block around them; to run them while other work goes on, declare a function that makes them, and spawn a call of it in a block whose `}` waits for it, as `taskgroup (io) { a = spawn f(x) }`, with `a` declared above it");
    return p.newExpr(kw.start, end, .bad);
}

/// Reports `lit`, at `at`, a span of time written as another language writes one, as
/// `1.5s` or `2m`, the token `t`: `fix` is the literal.
pub fn spanHabit(p: *Parser, t: Token, lit: []const u8, fix: []const u8) !void {
    if (lexer.spanInDays(lit)) return p.reportEdit(t.start, "bad-literal", try p.diags.print("`{s}` is not a span literal: a span has no unit of days, since a day on the calendar isn't always 24 hours, and a span is a whole number and its unit, `ns`, `us`, `ms`, `s`, `min` or `h`", .{lit}), .{ t.start, t.end }, fix, "");
    try p.reportEdit(t.start, "bad-literal", try p.diags.print("`{s}` is not a span literal: a span of time is a whole number and its unit, `ns`, `us`, `ms`, `s`, `min` or `h`", .{lit}), .{ t.start, t.end }, fix, "");
}

/// Reports `x++`, `++x`, `x--` or `--x`, given the `++` or `--` and the operand. Only
/// `--x` can be a double negation meant, so only its fix names one.
fn noIncrement(p: *Parser, op: Token, operand: *const Expr) !void {
    const x = p.source(operand);
    const span: [2]u32 = .{ @min(op.start, operand.start), @max(op.end, operand.end) };
    // Inside an expression, an assignment is no value: it goes on a line of its own,
    // after the read for `x++`, before it for `++x`.
    // A statement stands alone on its line.
    const all = p.src.text;
    const line_start = if (std.mem.lastIndexOfScalar(u8, all[0..span[0]], '\n')) |k| k + 1 else 0;
    const before = std.mem.trim(u8, all[line_start..span[0]], " \t");
    const after = std.mem.trimStart(u8, all[span[1]..], " \t");
    const alone = before.len == 0 and (after.len == 0 or after[0] == '\n' or after[0] == '\r');
    const sign: u8 = if (op.tag == .plus_plus) '+' else '-';
    const words = if (op.tag == .plus_plus) "there is no `++`" else "there is no `--`";
    if (op.tag == .minus_minus and op.start < operand.start and !alone) return p.report(op.start, "increment", words, try decrementFix(p, x, operand.kind == .int or operand.kind == .float or operand.kind == .span));
    if (!alone) {
        const fix = if (op.start > operand.start)
            try p.diags.print("read `{s}` here, and write `{s} {c}= 1` on the line after", .{ x, x, sign })
        else
            try p.diags.print("write `{s} {c}= 1` on the line before, and read `{s}` here", .{ x, sign, x });
        return p.report(op.start, "increment", words, fix);
    }
    if (op.tag == .plus_plus) {
        try p.reportEdit(op.start, "increment", words, span, try p.diags.print("{s} += 1", .{x}), "");
    } else if (op.start > operand.start) {
        try p.reportEdit(op.start, "increment", words, span, try p.diags.print("{s} -= 1", .{x}), "");
    } else {
        try p.report(op.start, "increment", "there is no `--`", try decrementFix(p, x, operand.kind == .int or operand.kind == .float or operand.kind == .span));
    }
}

/// The fix for `--x` or `- -x`. A literal can't be decremented, so only the negation is named.
fn decrementFix(p: *Parser, x: []const u8, is_literal: bool) ![]const u8 {
    if (is_literal) return p.diags.print("a double negation is written `-(-{s})`", .{x});
    return p.diags.print("write `{s} -= 1`; a double negation is written `-(-{s})`", .{ x, x });
}
