//! Parse calls, member access, indexing and type arguments on calls.

const std = @import("std");
const ast = @import("../ast.zig");
const lexer = @import("../lexer.zig");
const diag = @import("../diag.zig");
const Type = @import("../checked.zig").Type;
const Expr = ast.Expr;
const Error = @import("../parser.zig").Error;
const Parser = @import("../parser.zig").Parser;
const Spread = @import("../parser.zig").Parser.Spread;
const isRange = @import("loops.zig").isRange;
const isPrintMacro = @import("recovery.zig").isPrintMacro;
const assignOp = @import("statements.zig").assignOp;
const castType = @import("types.zig").castType;
const dottedTypeEnd = @import("types.zig").dottedTypeEnd;

/// Whether `e` is a call of a function, written as one or on a value. A conversion,
/// as in `u8(x)`, is one too here: only the checker tells them apart.
pub fn isCall(e: *const Expr) bool {
    return e.kind == .call or e.kind == .method_call or e.kind == .path_call;
}

/// `.field`, `.name(args)` and `->name(args)` after an expression, any number of times.
pub fn parsePostfix(p: *Parser, object: *Expr) Error!*Expr {
    var e = object;
    var continuation: ?usize = null;
    var joins: std.ArrayList(diag.Piece) = .empty;
    var has_comment = false;
    defer if (continuation) |index| {
        const d = &p.diags.items.items[index];
        if (has_comment) {
            d.fix = "move the intervening comments above the statement, then join the chain's lines or put it in parentheses";
        } else if (index + 1 == p.diags.items.items.len) {
            d.fix = "join the chain's lines; to keep it split across lines, put it in parentheses";
            d.edit = joins.items;
        }
    };
    while (true) {
        const t = p.peek();
        switch (t.tag) {
            .newline => {
                const next = p.tokenAfter(p.pos);
                const op = p.tokens[next];
                if (op.tag != .dot and op.tag != .arrow) return e;
                // A variant name after a leading dot is not a member continuation.
                const name = p.tokens[next + 1];
                if (name.tag != .ident or !ast.isSnakeCase(p.text(name))) return e;
                // Keep the receiver for checking, but leave a parse error before crossing the newline.
                if (continuation == null) {
                    const index = p.diags.items.items.len;
                    try p.report(op.start, "line-continuation", try p.diags.print("a newline ends this expression before `{s}`", .{p.text(op)}), "put the chain in parentheses or join its lines");
                    continuation = index;
                }
                const end = p.tokens[p.pos - 1].end;
                if (std.mem.trim(u8, p.src.text[end..op.start], " \t\r\n").len != 0) has_comment = true;
                if (!has_comment) try joins.append(p.diags.arena, .{ .start = end, .end = op.start, .text = "" });
                p.pos = next;
                continue;
            },
            .question => {
                // `??`, or C's `c ? a : b`, which is read where an expression ends.
                if (p.atDefault() or p.ternaryAhead()) return e;
                e = try p.afterQuestion(e);
                continue;
            },
            // TypeScript's and Swift's `x!`.
            .bang => {
                _ = p.advance();
                // Rust's `vec![…]`.
                if (e.kind == .name and std.mem.eql(u8, e.kind.name, "vec") and p.peek().tag == .l_bracket) {
                    const items = try p.arrayLiteral();
                    try p.report(e.start, "list-literal", "`vec![…]` is Rust's: a list of items is made by `List<T>.from`, which moves the items of an array in", try p.diags.print("write `List<T>.from({s})`, with `T` the items' type", .{p.source(items)}));
                    e = try p.newExpr(e.start, items.end, .bad);
                    continue;
                }
                // Rust's `println!(…)` and `format!(…)`: read as a call of `println!`,
                // which the checker reports with the call that prints or the text it makes.
                if (e.kind == .name and p.peek().tag == .l_paren and isPrintMacro(e.kind.name)) {
                    const args = try p.parseArgs(e.start);
                    e = try p.newExpr(e.start, p.tokens[p.pos - 1].end, .{ .call = .{ .callee = .{ .text = p.src.text[e.start..t.end], .start = e.start }, .args = args } });
                    continue;
                }
                try p.unwrapHabit(t.start, "there is no `!` after a value", e);
                e = try p.newExpr(e.start, t.end, .bad);
                continue;
            },
            // Zig's `x orelse y`.
            .ident => if (p.isWord(t, "orelse")) {
                _ = p.advance();
                return p.orElse(e, t);
            },
            // Rust's `x as T`: there is no cast. (`lock m as x` is `lock`'s.)
            .keyword => if (p.isKeyword(t, "as") and castType(p)) {
                e = try parseCast(p, e, p.advance());
                continue;
            },
            .l_bracket => {
                e = try parseIndex(p, e);
                continue;
            },
            // `scaler(true)(1)` or `(f ?? g)(x)`: a function value is called through a
            // local. Read as a value with an error, its arguments checked by nothing.
            .l_paren => if (p.tokens[p.pos].tag == .l_paren) {
                const args = try p.parseArgs(e.start);
                var list: std.ArrayList(u8) = .empty;
                for (args, 0..) |a, k| try list.print(p.arena, "{s}{s}", .{ if (k > 0) ", " else "", p.source(a) });
                const inner = if (e.kind == .paren) e.kind.paren else e;
                // The local's name is none the call names, as `f` in `(f ?? g)(x)`.
                const name = for ([_][]const u8{ "f", "g", "h" }) |n| {
                    if (!ast.hasWord(p.source(e), n) and !ast.hasWord(list.items, n)) break n;
                } else "callee";
                // C's cast to a pointer type, `(*Buf)(p)`.
                // A name of a type: capitalised, a number's, `bool`, C's `void` or a `c::` one.
                const typed = inner.kind == .unary and inner.kind.unary.op == .deref and switch (inner.kind.unary.operand.kind) {
                    .name => |n| std.ascii.isUpper(n[0]) or Type.fromName(n) != null or std.mem.eql(u8, n, "void"),
                    else => std.mem.startsWith(u8, p.source(inner.kind.unary.operand), "c::"),
                };
                if (typed) {
                    const to = p.source(inner.kind.unary.operand);
                    const pointer = if (std.mem.eql(u8, to, "void")) "AnyPtr" else try p.diags.print("Ptr<{s}>", .{to});
                    try p.report(e.start, "c-habit", try p.diags.print("there is no cast: `{s}({s})` is C's, and changing a raw pointer type uses `ptr::cast` on a typed binding", .{ p.source(e), list.items }), try p.diags.print("write `let typed: ?{s} = ptr::cast({s})`, or a nonoptional type if the input is known non-null", .{ pointer, list.items }));
                    e = try p.newExpr(e.start, p.tokens[p.pos - 1].end, .bad);
                    continue;
                }
                try p.report(t.start, "call-value", try p.diags.print("`{s}` gives a function value, and a function value is called through a local", .{p.source(e)}), try p.diags.print("bind it first: `let {s} = {s}`, then `{s}({s})`", .{ name, p.source(inner), name, list.items }));
                e = try p.newExpr(e.start, p.tokens[p.pos - 1].end, .bad);
                continue;
            },
            else => {},
        }
        if (t.tag != .dot and t.tag != .arrow) return e;
        _ = p.advance();
        const n = p.peek();
        // Zig's `x.?`.
        if (t.tag == .dot and n.tag == .question) {
            _ = p.advance();
            try p.unwrapHabit(t.start, "there is no `.?`", e);
            e = try p.newExpr(e.start, n.end, .bad);
            continue;
        }
        // Zig's `p.*`, whose error is the checker's.
        if (t.tag == .dot and n.tag == .star) {
            _ = p.advance();
            e = try p.newExpr(e.start, n.end, .{ .unary = .{ .op = .deref_after, .op_start = n.start, .operand = e } });
            continue;
        }
        // `1.`, which C reads as a float: here a float has a digit on each side of its `.`.
        if (t.tag == .dot and e.kind == .int and n.tag != .ident and n.start == t.end) {
            const lit = p.src.text[e.start..t.end];
            try p.reportEdit(e.start, "bad-literal", try p.diags.print("`{s}` is not a float literal: a float has a digit on each side of its `.`", .{lit}), .{ e.start, t.end }, try p.diags.print("{s}0", .{lit}), "");
            e = try p.newExpr(e.start, t.end, .bad);
            continue;
        }
        // `tasks->spawn(f, a)`, a task started by a function that takes a function and
        // its arguments: a task is a `spawn` line, whose call is written whole. `x.spawn`
        // with no call is read as a field, as a C struct's may be named, and the checker
        // reports it where the type has none (see `afterDotIsField`).
        if (n.tag == .keyword and std.mem.eql(u8, p.text(n), "spawn") and !p.afterDotIsField(t)) {
            _ = p.advance();
            const args = if (p.peek().tag == .l_paren) try p.parseArgs(e.start) else &.{};
            var call: std.ArrayList(u8) = .empty;
            if (args.len == 0) try call.appendSlice(p.arena, "f(x)") else {
                try call.print(p.arena, "{s}(", .{p.source(args[0])});
                for (args[1..], 0..) |a, k| try call.print(p.arena, "{s}{s}", .{ if (k > 0) ", " else "", p.source(a) });
                try call.append(p.arena, ')');
            }
            // With nothing to run, as Rust's `command.spawn()`: a program beside this one,
            // or a task.
            if (args.len == 0) {
                const words = try ast.noSpawn(p.diags.arena, p.text(t), p.source(e));
                try p.report(n.start, "spawn-form", words.message, words.fix);
            } else try p.report(n.start, "spawn-form", try p.diags.print("there is no `{s}spawn`: a task is started by `spawn` before its call, written whole, inside a `taskgroup` block", .{p.text(t)}), try p.diags.print("write `spawn {s}`, inside `taskgroup (io) {{ … }}`", .{call.items}));
            e = try p.newExpr(e.start, p.tokens[p.pos - 1].end, .bad);
            continue;
        }
        // `m.lock()`, a call, is read as one of a function named `lock`, which no type
        // has: the checker reports it by what `m` is, a mutex (`lock-form`) or a file
        // (`fs::Lock`). `m->lock` with no call: a mutex's data is reached by the `lock`
        // statement, whose block its uses go in. `m.lock` is read as a field, which the
        // checker reports so where the type has none.
        if (n.tag == .keyword and std.mem.eql(u8, p.text(n), "lock") and p.tokens[p.pos + 1].tag == .l_paren) {
            const lock_tok = p.advance();
            const args = try p.parseArgs(e.start);
            e = try p.newExpr(e.start, p.tokens[p.pos - 1].end, .{ .method_call = .{ .object = e, .name = .{ .text = p.text(lock_tok), .start = lock_tok.start }, .args = args, .arrow = t.tag == .arrow } });
            continue;
        }
        if (n.tag == .keyword and std.mem.eql(u8, p.text(n), "lock") and !p.afterDotIsField(t)) {
            _ = p.advance();
            const into = if (p.into) |i| (if (i.keyword != null and i.value_start == e.start) i.name else null) else null;
            const words = try ast.noLock(p.diags.arena, p.text(t), p.source(e), into);
            try p.report(n.start, "lock-form", words.message, words.fix);
            e = try p.newExpr(e.start, p.tokens[p.pos - 1].end, .bad);
            continue;
        }
        // A reserved word after `.` is a field's name, as C's `ev.in` (design/c-abi.md): no
        // field of this language has one, and the checker says so. So is Rust's
        // `f(x).await`, which the checker reports where the type has no `await`.
        const name_tok = if (p.afterDotIsField(t) and lexer.isReserved(n.tag)) p.advance() else try p.expect(.ident, try p.diags.print("a field or a function name after `{s}`", .{p.text(t)}));
        const name: ast.Name = .{ .text = p.text(name_tok), .start = name_tok.start };
        // Go's `wg.Add(1)`, `wg.Done()`, `wg.Wait()`, errgroup's `g.Go(f)` and
        // `g.SetLimit(8)`, and `sync.WaitGroup`: a function's name has no capital, so
        // none of them names one of this language.
        if (try p.goWaitGroup(e, name)) |bad| {
            e = bad;
            continue;
        }
        if (try p.callTypeArgs(name)) |type_args| {
            e = try p.typeArgsUse(e.start, name, name_tok.end, type_args, e, if (t.tag == .arrow) t.start else null);
            continue;
        }
        if (t.tag == .arrow and p.peek().tag != .l_paren) {
            // C's `p->x`: a field is read with `.`, and `->` only calls. Read as a field,
            // which the checker reports by what `p` is.
            e = try p.newExpr(e.start, name_tok.end, .{ .field = .{ .object = e, .name = name, .arrow = t.start } });
            continue;
        }
        if (std.mem.eql(u8, name.text, "drain")) if (try p.drainRange(e, name, t.tag == .arrow)) |call| {
            e = call;
            continue;
        };
        if (p.peek().tag == .l_paren) {
            const args = try p.parseArgs(e.start);
            e = try p.newExpr(e.start, p.tokens[p.pos - 1].end, .{ .method_call = .{ .object = e, .name = name, .args = args, .arrow = t.tag == .arrow } });
        } else if (try p.literalAfter(e, name)) |lit| {
            e = lit;
        } else {
            e = try p.newExpr(e.start, name_tok.end, .{ .field = .{ .object = e, .name = name } });
        }
    }
}

/// `x as T`, with the same conversion advice for qualified targets as for bare ones.
fn parseCast(p: *Parser, e: *Expr, as: lexer.Token) Error!*Expr {
    const in_star = p.in_star;
    p.in_star = true;
    const from = p.peek().start;
    const before = p.diags.items.items.len;
    const target = typed: {
        defer p.in_star = in_star;
        break :typed try p.typeNode("a type after `as`");
    };
    const end = p.lastEnd();
    const shown = try target.text(p.arena);
    const x = p.source(e);
    const pointer = target.kind == .pointer or (target.kind == .name and std.mem.eql(u8, target.kind.name, "AnyPtr"));
    const code = if (pointer) "" else try p.diags.print("{s}({s})", .{ shown, x });
    const message = if (pointer)
        try p.diags.print("there is no cast: `{s} as {s}` is another language's, and changing a raw pointer type uses `ptr::cast` on a typed binding", .{ x, p.src.text[from..end] })
    else
        "there is no cast with `as`";
    const fix = if (pointer) try p.castFix(x, shown) else try p.diags.print("write `{s}`", .{code});
    const reports = p.diags.items.items[before..];
    if (reports.len == 1 and std.mem.eql(u8, reports[0].name, "module-dot")) {
        // A separator edit alone leaves `as`, and a cast edit alone loses the import.
        // Expand the path's repair to cover the cast, keeping its import piece, if any.
        const d = &reports[0];
        d.message = try p.diags.print("{s}; {s}", .{ d.message, message });
        if (pointer or d.edit.len == 0) {
            d.fix = if (pointer)
                try p.diags.print("use the imported module's name before `::` in the type, then {s}", .{fix})
            else
                try p.diags.print("{s}; for a numeric conversion, write `{s}`", .{ d.fix.?, code });
            d.edit = &.{};
        } else {
            const at = d.edit[d.edit.len - 1].start;
            try p.found.cast_targets.append(p.arena, .{ .start = at, .text = shown });
            const pieces = try p.arena.dupe(diag.Piece, d.edit);
            const replace = &pieces[pieces.len - 1];
            if (pieces.len > 1) {
                d.fix = try p.diags.print("add `{s}` and {s}", .{ std.mem.trim(u8, pieces[0].text, " \t\r\n"), fix });
            } else d.fix = fix;
            replace.* = .{ .start = e.start, .end = end, .text = try castReplacement(p, e, end, shown, code) };
            d.edit = pieces;
            d.verify_edit = .numeric_cast;
        }
    } else if (pointer) {
        try p.report(as.start, "c-habit", message, fix);
    } else {
        try p.found.cast_targets.append(p.arena, .{ .start = as.start, .text = shown });
        try p.reportPiece(as.start, "c-habit", message, fix, .{ e.start, end }, try castReplacement(p, e, end, shown, code));
        p.diags.items.items[p.diags.items.items.len - 1].verify_edit = .numeric_cast;
    }
    return p.newExpr(e.start, end, .bad);
}

/// The conversion's argument list has room for comments from the old `as` and type path.
fn castReplacement(p: *Parser, e: *const Expr, end: u32, target: []const u8, code: []const u8) ![]const u8 {
    const gap = p.src.text[e.end..end];
    if (std.mem.indexOf(u8, gap, "//") == null) return code;
    const leading = p.src.text[p.src.lineSpan(e.start)[0]..e.start];
    const indent = leading[0 .. leading.len - std.mem.trimStart(u8, leading, " \t").len];
    var out: std.ArrayList(u8) = .empty;
    try out.print(p.arena, "{s}(\n", .{target});
    var lines = std.mem.splitScalar(u8, gap, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, "//") orelse continue;
        try out.print(p.arena, "{s}    {s}\n", .{ indent, std.mem.trimEnd(u8, line[at..], " \t\r") });
    }
    try out.print(p.arena, "{s}    {s}\n{s})", .{ indent, p.source(e), indent });
    return out.items;
}

/// `<u32, Order>`, or Rust's `::<u32>`, after `name`, a function's name just read, when
/// spelling makes it type arguments (design/modules.md); null when none start here. A
/// capitalised name is a type's, which reads its own. Whether a call or a function value
/// takes them is the checker's to say (design/generics.md), as is Rust's `::`.
pub fn callTypeArgs(p: *Parser, name: ast.Name) Error!?*const ast.TypeArgs {
    if (std.ascii.isUpper(name.text[0])) return null;
    const first = p.peek();
    const colons = first.tag == .colon_colon and p.peekNext().tag == .less;
    if (!colons and !(first.tag == .less and typeArgsCallAhead(p))) return null;
    if (colons) _ = p.advance();
    _ = p.advance();
    p.paren_depth += 1;
    defer p.paren_depth -= 1;
    var list: std.ArrayList(ast.Name) = .empty;
    var spelled: std.ArrayList(u8) = .empty;
    try spelled.append(p.arena, '<');
    while (true) {
        const at = p.peek().start;
        const node = try p.typeNode("a type argument");
        const written = try node.text(p.arena);
        if (list.items.len > 0) try spelled.appendSlice(p.arena, ", ");
        try spelled.appendSlice(p.arena, written);
        try list.append(p.arena, .{ .text = written, .start = at });
        const next = p.peek();
        if (next.tag == .greater) break;
        if (next.tag != .comma) return p.fail(next.start, try p.diags.print("expected `,` or `>` after a type argument, found {s}", .{try p.describe(next)}), "separate the type arguments with `,`, and close them with `>`");
        _ = p.advance();
    }
    const close = p.advance();
    try spelled.append(p.arena, '>');
    const out = try p.arena.create(ast.TypeArgs);
    out.* = .{ .list = list.items, .text = spelled.items, .start = first.start, .end = close.end, .colons = colons };
    return out;
}

/// `name` followed by `type_args`, read: its call, when `(` follows, of `name` alone, or
/// of `object.name` or `object->name`, `arrow` the offset of the `->`; else its value, as
/// `make<Order>`, which after `->` the checker reports as C's `p->x`.
pub fn typeArgsUse(p: *Parser, start: u32, name: ast.Name, name_end: u32, type_args: *const ast.TypeArgs, object: ?*Expr, arrow: ?u32) Error!*Expr {
    if (p.peek().tag == .l_paren) {
        const args = try p.parseArgs(start);
        const end = p.tokens[p.pos - 1].end;
        if (object) |o| return p.newExpr(start, end, .{ .method_call = .{ .object = o, .name = name, .args = args, .arrow = arrow != null, .type_args = type_args } });
        return p.newExpr(start, end, .{ .call = .{ .callee = name, .args = args, .type_args = type_args } });
    }
    const value = if (object) |o|
        try p.newExpr(start, name_end, .{ .field = .{ .object = o, .name = name, .arrow = arrow } })
    else
        try p.newExpr(start, name_end, .{ .name = name.text });
    return p.newExpr(start, type_args.end, .{ .typed_value = .{ .value = value, .type_args = type_args } });
}

/// Whether the `<` next, after a lowercase name, starts type arguments, as in
/// `max<u32>(…)` or `make<Order>`, decided from spelling (design/modules.md): besides
/// what `typeArgsAhead` takes, every name in them is a type's: type-shaped, a built-in
/// type, a module before `::` (`geo::Point`), or a constant as an array's length. So `both(lo < n, n > (hi ?? 0))` and `p.x < n, n > (m)` are
/// comparisons, as `n` is a value. A name after `c::` has no case rule, so `c::` is
/// never in them: `g(x < c::A, c::B > (z))` is two comparisons too. Nor does an operand
/// follow them, which no call and no function value has after its `>`: `both(a < N, N >
/// b)` compares, and `N`, a constant spelled as a type, has its naming error alone. Nor
/// is the `>` half of a shift: `a < N >> 1` compares `a` with `N >> 1`.
fn typeArgsCallAhead(p: *Parser) bool {
    const close = p.typeArgsAhead() orelse return false;
    if (close + 1 < p.tokens.len) switch (p.tokens[close + 1].tag) {
        .ident, .int, .float, .string, .char, .kw_true, .kw_false, .kw_null, .minus, .bang, .tilde => return false,
        .greater => if (p.tokens[close + 1].start == p.tokens[close].end) return false,
        else => {},
    };
    for (p.pos + 1..close) |i| {
        const t = p.tokens[i];
        if (t.tag != .ident) continue;
        const name = p.text(t);
        const after = p.tokens[p.tokenAfter(i)].tag;
        if (after == .colon_colon or after == .dot) {
            if (!std.ascii.isLower(name[0]) or std.mem.eql(u8, name, "c")) return false;
        } else if (std.ascii.isUpper(name[0])) {
            // A constant only as an array's length, as in `[MAX]u8`.
            if (!ast.isTypeShaped(name) and p.tokens[i - 1].tag != .l_bracket) return false;
        } else if (Type.fromName(name) == null and !std.mem.eql(u8, name, "void")) return false;
    }
    return true;
}

/// The index of the `>` that closes the `<` next, when what is between them is only
/// what types are written with, as in `<u32, ?String>`. Null when it isn't, as in
/// `MAX < n`, a comparison. Parentheses are a function type's alone: `(` follows `fn`,
/// its parameters may span lines, and an unmatched `)` ends the scan, as in
/// `f((lo < n), n > (m))`.
pub fn typeArgsAhead(p: *Parser) ?usize {
    return typeArgsEnd(p, p.pos);
}

pub fn typeArgsEnd(p: *Parser, first: usize) ?usize {
    var depth: usize = 0;
    var parens: usize = 0;
    var i = first;
    while (i < p.tokens.len) : (i += 1) {
        switch (p.tokens[i].tag) {
            .less => depth += 1,
            .greater => {
                depth -= 1;
                if (depth == 0) return if (parens == 0) i else null;
            },
            .l_paren => if (p.tokens[i - 1].tag == .kw_fn) {
                parens += 1;
            } else return null,
            .r_paren => if (parens > 0) {
                parens -= 1;
            } else return null,
            .newline => if (parens == 0) return null,
            .dot => {
                var left = i - 1;
                while (p.tokens[left].tag == .newline) left -= 1;
                if (p.tokens[left].tag != .ident or !ast.isSnakeCase(p.text(p.tokens[left]))) return null;
                i = dottedTypeEnd(p, i, parens > 0) orelse return null;
            },
            .ident, .colon_colon, .comma, .question, .bang, .kw_fn => {},
            // `Ptr<u32>` and `&u32` where a type starts, which the type reports: no product
            // and no operand starts there.
            .star, .star_star, .amp => switch (p.tokens[i - 1].tag) {
                .less, .comma, .question, .star, .amp, .l_paren, .r_bracket => {},
                else => return null,
            },
            // `[]` of a slice, which an index never is, and `[4]` of an array, which a
            // type follows, as no index is.
            .l_bracket => if (i + 1 >= p.tokens.len or (p.tokens[i + 1].tag != .r_bracket and p.arrayLengthAt(i) == null)) return null,
            .r_bracket => if (p.tokens[i - 1].tag != .l_bracket and p.arrayLengthAt(i - 2) == null) return null,
            .int => if (p.tokens[i - 1].tag != .l_bracket or p.arrayLengthAt(i - 1) == null) return null,
            // The modes of a function type's parameters, and `export fn`.
            .keyword => for ([_][]const u8{ "mut", "own", "export" }) |w| {
                if (std.mem.eql(u8, p.text(p.tokens[i]), w)) break;
            } else return null,
            else => return null,
        }
    }
    return null;
}

/// The index of the `]` of an array type's length, `[4]` or `[n]`, whose `[` is token
/// `i`, when a type follows it on the line; else null.
pub fn arrayLengthAt(p: *Parser, i: usize) ?usize {
    if (i + 3 >= p.tokens.len or p.tokens[i].tag != .l_bracket) return null;
    const len = p.tokens[i + 1].tag;
    if ((len != .int and len != .ident) or p.tokens[i + 2].tag != .r_bracket) return null;
    const item = p.tokens[i + 3];
    return switch (item.tag) {
        .ident, .question, .l_bracket, .l_paren, .kw_fn => i + 2,
        .keyword => if (p.isKeyword(item, "export") and i + 4 < p.tokens.len and p.tokens[i + 4].tag == .kw_fn) i + 2 else null,
        else => null,
    };
}

/// `[index]` after `object`, from the `[`, or a slice, `[a..<b]`, `[a..=b]`, `[..<b]` or
/// `[a..]`. A slice with `..` and an end, or with `..<` or `..=` and none, is reported,
/// and read as one that names the bound it has.
fn parseIndex(p: *Parser, object: *Expr) Error!*Expr {
    const open = p.advance();
    p.paren_depth += 1;
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = false;
    // Read below the level of a range, which in brackets is a slice.
    var index: ?*Expr = null;
    if (!isRange(p.peek().tag) and p.peek().tag != .colon) index = try p.parseDefault();
    // Go's and Python's `b[i:j]`, `b[i:]` and `b[:j]`: read as the slice it means, which
    // the checker reports, so a habit around it, as Go's `binary.BigEndian.Uint32(b[i:])`,
    // gets its own fix alone.
    if (p.peek().tag == .colon) {
        const colon = p.advance();
        var end: ?*Expr = null;
        if (p.peek().tag != .r_bracket) end = try p.parseDefault();
        const close = try p.expect(.r_bracket, "`]` after the slice");
        p.paren_depth -= 1;
        return p.newExpr(object.start, close.end, .{ .slice = .{ .object = object, .start = index, .end = end, .inclusive = false, .open = open.start, .colon = colon.start } });
    }
    if (isRange(p.peek().tag)) {
        const op = p.advance();
        var end: ?*Expr = null;
        if (p.peek().tag != .r_bracket) end = try p.parseDefault();
        const close = try p.expect(.r_bracket, "`]` after the range");
        p.paren_depth -= 1;
        const x = p.source(object);
        if (op.tag == .dot_dot) {
            if (end) |b| {
                if (index) |a| {
                    try p.bareRange(op, a, b);
                } else {
                    const bound = try p.boundText(b);
                    try p.report(op.start, "bare-range", try p.diags.print("`{s}` is not a range: the end is excluded in `..<b` and included in `..=b`", .{p.text(op)}), try p.diags.print("write `{s}[..<{s}]` to stop before `{s}`, or `{s}[..={s}]` to include it", .{ x, bound, p.source(b), x, bound }));
                }
            } else if (p.text(op).len == 3) {
                try p.reportEdit(op.start, "bare-range", try p.diags.print("`...` is not a range: an open end is written `..`, as in `{s}[a..]`", .{x}), .{ object.start, close.end }, try p.diags.print("{s}[{s}..]", .{ x, if (index) |a| try p.boundText(a) else "" }), "");
            } else if (index == null and assignOp(p.peek()) == null) {
                // On the left of `=`, `xs[..]` is every item, which the copy changes, where
                // `xs = ys` would rebind `xs` (design/memory.md); before `+=`, the checker's
                // `run-op`.
                try p.report(op.start, "whole-slice", try p.diags.print("`{s}[..]` names all of `{s}`, which `{s}` names itself", .{ x, x, x }), try p.diags.print("write `{s}`, which is borrowed whole wherever a view is expected: an argument, a result, or of a list or an array, a `let` with the type written, `let v: []T = {s}`", .{ x, x }));
            }
        } else if (end == null) {
            const symbol = p.text(op);
            const fix = if (index) |a| fix: {
                const bound = try p.boundText(a);
                break :fix try p.diags.print("for the rest of it, from `{s}`, write `{s}[{s}..]`; or give the end, as in `{s}[{s}{s}n]`", .{ p.source(a), x, bound, x, bound, symbol });
            } else try p.diags.print("write `{s}`, or give the end, as in `{s}[{s}n]`", .{ x, x, symbol });
            try p.report(op.start, "slice-end", try p.diags.print("`{s}` needs an end after it: an open end is written `..`, as in `{s}[a..]`", .{ symbol, x }), fix);
        }
        return p.newExpr(object.start, close.end, .{ .slice = .{ .object = object, .start = index, .end = end, .inclusive = op.tag == .dot_dot_equal, .open = open.start } });
    }
    const close = try p.expect(.r_bracket, "`]` after the index");
    p.paren_depth -= 1;
    return p.newExpr(object.start, close.end, .{ .index = .{ .object = object, .index = index.?, .open = open.start } });
}

/// The arguments of the call that starts at `start`, from the `(` to the `)`.
pub fn parseArgs(p: *Parser, start: u32) Error![]*Expr {
    const open = p.advance();
    p.paren_depth += 1;
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = false;
    var args: std.ArrayList(*Expr) = .empty;
    var spreads: std.ArrayList(Spread) = .empty;
    const outer_spreads = p.spreads;
    p.spreads = &spreads;
    defer p.spreads = outer_spreads;
    // `move x` or Swift's `consume x`: a word before an argument that moves, for `own`.
    // Each is reported once the call is read, and the argument read as `own x`.
    var words: std.ArrayList(usize) = .empty;
    // A trailing comma is layout, which the formatter settles.
    while (p.peek().tag != .r_paren) {
        const t = p.peek();
        if (t.tag == .ident and std.mem.eql(u8, p.text(t), "params") and p.peekNext().tag == .equal) {
            return p.fail(t.start, "there is no named argument `params=`: a call passes its arguments by position", "for an HTTP query, build `http::Params`, call `request->set_query(params)` on a `var` request, then send it. For a form body, write `http::ClientRequest.form(method, url, params)`");
        }
        const word_ahead = t.tag == .ident and (std.mem.eql(u8, p.text(t), "move") or std.mem.eql(u8, p.text(t), "consume")) and p.peekAt(1).tag == .ident;
        if (t.tag == .amp) {
            // C's and Rust's `&x` and `&mut x`: a call borrows an argument with no sigil. Read
            // as the argument it should be.
            _ = p.advance();
            const m = p.peek();
            const with_mut = m.tag == .keyword and std.mem.eql(u8, p.text(m), "mut");
            if (with_mut) _ = p.advance();
            const arg = try p.parseValue();
            const x = p.source(arg);
            // Only C may keep an address past the call; a raw `Ptr<T>` parameter of our own
            // asks for `ptr::of` itself (`borrow-pointer`).
            const c_call = std.mem.startsWith(u8, p.src.text[start..open.start], "c::");
            if (with_mut) {
                try p.reportEdit(t.start, "address-of", "there is no `&`: an argument to change is borrowed with `mut`, and the call says so with no sigil", .{ t.start, arg.end }, try p.diags.print("mut {s}", .{x}), if (c_call) try p.diags.print("; for an address C keeps past the call, `ptr::of(mut {s})`", .{x}) else "");
                try args.append(p.arena, try p.newExpr(t.start, arg.end, .{ .borrow_mut = arg }));
            } else if (c_call) {
                try p.report(t.start, "address-of", "there is no `&`: an argument is borrowed with no sigil, as each parameter borrows unless it says `mut` or `own`", try p.diags.print("write `{s}`; where C writes there, `mut {s}`; for an address C keeps past the call, `ptr::of({s})`", .{ x, x, x }));
                try args.append(p.arena, arg);
            } else {
                try p.report(t.start, "address-of", "there is no `&`: an argument is borrowed with no sigil, as each parameter borrows unless it says `mut` or `own`", try p.diags.print("write `{s}`; if the function changes it, `mut {s}`", .{ x, x }));
                try args.append(p.arena, arg);
            }
        } else if (word_ahead) {
            // Read as `own x`, the word it stands for, so the take has its one error.
            try words.append(p.arena, p.pos);
            _ = p.advance();
            const arg = try p.parseValue();
            try args.append(p.arena, try p.newExpr(t.start, arg.end, .{ .give = arg }));
        } else if (p.habitAnonAhead()) |form| {
            try args.append(p.arena, try p.parseHabitAnon(form));
        } else if (t.tag == .ident and @import("primary.zig").namedArgAhead(p)) {
            // Python's `f(x = 1)`, which the checker reports by the parameter or field.
            try args.append(p.arena, try @import("primary.zig").namedArg(p));
        } else if (t.tag == .keyword and std.mem.eql(u8, p.text(t), "mut")) {
            // `mut place`: whether the place is one and the parameter takes it so is the
            // checker's to say.
            _ = p.advance();
            const arg = try p.parseValue();
            try args.append(p.arena, try p.newExpr(t.start, arg.end, .{ .borrow_mut = arg }));
        } else {
            try args.append(p.arena, try p.parseValue());
        }
        if (p.peek().tag != .comma) break;
        _ = p.advance();
    }
    const close = try p.closeParen(open);
    p.paren_depth -= 1;
    // A function takes many values of one type as a slice, passed as it is.
    for (spreads.items) |s| {
        const dots = s.dots;
        const x = p.source(s.arg);
        const call = try std.mem.concat(p.arena, u8, &.{ p.src.text[start..dots.start], p.src.text[dots.end..close.end] });
        try p.diags.addEdit(p.src, dots.start, "variadic", try p.diags.print("there is no spread, as `{s}...`: a function takes many values of one type as one slice, as `xs: []u32`, and a slice or an array is passed to it as it is", .{x}), try p.diags.print("write `{s}`", .{call}), try p.arena.dupe(diag.Piece, &.{.{ .start = dots.start, .end = dots.end, .text = "" }}));
    }
    if (words.items.len > 0) {
        // The call as written, `own` in place of each word.
        var fixed: std.ArrayList(u8) = .empty;
        var from = start;
        for (words.items) |k| {
            try fixed.appendSlice(p.arena, p.src.text[from..p.tokens[k].start]);
            try fixed.appendSlice(p.arena, "own");
            from = p.tokens[k].end;
        }
        try fixed.appendSlice(p.arena, p.src.text[from..close.end]);
        const w = p.tokens[words.items[0]];
        try p.reportPiece(w.start, "move-word", try p.diags.print("there is no `{s}`: a value given away is marked `own` where it stands, as in `keep(own x)`", .{p.text(w)}), try p.diags.print("write `{s}`", .{fixed.items}), .{ start, close.end }, fixed.items);
    }
    return args.items;
}
