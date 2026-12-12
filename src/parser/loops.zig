//! Parse loops, ranges and iteration headers.

const std = @import("std");
const ast = @import("../ast.zig");
const lexer = @import("../lexer.zig");
const indexSecond = @import("../checker/tables.zig").indexSecond;
const Token = lexer.Token;
const Tag = lexer.Tag;
const Expr = ast.Expr;
const Error = @import("../parser.zig").Error;
const Parser = @import("../parser.zig").Parser;
const habits = @import("loop_habits.zig");
const statements = @import("statements.zig");

/// An optional binding in `while let` recovers as `for let` so its body is checked.
/// Other patterns need a `match` inside a `for`; the body is parsed but not checked.
pub fn parseWhileLet(p: *Parser) Error!ast.Stmt {
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = true;
    const kw = p.advance();
    const let = p.advance();
    _ = p.takeMuts();
    var skipped = false;
    const pattern = try p.parsePattern(&skipped);
    _ = try p.expect(.equal, "`=` and the value to match after the pattern");
    const subject = try p.parseValue();
    const message = "there is no `while`: a loop that runs while a condition holds is a `for`, and one that works a value out each pass, until it is null, is `for let`";
    if (statements.unwrappedName(pattern)) |name| {
        const value = p.source(subject);
        const y = name.text;
        const head = try p.diags.print("for let {s} = {s}", .{ y, if (std.mem.indexOfScalar(u8, value, '\n') != null) "…" else value });
        try p.reportPiece(kw.start, "while-loop", message, try p.diags.print("write `{s}`; past its head, `{s}` is never null", .{ head, y }), .{ kw.start, subject.end }, head);
        return .{ .@"for" = try pullLoop(p, kw, let.start, name, subject) };
    }
    var has_break = false;
    const outer = p.loop_has_break;
    p.loop_has_break = &has_break;
    defer p.loop_has_break = outer;
    _ = try p.parseBlock(kw, "`while`", "`{` after the value");
    if (statements.letMatchPatternText(p, pattern)) |pat| {
        const detail = try p.diags.print("    for {{\n        match {s} {{\n            {s} => {{ … }}\n            _ => break\n        }}\n    }}\n", .{ p.source(subject), pat });
        try p.diags.addDetail(p.src, kw.start, "while-loop", message, "loop with `for`, and `match` the value in the loop, with `break` for every other value:", detail);
    } else {
        try p.report(kw.start, "while-loop", message, "write a `match` inside a `for` loop: " ++ statements.variant_arm_advice ++ "; use `_ => break` for the other variants");
    }
    return .{ .expr = try p.newExpr(kw.start, p.tokens[p.pos - 1].end, .bad) };
}

/// Whether Zig's `while (value) |x|` comes next, from the `while`.
pub fn zigCaptureAhead(p: *Parser) bool {
    if (p.peekNext().tag != .l_paren) return false;
    var depth: usize = 0;
    var i = p.pos + 1;
    while (true) : (i += 1) switch (p.tokens[i].tag) {
        .l_paren => depth += 1,
        .r_paren => {
            depth -= 1;
            if (depth == 0) break;
        },
        .newline, .eof, .l_brace => return false,
        else => {},
    };
    return p.tokens[i + 1].tag == .pipe and p.tokens[i + 2].tag == .ident and p.tokens[i + 3].tag == .pipe;
}

/// Zig's `while (value) |x| { … }`, from the `while`: reported with `for let x = value`,
/// and read as it.
pub fn parseZigWhile(p: *Parser) Error!ast.For {
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = true;
    const kw = p.advance();
    _ = p.advance();
    const subject = try p.parseValue();
    _ = try p.expect(.r_paren, "`)` after the value");
    _ = p.advance();
    const n = p.advance();
    const bar = p.advance();
    const name: ast.Name = .{ .text = p.text(n), .start = n.start };
    const value = p.source(subject);
    const head = try p.diags.print("for let {s} = {s}", .{ name.text, if (std.mem.indexOfScalar(u8, value, '\n') != null) "…" else value });
    try p.reportPiece(kw.start, "while-loop", "there is no `while`, and no `|x|` that binds a value: a loop that works a value out each pass, until it is null, is `for let`", try p.diags.print("write `{s}`; past its head, `{s}` is never null", .{ head, name.text }), .{ kw.start, bar.end }, head);
    return pullLoop(p, kw, subject.start, name, subject);
}

/// Look for the range operator at the outer level of a parenthesised loop source.
fn parenthesisedRange(p: *Parser) bool {
    if (p.peek().tag != .l_paren) return false;
    var depth: usize = 1;
    for (p.tokens[p.pos + 1 ..]) |t| switch (t.tag) {
        .l_paren, .l_bracket, .l_brace => depth += 1,
        .r_paren, .r_bracket, .r_brace => {
            depth -= 1;
            if (depth == 0) return false;
        },
        .eof => return false,
        else => if (depth == 1 and isRange(t.tag)) return true,
    };
    return false;
}

fn reverseName(name: []const u8) bool {
    for ([_][]const u8{ "reversed", "rev", "toReversed", "reverse" }) |word| if (std.mem.eql(u8, name, word)) return true;
    return false;
}

fn rangeHead(p: *Parser, start: *Expr, first: ast.Name, second: ?ast.Name, in_mut: ?[2]u32, lead_mut: ?u32, open: ?Token, stride: *?habits.Stride) Error!ast.For.Header {
    const op = p.advance();
    const end = try p.parseDefault();
    try p.defaultBound(start, op, end);
    if (op.tag == .dot_dot) try p.bareRange(op, start, end);
    const sym = if (op.tag == .dot_dot) "..<" else p.text(op);
    if (second) |n| try p.report(n.start, "range-names", try p.diags.print("a range loop has one name, its counter, and `{s}` is a second", .{n.text}), try p.diags.print("write `for {s} in …`; two names give the index or the key, then the item, in a loop over a list or a map", .{first.text}));
    if (open) |o| {
        _ = try p.closeParen(o);
        p.paren_depth -= 1;
        if (p.peek().tag != .dot and p.peek().tag != .arrow) {
            try p.reportEdit(o.start, "range-value", "a parenthesised range stands only before `.reversed()`", .{ o.start, p.tokens[p.pos - 1].end }, try p.diags.print("{s}{s}{s}", .{ try p.boundText(start), sym, try p.boundText(end) }), "");
        } else {
            const separator = p.advance();
            const method = try p.expect(.ident, "`reversed` after the range");
            const args = try p.expect(.l_paren, "`(` after the loop form");
            if (p.isWord(method, "step_by")) {
                p.paren_depth += 1;
                const step = try p.parseValue();
                _ = try p.closeParen(args);
                p.paren_depth -= 1;
                // Rust's `.step_by(k).rev()`: the same passes, backwards.
                const reversed = (p.peek().tag == .dot or p.peek().tag == .arrow) and p.peekNext().tag == .ident and reverseName(p.text(p.peekNext())) and p.tokens[p.pos + 2].tag == .l_paren and p.tokens[p.pos + 3].tag == .r_paren;
                if (reversed) p.pos += 4;
                stride.* = .{ .at = method.start, .range = .{ .counter = first, .start = start, .end = end, .inclusive = op.tag == .dot_dot_equal, .reversed = reversed, .op_start = op.start }, .step = step, .chain = .{ separator.start, p.lastEnd() } };
            } else {
                _ = try p.expect(.r_paren, "`)`: `.reversed()` takes no arguments");
                if (!reverseName(p.text(method))) {
                    try p.report(method.start, "range-value", "a range is not a value: only `.reversed()` walks it backwards", "use a bare range to count forward, or `.reversed()` to count down");
                } else if (separator.tag == .arrow or !p.isWord(method, "reversed")) {
                    try p.reportEdit(method.start, if (separator.tag == .arrow) "extra-arrow" else "reverse-loop", "walk a run backwards with `.reversed()`", .{ separator.start, p.tokens[p.pos - 1].end }, ".reversed()", "");
                }
            }
        }
    }
    if (in_mut orelse if (lead_mut) |m| [2]u32{ m, first.start } else null) |m| if (second == null) {
        const range = try p.diags.print("for {s} in {s}{s}{s}{s}{s}", .{ first.text, if (open != null) "(" else "", try p.boundText(start), sym, try p.boundText(end), if (open != null) ").reversed()" else "" });
        try p.reportPiece(m[0], "loop-mut", try p.diags.print("`mut` makes the items of a list a loop is over changeable in place, and `{s}` is a range's counter, which the loop gives each pass and the body can't change", .{first.text}), try p.diags.print("write `{s}`; to change a copy, declare a `var` from `{s}` in the body", .{ range, first.text }), m, "");
    };
    // A suffix after the form would be a chain, not another loop source.
    if (open != null and (p.peek().tag == .dot or p.peek().tag == .arrow)) return p.fail(p.peek().start, "a reversed range loop can't be chained", "use `.reversed()` alone after the range");
    return .{ .range = .{ .counter = first, .start = start, .end = end, .inclusive = op.tag == .dot_dot_equal, .reversed = open != null, .op_start = op.start } };
}

/// Reports `start..<end` or `start..=end`, `op` between them, when it is the one argument
/// of Rust's `rng.gen_range(…)` or `random_range(…)`: a range is no value, and a number
/// from one needs a positive span. The checker can refine the advice on a resolved
/// generator (`range_draws`). Returns whether it did.
pub fn rangeDraw(p: *Parser, start: *Expr, op: Token, end: *Expr) !bool {
    if (p.peek().tag != .r_paren) return false;
    var k = p.pos;
    while (k > 0 and p.tokens[k].start != start.start) k -= 1;
    if (k < 2 or p.tokens[k - 1].tag != .l_paren or p.tokens[k - 2].tag != .ident) return false;
    if (!std.mem.eql(u8, p.text(p.tokens[k - 2]), "gen_range") and !std.mem.eql(u8, p.text(p.tokens[k - 2]), "random_range")) return false;
    const inclusive = op.tag == .dot_dot_equal;
    const span = if (inclusive) "hi - lo + 1" else "hi - lo";
    try p.report(start.start, "range-value", "a range is not a value", try p.diags.print("on a `random::PredictableGenerator`, draw with `rng->below(n)`; use the positive span `{s}` in an integer type that can hold it, then add `lo`", .{span}));
    try p.found.range_draws.append(p.arena, .{ .at = start.start, .lo = start, .hi = end, .inclusive = inclusive });
    return true;
}

/// Notes `start`, `op` and `end`, a range read and reported in a pattern as the one
/// argument of a call, as Rust's `Some(1..=5)`: the checker may read it as the pattern it
/// is (`range_draws`).
pub fn patternRange(p: *Parser, start: *Expr, op: Token, end: *Expr) !void {
    if (!p.in_pattern or op.tag == .dot_dot or p.peek().tag != .r_paren) return;
    var k = p.pos;
    while (k > 0 and p.tokens[k].start != start.start) k -= 1;
    if (k < 2 or p.tokens[k - 1].tag != .l_paren or p.tokens[k - 2].tag != .ident) return;
    try p.found.range_draws.append(p.arena, .{ .at = start.start, .lo = start, .hi = end, .inclusive = op.tag == .dot_dot_equal });
}

/// Rust's `xs.drain(..n)` on `object`, `arrow` written before `drain`, its `(` ahead
/// holding a range: a range is no value. Reported, and read as the call given a bad
/// value; on a list the checker writes the error anew, with `keep_first` or
/// `drop_first` (`drain_ranges`). Null, with nothing read, for any other argument.
pub fn drainRange(p: *Parser, object: *Expr, name: ast.Name, arrow: bool) Error!?*Expr {
    if (p.peek().tag != .l_paren) return null;
    var k = p.pos + 1;
    var depth: u32 = 0;
    while (true) : (k += 1) switch (p.tokens[k].tag) {
        .l_paren, .l_bracket, .l_brace => depth += 1,
        .r_paren, .r_bracket, .r_brace => {
            if (depth == 0) return null;
            depth -= 1;
        },
        .comma => if (depth == 0) return null,
        .eof => return null,
        else => |tag| if (depth == 0 and isRange(tag)) break,
    };
    const open = p.advance();
    const lo: ?*Expr = if (isRange(p.peek().tag)) null else try p.parseDefault();
    const op = p.peek();
    if (!isRange(op.tag)) return p.fail(op.start, try p.diags.print("expected a range in `drain(…)`, found {s}", .{try p.describe(op)}), null);
    _ = p.advance();
    const hi: ?*Expr = if (p.peek().tag == .r_paren) null else try p.parseDefault();
    const close = try p.closeParen(open);
    const at = if (lo) |a| a.start else op.start;
    try p.report(at, "range-value", "a range is not a value: it is written only after `in`, in a `for`", "pass `drain` the numbers it takes");
    try p.found.drain_ranges.append(p.arena, .{ .at = at, .lo = lo, .hi = hi, .inclusive = op.tag == .dot_dot_equal });
    const args = try p.arena.alloc(*Expr, 1);
    args[0] = try p.newExpr(at, if (hi) |b| b.end else op.end, .bad);
    return try p.newExpr(object.start, close.end, .{ .method_call = .{ .object = object, .name = name, .args = args, .arrow = arrow } });
}

pub fn isRange(tag: Tag) bool {
    return tag == .dot_dot_less or tag == .dot_dot_equal or tag == .dot_dot;
}

/// A `for` statement: its header, then its body. A `break` in the body marks the loop
/// unless a nested loop takes it; one in the header belongs to the enclosing loop.
pub fn parseFor(p: *Parser) Error!ast.For {
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = true;
    const refused = p.refused.items.len;
    defer p.refused.shrinkRetainingCapacity(refused);
    const kw = p.advance();
    const t = p.peek();
    var stride: ?habits.Stride = null;
    var header: ast.For.Header = undefined;
    var open_what: []const u8 = undefined;
    if (habits.semicolonAhead(p)) return habits.removedLoop(p, kw);
    if (t.tag == .l_brace or t.tag == .newline) {
        header = .endless;
        open_what = "`{` after `for`";
    } else if ((t.tag == .kw_var or t.tag == .kw_let) and declaredItem(p)) {
        // `for let i in 0..<3`, `for let mut x in xs`: reported, and read without the
        // `let` and the `mut`, so the loop is still checked.
        _ = p.advance();
        _ = p.takeMuts();
        const rest = std.mem.trimEnd(u8, p.src.text[p.peek().start..p.lineEnd()], " \t\r");
        try p.reportEdit(t.start, "loop-counter", try p.diags.print("a `for` over a range or the items of a collection declares the name after it itself, with no `{s}`", .{p.text(t)}), .{ kw.start, p.peek().start + @as(u32, @intCast(rest.len)) }, try p.diags.print("for {s}", .{rest}), "");
        header = try parseRangeMut(p, null, &stride);
        open_what = if (header == .range) "`{` after the range" else "`{` after what the loop is over";
    } else if (t.tag == .kw_var or t.tag == .kw_let) {
        return parsePull(p, kw);
    } else if (goRangeAhead(p)) {
        header = try parseGoRange(p);
        open_what = "`{` after what the loop is over";
    } else if (p.peekNext().tag == .kw_in or twoNamesAhead(p, p.pos)) {
        header = try parseRangeMut(p, null, &stride);
        open_what = if (header == .range) "`{` after the range" else "`{` after what the loop is over";
    } else if (t.tag == .keyword and std.mem.eql(u8, p.text(t), "mut") and nameAt(p, p.pos + 1) and (p.tokens[p.pos + 2].tag == .kw_in or twoNamesAhead(p, p.pos + 1))) {
        _ = p.advance();
        header = try parseRangeMut(p, t.start, &stride);
        open_what = if (header == .range) "`{` after the range" else "`{` after what the loop is over";
    } else {
        const cond = try p.parseValue();
        header = .{ .cond = cond };
        open_what = "`{` after the condition";
    }
    var has_break = false;
    const outer = p.loop_has_break;
    p.loop_has_break = &has_break;
    defer p.loop_has_break = outer;
    const head_end = p.lastEnd();
    const body = try p.parseBody(kw, "`for`", open_what, kw.start, "a `for`");
    if (stride) |step| {
        try habits.strideFix(p, kw, step, head_end, body);
        return habits.ignored(p, kw, body);
    }
    return .{ .start = kw.start, .header = header, .body = body, .has_break = has_break };
}

/// Whether Go's loop header comes next, after the `for`: `i, x := range xs`, `x := range
/// xs`, or `range xs` with no names.
fn goRangeAhead(p: *Parser) bool {
    var i = p.pos;
    const bare = p.isWord(p.tokens[i], "range") and switch (p.tokens[i + 1].tag) {
        .ident, .int => true,
        else => false,
    };
    if (bare) return true;
    if (!nameAt(p, i)) return false;
    if (p.tokens[i + 1].tag == .comma and nameAt(p, i + 2)) i += 2;
    if (p.tokens[i + 1].tag != .colon or p.tokens[i + 2].tag != .equal) return false;
    return p.tokens[i + 1].end == p.tokens[i + 2].start and p.isWord(p.tokens[i + 3], "range");
}

/// Go's `for i, x := range xs`, `for x := range xs` or `for range xs`, from after the
/// `for`: read as `for i, x in xs`, `for x in xs` or `for _ in xs`, which the checker
/// reports with what Go's names mean for the type of `xs` (`ast.For.Each.go_range`).
fn parseGoRange(p: *Parser) Error!ast.For.Header {
    var position: ?ast.Name = null;
    var item: ?ast.Name = null;
    if (p.peekNext().tag == .comma or p.peekNext().tag == .colon) {
        item = try p.parseDeclName("item", "`for`");
        if (p.peek().tag == .comma) {
            _ = p.advance();
            position = item;
            item = try p.parseDeclName("item", "`,`");
        }
        _ = p.advance();
        _ = p.advance();
    }
    const word = p.advance();
    const items = try p.parseDefault();
    return .{ .each = .{ .item = item orelse .{ .text = "_", .start = word.start }, .position = position, .items = items, .go_range = word.start } };
}

/// `for let x = value { … }`, from the `let`, `kw` the `for`: read as the endless loop it
/// means, whose body starts `let x = value` and `if x == null { break }` (see
/// `ast.For.pull`). A `var`, a `mut` or a type after the name is reported (`pull-form`)
/// and read as the `let` alone.
fn parsePull(p: *Parser, kw: Token) Error!ast.For {
    const let = p.advance();
    const muts = p.takeMuts();
    const name = try p.parseDeclName("local", "`for let`");
    const name_end: u32 = name.start + @as(u32, @intCast(name.text.len));
    const typed = p.peek().tag == .colon;
    if (typed) {
        _ = p.advance();
        _ = try p.typeNode("a type after `:`");
    }
    _ = try p.expect(.equal, "`=` and the value after the name, as in `for let x = xs->pop() {`");
    // `for let e = mut tree->next(mut at)`: a writable `let` each pass, a walk over places.
    const mut_tok = p.peek();
    const with_mut = mut_tok.tag == .keyword and std.mem.eql(u8, p.text(mut_tok), "mut");
    if (with_mut) _ = p.advance();
    const parsed = try p.parseValue();
    const value = if (with_mut) try p.newExpr(mut_tok.start, parsed.end, .{ .borrow_mut = parsed }) else parsed;
    const head = try p.diags.print("for let {s} = {s}", .{ name.text, if (std.mem.indexOfScalar(u8, p.source(value), '\n') != null) "…" else p.source(value) });
    const span: [2]u32 = .{ kw.start, value.end };
    if (let.tag == .kw_var) {
        try p.reportPiece(let.start, "pull-form", "a loop that works a value out before every pass, and ends where it is null, binds it with `let`, which is a new binding each pass", try p.diags.print("write `{s}`", .{head}), span, head);
    } else if (muts) |m| {
        try p.reportPiece(m, "pull-form", try p.diags.print("`{s}` is the value of `for let`, a `let` new each pass, which can't change: `mut` is Rust's", .{name.text}), try p.diags.print("write `{s}`; to change a copy, declare a `var` from `{s}` in the body", .{ head, name.text }), span, head);
    } else if (std.mem.eql(u8, name.text, "_")) {
        // Pulled for its test alone: the loop is the one with a condition, read as it.
        const value_text = if (value.kind == .binary) try p.diags.print("({s})", .{p.source(value)}) else p.source(value);
        const cond = try p.diags.print("for {s} != null", .{value_text});
        try p.reportPiece(name.start, "pull-form", "`_` binds nothing, and a loop that only tests its value for null is a `for` with that condition", try p.diags.print("write `{s}`", .{cond}), span, cond);
        const none = try p.newExpr(value.end, value.end, .null);
        var has_break = false;
        const outer = p.loop_has_break;
        p.loop_has_break = &has_break;
        defer p.loop_has_break = outer;
        const body = try p.parseBody(kw, "`for`", "`{` after the value", kw.start, "a `for`");
        const test_ = try p.newExpr(value.start, value.end, .{ .binary = .{ .op = .ne, .op_start = value.end, .lhs = value, .rhs = none } });
        return .{ .start = kw.start, .header = .{ .cond = test_ }, .body = body, .has_break = has_break };
    } else if (typed) {
        try p.reportPiece(name_end, "pull-form", try p.diags.print("the value of `for let` has no type after its name: `{s}` has the value's type, less its null", .{name.text}), try p.diags.print("write `{s}`", .{head}), span, head);
    }
    return pullLoop(p, kw, let.start, name, value);
}

/// The loop `for let name = value { … }`, from its `{`: `kw` the `for` (or the word in
/// its place), `let_start` the offset of the `let`. The body is the parser's `let` and
/// null test, then the body as written (see `ast.For.pull`).
fn pullLoop(p: *Parser, kw: Token, let_start: u32, name: ast.Name, value: *Expr) Error!ast.For {
    var has_break = false;
    const outer = p.loop_has_break;
    p.loop_has_break = &has_break;
    defer p.loop_has_break = outer;
    const written = try p.parseBody(kw, "`for`", "`{` after the value", kw.start, "a `for`");
    // `if x == null { break }`, at the name, which it tests.
    const name_end: u32 = name.start + @as(u32, @intCast(name.text.len));
    const tested = try p.newExpr(name.start, name_end, .{ .name = name.text });
    const none = try p.newExpr(name_end, name_end, .null);
    const cond = try p.newExpr(name.start, name_end, .{ .binary = .{ .op = .eq, .op_start = name_end, .lhs = tested, .rhs = none } });
    const leave = try p.arena.alloc(ast.Stmt, 1);
    leave[0] = .{ .@"break" = name.start };
    const branches = try p.arena.alloc(ast.If.Branch, 1);
    branches[0] = .{ .cond = cond, .block = .{ .stmts = leave, .start = name.start, .end = name_end } };
    const test_ = try p.newExpr(name.start, name_end, .{ .@"if" = .{ .branches = branches, .else_block = null } });
    const stmts = try p.arena.alloc(ast.Stmt, written.stmts.len + 2);
    stmts[0] = .{ .local = .{ .start = let_start, .mutable = false, .name = name, .type_name = null, .value = value, .pull = true } };
    stmts[1] = .{ .expr = test_ };
    @memcpy(stmts[2..], written.stmts);
    return .{ .start = kw.start, .header = .endless, .body = .{ .stmts = stmts, .start = written.start, .end = written.end }, .has_break = has_break };
}

/// Whether the `let` or `var` next, and any `mut` after it, comes before `name in` or
/// `name, name in`, the header of a loop over a range or a collection.
fn declaredItem(p: *Parser) bool {
    var i = p.pos + 1;
    while (p.tokens[i].tag == .keyword and std.mem.eql(u8, p.text(p.tokens[i]), "mut")) i += 1;
    return (nameAt(p, i) and p.tokens[i + 1].tag == .kw_in) or twoNamesAhead(p, i);
}

/// Whether token `i` can be a loop's name: a name, or a reserved word, which
/// `parseDeclName` reports.
fn nameAt(p: *Parser, i: usize) bool {
    const tag = p.tokens[i].tag;
    return tag == .ident or (lexer.isReserved(tag) and tag != .kw_in);
}

/// Whether tokens `i` on are `name, name in` or `name, mut name in`, the header of a
/// loop that names a position and its item.
fn twoNamesAhead(p: *Parser, i: usize) bool {
    if (i + 3 >= p.tokens.len) return false;
    if (!nameAt(p, i) or p.tokens[i + 1].tag != .comma) return false;
    var j = i + 2;
    if (p.tokens[j].tag == .keyword and std.mem.eql(u8, p.text(p.tokens[j]), "mut")) j += 1;
    return j + 1 < p.tokens.len and nameAt(p, j) and p.tokens[j + 1].tag == .kw_in;
}

/// An `in` loop, after a `mut` at `lead_mut` if any. `for x in mut xs` changes each item
/// in place, `for i, x in mut xs` with its index: `mut` stands before the list, the
/// place borrowed (design/control-flow.md, Loops over items). Rust's `for mut x in xs`,
/// and `for i, mut x in xs` or `for mut i, x in xs`, are reported (`loop-mut`), whose fix
/// moves the `mut` there, and read as it, so the body is still checked. A `mut` on a
/// range is reported here too (`loop-mut`), and dropped.
fn parseRangeMut(p: *Parser, lead_mut: ?u32, stride: *?habits.Stride) Error!ast.For.Header {
    const first = try p.parseDeclName("counter", "`for`");
    var second: ?ast.Name = null;
    var item_mut: ?u32 = null;
    if (p.peek().tag == .comma) {
        _ = p.advance();
        const m = p.peek();
        if (m.tag == .keyword and std.mem.eql(u8, p.text(m), "mut")) {
            item_mut = m.start;
            _ = p.advance();
        }
        second = try p.parseDeclName("item", "`,`");
    }
    _ = p.advance();
    // The `mut` after `in`, and the offset of what follows it.
    var in_mut: ?[2]u32 = null;
    if (p.isKeyword(p.peek(), "mut")) in_mut = .{ p.advance().start, p.peek().start };
    // The `mut` written before a name, Rust's place for it.
    const name_mut = lead_mut orelse item_mut;
    if (parenthesisedRange(p)) {
        const saved = p.paren_depth;
        defer p.paren_depth = saved;
        const open = p.advance();
        p.paren_depth += 1;
        const lo = try p.parseDefault();
        return rangeHead(p, lo, first, second, in_mut, name_mut, open, stride);
    }
    const start = try p.parseDefault();
    const op = p.peek();
    switch (op.tag) {
        .dot_dot_less, .dot_dot_equal, .dot_dot => {},
        else => {
            if (name_mut) |m| {
                // `for mut x, i in xs`: the index second too, which `loop-order` leaves
                // to this fix (`checker/loops.zig`, `loopNames`).
                const names = if (second) |s| (if (lead_mut != null and indexSecond(first.text, s.text))
                    try p.diags.print("{s}, {s}", .{ s.text, first.text })
                else
                    try p.diags.print("{s}, {s}", .{ first.text, s.text })) else first.text;
                const code = try p.diags.print("{s} in mut {s}", .{ names, p.source(start) });
                try p.reportPiece(m, "loop-mut", "`mut` stands before the list whose items a loop changes in place, as before any place borrowed with `mut`; Rust's `mut` before a loop's name makes a copy of each item that can change", try p.diags.print("write `for {s}`", .{code}), .{ lead_mut orelse first.start, start.end }, code);
            }
            const m = if (in_mut) |im| im[0] else name_mut;
            return .{ .each = if (second) |s|
                .{ .item = s, .position = first, .mut = m, .items = start }
            else
                .{ .item = first, .mut = m, .items = start } };
        },
    }
    return rangeHead(p, start, first, second, in_mut, lead_mut, null, stride);
}

/// Reports `start..end`, the `..` at `op`, with both spellings of a range.
pub fn bareRange(p: *Parser, op: Token, start: *const Expr, end: *const Expr) !void {
    const a = try p.boundText(start);
    const b = try p.boundText(end);
    try p.report(op.start, "bare-range", try p.diags.print("`{s}` is not a range: the end is excluded in `a..<b` and included in `a..=b`", .{p.text(op)}), try p.diags.print("write `{s}..<{s}` to stop before `{s}`, or `{s}..={s}` to include it", .{ a, b, b, a, b }));
}
