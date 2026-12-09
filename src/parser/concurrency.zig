//! Parse task groups, spawn, lock and hold.

const std = @import("std");
const ast = @import("../ast.zig");
const lexer = @import("../lexer.zig");
const diag = @import("../diag.zig");
const Token = lexer.Token;
const Tag = lexer.Tag;
const Expr = ast.Expr;
const Error = @import("../parser.zig").Error;
const Parser = @import("../parser.zig").Parser;

/// The fix for a header the block doesn't take, with `cap` the capability written.
fn headerFix(p: *Parser, cap: []const u8) ![]const u8 {
    return p.diags.print("write `taskgroup ({s}) {{`", .{cap});
}

/// The error for a header that names no capability, as `taskgroup {` or `taskgroup () {`.
fn noCapability(p: *Parser, at: u32) !void {
    try p.report(at, "taskgroup-header", "a `taskgroup`'s header names the capability its tasks run on, in parentheses, and this one names none", "write `taskgroup (io) {` for tasks that may wait, as on I/O; or `taskgroup (cpu) {` for tasks that compute");
}

fn groupHeader(p: *Parser, cap: []const u8, limit: ?[]const u8) ![]const u8 {
    return if (limit) |n|
        p.diags.print("taskgroup ({s}, limit: {s})", .{ cap, n })
    else
        p.diags.print("taskgroup ({s})", .{cap});
}

/// The whole header's edit for a misplaced limit or a labeled capability.
fn groupHeaderEdit(p: *Parser, start: u32, at: u32, message: []const u8, cap: *const Expr, limit: ?*const Expr) !void {
    const header = try groupHeader(p, p.source(cap), if (limit) |n| p.source(n) else null);
    try p.reportEdit(at, "taskgroup-limit", message, .{ start, p.lastEnd() }, header, "");
}

/// Whether the word at the parser starts a block's header, as `waitgroup using io {`,
/// `waitgroup(io) {` or `waitgroup {`: a `{`, a word, or a bracket closed before a `{` or
/// a word (`limit 8`) after it, and a `{` on its line outside brackets; so not
/// `waitgroup(fn(x: u64) u64 { … })` or `waitgroup[0] = Point{x: 1}`. Elsewhere the word
/// is a name like any other.
pub fn startsGroupHeader(p: *Parser) bool {
    const n = p.peekNext();
    var i = p.pos + 1;
    switch (n.tag) {
        .l_brace => return true,
        .l_paren, .less, .l_bracket => {
            const close: Tag = switch (n.tag) {
                .l_paren => .r_paren,
                .less => .greater,
                else => .r_bracket,
            };
            var open: usize = 0;
            while (true) : (i += 1) {
                const t = p.tokens[i].tag;
                if (t == .newline or t == .eof) return false;
                if (t == n.tag) open += 1;
                if (t == close) {
                    open -= 1;
                    if (open == 0) break;
                }
            }
            i += 1;
            if (p.tokens[i].tag != .l_brace and p.tokens[i].tag != .ident) return false;
        },
        .ident, .kw_in => if (n.start == p.peek().end) return false,
        else => return false,
    }
    var depth: usize = 0;
    while (p.tokens[i].tag != .newline and p.tokens[i].tag != .eof) : (i += 1) switch (p.tokens[i].tag) {
        .l_paren, .l_bracket => depth += 1,
        .r_paren, .r_bracket => depth -|= 1,
        .l_brace => if (depth == 0) return true,
        else => {},
    };
    return false;
}

/// Whether `word` starts a limit written as a block (see `limitBlock`).
pub fn isLimitWord(word: []const u8) bool {
    for ([_][]const u8{ "timeout", "within", "until", "with_timeout", "deadline" }) |w| if (std.mem.eql(u8, word, w)) return true;
    return false;
}

/// Whether the word `word` comes before the end of the line, from the next token on.
pub fn lineHasWord(p: *Parser, word: []const u8) bool {
    var i = p.pos;
    while (p.tokens[i].tag != .newline and p.tokens[i].tag != .eof) : (i += 1) {
        if (p.isWord(p.tokens[i], word)) return true;
    }
    return false;
}

/// Whether the keyword `word` comes before the end of the line, from the next token on.
pub fn lineHasKeyword(p: *Parser, word: []const u8) bool {
    var i = p.pos;
    while (p.tokens[i].tag != .newline and p.tokens[i].tag != .eof) : (i += 1) {
        if (p.isKeyword(p.tokens[i], word)) return true;
    }
    return false;
}

/// Whether a `{` comes before the end of the line, from the next token on.
pub fn lineHasBrace(p: *Parser) bool {
    var i = p.pos;
    while (p.tokens[i].tag != .newline and p.tokens[i].tag != .eof) : (i += 1) {
        if (p.tokens[i].tag == .l_brace) return true;
    }
    return false;
}

/// Reports a limit written as a block, `timeout d {`, `within d using io {` or
/// `until stop {`, from its word, and skips it: a limit is the `io` narrowed in the call
/// it bounds (design/concurrency.md, Limits and stops).
pub fn limitBlock(p: *Parser) Error!*Expr {
    const word = p.advance();
    const in_header = p.in_header;
    p.in_header = true;
    const value = try p.parseExpr();
    var io: []const u8 = "io";
    if (p.isWord(p.peek(), "using")) {
        _ = p.advance();
        io = p.source(try p.parseExpr());
    }
    p.in_header = in_header;
    const until = std.mem.eql(u8, p.text(word), "until");
    const narrowed = if (until) try p.diags.print("{s}.until({s})", .{ io, p.source(value) }) else try p.diags.print("{s}.within({s})", .{ io, p.source(value) });
    const message = if (until)
        try p.diags.print("there is no `{s}` block: an `io` that stops once a `std::Stop` has happened is `{s}.until(stop)`, written in each call it ends, so the call shows it", .{ p.text(word), io })
    else
        try p.diags.print("there is no `{s}` block: a time limit is the `io` narrowed, `{s}.within(d)`, written in each call it bounds, so the call shows it", .{ p.text(word), io });
    try p.report(word.start, "limit-block", message, try p.diags.print("remove the block's line and its `}}`, and pass `{s}` in place of `{s}` to each call in it that it {s}; for several calls, `let io_x = {s}` above them, and pass `io_x`", .{ narrowed, io, if (until) "ends" else "bounds", narrowed }));
    _ = try p.parseBlock(word, "limit's block", "`{` after the limit");
    return p.newExpr(word.start, p.tokens[p.pos - 1].end, .bad);
}

/// How `parseTaskGroup` reports the header: `taskgroup`, every spelling the block
/// doesn't take; `word`, the word read in place of `taskgroup` (`waitgroup`,
/// `concurrently`), with the header in the fix, and not the spelling after it; `quiet`,
/// neither, the block being reported where it stands (`taskGroupValue`).
const GroupWord = enum { taskgroup, word, quiet };

/// `taskgroup (cap) { … }`, from the word: the capability, a name the checker requires,
/// an optional `limit: n`, and the block. Other spellings are reported and read as
/// that header, so each can have one fix.
pub fn parseTaskGroup(p: *Parser, word: GroupWord) Error!ast.TaskGroup {
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = true;
    const quiet = word != .taskgroup;
    const kw = p.advance();
    const n = p.peek();
    var cap: *Expr = undefined;
    var limit: ?*Expr = null;
    var misplaced: ?u32 = null;
    var labeled: ?u32 = null;
    switch (n.tag) {
        .l_brace => {
            if (!quiet) try noCapability(p, n.start);
            cap = try p.newExpr(n.start, n.end, .bad);
        },
        // `taskgroup (io) {`, and `taskgroup<io> {`, `taskgroup[io] {`.
        .l_paren, .less, .l_bracket => {
            const close: Tag = switch (n.tag) {
                .l_paren => .r_paren,
                .less => .greater,
                else => .r_bracket,
            };
            const items = try headerItems(p, close, quiet);
            cap = items.cap;
            limit = items.limit;
            labeled = items.using_at;
            misplaced = items.misplaced orelse if (limit != null and n.tag != .l_paren) n.start else null;
            if (limit == null and n.tag != .l_paren and !quiet) {
                const name = capName(p, cap);
                const why = if (n.tag == .less) "`<>` holds types, and would make the word a generic type" else "`[]` is an array's";
                try p.report(n.start, "taskgroup-header", try p.diags.print("a `taskgroup` takes its capability in parentheses: {s}", .{why}), try headerFix(p, name));
            }
        },
        .ident, .kw_in => {
            const after = p.peekNext();
            if (n.tag == .ident and after.tag == .l_brace and !p.isWord(n, "using")) {
                // `taskgroup io {`: a noun before a bare name declares that name.
                if (!quiet) try p.report(n.start, "taskgroup-header", try p.diags.print("a `taskgroup` takes its capability in parentheses: `taskgroup {s}` reads as a declaration of `{s}`", .{ p.text(n), p.text(n) }), try headerFix(p, p.text(n)));
                cap = try p.parseExpr();
            } else {
                // `taskgroup using io {`, `taskgroup on io {`, `taskgroup with io {`,
                // `taskgroup in io {`, and `using (io, 8)`.
                _ = p.advance();
                if (p.peek().tag == .l_paren) {
                    const items = try headerItems(p, .r_paren, quiet);
                    cap = items.cap;
                    limit = items.limit;
                    labeled = items.using_at;
                    if (limit != null) misplaced = n.start;
                } else if (p.peek().tag == .l_brace) {
                    // `taskgroup using {`.
                    if (!quiet) try noCapability(p, n.start);
                    cap = try p.newExpr(p.peek().start, p.peek().end, .bad);
                } else cap = try p.parseExpr();
                if (!quiet and limit == null and labeled == null and cap.kind != .bad) try p.report(n.start, "taskgroup-header", try p.diags.print("a `taskgroup` takes its capability in parentheses, as a call takes its arguments, not after `{s}`", .{p.text(n)}), try headerFix(p, capName(p, cap)));
            }
        },
        else => return p.fail(n.start, try p.diags.print("expected `(` and the capability the tasks run on after `{s}`, found {s}", .{ p.text(kw), try p.describe(n) }), "write `taskgroup (io) {`"),
    }
    // `taskgroup (io).limit(n)` or `taskgroup (io) limit n` (also the old `max n`).
    const after = p.peek();
    if (limit == null and after.tag == .dot and p.isWord(p.peekAt(1), "limit") and p.peekAt(2).tag == .l_paren) {
        _ = p.advance();
        _ = p.advance();
        const args = try p.parseArgs(after.start);
        if (args.len != 1) return p.fail(after.start, "a taskgroup limit is one value", "write `taskgroup (io, limit: n) {`");
        limit = args[0];
        misplaced = after.start;
    } else if (limit == null and (p.isWord(after, "limit") or p.isWord(after, "max"))) {
        _ = p.advance();
        limit = try p.parseValue();
        misplaced = after.start;
    }
    if (!quiet) {
        if (misplaced) |at| {
            try groupHeaderEdit(p, kw.start, at, "write the concurrency cap as `limit: n` inside the `taskgroup` header", cap, limit);
        } else if (labeled) |at| {
            try groupHeaderEdit(p, kw.start, at, "the capability is the first input of a `taskgroup`, without a `using:` label", cap, limit);
        }
    }
    if (word == .word) try p.report(kw.start, "taskgroup-header", try p.diags.print("there is no `{s}`: tasks run in a `taskgroup` block, whose `}}` waits for every task", .{p.text(kw)}), if (limit) |x| try p.diags.print("write `taskgroup ({s}, limit: {s}) {{`", .{ capName(p, cap), p.source(x) }) else try headerFix(p, capName(p, cap)));
    p.in_header = false;
    const body = try p.parseBlock(kw, "`taskgroup` block", "`{` after the block's header");
    return .{ .start = kw.start, .cap = cap, .limit = limit, .body = body };
}

/// The capability's name in `cap`, for a fix: `io` for an expression.
fn capName(p: *Parser, cap: *const Expr) []const u8 {
    _ = p;
    const x = cap.stripParens();
    return if (x.kind == .name) x.kind.name else "io";
}

const GroupHeader = struct {
    cap: *Expr,
    limit: ?*Expr = null,
    using_at: ?u32 = null,
    misplaced: ?u32 = null,
};

/// The capability and optional limit, from the opening bracket. Also reads habits
/// to the same AST, keeping the offsets for the header edit.
fn headerItems(p: *Parser, close: Tag, quiet: bool) Error!GroupHeader {
    const open = p.advance();
    p.paren_depth += 1;
    defer p.paren_depth -= 1;
    if (p.peek().tag == close) {
        const t = p.advance();
        if (!quiet) try noCapability(p, t.start);
        return .{ .cap = try p.newExpr(open.start, t.end, .bad) };
    }
    var using_at: ?u32 = null;
    if (p.isWord(p.peek(), "using") and p.peekAt(1).tag == .colon) {
        using_at = p.advance().start;
        _ = p.advance();
    }
    // `<io>`: a `>` would read as a comparison.
    const cap = if (close == .greater) blk: {
        const t = try p.expect(.ident, "the capability's name");
        break :blk try p.newExpr(t.start, t.end, .{ .name = p.text(t) });
    } else try p.parseExpr();
    var items: GroupHeader = .{ .cap = cap, .using_at = using_at };
    if (p.peek().tag == .comma) {
        _ = p.advance();
        const t = p.peek();
        const has_label = t.tag == .ident and p.peekAt(1).tag == .colon;
        if (has_label) {
            _ = p.advance();
            _ = p.advance();
        }
        if (!has_label or !p.isWord(t, "limit")) items.misplaced = t.start;
        const in_header = p.in_header;
        defer p.in_header = in_header;
        p.in_header = false;
        items.limit = try p.parseValue();
    }
    const t = p.peek();
    if (t.tag != close) return p.fail(t.start, try p.diags.print("expected `{s}`, found {s}", .{ switch (close) {
        .r_paren => ")",
        .greater => ">",
        else => "]",
    }, try p.describe(t) }), "write `taskgroup (io) {` or `taskgroup (io, limit: n) {`");
    _ = p.advance();
    return items;
}

/// Recover from `group name(cap) T!E { … }` as a `taskgroup` block. Keep the name
/// so the checker can also diagnose and suggest a fix for `name.wait_all(cap)`.
pub fn parseOldGroup(p: *Parser) Error!ast.TaskGroup {
    const kw = p.advance();
    const n = p.advance();
    const name: ast.Name = .{ .text = p.text(n), .start = n.start };
    const items = try headerItems(p, .r_paren, false);
    const cap = capName(p, items.cap);
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = true;
    const result: ?ast.Name = if (p.peek().tag == .l_brace) null else try p.parseType("the type each task gives, or `{`");
    p.in_header = in_header;
    const message = "there is no `group`: tasks run in a `taskgroup` block, which has no name, no result type and no `wait_all`, and each task's result goes to a place declared above the block, written at its `}`";
    const fix = if (result) |r| fix: {
        const t = p.src.text[r.start..p.tokens[p.pos - 1].end];
        const bang = std.mem.findScalar(u8, t, '!');
        const value = if (bang) |b| t[0..b] else t;
        const try_ = if (bang != null) "try " else "";
        if (value.len == 0 or std.mem.eql(u8, value, "void")) break :fix try p.diags.print("write `taskgroup ({s}) {{`, and `{s}spawn f(x)` for each task", .{ cap, try_ });
        break :fix try p.diags.print("write `taskgroup ({s}) {{`; declare the results above it, `var results = List<{s}>.new()`, write `results->push({s}spawn f(x))` for each task, and use `results` after the `}}`, where `{s}.wait_all({s})` gave them; a single result is `let r: {s}` above the block and `r = {s}spawn f(x)`", .{ cap, value, try_, name.text, cap, value, try_ });
    } else try p.diags.print("write `taskgroup ({s}) {{`, and `spawn f(x)` for each task", .{cap});
    try p.report(kw.start, "taskgroup-form", message, fix);
    if (items.limit) |x| try p.report(x.start, "taskgroup-limit", "the old `group` form has no limit", try p.diags.print("write `taskgroup ({s}, limit: {s}) {{`", .{ cap, p.source(x) }));
    const body = try p.parseBlock(kw, "`group` block", "`{` after the group's header");
    return .{ .start = kw.start, .cap = items.cap, .body = body, .old = name };
}

/// `lock m { … }` or `lock mut m { … }`, from the `lock`: whether it may change the data,
/// the mutex, read as the condition of an `if` is, and the block, in which `m` is the
/// data. The earlier form's `lock m as x {` and `lock m as mut x {` are reported, with the
/// header the fix gives, and their block skipped: it names the data `x`.
pub fn parseLock(p: *Parser) Error!ast.Lock {
    const paren_depth = p.paren_depth;
    defer p.paren_depth = paren_depth;
    p.paren_depth = 0;
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = true;
    const kw = p.advance();
    // `lock(mut m) {`: parentheses hold a list a statement is given, and `mut` stands
    // before the place, as in `for x in mut xs` (design/control-flow.md, Loops over items).
    if (p.peek().tag == .l_paren and p.isKeyword(p.peekNext(), "mut")) {
        const open = p.advance();
        const m = p.advance();
        const inner = try p.parseExpr();
        const close = try p.closeParen(open);
        try p.reportEdit(open.start, "lock-form", "a `lock` takes its mutex bare, as `if` takes its condition, with `mut` before it: in parentheses, `mut m` reads as `m` borrowed with `mut` by a call", .{ kw.start, close.end }, try p.diags.print("lock mut {s}", .{p.source(inner)}), "");
        const body = try p.parseBlock(kw, "`lock` block", try p.diags.print("`{{` after `lock mut {s}`", .{p.source(inner)}));
        return .{ .start = kw.start, .mut = m.start, .mutex = inner, .body = body };
    }
    const mut: ?u32 = if (p.peek().tag == .keyword and std.mem.eql(u8, p.text(p.peek()), "mut")) p.advance().start else null;
    const mutex = try p.parseExpr();
    const n = p.peek();
    if (n.tag == .keyword and std.mem.eql(u8, p.text(n), "as")) {
        _ = p.advance();
        const as_mut = p.peek().tag == .keyword and std.mem.eql(u8, p.text(p.peek()), "mut");
        if (as_mut) _ = p.advance();
        const name = if (p.peek().tag == .ident) p.text(p.advance()) else "x";
        const m = p.source(mutex.stripParens());
        const header = if (mut != null or as_mut)
            try p.diags.print("`lock mut {s} {{`", .{m})
        else
            try p.diags.print("`lock {s} {{` to read, or `lock mut {s} {{` to change", .{ m, m });
        try p.report(n.start, "lock-form", try p.diags.print("a `lock` gives the data no name: inside its block, `{s}` is the data", .{m}), try p.diags.print("drop `as {s}{s}`: write {s}, and use `{s}` where the block uses `{s}`", .{ if (as_mut) "mut " else "", name, header, m, name }));
        if (p.peek().tag == .l_brace) _ = try p.parseBlock(kw, "`lock` block", "`{`");
        return error.Syntax;
    }
    const body = try p.parseBlock(kw, "`lock` block", try p.diags.print("`{{` after `lock {s}{s}`", .{ if (mut != null) "mut " else "", p.source(mutex.stripParens()) }));
    return .{ .start = kw.start, .mut = mut, .mutex = mutex, .body = body };
}

/// `let v = lock m { … }`, from the `lock`: reported, with the `let` assigned in the
/// block that the fix gives, and read as an expression with an error.
pub fn lockValue(p: *Parser, kw: Token) Error!*Expr {
    const into = p.into;
    const l = try p.parseLock();
    const end = p.tokens[p.pos - 1].end;
    const m = p.source(l.mutex.stripParens());
    const header = try p.diags.print("lock {s}{s} {{", .{ if (l.mut != null) "mut " else "", m });
    // The value the writer meant: the block's last line, when it is a value.
    const last: []const u8 = if (l.body.stmts.len > 0 and l.body.stmts[l.body.stmts.len - 1] == .expr) p.source(l.body.stmts[l.body.stmts.len - 1].expr) else "…";
    const message = "a `lock` is a statement and gives no value, as an `if` doesn't: what leaves its block is assigned there to a `let` declared before it, or returned";
    var lines: std.ArrayList(u8) = .empty;
    var fix: []const u8 = undefined;
    if (into != null and into.?.keyword != null and into.?.value_start == kw.start) {
        const i = into.?;
        fix = try p.diags.print("declare `{s}` with its type and no value, and assign it in the block, an owner, not a view of `{s}`{s}:", .{ i.name, m, if (i.type_text == null) "; write the type in place of `…`" else "" });
        try lines.print(p.arena, "    let {s}: {s}\n    {s}\n        {s} = {s}\n    }}\n", .{ i.name, i.type_text orelse "…", header, i.name, last });
    } else {
        fix = "declare `result` with its type and no value, and assign it in the block, an owner; write the type in place of `…`:";
        try lines.print(p.arena, "    let result: …\n    {s}\n        result = {s}\n    }}\n", .{ header, last });
    }
    try p.diags.addDetail(p.src, kw.start, "lock-value", message, fix, lines.items);
    return p.newExpr(kw.start, end, .bad);
}

/// `hold value { … }`, from the `hold` (design/memory.md, Ownership and drops): the value, read
/// as the condition of an `if` is, `try` and all, and the block. The forms the fix gives
/// `hold try … {` are reported and read as it: `hold(try X) {`, whose `try` would stand
/// in parentheses; `hold mut X {`, which borrows no place. With no block, `hold try X`
/// alone, as C#'s `using var`, it is reported and skipped.
pub fn parseHold(p: *Parser) Error!ast.Hold {
    const paren_depth = p.paren_depth;
    defer p.paren_depth = paren_depth;
    p.paren_depth = 0;
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = true;
    const kw = p.advance();
    if (p.isKeyword(p.peek(), "mut")) {
        const m = p.advance();
        try p.diags.addEdit(p.src, m.start, "hold-form", "a `hold` holds a value it is given, and borrows no place: there is nothing for `mut` to change", "remove `mut`", try p.arena.dupe(diag.Piece, &.{.{ .start = m.start, .end = p.peek().start, .text = "" }}));
    }
    var value = try p.parseExpr();
    if (value.kind == .paren and value.stripParens().kind == .@"try") {
        var inner = value;
        while (inner.kind == .paren) inner = inner.kind.paren;
        try p.reportEdit(value.start, "hold-form", "`try` never stands inside parentheses, and a `hold` takes its value bare, as `if` takes its condition", .{ kw.start, value.end }, try p.diags.print("hold {s}", .{p.source(inner)}), "");
        value = inner;
    }
    if (p.peek().tag != .l_brace) {
        const x = p.source(value.stripParens());
        try p.report(kw.start, "hold-form", "a `hold` holds its value through the block after it, and lets go at its `}`: with no block it would hold it nowhere", try p.diags.print("write `hold {s}{s} {{` before the lines that need it, and `}}` after them", .{ if (value.kind == .@"try") "" else "try ", x }));
        p.skipRestOfLine();
        return error.Syntax;
    }
    const body = try p.parseBlock(kw, "`hold` block", try p.diags.print("`{{` after `hold {s}`", .{p.source(value)}));
    return .{ .start = kw.start, .value = value, .body = body };
}

/// `try hold X {`, from the `try`: reported, with the `hold` the fix gives, and read as
/// it, `try` moved to the value.
pub fn tryHold(p: *Parser) Error!ast.Hold {
    const t = p.advance();
    const h = try p.parseHold();
    const x = p.source(h.value);
    const fixed = if (h.value.kind == .@"try") try p.diags.print("hold {s}", .{x}) else try p.diags.print("hold try {s}", .{x});
    try p.reportEdit(t.start, "hold-form", "`try` stands after `hold`, before the value it passes the error of up: the line's second word", .{ t.start, h.value.end }, fixed, "");
    if (h.value.kind == .@"try") return h;
    var held = h;
    held.value = try p.newExpr(h.value.start, h.value.end, .{ .@"try" = h.value });
    return held;
}

/// `let v = hold … {`, from the `hold`: reported, and read as an expression with an
/// error. A `hold` has no value, and its value no name.
pub fn holdValue(p: *Parser, kw: Token) Error!*Expr {
    const into = p.into;
    const h = p.parseHold() catch |err| switch (err) {
        error.Syntax => return p.newExpr(kw.start, p.tokens[p.pos - 1].end, .bad),
        else => return err,
    };
    const x = p.source(h.value);
    const value = if (h.value.kind == .@"try") x else try p.diags.print("try {s}", .{x});
    const named = if (into != null and into.?.keyword != null and into.?.value_start == kw.start) try p.diags.print(" and gives `{s}` nothing", .{into.?.name}) else "";
    try p.report(kw.start, "hold-form", try p.diags.print("a `hold` is a statement, as an `if` is: it holds its value with no name through its block{s}", .{named}), try p.diags.print("write `hold {s} {{` on a line of its own, around the lines that need it; a value the block reads, as a file, is bound with `let` and closes as it goes out of scope", .{value}));
    return p.newExpr(kw.start, p.tokens[p.pos - 1].end, .bad);
}

/// Python's `with X as x:` and C#'s `using (var x = X) {`, `using (X) {` and `using var
/// x = X;`, from the word: reported, with the `hold` the fix gives, and skipped, as its
/// block names the value.
pub fn withBlock(p: *Parser) Error!*Expr {
    const word = p.advance();
    // The value: after `(`, `var x =` or `let x =` where C# writes them.
    if (p.peek().tag == .l_paren) _ = p.advance();
    if ((p.peek().tag == .kw_var or p.peek().tag == .kw_let or p.isWord(p.peek(), "auto")) and p.peekNext().tag == .ident and p.peekAt(2).tag == .equal) p.pos += 3;
    const value: ?*Expr = p.parseExpr() catch null;
    const x = if (value) |v| p.source(v.stripParens()) else "X";
    p.skipRestOfLine();
    const message = try p.diags.print("there is no `{s}`: a value held only for its drop, as an `fs::Lock`, is held by a block, `hold try … {{`, which lets go at its `}}` on every way out", .{p.text(word)});
    try p.report(word.start, "hold-form", message, try p.diags.print("write `hold {s}{s} {{` around the lines that need it; a value the block reads, as a file, is bound with `let`, as `let f = try {s}`, and closes as it goes out of scope", .{ if (std.mem.startsWith(u8, x, "try ")) "" else "try ", x, if (std.mem.startsWith(u8, x, "try ")) x["try ".len..] else x }));
    return p.newExpr(word.start, p.tokens[p.pos - 1].end, .bad);
}

/// `spawn call`, from the `spawn`: the call, read as any value is, with `own x` among
/// its arguments. `spawn in g f()`, `spawn try f()` and a block after
/// `spawn` are reported, with the line they should be.
pub fn parseSpawn(p: *Parser) Error!*Expr {
    const kw = p.advance();
    const n = p.peek();
    if (n.tag == .kw_in) {
        _ = p.advance();
        const g = try p.expect(.ident, "the group's name after `spawn in`");
        const call = try p.parseUnary();
        try p.report(n.start, "spawn-form", try p.diags.print("`{s}` is not valid: `spawn` starts a task in the innermost enclosing `taskgroup` block without naming the group", .{p.src.text[kw.start..g.end]}), try p.diags.print("write `spawn {s}`, its result to a place declared above the block, written at its `}}`, as `results->push(spawn {s})`; `try spawn` passes up an error of the function's own type", .{ p.source(call), p.source(call) }));
        return p.newExpr(kw.start, call.end, .bad);
    }
    if (n.tag == .kw_try) {
        _ = p.advance();
        const call = try p.parseUnary();
        try p.report(kw.start, "spawn-form", "`try` comes before `spawn`, as before any call it passes an error up from", try p.diags.print("write `try spawn {s}`", .{p.source(call)}));
        const spawned = try p.newExpr(kw.start, call.end, .{ .spawn = call });
        return p.newExpr(kw.start, call.end, .{ .@"try" = spawned });
    }
    if (n.tag == .l_brace) {
        const block = try p.parseBlock(kw, "block", "`{`");
        const one = if (block.stmts.len == 1 and block.stmts[0] == .expr) p.source(block.stmts[0].expr) else "f(x)";
        try p.report(block.start, "spawn-form", "a task is one call of a declared function, written after `spawn`, not a block", try p.diags.print("write `spawn {s}`; for a task of more than one call, declare a function that makes them, and spawn a call of it", .{one}));
        return p.newExpr(kw.start, p.tokens[p.pos - 1].end, .bad);
    }
    const call = try p.parseUnary();
    return p.newExpr(kw.start, call.end, .{ .spawn = call });
}

/// `var tg = taskgroup…` or `var wg = waitgroup…`, from the word: reported, and read
/// as a value with an error; a block after it, `taskgroup (io) { … }`, is read so its
/// errors show.
pub fn taskGroupValue(p: *Parser, kw: Token) Error!*Expr {
    const into = p.into;
    const header = p.startsGroupHeader();
    const cap = if (header) capName(p, (try p.parseTaskGroup(.quiet)).cap) else "io";
    const fix = if (into != null and into.?.value_start == kw.start)
        try p.diags.print("write the block where the tasks start, with no `{s} {s} =`: `taskgroup ({s}) {{ spawn f(x) }}`; a result goes to a place declared above it", .{ into.?.keyword orelse "", into.?.name, cap })
    else
        try p.diags.print("write the block where the tasks start: `taskgroup ({s}) {{ spawn f(x) }}`; a result goes to a place declared above it", .{cap});
    const message = if (std.mem.eql(u8, p.text(kw), "taskgroup"))
        "a `taskgroup` is a block, not a value: no `let`, `var` or argument holds one, and its `}` waits for its tasks"
    else
        try p.diags.print("there is no `{s}`, and a `taskgroup` is a block, not a value: no `let`, `var` or argument holds one, and its `}}` waits for its tasks", .{p.text(kw)});
    try p.report(kw.start, "taskgroup-form", message, fix);
    if (!header) return error.Syntax;
    return p.newExpr(kw.start, p.tokens[p.pos - 1].end, .bad);
}

/// Whether the arguments ahead, from `(` to its `)`, hold a span of time, a span literal
/// or Go's `time.Second`: `t.Add(5s)` is Go's `Time.Add`, a point moved by a span, not a
/// wait group's count.
fn addsSpan(p: *Parser) bool {
    var depth: usize = 0;
    var i = p.pos;
    while (p.tokens[i].tag != .eof) : (i += 1) {
        const t = p.tokens[i];
        switch (t.tag) {
            .l_paren => depth += 1,
            .r_paren => {
                depth -= 1;
                if (depth == 0) return false;
            },
            .int => if (lexer.spanLiteral(p.src.text[t.start..t.end]) != .none) return true,
            .ident => if (std.mem.eql(u8, p.src.text[t.start..t.end], "time")) return true,
            else => {},
        }
    }
    return false;
}

pub fn goWaitGroupType(module: []const u8, name: []const u8) bool {
    return std.mem.eql(u8, module, "sync") and std.mem.eql(u8, name, "WaitGroup");
}

/// Reports `object.name(…)` or `object.name`, when it is Go's wait group, and gives it
/// read as a value with an error.
pub fn goWaitGroup(p: *Parser, object: *Expr, name: ast.Name) Error!?*Expr {
    const go_calls = [_][]const u8{ "Add", "Done", "Wait", "Go", "TryGo", "SetLimit" };
    const is_type = object.kind == .name and goWaitGroupType(object.kind.name, name.text);
    // On a value, not a type: `Op.Add()` is a variant's habit (`variant-call`).
    const on_value = std.ascii.isLower(p.src.text[object.start]);
    const go = for (go_calls) |g| {
        if (std.mem.eql(u8, name.text, g)) break true;
    } else false;
    const call = on_value and p.peek().tag == .l_paren and go and !(std.mem.eql(u8, name.text, "Add") and addsSpan(p));
    if (!is_type and !call) return null;
    const args = if (call) try p.parseArgs(object.start) else &.{};
    if (is_type and p.peek().tag == .l_brace and p.peekNext().tag == .r_brace) {
        _ = p.advance();
        _ = p.advance();
    }
    const end = p.tokens[p.pos - 1].end;
    if (std.mem.eql(u8, name.text, "SetLimit")) {
        const limit = if (args.len == 1) p.source(args[0]) else "n";
        const message = "a `taskgroup` is no value: its concurrency cap goes in the block's header, not in a `SetLimit` call";
        const cap = if (args.len == 1 and object.kind == .name) setLimitTarget(p, object.start, end) else null;
        if (cap) |target| {
            const header = try groupHeader(p, p.text(target.cap), limit);
            const edit: []const diag.Piece = try p.arena.dupe(diag.Piece, &.{
                .{ .start = target.line, .end = p.tokens[p.pos].end, .text = "" },
                .{ .start = target.start, .end = target.end, .text = header },
            });
            try p.diags.addEdit(p.src, name.start, "taskgroup-limit", message, try p.diags.print("write `{s} {{` and remove `{s}`", .{ header, p.src.text[object.start..end] }), edit);
        } else {
            try p.report(name.start, "taskgroup-limit", message, try p.diags.print("write `taskgroup (io, limit: {s}) {{` on the block that starts the tasks, and remove `{s}`", .{ limit, p.src.text[object.start..end] }));
        }
    } else if (is_type) {
        try p.report(object.start, "taskgroup-form", "there is no `sync.WaitGroup`: tasks run in a `taskgroup` block, which is no value, and its `}` waits for every task", "write `taskgroup (io) {`, with `spawn f(x)` for each task inside it, where `wg.Add(1)` and `go` stood; its `}` is `wg.Wait()`");
    } else {
        const what = if (std.mem.eql(u8, name.text, "Wait")) "the `}` of the block waits for every task" else if (std.mem.eql(u8, name.text, "Done")) "a task is done when its call returns" else if (std.mem.eql(u8, name.text, "Add")) "every `spawn` counts its task" else "a task is a `spawn` before a call of a declared function";
        try p.report(name.start, "taskgroup-form", try p.diags.print("there is no `{s}`: tasks run in a `taskgroup` block, which is no value, and {s}", .{ p.src.text[object.start..end], what }), "write `taskgroup (io) {`, with `spawn f(x)` for each task inside it, `try spawn f(x)` for one that may fail; remove `Add`, `Done` and `Wait`");
    }
    return try p.newExpr(object.start, end, .bad);
}

/// Only move a standalone `g.SetLimit(n)` into an immediately following, uncapped
/// `taskgroup (cap) {`. When there is no unambiguous header, give directions instead.
fn setLimitTarget(p: *Parser, start: u32, end: u32) ?struct { line: u32, start: u32, end: u32, cap: Token } {
    if (p.paren_depth != 0 or p.in_header or p.tokens[p.pos].tag != .newline) return null;
    const src = p.src.text;
    const line = if (std.mem.lastIndexOfScalar(u8, src[0..start], '\n')) |n| n + 1 else 0;
    if (std.mem.trim(u8, src[line..start], " \t").len != 0 or
        std.mem.trim(u8, src[end..p.tokens[p.pos].start], " \t\r").len != 0) return null;
    const next = p.tokens[p.pos + 1 ..];
    if (next.len < 5 or !p.isKeyword(next[0], "taskgroup") or next[1].tag != .l_paren or
        next[2].tag != .ident or next[3].tag != .r_paren or next[4].tag != .l_brace) return null;
    return .{ .line = @intCast(line), .start = next[0].start, .end = next[3].end, .cap = next[2] };
}
