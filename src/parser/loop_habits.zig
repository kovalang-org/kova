//! Repairs for semicolon headers and Rust's range `.step_by()`. Neither is an AST form.

const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const lexer = @import("../lexer.zig");
const Token = lexer.Token;
const parser = @import("../parser.zig");
const Parser = parser.Parser;
const Error = parser.Error;
const assignOp = @import("statements.zig").assignOp;

/// Scan only the header, not a loop's body or an array-repeat expression in a bound.
pub fn semicolonAhead(p: *Parser) bool {
    const wrapped = p.peek().tag == .l_paren;
    var depth: usize = 0;
    for (p.tokens[p.pos..], 0..) |t, i| switch (t.tag) {
        .semicolon => if (depth == @as(usize, @intFromBool(wrapped))) return true,
        .l_paren, .l_bracket => depth += 1,
        .r_paren, .r_bracket => {
            if (depth == 0) return false;
            depth -= 1;
            if (wrapped and depth == 0 and i > 0 and p.tokens[p.pos + i + 1].tag != .semicolon) return false;
        },
        .l_brace => return false,
        .newline => if (depth == 0) return false,
        .eof, .r_brace => return false,
        else => {},
    };
    return false;
}

const removed = "there is no three-part `for` and no `;` in a loop header";
const advice = "use a range to count up by one, `.reversed()` to count down, or a `var` before `for cond` and step at the end of each pass";

pub fn removedLoop(p: *Parser, kw: Token) Error!ast.For {
    return readRemoved(p, kw) catch |err| switch (err) {
        error.Syntax => {
            try p.report(kw.start, "loop-header", removed, advice);
            return error.Syntax;
        },
        else => |e| return e,
    };
}

fn readRemoved(p: *Parser, kw: Token) Error!ast.For {
    const saved = p.paren_depth;
    defer p.paren_depth = saved;
    const wrapped = p.peek().tag == .l_paren;
    if (wrapped) {
        _ = p.advance();
        p.paren_depth += 1;
    }
    var type_text: ?[]const u8 = null;
    var declared = true;
    const name, const initial = if (p.peek().tag == .kw_var or p.peek().tag == .kw_let) blk: {
        const local = try p.parseLocal();
        type_text = if (local.type_name) |t| t.text else null;
        break :blk .{ local.name.text, local.value orelse return error.Syntax };
    } else blk: {
        const first = try p.expect(.ident, "a counter's name or type");
        const c_type = if (p.peek().tag == .ident) foreignType(p.text(first)) else null;
        const n = if (c_type != null) p.advance() else first;
        type_text = c_type;
        // Go's `i := 0`, or an assignment to an already declared counter.
        const annotation = p.peek().tag == .colon;
        if (annotation) _ = p.advance();
        declared = annotation or c_type != null;
        _ = try p.expect(.equal, "`=` before the initial value");
        break :blk .{ p.text(n), try p.parseValue() };
    };
    _ = try p.expect(.semicolon, "`;` from the removed for header");
    const condition = try p.parseValue();
    _ = try p.expect(.semicolon, "`;` from the removed for header");
    const step = try readStep(p, name);
    if (wrapped) {
        _ = try p.expect(.r_paren, "`)` after the step");
        p.paren_depth -= 1;
    }
    const head_end = p.lastEnd();
    const body = try bodyOf(p, kw);
    if (step) |s| {
        if (declared and std.mem.indexOf(u8, p.src.text[kw.start..head_end], "//") == null) if (try rangeFix(p, name, initial, type_text, condition, s.unit, body)) |head| {
            try p.reportEdit(kw.start, "loop-header", removed, .{ kw.start, head_end }, head, "");
            return ignored(p, kw, body);
        };
        const tail = reachesTail(body);
        const counter = if (declared) try counterName(p, name, body.end) else name;
        const rename: ?Rename = if (std.mem.eql(u8, counter, name)) null else .{ .from = name, .to = counter };
        const init = if (declared) try declaration(p, counter, type_text, initial, tail or bodyWrites(p, body, name)) else try p.diags.print("{s} = {s}", .{ name, p.source(initial) });
        const cond = try renameWords(p, try operand(p, condition), rename);
        if (declared and type_text == null) try guessedCounter(p, kw.start, kw.start, initial, compared(condition, name), init);
        try conditionFix(p, kw.start, kw.start, head_end, body, init, cond, if (tail) try renameWords(p, s.text, rename) else null, rename, "loop-header", removed, try renameNote(p, rename));
    } else try p.report(kw.start, "loop-header", removed, advice);
    return ignored(p, kw, body);
}

fn foreignType(word: []const u8) ?[]const u8 {
    for ([_][2][]const u8{ .{ "int", "i32" }, .{ "size_t", "usize" }, .{ "uint32_t", "u32" }, .{ "int32_t", "i32" }, .{ "uint64_t", "u64" }, .{ "int64_t", "i64" } }) |pair| {
        if (std.mem.eql(u8, word, pair[0])) return pair[1];
    }
    return null;
}

const Step = struct { text: []const u8, unit: enum { up, down, other } = .other };

fn readStep(p: *Parser, name: []const u8) Error!?Step {
    const a = p.peek();
    const b = p.peekNext();
    const prefix = a.tag == .plus_plus or a.tag == .minus_minus;
    const symbol = if (prefix) a else b;
    const target = if (prefix) b else a;
    if (target.tag == .ident and (symbol.tag == .plus_plus or symbol.tag == .minus_minus)) {
        _ = p.advance();
        _ = p.advance();
        const up = symbol.tag == .plus_plus;
        return .{ .text = try p.diags.print("{s} {s}= 1", .{ p.text(target), if (up) "+" else "-" }), .unit = if (!p.isWord(target, name)) .other else if (up) .up else .down };
    }
    const left = try p.parseDefault();
    const op = p.peek();
    const assignment = assignOp(op) orelse return null;
    _ = p.advance();
    const right = try p.parseValue();
    const text = try p.diags.print("{s} {s} {s}", .{ p.source(left), p.text(op), p.source(right) });
    if (!isName(left, name)) return .{ .text = text };
    const r = right.stripParens();
    const unit = if (assignment.op) |arithmetic| blk: {
        if (int(r) != 1) break :blk Step{ .text = text };
        break :blk Step{ .text = text, .unit = if (arithmetic == .add) .up else if (arithmetic == .sub) .down else .other };
    } else if (r.kind == .binary and isName(r.kind.binary.lhs, name) and int(r.kind.binary.rhs) == 1)
        Step{ .text = text, .unit = if (r.kind.binary.op == .add) .up else if (r.kind.binary.op == .sub) .down else .other }
    else
        Step{ .text = text };
    return unit;
}

fn isName(e: *const ast.Expr, name: []const u8) bool {
    const x = e.stripParens();
    return x.kind == .name and std.mem.eql(u8, x.kind.name, name);
}

fn int(e: *const ast.Expr) ?i128 {
    const x = e.stripParens();
    if (x.kind != .int) return null;
    return if (x.kind.int.negative) -@as(i128, x.kind.int.magnitude) else x.kind.int.magnitude;
}

fn operand(p: *Parser, expr: *const ast.Expr) ![]const u8 {
    const e = expr.stripParens();
    return if (e.kind == .binary and e.kind.binary.op == .default) p.diags.print("({s})", .{p.source(e)}) else p.source(e);
}

/// What the counter `name` is compared with in `condition`, as `n` in `i < n` or `n > i`.
fn compared(condition: *const ast.Expr, name: []const u8) ?*ast.Expr {
    const x = condition.stripParens();
    if (x.kind != .binary or !x.kind.binary.op.isComparison()) return null;
    const b = x.kind.binary;
    return if (isName(b.lhs, name)) b.rhs else if (isName(b.rhs, name)) b.lhs else null;
}

/// Records `init`, a declaration by `declaration` of a counter with no type written, of the
/// fix reported at `at` for the loop at `loop`: where it starts at a literal, whose type it
/// guesses, the checker writes the type of `bound` (see `ast.Counter`).
fn guessedCounter(p: *Parser, at: u32, loop: u32, initial: *ast.Expr, bound: ?*ast.Expr, init: []const u8) !void {
    if (initial.stripParens().kind != .int) return;
    try p.found.counters.append(p.arena, .{ .at = at, .loop = loop, .bound = bound orelse return, .start = initial, .init = init });
}

fn declaration(p: *Parser, name: []const u8, written: ?[]const u8, initial: *const ast.Expr, changes: bool) ![]const u8 {
    const value = initial.stripParens();
    const ty = written orelse switch (value.kind) {
        .int => if (value.kind.int.negative) "isize" else "usize",
        .float => "f64",
        else => "",
    };
    const keyword = if (changes) "var" else "let";
    return if (ty.len == 0)
        p.diags.print("{s} {s} = {s}", .{ keyword, name, p.source(value) })
    else
        p.diags.print("{s} {s}: {s} = {s}", .{ keyword, name, ty, p.source(value) });
}

fn bodyOf(p: *Parser, kw: Token) Error!ast.Block {
    var has_break = false;
    const outer = p.loop_has_break;
    defer p.loop_has_break = outer;
    p.loop_has_break = &has_break;
    return p.parseBody(kw, "`for`", "`{` after the step", kw.start, "a `for`");
}

pub fn ignored(p: *Parser, kw: Token, body: ast.Block) Error!ast.For {
    return .{ .start = kw.start, .header = .{ .cond = try p.newExpr(kw.start, kw.end, .bad) }, .body = .{ .stmts = &.{}, .start = body.start, .end = body.end }, .has_break = false };
}

fn rangeFix(p: *Parser, name: []const u8, initial: *const ast.Expr, ty: ?[]const u8, condition: *const ast.Expr, unit: @FieldType(Step, "unit"), body: ast.Block) !?[]const u8 {
    if (unit == .other) return null;
    const test_ = condition.stripParens();
    if (test_.kind != .binary) return null;
    const cmp = test_.kind.binary;
    if (!isName(cmp.lhs, name)) return null;
    const limit = cmp.rhs.stripParens();
    // A range reads its limits once. Only simple limits are automatic, and not if the
    // body can change the counter or the limit or pass either by writable borrow.
    if (!stableLimit(p, body, limit, name) or bodyWrites(p, body, name)) return null;
    const start = initial.stripParens();
    if (start.kind == .float) return null;
    if (ty) |t| if (std.mem.eql(u8, t, "f32") or std.mem.eql(u8, t, "f64")) return null;
    var a = try p.boundText(initial);
    if (ty) |t| if (int(start) != null and int(limit) != null and !std.mem.eql(u8, t, "usize")) {
        a = try p.diags.print("{s}({s})", .{ t, p.source(start) });
    };
    if (unit == .up and (cmp.op == .lt or cmp.op == .le)) {
        // A condition loop may be empty even when both bounds are written as literals.
        if (int(start)) |lo| if (int(limit)) |hi| {
            if (lo > hi or (lo == hi and cmp.op == .lt)) return null;
        };
        return try p.diags.print("for {s} in {s}{s}{s}", .{ name, a, if (cmp.op == .lt) "..<" else "..=", try p.boundText(limit) });
    }
    if (unit == .down and (cmp.op == .gt or cmp.op == .ge)) {
        if (cmp.op == .ge and start.kind == .binary and start.kind.binary.op == .sub and int(start.kind.binary.rhs) == 1) {
            return try p.diags.print("for {s} in ({s}..<{s}).reversed()", .{ name, try p.boundText(limit), try p.boundText(start.kind.binary.lhs) });
        }
        // `i > lo` starts at the written high bound and finishes just above `lo`.
        // Computing `lo + 1` is only a sure edit for a small literal (in every type).
        const lo = if (cmp.op == .ge) try p.boundText(limit) else blk: {
            const n = int(limit) orelse return null;
            if (n < 0 or n >= 127) return null;
            break :blk try p.diags.print("{d}", .{n + 1});
        };
        if (int(start)) |hi| if (int(limit)) |lower| {
            if (hi < lower or (hi == lower and cmp.op == .gt)) return null;
        };
        return try p.diags.print("for {s} in ({s}..={s}).reversed()", .{ name, lo, a });
    }
    return null;
}

fn stableLimit(p: *Parser, body: ast.Block, bound: *const ast.Expr, counter: []const u8) bool {
    const e = bound.stripParens();
    return switch (e.kind) {
        .int => true,
        .name => !std.mem.eql(u8, e.kind.name, counter) and !bodyWrites(p, body, e.kind.name),
        .binary => |b| switch (b.op) {
            .add, .sub, .mul, .div, .rem => stableLimit(p, body, b.lhs, counter) and stableLimit(p, body, b.rhs, counter),
            else => false,
        },
        else => false,
    };
}

fn bodyWrites(p: *Parser, body: ast.Block, name: []const u8) bool {
    for (p.tokens, 0..) |t, i| {
        if (t.start <= body.start) continue;
        if (t.start >= body.end) break;
        if (!p.isWord(t, name)) continue;
        var left = i;
        var right = i;
        while (p.tokens[left - 1].tag == .l_paren and p.tokens[right + 1].tag == .r_paren) {
            left -= 1;
            right += 1;
        }
        const before = p.tokens[left - 1];
        const after = p.tokens[right + 1];
        if (p.isKeyword(before, "mut") or p.isKeyword(before, "own") or assignOp(after) != null or after.tag == .arrow or after.tag == .plus_plus or after.tag == .minus_minus) return true;
    }
    return false;
}

fn reachesTail(body: ast.Block) bool {
    if (body.stmts.len == 0) return true;
    return switch (body.stmts[body.stmts.len - 1]) {
        .@"break", .ret, .panic => false,
        else => true,
    };
}

/// A counter's name as written, and the one its declaration before the loop takes.
const Rename = struct { from: []const u8, to: []const u8 };

/// The name for the counter `written` of a loop whose body ends at `body_end`, declared
/// before the loop. A range's or a header's counter is in scope in its loop alone, and a
/// `var` before the loop to the end of the block that holds it, so that rest of the block
/// is where the name can collide: with a later local, or the next loop's counter. There
/// the counter takes a name the file never mentions, as `_`, which can't be read, does.
fn counterName(p: *Parser, written: []const u8, body_end: u32) ![]const u8 {
    const discard = std.mem.eql(u8, written, "_");
    if (!discard and !mentionedAfter(p, written, body_end)) return written;
    if (discard) for ([_][]const u8{ "i", "j", "k" }) |name| if (try claim(p, name)) return name;
    var n: usize = 2;
    while (true) : (n += 1) {
        const name = try p.diags.print("{s}{d}", .{ if (discard) "i" else written, n });
        if (try claim(p, name)) return name;
    }
}

/// Whether the rest of the block that holds the loop ending at `body_end` mentions `word`
/// other than as a field.
fn mentionedAfter(p: *Parser, word: []const u8, body_end: u32) bool {
    var depth: usize = 0;
    for (p.tokens, 0..) |t, i| {
        if (t.start <= body_end) continue;
        switch (t.tag) {
            .l_brace => depth += 1,
            .r_brace => if (depth == 0) return false else {
                depth -= 1;
            },
            .eof => return false,
            else => if (mentions(p, i, word) and !isField(p, i)) return true,
        }
    }
    return false;
}

/// `name`, for a counter, where no token of the file mentions it and no other loop's
/// counter in the function took it.
fn claim(p: *Parser, name: []const u8) !bool {
    const taken = &p.counter_names;
    if (!std.meta.eql(taken.in, p.fn_start)) taken.* = .{ .in = p.fn_start };
    for (taken.names.items) |other| if (std.mem.eql(u8, other, name)) return false;
    for (0..p.tokens.len) |i| if (mentions(p, i, name)) return false;
    try taken.names.append(p.arena, name);
    return true;
}

/// Whether token `i` is the name `word`, or a string whose interpolation may read it.
fn mentions(p: *Parser, i: usize, word: []const u8) bool {
    const t = p.tokens[i];
    return switch (t.tag) {
        .ident => std.mem.eql(u8, p.text(t), word),
        .string => !lexer.isRaw(p.text(t)) and std.mem.indexOf(u8, p.text(t), "${") != null and wordAt(p.text(t), word, 0) != null,
        else => false,
    };
}

/// Whether the name at token `i` is a field's or a method's, as in `x.i` or `S{ i: v }`, not
/// a local's or a parameter's with its type, as `let i: T` or `fn(i: T)`.
fn isField(p: *Parser, i: usize) bool {
    if (i == 0) return false;
    const before = p.tokens[i - 1].tag;
    return before == .dot or (i + 1 < p.tokens.len and p.tokens[i + 1].tag == .colon and before != .kw_let and before != .kw_var and before != .l_paren);
}

/// The first offset at or past `from` where `word` stands in `text` as a word of its own.
fn wordAt(text: []const u8, word: []const u8, from: usize) ?usize {
    var at = from;
    while (std.mem.indexOfPos(u8, text, at, word)) |i| : (at = i + 1) {
        const end = i + word.len;
        if ((i == 0 or !isWordByte(text[i - 1])) and (end == text.len or !isWordByte(text[end]))) return i;
    }
    return null;
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// `text`, a header's condition or step, with the counter renamed, but not a field.
fn renameWords(p: *Parser, text: []const u8, rename: ?Rename) ![]const u8 {
    const r = rename orelse return text;
    var out: std.ArrayList(u8) = .empty;
    var last: usize = 0;
    var at: usize = 0;
    while (wordAt(text, r.from, at)) |i| : (at = i + r.from.len) {
        const end = i + r.from.len;
        if ((i > 0 and text[i - 1] == '.') or (end < text.len and text[end] == ':' and (end + 1 == text.len or text[end + 1] != ':'))) continue;
        try out.appendSlice(p.arena, text[last..i]);
        try out.appendSlice(p.arena, r.to);
        last = end;
    }
    try out.appendSlice(p.arena, text[last..]);
    return out.items;
}

/// A piece for each use of the counter from `start` to `end`, in a loop's body, that renames
/// it, so the edit leaves the rest of the body, and another fix there, alone; null where a
/// string's interpolation mentions it, which no sure edit renames.
fn renamedUses(p: *Parser, start: usize, end: usize, r: Rename) !?[]const diag.Piece {
    var out: std.ArrayList(diag.Piece) = .empty;
    for (p.tokens, 0..) |t, i| {
        if (t.start < start) continue;
        if (t.start >= end) break;
        if (!mentions(p, i, r.from) or isField(p, i)) continue;
        if (t.tag != .ident) return null;
        try out.append(p.arena, .{ .start = t.start, .end = t.end, .text = r.to });
    }
    return out.items;
}

/// The source from `start` to `end` with `pieces`, which lie in it in order, put in.
fn withPieces(p: *Parser, start: usize, end: usize, pieces: []const diag.Piece) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var last = start;
    for (pieces) |x| {
        try out.appendSlice(p.arena, p.src.text[last..x.start]);
        try out.appendSlice(p.arena, x.text);
        last = x.end;
    }
    try out.appendSlice(p.arena, p.src.text[last..end]);
    return out.items;
}

fn renameNote(p: *Parser, rename: ?Rename) ![]const u8 {
    const r = rename orelse return "";
    return p.diags.print("; the counter is `{s}` in the body too: declared before the loop, it is in scope after it, where `{s}` is used", .{ r.to, r.from });
}

/// Step at the tail of a condition loop. If a `continue` occurs, the writer needs to
/// place a step on that path as well. Keep advice rather than moving arbitrary control flow.
/// `rename` renames the counter in the body as well.
fn conditionFix(p: *Parser, offset: u32, from: u32, head_end: u32, body: ast.Block, init: []const u8, cond: []const u8, tail_step: ?[]const u8, rename: ?Rename, code: []const u8, message: []const u8, note: []const u8) !void {
    const fix = if (tail_step) |step|
        try p.diags.print("write `{s}`, then `for {s} {{`; put `{s}` at the end of each pass and before any `continue`{s}", .{ init, cond, step, note })
    else
        try p.diags.print("write `{s}`, then `for {s} {{`; the final exit needs no step, but any `continue` does{s}", .{ init, cond, note });
    const src = p.src.text;
    const indent_start = if (std.mem.lastIndexOfScalar(u8, src[0..from], '\n')) |i| i + 1 else 0;
    const indent = src[indent_start..from];
    if (std.mem.trim(u8, indent, " \t").len != 0 or std.mem.indexOf(u8, src[from..head_end], "//") != null or body.start >= body.end or src[body.start] != '{' or src[body.end] != '}') return p.report(offset, code, message, fix);
    for (p.tokens) |t| {
        if (t.start <= body.start) continue;
        if (t.start >= body.end) break;
        if (t.tag == .kw_continue) return p.report(offset, code, message, fix);
    }
    const tail_line = if (std.mem.lastIndexOfScalar(u8, src[0..body.end], '\n')) |i| i + 1 else 0;
    const standalone_close = tail_line > body.start and std.mem.trim(u8, src[tail_line..body.end], " \t").len == 0;
    const head = try p.diags.print("{s}\n{s}for {s}", .{ init, indent, cond });
    if (std.mem.indexOf(u8, head, "…") != null) return p.report(offset, code, message, fix);
    var pieces: std.ArrayList(diag.Piece) = .empty;
    const uses = if (rename) |r| try renamedUses(p, body.start + 1, body.end, r) orelse return p.report(offset, code, message, fix) else &.{};
    if (tail_step == null or standalone_close) {
        try pieces.append(p.arena, .{ .start = from, .end = head_end, .text = head });
        try pieces.appendSlice(p.arena, uses);
        if (tail_step) |step| try pieces.append(p.arena, .{ .start = @intCast(tail_line), .end = @intCast(tail_line), .text = try p.diags.print("{s}    {s}\n", .{ indent, step }) });
    } else {
        const step = tail_step.?;
        const kept = try withPieces(p, body.start + 1, body.end, uses);
        const inside = std.mem.trim(u8, kept, " \t");
        if (std.mem.indexOfScalar(u8, inside, '\n') != null or std.mem.indexOf(u8, inside, "//") != null) return p.report(offset, code, message, fix);
        try pieces.appendSlice(p.arena, &.{
            .{ .start = from, .end = body.start + 1, .text = try p.diags.print("{s} {{\n", .{head}) },
            .{ .start = body.start + 1, .end = body.end, .text = if (inside.len == 0)
                try p.diags.print("{s}    {s}\n{s}", .{ indent, step, indent })
            else
                try p.diags.print("{s}    {s}\n{s}    {s}\n{s}", .{ indent, inside, indent, step, indent }) },
        });
    }
    try p.diags.addEdit(p.src, offset, code, message, fix, pieces.items);
}

/// A range's `.step_by(step)`, at `at`; `chain` spans from its `.` to the end of the last
/// call, a `.reversed()` after it included (`range.reversed`).
pub const Stride = struct { at: u32, range: ast.For.Range, step: *const ast.Expr, chain: [2]u32 };

pub fn strideFix(p: *Parser, kw: Token, stride: Stride, head_end: u32, body: ast.Block) Error!void {
    const r = stride.range;
    // A counter no pass reads, `_`, takes its passes in either order.
    if (r.reversed and !std.mem.eql(u8, r.counter.text, "_")) return reversedStride(p, kw, stride, body);
    const tail = reachesTail(body);
    const written = r.counter.text;
    const name = try counterName(p, written, body.end);
    // `_` is never read, so nothing in the body is renamed.
    const rename: ?Rename = if (std.mem.eql(u8, written, "_") or std.mem.eql(u8, name, written)) null else .{ .from = written, .to = name };
    const init = try declaration(p, name, null, r.start, tail or bodyWrites(p, body, written));
    const cond = try p.diags.print("{s} {s} {s}", .{ name, if (r.inclusive) "<=" else "<", try operand(p, r.end) });
    try guessedCounter(p, stride.at, kw.start, r.start, r.end, init);
    const step = if (tail) try p.diags.print("{s} += {s}", .{ name, p.source(stride.step) }) else null;
    try conditionFix(p, stride.at, kw.start, head_end, body, init, cond, step, rename, "range-value", stride_message, try p.diags.print("{s}{s}", .{ try renameNote(p, rename), stride_note }));
}

const stride_message = "a range is not a value and has no `.step_by()`";
const stride_note = "; for fixed-width parts of a run, use `.chunks(n)`";

/// Rust's `(a..<b).step_by(k).rev()`: `(a..<b).reversed()`, whose passes off the step
/// continue. No new name, and the counter keeps the range's type; an edit where `a` and `k`
/// are literals and the body starts on a line of its own.
fn reversedStride(p: *Parser, kw: Token, stride: Stride, body: ast.Block) Error!void {
    const r = stride.range;
    const name = r.counter.text;
    const start = int(r.start);
    const off = if (start == 0) name else try p.diags.print("({s} - {s})", .{ name, try term(p, r.start) });
    const skip = try p.diags.print("if {s} % {s} != 0", .{ off, try term(p, stride.step) });
    const fix = try p.diags.print("write `.reversed()` in place of `{s}`, and start the body with an `{s}` that does `continue`{s}", .{ p.src.text[stride.chain[0]..stride.chain[1]], skip, stride_note });
    const src = p.src.text;
    const indent_start = if (std.mem.lastIndexOfScalar(u8, src[0..kw.start], '\n')) |i| i + 1 else 0;
    const indent = src[indent_start..kw.start];
    const k = int(stride.step) orelse 0;
    if (start == null or start.? < 0 or k < 1 or std.mem.trim(u8, indent, " \t").len != 0 or src[body.start] != '{' or src[body.start + 1] != '\n') return p.report(stride.at, "range-value", stride_message, fix);
    const pieces = [_]diag.Piece{
        .{ .start = stride.chain[0], .end = stride.chain[1], .text = ".reversed()" },
        .{ .start = body.start + 1, .end = body.start + 1, .text = try p.diags.print("\n{s}    {s} {{\n{s}        continue\n{s}    }}", .{ indent, skip, indent, indent }) },
    };
    try p.diags.addEdit(p.src, stride.at, "range-value", stride_message, fix, try p.arena.dupe(diag.Piece, &pieces));
}

/// `e` as an operand of `-` or `%`: in parentheses where it is more than a name or a literal.
fn term(p: *Parser, e: *const ast.Expr) ![]const u8 {
    const x = e.stripParens();
    return if (x.kind == .name or (x.kind == .int and !x.kind.int.negative)) p.source(x) else p.diags.print("({s})", .{p.source(x)});
}
