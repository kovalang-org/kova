//! Parse anonymous and nested functions.

const std = @import("std");
const ast = @import("../ast.zig");
const lexer = @import("../lexer.zig");
const Token = lexer.Token;
const Expr = ast.Expr;
const Error = @import("../parser.zig").Error;
const Parser = @import("../parser.zig").Parser;

/// `fn(a: u32, b: u32) bool { … }`, an anonymous function: a declaration's parameter
/// list, a function type's result, on the line of the `)`, and a block. A parameter whose
/// type is left out is read and reported, and so is a body that is a value, after `=>`:
/// the checker writes each fix anew with the types of the parameter it is passed for. A
/// `break` in the body belongs to no loop around it.
pub fn parseAnon(p: *Parser) Error!*Expr {
    const kw = p.advance();
    const refused = p.refused.items.len;
    defer p.refused.shrinkRetainingCapacity(refused);
    const open = p.peek();
    if (open.tag != .l_paren) {
        const fix = if (open.tag == .ident) try p.diags.print("remove the name, `fn(`; or declare `{s}` at the top level and pass `{s}`", .{ p.text(open), p.text(open) }) else null;
        return p.fail(open.start, try p.diags.print("expected `(` after `fn`, found {s}: a function written as a value has no name, and is an argument, as `fn(a: u32, b: u32) bool {{ … }}`", .{try p.describe(open)}), fix);
    }
    const params = try p.parseParamsOf(true);
    try p.returnArrow();
    // The result is on the line of the `)`, as a function type's.
    var ret: ?ast.Name = null;
    const r = p.tokens[p.pos];
    if (p.startsResult(r)) {
        p.type_place = .ret;
        defer p.type_place = .other;
        ret = try p.parseType("a type");
    }
    var a: ast.Anon = .{ .params = params, .ret = ret, .body = undefined };
    const untyped = for (params) |q| {
        if (q.type_name.text.len == 0) break q;
    } else null;
    if (p.peek().tag == .fat_arrow) {
        _ = p.advance();
        a.body = try anonValueBody(p);
        const value = a.body.stmts[0].ret.value.?;
        try anonReport(p, &a, if (untyped) |q| q.name.start else value.start, "anonymous-body", "an anonymous function's body is a block, which gives its result with `return`", p.source(value));
        return p.newExpr(kw.start, value.end, .{ .anon = a });
    }
    // `fn(u32) bool` alone, a function type, where a value goes.
    if (p.peek().tag != .l_brace and params.len > 0 and untyped != null) {
        const written = p.src.text[kw.start..p.tokens[p.pos - 1].end];
        return p.fail(kw.start, try p.diags.print("`{s}` is a function type, and a value goes here", .{written}), try p.diags.print("a function value is the name of a declared function, as `let f: {s} = name`; an anonymous function, with each parameter's name and a body, is an argument, as `f(fn(x: {s}){s}{s} {{ … }})`", .{ written, params[0].name.text, if (ret != null) " " else "", if (ret) |t| t.text else "" }));
    }
    a.body = try anonBlock(p, kw);
    if (untyped) |q| try anonReport(p, &a, q.name.start, "anonymous-header", try p.diags.print("`{s}` has no type: an anonymous function is written as a declaration without its name, each parameter with its mode and type, and its result", .{q.name.text}), null);
    return p.newExpr(kw.start, a.body.end + 1, .{ .anon = a });
}

/// `fn name(…) … { … }` inside a body: reported, and read as declared at the top level
/// (see `hoisted`), with the type parameters of the functions around it that it doesn't
/// declare itself, which its body may name (see `ast.Fn.local`). A function is declared
/// at the top level, or written without its name as an argument (design/generics.md,
/// Function values and callbacks).
pub fn localFn(p: *Parser) Error!ast.Stmt {
    const kw = p.peek();
    const refused = p.refused.items.len;
    defer p.refused.shrinkRetainingCapacity(refused);
    const outer = p.loop_has_break;
    p.loop_has_break = null;
    defer p.loop_has_break = outer;
    const around = p.type_params;
    defer p.type_params = around;
    var f = try p.parseFnHead(null);
    var header = ast.FnHeader.of(f);
    header.name = "";
    const anon = try std.mem.replaceOwned(u8, p.arena, try p.diags.print("{f}", .{header}), "fn (", "fn(");
    // Go's `func name(…)`: its word is `fn` wherever it goes.
    const word = if (kw.tag == .kw_fn) "" else try p.diags.print("write `fn` for `{s}`, and ", .{p.text(kw)});
    try p.report(kw.start, "local-function", try p.diags.print("`{s}` is declared inside a body, and a function is declared at the top level of a file, or written without its name as an argument", .{f.name.text}), try p.diags.print("{s}move it to the top level, where it reads only its parameters; or where `{s}` is passed, write the function there without its name: `{s} {{ … }}`", .{ word, f.name.text, anon }));
    var inherited: std.ArrayList(ast.TypeParam) = .empty;
    for (around) |t| {
        const own = for (f.type_params) |x| {
            if (std.mem.eql(u8, x.name.text, t.name.text)) break true;
        } else false;
        if (!own) try inherited.append(p.arena, t);
    }
    f.type_params = try std.mem.concat(p.arena, ast.TypeParam, &.{ inherited.items, f.type_params });
    f.local = .{ .around = p.fn_start, .inherited = @intCast(inherited.items.len) };
    p.type_params = f.type_params;
    const body = try p.parseFnBlock(kw, "function", "`{` after the function's signature", f.place != null);
    f.body = body.stmts;
    f.body_incomplete = body.incomplete;
    f.open = body.start;
    f.end = body.end;
    try p.found.hoisted.append(p.arena, .{ .func = f });
    return .{ .expr = try p.newExpr(kw.start, body.end + 1, .bad) };
}

/// `|a, b| { … }`, Rust's closure, and `||` for one with none, read as an anonymous
/// function whose types are left out, and reported (see `parseAnon`). A type or a mode
/// written on a name, a result after `->`, and a body that is a value are read too.
pub fn parsePipes(p: *Parser) Error!*Expr {
    const open = p.advance();
    var params: std.ArrayList(ast.Param) = .empty;
    if (open.tag == .pipe) {
        while (p.peek().tag != .pipe) {
            if (p.isModeWord(p.peek())) _ = p.advance();
            const n = try p.expect(.ident, "a parameter's name");
            // A type written on it is kept for the fix.
            var ty: ast.Name = .{ .text = "", .start = n.start };
            if (p.peek().tag == .colon) {
                _ = p.advance();
                ty = try p.parseType("a type");
            }
            try params.append(p.arena, .{ .name = .{ .text = p.text(n), .start = n.start }, .mode = null, .type_name = ty });
            if (p.peek().tag != .comma) break;
            _ = p.advance();
        }
        _ = try p.expect(.pipe, "`|` after the parameters");
    }
    var ret: ?ast.Name = null;
    if (p.peek().tag == .arrow) {
        _ = p.advance();
        ret = try p.parseType("a type");
    }
    return habitAnon(p, open.start, .pipes, params.items, ret);
}

/// The rest of an anonymous function written as another language writes one, `form`,
/// from `start`, its parameters and its result read: its body, a block or a value, and
/// its error.
fn habitAnon(p: *Parser, start: u32, form: ast.Anon.Form, params: []const ast.Param, ret: ?ast.Name) Error!*Expr {
    var a: ast.Anon = .{ .form = form, .params = params, .ret = ret, .body = undefined };
    const message = switch (form) {
        .pipes => "Rust's closure",
        .func => "Go's function literal",
        .function => "JavaScript's function expression",
        .arrow => "JavaScript's arrow function",
        .@"fn" => unreachable,
    };
    const written = p.src.text[start..p.tokens[p.pos - 1].end];
    const what = try p.diags.print("`{s}` starts {s}: an anonymous function is written as a declaration without its name, after `fn`, with each parameter's type and its result", .{ written, message });
    if (p.peek().tag != .l_brace) {
        a.body = try anonValueBody(p);
        const value = a.body.stmts[0].ret.value.?;
        try anonReport(p, &a, start, "anonymous-form", what, p.source(value));
        return p.newExpr(start, value.end, .{ .anon = a });
    }
    a.body = try anonBlock(p, p.tokens[p.pos]);
    try anonReport(p, &a, start, "anonymous-form", what, null);
    return p.newExpr(start, a.body.end + 1, .{ .anon = a });
}

/// An anonymous function's block, whose `break` belongs to no loop around it. `kw`
/// starts the function.
fn anonBlock(p: *Parser, kw: Token) Error!ast.Block {
    const outer = p.loop_has_break;
    p.loop_has_break = null;
    defer p.loop_has_break = outer;
    return p.parseFnBlock(kw, "anonymous function", "`{` after the anonymous function's header", false);
}

/// A body that is a value, read as the block `{ return value }`.
fn anonValueBody(p: *Parser) Error!ast.Block {
    const outer = p.returns_place;
    defer p.returns_place = outer;
    p.returns_place = false;
    const value = try p.parseValue();
    const stmts = try p.arena.alloc(ast.Stmt, 1);
    stmts[0] = .{ .ret = .{ .start = value.start, .value = value } };
    return .{ .stmts = stmts, .start = value.start, .end = value.end };
}

/// Reports `a` at `at`, as `name` with `message`, with a fix that writes its header with
/// `T` for each type left out and the result's, and its body: `{ return value }` for
/// one that is a value, else `{ … }`. The checker writes the fix anew where the types
/// are known (see `ast.Anon.reported`).
fn anonReport(p: *Parser, a: *ast.Anon, at: u32, name: []const u8, message: []const u8, value: ?[]const u8) !void {
    var header: std.ArrayList(u8) = .empty;
    try header.appendSlice(p.arena, "fn(");
    for (a.params, 0..) |q, k| {
        const mode = if (q.mode) |m| if (m.kind == .mut) "mut " else "own " else "";
        try header.print(p.arena, "{s}{s}: {s}{s}", .{ if (k > 0) ", " else "", q.name.text, mode, if (q.type_name.text.len > 0) q.type_name.text else "T" });
    }
    try header.append(p.arena, ')');
    if (a.ret) |r| {
        try header.print(p.arena, " {s}", .{r.text});
    } else if (a.form != .@"fn" and (value != null or returnsValue(p, a.body))) try header.appendSlice(p.arena, " T");
    const body = if (value) |v| try p.diags.print("{{ return {s} }}", .{v}) else "{ … }";
    var filled = a.ret == null or a.ret.?.text.len > 0;
    for (a.params) |q| filled = filled and q.type_name.text.len > 0;
    const fill = if (filled and !std.mem.endsWith(u8, header.items, " T")) "" else ", each `T` the type it takes or returns";
    // The whole value of a `let`, as Go's `f := func(…) { … }`: no argument, so a
    // function declared under the local's name.
    const into = if (p.into) |i| if (i.keyword != null and i.value_start == at and Parser.endsStatement(p.peek().tag)) i else null else null;
    if (into) |i| {
        const named = try p.diags.print("fn {s}{s}", .{ i.name, header.items["fn".len..] });
        try p.report(at, name, try p.diags.print("{s}, and is only an argument: it can't be bound to a local", .{message}), try p.diags.print("declare it at the top level, as `{s} {s}`{s}, and use `{s}`, a value that can be stored", .{ named, body, fill, i.name }));
    } else try p.report(at, name, message, try p.diags.print("write `{s} {s}`{s}", .{ header.items, body, fill }));
    const r = try p.arena.create(ast.Anon.Reported);
    r.* = .{ .name = name, .at = at };
    try p.found.anon_errors.append(p.arena, r);
    a.reported = r;
}

/// Whether `body`, read, has a `return` with a value: a token after a `return` on its line.
fn returnsValue(p: *Parser, body: ast.Block) bool {
    for (p.tokens[0 .. p.tokens.len - 1], p.tokens[1..]) |t, next| {
        if (t.start <= body.start or t.start >= body.end or t.tag != .kw_return) continue;
        if (next.tag != .newline and next.tag != .r_brace) return true;
    }
    return false;
}

/// Whether the tokens next start another language's anonymous function, as an argument:
/// Go's `func(a, b int) bool {`, JavaScript's `function(a, b) {` and `(a, b) =>`.
pub fn habitAnonAhead(p: *Parser) ?ast.Anon.Form {
    const t = p.peek();
    const word: ?ast.Anon.Form = if (p.isWord(t, "func")) .func else if (p.isWord(t, "function")) .function else null;
    const open = if (word != null) p.pos + 1 else p.pos;
    if (p.tokens[open].tag != .l_paren) return null;
    var i = p.closingParen(open) orelse return null;
    i += 1;
    if (word == null) return if (p.tokens[i].tag == .fat_arrow) .arrow else null;
    // A result, as Go's `bool`, then `{`.
    while (true) : (i += 1) switch (p.tokens[i].tag) {
        .l_brace => return word,
        .newline, .comma, .r_paren, .eof, .r_brace, .fat_arrow => return null,
        else => {},
    };
}

/// The index of the `)` that closes the `(` at token `open`, if it closes before a
/// brace or the end.
pub fn closingParen(p: *Parser, open: usize) ?usize {
    var depth: usize = 0;
    for (p.tokens[open..], open..) |t, i| switch (t.tag) {
        .l_paren => depth += 1,
        .r_paren => {
            depth -= 1;
            if (depth == 0) return i;
        },
        .l_brace, .r_brace, .eof => return null,
        else => {},
    };
    return null;
}

/// Another language's anonymous function, `form`, an argument (see `habitAnonAhead`):
/// the first name of each parameter, as `a` of Go's `a int` or TypeScript's `a: number`.
pub fn parseHabitAnon(p: *Parser, form: ast.Anon.Form) Error!*Expr {
    const start = p.peek().start;
    if (form != .arrow) _ = p.advance();
    const open = p.pos;
    const close = p.closingParen(open).?;
    var params: std.ArrayList(ast.Param) = .empty;
    var first = true;
    var depth: usize = 0;
    // Go's types, as `int` of `x int`, written as they are: the error's fix keeps them.
    // A name with none, as `a` of `a, b int`, takes the next one's.
    var type_from: ?u32 = null;
    for (p.tokens[open + 1 .. close + 1]) |t| {
        const ends = t.tag == .r_paren and depth == 0 or t.tag == .comma and depth == 0;
        if (ends and form == .func and params.items.len > 0) if (type_from) |from| {
            const written = std.mem.trim(u8, p.src.text[from..t.start], " \t\r\n:");
            var k = params.items.len;
            while (k > 0 and params.items[k - 1].type_name.text.len == 0) : (k -= 1) params.items[k - 1].type_name = .{ .text = written, .start = from };
            type_from = null;
        };
        switch (t.tag) {
            .l_paren, .l_bracket, .less => depth += 1,
            .r_paren, .r_bracket, .greater => depth -|= 1,
            .comma => if (depth == 0) {
                first = true;
            },
            .ident => if (first and depth == 0) {
                first = false;
                type_from = t.end;
                try params.append(p.arena, .{ .name = .{ .text = p.text(t), .start = t.start }, .mode = null, .type_name = .{ .text = "", .start = t.start } });
            },
            .newline => {},
            else => first = false,
        }
    }
    p.pos = close + 1;
    var ret: ?ast.Name = null;
    if (form == .arrow) {
        _ = p.advance();
    } else {
        const from = p.peek().start;
        while (p.peek().tag != .l_brace) _ = p.advance();
        const written = std.mem.trim(u8, p.src.text[from..p.peek().start], " \t");
        if (form == .func and written.len > 0) ret = .{ .text = written, .start = from };
    }
    return habitAnon(p, start, form, params.items, ret);
}
