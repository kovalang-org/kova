//! Diagnose foreign syntax and read through it to avoid cascading errors.

const std = @import("std");
const ast = @import("../ast.zig");
const lexer = @import("../lexer.zig");
const diag = @import("../diag.zig");
const literalType = @import("../checker/helpers.zig").literalType;
const Token = lexer.Token;
const Expr = ast.Expr;
const Error = @import("../parser.zig").Error;
const Into = @import("../parser.zig").Parser.Into;
const Parser = @import("../parser.zig").Parser;
const endsStatement = @import("../parser.zig").Parser.endsStatement;

/// Whether `name!` is one of Rust's macros that the checker reports as a call: those that
/// print, `println`, `print`, `eprintln` or `eprint`, that format text, `format`, or that
/// check, `assert` and `assert_eq`.
pub fn isCallMacro(name: []const u8) bool {
    for ([_][]const u8{ "println", "print", "eprintln", "eprint", "format", "assert", "assert_eq" }) |m| if (std.mem.eql(u8, name, m)) return true;
    return false;
}

/// Reads `unsafe` before a declaration at the top level, as Rust's `unsafe fn` or
/// `pub unsafe fn`, when it is there: the word is reserved, and its only use is this
/// error. The declaration after it is still read.
pub fn unsafePrefix(p: *Parser) !void {
    const t = p.peek();
    if (!p.isKeyword(t, "unsafe")) return;
    _ = p.advance();
    const edit = try p.arena.dupe(diag.Piece, &.{.{ .start = t.start, .end = p.peek().start, .text = "" }});
    try p.diags.addEdit(p.src, t.start, "unsafe", "there is no `unsafe` declaration: a `c::` or `ptr::` call is the mark of its own line, and a word before the declaration says nothing more", "remove `unsafe`", edit);
}

/// Reads `async` before `fn`, as Rust's, JS's, Python's and C#'s, when it is there: code is written in plain blocking style (design/concurrency.md). Reported,
/// and the function after it still read.
pub fn asyncPrefix(p: *Parser) !void {
    const t = p.peek();
    if (!p.isWord(t, "async") or p.peekNext().tag != .kw_fn) return;
    _ = p.advance();
    const edit = try p.arena.dupe(diag.Piece, &.{.{ .start = t.start, .end = p.peek().start, .text = "" }});
    try p.diags.addEdit(p.src, t.start, "async", "there is no `async`: code is written in plain blocking style, and a call returns when its result is ready", try p.diags.print("remove `async`; {s}", .{try ast.atOnceFix(p.diags.arena, null, "")}), edit);
}

/// Reads `->` after the `)` of a function's parameters, as Rust's and Python's, when it is
/// there: the result's type follows the `)` alone. Reported, and the result after it still
/// read, so a habit in the type itself, as Rust's `Result<T, E>`, gets its own error and fix.
/// Rust's `-> ()` and `-> !` are removed whole: a function with no result, or that never
/// returns, has nothing after the `)`.
/// Called before the result of a declaration, an anonymous function and a function type.
pub fn returnArrow(p: *Parser) !void {
    const t = p.tokens[p.pos];
    if (t.tag != .arrow) return;
    p.pos += 1;
    const unit = p.tokens[p.pos].tag == .l_paren and p.tokens[p.pos + 1].tag == .r_paren;
    const never = p.tokens[p.pos].tag == .bang and !p.startsResult(p.tokens[p.pos + 1]);
    if (unit) p.pos += 2;
    if (never) p.pos += 1;
    const edit = try p.arena.dupe(diag.Piece, &.{.{ .start = t.start, .end = p.tokens[p.pos].start, .text = "" }});
    if (unit or never) {
        const written = if (unit) "-> ()" else "-> !";
        return p.diags.addEdit(p.src, t.start, "return-arrow", try p.diags.print("there is no `{s}`: a function with no result, or one that never returns, has nothing after the `)` of its parameters", .{written}), try p.diags.print("remove `{s}`", .{written}), edit);
    }
    try p.diags.addEdit(p.src, t.start, "return-arrow", "there is no `->` before a function's result: its type follows the `)` of the parameters, as in `fn f(x: u32) bool`", "remove `->`", edit);
}

/// Whether `t`, the next token, is another language's word for `fn` before a function's
/// name or, for a method, its receiver: Go's `func`, JavaScript's `function`.
pub fn fnWordAt(p: *Parser, t: Token) bool {
    if (!p.isWord(t, "func") and !p.isWord(t, "function")) return false;
    const next = p.peekNext().tag;
    return next == .ident or next == .l_paren;
}

/// Reports `t`, a word `fnWordAt` takes for `fn`, whose declaration is still read: its
/// edit writes `fn`.
pub fn fnWord(p: *Parser, t: Token) !void {
    try p.reportEdit(t.start, "fn-form", try p.diags.print("there is no `{s}`: a function is declared with `fn`", .{p.text(t)}), .{ t.start, t.end }, "fn", "");
}

/// Go's `package main` at `t`: reported, with the edit that removes its line and the blank
/// lines after it, and skipped.
pub fn packageLine(p: *Parser, t: Token) !void {
    p.skipStatement();
    while (p.tokens[p.pos].tag == .newline) p.pos += 1;
    const end = if (p.tokens[p.pos].tag == .eof) p.src.text.len else p.src.lineSpan(p.tokens[p.pos].start)[0];
    try p.reportPiece(t.start, "package-line", "there is no `package` line: a file's module is named by its path in the package, and a program starts at its `fn main`", "remove this line", .{ t.start, @intCast(end) }, "");
}

/// Whether a type starts at the next token, on the line of the name just read before it,
/// with no `:` between them, as Go writes `n int` and `var x int = 3`.
pub fn goTypeAhead(p: *Parser) bool {
    return switch (p.tokens[p.pos].tag) {
        .ident, .l_bracket, .star, .question => true,
        else => false,
    };
}

/// Reports Go's `name T`, `name`, of a `what`, declared with its type after it, from
/// `type_start` to the last token read, and no `:`: the edit writes the `:`.
pub fn goTypeColon(p: *Parser, name: ast.Name, type_start: u32, what: []const u8) !void {
    const written = p.src.text[type_start..p.lastEnd()];
    const name_end: u32 = name.start + @as(u32, @intCast(name.text.len));
    try p.reportPiece(type_start, "type-colon", try p.diags.print("{s} {s}'s type follows its name and `:`", .{ diag.article(what), what }), try p.diags.print("write `{s}: {s}`", .{ name.text, written }), .{ name_end, type_start }, ": ");
}

/// Reads `pub` before a declaration at the top level. Returns null when what follows
/// takes no `pub`, which is reported: a test, an import, or no declaration.
pub fn pubPrefix(p: *Parser) !bool {
    const kw = p.advance();
    const next = p.peek();
    if (p.isWord(next, "extern") or p.isWord(next, "type") or p.isWord(next, "builtin") or p.isKeyword(next, "export")) return true;
    if (p.isWord(next, "async") and p.peekNext().tag == .kw_fn) return true;
    if (fnWordAt(p, next)) return true;
    switch (next.tag) {
        .kw_fn, .kw_struct, .kw_enum, .kw_let, .kw_var => return true,
        .kw_test => try p.report(kw.start, "misplaced-pub", "a test is never called, so it has no `pub`: the test runner finds every test", "remove `pub`"),
        .kw_import => try p.report(kw.start, "misplaced-pub", "an import binds a module's name in its own file only: there are no re-exports, so a name has one import path", "remove `pub`"),
        else => {
            if (next.tag == .keyword and (std.mem.eql(u8, p.text(next), "const") or std.mem.eql(u8, p.text(next), "interface") or std.mem.eql(u8, p.text(next), "iterator") or std.mem.eql(u8, p.text(next), "unsafe"))) return true;
            try p.report(kw.start, "syntax", try p.diags.print("expected `fn`, `iterator`, `struct`, `enum`, `interface` or `const` after `pub`, found {s}", .{try p.describe(next)}), "`pub` goes before a declaration at the top level of a file, or before a field of a struct");
        },
    }
    return false;
}

/// Reports Rust's `use a::b;`, at the `use`, and reads it as the import of the module it
/// names: a type, `*` or `{…}` at its end is left out, since an import names a module.
pub fn useHabit(p: *Parser) !?ast.Import {
    const kw = p.advance();
    var path: std.ArrayList(u8) = .empty;
    var last: ?Token = null;
    var start: u32 = p.peek().start;
    while (p.peek().tag == .ident) {
        const seg = p.peek();
        if (std.ascii.isUpper(p.text(seg)[0])) break;
        _ = p.advance();
        if (last == null) start = seg.start;
        try path.print(p.arena, "{s}{s}", .{ if (last == null) "" else "::", p.text(seg) });
        last = seg;
        if (p.peek().tag != .colon_colon) break;
        _ = p.advance();
    }
    const fix = if (last != null) try p.diags.print("write `import {s}`", .{path.items}) else "write `import` and the module's path, as in `import std::testing`";
    try p.report(kw.start, "use-import", "there is no `use`: a module is imported with `import` and its path, and what it declares is reached through its last name, as `testing::expect(…)`", fix);
    p.skipStatement();
    const l = last orelse return null;
    return .{ .start = start, .path = path.items, .last = p.text(l) };
}

/// Reports Rust's `impl` block and `trait`, at `t`, and skips the declaration. Returns
/// whether it was one.
pub fn declHabit(p: *Parser, t: Token) !bool {
    if (t.tag == .ident and std.mem.eql(u8, p.text(t), "func") and p.peekNext().tag == .l_paren and p.lineHasWord("Seq")) {
        // Go's `func (t *T) All() iter.Seq[V] {`: the receiver's type is its last name.
        var i = p.pos + 2;
        var ty: []const u8 = "T";
        while (p.tokens[i].tag != .r_paren and p.tokens[i].tag != .newline and p.tokens[i].tag != .eof) : (i += 1) {
            if (p.tokens[i].tag == .ident) ty = p.text(p.tokens[i]);
        }
        try iteratorHabit(p, t, ty);
        p.skipStatement();
        return true;
    }
    if (t.tag == .ident and std.mem.eql(u8, p.text(t), "func") and p.peekNext().tag == .ident and p.lineHasWord("Seq")) {
        // Go's `func All(…) iter.Seq[V] {`, with no receiver.
        try freeIteratorHabit(p, t, p.text(p.peekNext()));
        p.skipStatement();
        return true;
    }
    // C++'s free operator function, as in `Point operator+(Point a, Point b)`.
    if (t.tag == .ident and p.isWord(p.peekNext(), "operator")) {
        if (ast.BinOp.fromToken(null, p.peekAt(2).tag)) |bin| if (ast.Operator.fromBinary(bin)) |op| {
            try operatorHabit(p, p.peekNext().start, op, p.text(t), "C++'s `operator` name");
            p.skipStatement();
            return true;
        };
    }
    if (t.tag != .ident or (p.peekNext().tag != .ident and p.peekNext().tag != .less)) return false;
    const word = p.text(t);
    const generator = std.mem.eql(u8, word, "def") and pythonGenerator(p);
    if (std.mem.eql(u8, word, "def") and (generator or std.mem.eql(u8, p.text(p.peekNext()), "__iter__") or std.mem.eql(u8, p.text(p.peekNext()), "__next__"))) {
        // Python's, and its body, the lines indented below it: a generator that takes
        // no `self` is a free iterator.
        const name = p.text(p.peekNext());
        const free = generator and !std.mem.eql(u8, name, "__iter__") and !p.lineHasWord("self");
        if (free) try freeIteratorHabit(p, t, name) else try iteratorHabit(p, t, "T");
        p.skipStatement();
        while (p.tokens[p.pos].tag == .newline or (p.tokens[p.pos].tag != .eof and p.tokens[p.pos].start > 0 and p.src.text[p.tokens[p.pos].start - 1] != '\n')) {
            if (p.tokens[p.pos].tag == .newline) p.pos += 1 else p.skipStatement();
        }
        return true;
    }
    if (std.mem.eql(u8, word, "trait")) {
        const name = p.text(p.peekNext());
        try p.report(t.start, "trait", "there are no traits: a set of functions that types implement is an `interface`", try p.diags.print("write `interface {s} {{`, with each function declared on a value of `Self`, as in `fn (w: mut Self)->write(text: String)`", .{name}));
    } else if (std.mem.eql(u8, word, "impl")) {
        // `impl Writer for Buffer {`, or `impl Buffer {`.
        var i = p.pos + 1;
        if (p.tokens[i].tag == .less) while (p.tokens[i].tag != .greater and p.tokens[i].tag != .newline and p.tokens[i].tag != .eof) : (i += 1) {};
        if (p.tokens[i].tag == .greater) i += 1;
        var parts: [2]?[]const u8 = .{ null, null };
        var k: usize = 0;
        while (p.tokens[i].tag != .l_brace and p.tokens[i].tag != .newline and p.tokens[i].tag != .eof) : (i += 1) {
            const tok = p.tokens[i];
            if (tok.tag == .kw_for) {
                k = 1;
            } else if (tok.tag == .ident and (parts[k] == null or p.tokens[i - 1].tag == .colon_colon)) {
                parts[k] = p.text(tok);
            }
        }
        const iterator = if (parts[0]) |name| std.mem.eql(u8, name, "Iterator") or std.mem.eql(u8, name, "IntoIterator") else false;
        if (iterator and parts[1] != null) {
            try iteratorHabit(p, t, parts[1].?);
        } else if (parts[1]) |ty| {
            const iface = parts[0] orelse "Writer";
            const arithmetic = std.StaticStringMap(ast.Operator).initComptime(.{
                .{ "Add", .add }, .{ "Sub", .sub }, .{ "Mul", .mul }, .{ "Div", .div }, .{ "Neg", .neg },
            }).get(iface);
            if (arithmetic) |op| {
                try operatorHabit(p, t.start, op, ty, "Rust's arithmetic `impl` block");
                p.skipStatement();
                return true;
            }
            try p.report(t.start, "impl-block", try p.diags.print("a type says what it implements on its own declaration, with `implements`, and nowhere else: there are no `impl` blocks, so `{s}` implements `{s}` only if its declaration says so", .{ ty, iface }), try p.diags.print("add `implements {s}` to the declaration, as in `struct {s} implements {s} {{`, and declare each function of this block on its own, attached to `{s}`, as in `fn (x: mut {s})->name(…)`", .{ iface, ty, iface, ty, ty }));
        } else {
            const ty = parts[0] orelse "Point";
            try p.report(t.start, "impl-block", "there are no `impl` blocks: a function is attached to a type where it is declared", try p.diags.print("declare each function of this block on its own, as in `fn (x: {s}).name(…)` or `fn {s}.new(…)`", .{ ty, ty }));
        }
    } else return false;
    p.skipStatement();
    return true;
}

pub fn operatorHabit(p: *Parser, at: u32, op: ast.Operator, ty: []const u8, from: []const u8) !void {
    const head = if (op == .neg) try p.diags.print("fn -(a: {s}) {s}", .{ ty, ty }) else try p.diags.print("fn (a: {s}) {s} (b: {s}) {s}", .{ ty, op.symbol(), ty, if (op.isComparison()) "bool" else ty });
    try p.report(at, "operator-declaration", try p.diags.print("{s} isn't an operator declaration in Kova; the symbol stands where it does in the expression", .{from}), try p.diags.print("write `{s}` in the operand's module", .{head}));
}

/// Reports another language's iterator for type `ty`, at `t`: Rust's `impl Iterator`,
/// Python's `__iter__`, Go's `iter.Seq`.
fn iteratorHabit(p: *Parser, t: Token, ty: []const u8) !void {
    try p.report(t.start, "iterator", "there is no iterator protocol: a type is walked by an `iterator` declared on it, whose body gives each item with `yield`, and a `for` names it", try p.diags.print("declare `iterator (t: {s}).items() V in t {{`, with `yield x` for each item, and loop with `for x in t.items() {{`; a walk that may fail or changes what it walks is a function that steps a position, in a `for let`", .{ty}));
}

/// Reports another language's iterator with no receiver, `name`, at `t`: Go's
/// `func name(…) iter.Seq[V]`, a Python generator with no `self`.
fn freeIteratorHabit(p: *Parser, t: Token, written: []const u8) !void {
    const name = try ast.toSnakeCase(p.arena, written);
    try p.report(t.start, "iterator", "there is no iterator value: a walk is an `iterator`, declared as a function is, whose body gives each item with `yield`, and a `for` names it", try p.diags.print("declare `iterator {s}(…) V {{`, with `yield x` for each item, and loop with `for x in {s}(…) {{`", .{ name, name }));
}

/// Whether the Python `def` at the next token has a `yield` in its body, the lines
/// indented below it.
fn pythonGenerator(p: *Parser) bool {
    var i = p.pos;
    while (p.tokens[i].tag != .newline and p.tokens[i].tag != .eof) : (i += 1) {}
    while (p.tokens[i].tag == .newline) {
        i += 1;
        const tok = p.tokens[i];
        if (tok.tag == .eof or tok.start == 0 or p.src.text[tok.start - 1] == '\n') break;
        while (p.tokens[i].tag != .newline and p.tokens[i].tag != .eof) : (i += 1) {
            if (p.isKeyword(p.tokens[i], "yield")) return true;
        }
    }
    return false;
}

/// Reports a top-level `let` or `var`, keyword `kw`, of name `name`: read as a constant,
/// whose line the fix spells. `typed`: whether a type follows the name. `value`: the
/// value of a line with no type, whose literals may show the type the fix writes; null
/// when it didn't parse.
pub fn topLevelHabit(p: *Parser, kw: Token, name: ast.Name, typed: bool, value: ?*const Expr) Error!void {
    // The rest of the line, its name spelled as a constant's, `LIMIT` for `limit`
    // (design/modules.md); a new name is given at each use too, so in words.
    const renamed = if (ast.isConstantName(name.text)) name.text else try ast.toConstantName(p.arena, name.text);
    const after = std.mem.trimEnd(u8, p.src.text[name.start + name.text.len .. (std.mem.indexOfScalarPos(u8, p.src.text, name.start, '\n') orelse p.src.text.len)], " \t\r");
    // Go's `var x int = 3`, its type with no `:` before it.
    const colon = if (typed and !std.mem.startsWith(u8, std.mem.trimStart(u8, after, " \t"), ":")) ":" else "";
    const rest = try std.mem.concat(p.arena, u8, &.{ renamed, colon, after });
    const uses = if (renamed.ptr == name.text.ptr) "" else try p.diags.print(", and `{s}` at each use of `{s}`", .{ renamed, name.text });
    const ty: ?[]const u8 = if (value) |v| try literalType(p.arena, v) else null;
    const as_const = if (typed)
        try p.diags.print("`const {s}`{s}", .{ rest, uses })
    else if (ty) |t|
        try p.diags.print("`const {s}`, with its type after the name, as in `const {s}: {s} = …`{s}", .{ rest, renamed, t, uses })
    else
        try p.diags.print("`const {s}`, with its type after the name{s}", .{ rest, uses });
    if (kw.tag == .kw_let) {
        const message = "a value at the top level of a file is a constant, declared with `const` and its type: a `let` is a local, and runs when its line is reached";
        if (typed and uses.len == 0) {
            try p.reportEdit(kw.start, "top-level-let", message, .{ kw.start, name.start + @as(u32, @intCast(name.text.len + after.len)) }, try p.diags.print("const {s}", .{rest}), "");
        } else try p.report(kw.start, "top-level-let", message, try p.diags.print("write {s}", .{as_const}));
    } else {
        try p.report(kw.start, "top-level-var", "there are no mutable globals: importing a module runs nothing, so a value that changes lives in a function", try p.diags.print("declare it in the function that changes it, and pass it to those that need it; for a value that never changes, write {s}", .{as_const}));
    }
}

/// What a word that can come before a declaration means, while it is not built.
pub fn notBuiltPrefix(word: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, word, "packed")) return "`packed` is not built yet";
    return null;
}

/// Suggest a typed binding with `ptr::cast` for a raw pointer cast `x as shown`. For a
/// `void *` parameter of an `export fn`, suggest declaring the context by its type, e.g.
/// `rows: mut Rows` for `Ptr<Rows>` (design/c-abi.md, C structs, unions and function pointers).
pub fn castFix(p: *Parser, x: []const u8, shown: []const u8) ![]const u8 {
    const bare = std.mem.trimStart(u8, shown, "?");
    const to = if (std.mem.startsWith(u8, bare, "Ptr<")) bare["Ptr<".len .. bare.len - 1] else "";
    for (p.export_params) |param| {
        if (!std.mem.eql(u8, param.name.text, x)) continue;
        if (!std.mem.eql(u8, param.type_name.text, "?AnyPtr") and !std.mem.eql(u8, param.type_name.text, "AnyPtr")) break;
        if (to.len == 0 or !std.ascii.isUpper(to[0])) return p.diags.print("declare the parameter as what C passes, `{s}: mut {s}`, for a context passed with `mut` to the call that registers the callback", .{ x, to });
        var name: std.ArrayList(u8) = .empty;
        for (to, 0..) |ch, k| {
            if (std.ascii.isUpper(ch) and k > 0) try name.append(p.arena, '_');
            try name.append(p.arena, std.ascii.toLower(ch));
        }
        return p.diags.print("declare the parameter as what C passes, `{s}: mut {s}`, for a context passed with `mut`, as `mut {s}`, to the call that registers the callback", .{ name.items, to, name.items });
    }
    return p.diags.print("write `let typed: ?{s} = ptr::cast({s})`, or a nonoptional type if the input is known non-null", .{ std.mem.trimStart(u8, shown, "?"), x });
}

/// Reports `x!` or `x.?`, which `head` names, at `offset`, after `e`, the `x`. The fix
/// tests it for null, or gives a default. It binds the name of the `let` when the
/// unwrapped value is the whole of its value.
pub fn unwrapHabit(p: *Parser, offset: u32, head: []const u8, e: *const Expr) !void {
    const message = try p.diags.print("{s}: an optional is unwrapped by a test for null, in an `if` whose block leaves", .{head});
    const lead = try p.diags.print("for a value to use when it is null, write `{s} ?? …`; to unwrap it, ", .{try p.defaultSide(e)});
    try p.reportGuard(offset, "unwrap", message, e, "        return …\n", if (endsStatement(p.peek().tag)) .value else .inner, lead);
}

/// After `e`, a `?`: Rust's and Swift's `x?` or `x?.field`. Read as `x?`, which the
/// checker reports by the type of `x`: Rust's, on a `T!E`, is `try`; for any other, the
/// words of the test for null are made here, where the statement around it is known.
pub fn afterQuestion(p: *Parser, e: *Expr) Error!*Expr {
    const q = p.advance();
    const next = p.peek();
    const chained = next.tag == .dot or next.tag == .arrow;
    const unwrap: ast.Unwrap = if (chained) words: {
        const field = p.peekAt(1);
        const name = if (field.tag == .ident) p.text(field) else "field";
        const fix = try p.diags.print("bind it with `let`, and leave in an `if` when it is null; after the `if`, read `y.{s}` (for a value to use when it is null, assign a `let` in each block of an `if` instead):", .{name});
        const detail = try p.diags.print("    let y = {s}\n    if y == null {{\n        return …\n    }}\n", .{p.source(e)});
        break :words .{ .message = try p.diags.print("there is no `?{s}`: an optional is tested for null before its fields are read", .{p.text(next)}), .fix = fix, .detail = detail };
    } else try p.guardWords("there is no `?` after a value: an `if` that tests for null returns `null`", e, "        return null\n", if (endsStatement(next.tag)) .value else .inner, "");
    return p.newExpr(e.start, q.end, .{ .question = .{ .operand = e, .at = q.start, .chained = chained, .unwrap = unwrap } });
}

/// Whether the `?` next is C's `c ? a : b` rather than Rust's `x?`: a `:` follows on its
/// line, outside brackets, before a `,` or the bracket that closes the one the `?` is in.
pub fn ternaryAhead(p: *Parser) bool {
    var depth: u32 = 0;
    var i = p.pos + 1;
    while (true) : (i += 1) switch (p.tokens[i].tag) {
        .colon => if (depth == 0) return true,
        .l_paren, .l_brace => depth += 1,
        .r_paren, .r_brace => {
            if (depth == 0) return false;
            depth -= 1;
        },
        .comma => if (depth == 0) return false,
        // Inside `( )` a newline is layout.
        .newline => if (p.paren_depth == 0) return false,
        .eof => return false,
        else => {},
    };
}

/// `c ? a : b`, read only for the fix of its error. A ternary in either value is
/// part of it, so a nested one gets the one error.
const Ternary = struct { cond: *const Expr, then: Branch, other: Branch };

const Branch = union(enum) { value: *const Expr, ternary: *const Ternary };

/// C's `cond ? a : b`, from the `?`. It is reported, and read as an expression with
/// an error. The fix assigns a `let` in each block of an `if`, or returns in each.
pub fn ternary(p: *Parser, cond: *const Expr) Error!*Expr {
    const q = p.peek();
    const t = try parseTernary(p, cond);
    const end = p.tokens[p.pos - 1].end;
    const whole = endsStatement(p.peek().tag);
    const into: ?Into = if (whole) (if (p.into) |i| (if (i.value_start == cond.start) i else null) else null) else null;
    var message: []const u8 = "there is no `c ? a : b`: a value that depends on a condition is a `let` assigned once in each block of an `if`";
    var fix: []const u8 = undefined;
    var lines: std.ArrayList(u8) = .empty;
    if (whole and p.return_value == cond.start) {
        message = "there is no `c ? a : b`: a value that depends on a condition is returned from each block of an `if`";
        fix = "return in each block of an `if`:";
        try ternaryLines(p, &lines, t, "    ", "return ");
    } else if (into) |i| {
        if (i.keyword) |keyword| {
            const mutable = std.mem.eql(u8, keyword, "var");
            const type_text = i.type_text orelse "…";
            const changes = if (mutable) try p.diags.print(" (if it changes later, keep the `var` and give it a starting value, as in `var {s}: {s} = …`)", .{ i.name, type_text }) else "";
            fix = try p.diags.print("{s}declare `{s}` with {s}its type and no value, then assign it in each block of an `if`{s}{s}:", .{
                if (mutable) "a `var` can't be declared without a value, so " else "",
                i.name,
                if (mutable) "`let`, " else "",
                changes,
                if (i.type_text == null) "; write the type in place of `…`" else "",
            });
            try lines.print(p.arena, "    let {s}: {s}\n", .{ i.name, type_text });
        } else {
            fix = try p.diags.print("assign `{s}` in each block of an `if`:", .{i.name});
        }
        try ternaryLines(p, &lines, t, "    ", try p.diags.print("{s} {s} ", .{ i.name, i.symbol }));
    } else {
        const src = p.src.text;
        const line_start = if (std.mem.lastIndexOfScalar(u8, src[0..cond.start], '\n')) |n| n + 1 else 0;
        const line_end = std.mem.indexOfScalarPos(u8, src, end, '\n') orelse src.len;
        const before = std.mem.trimStart(u8, src[line_start..cond.start], " \t");
        const after = std.mem.trimEnd(u8, src[end..line_end], " \t\r");
        if (before.len == 0 and after.len == 0 and p.paren_depth == 0) {
            // On a line of its own, each value is a statement.
            message = "there is no `c ? a : b`: an `if` chooses which of two statements runs";
            fix = "write an `if` with one in each block:";
            try ternaryLines(p, &lines, t, "    ", "");
        } else {
            fix = "declare `result` with its type and no value, assign it in each block of an `if`, then use it; write the type in place of `…`:";
            try lines.appendSlice(p.arena, "    let result: …\n");
            try ternaryLines(p, &lines, t, "    ", "result = ");
            try lines.print(p.arena, "    {s}result{s}\n", .{ before, after });
        }
    }
    try p.diags.addDetail(p.src, q.start, "ternary", message, fix, lines.items);
    return p.newExpr(cond.start, end, .bad);
}

/// The rest of `cond ? a : b`, from the `?`.
fn parseTernary(p: *Parser, cond: *const Expr) Error!*const Ternary {
    _ = p.advance();
    const then = try ternaryBranch(p);
    _ = try p.expect(.colon, "`:` after the value to use when the condition holds");
    const t = try p.arena.create(Ternary);
    t.* = .{ .cond = cond, .then = then, .other = try ternaryBranch(p) };
    return t;
}

fn ternaryBranch(p: *Parser) Error!Branch {
    const e = try p.parseDefault();
    if (p.peek().tag == .question and p.ternaryAhead()) return .{ .ternary = try parseTernary(p, e) };
    return .{ .value = e };
}

/// The `if` that replaces `t`, each line after `indent`, with `lead` before each value.
/// A ternary after `:` is an `else if`.
fn ternaryLines(p: *Parser, out: *std.ArrayList(u8), t: *const Ternary, indent: []const u8, lead: []const u8) Error!void {
    const inner = try p.diags.print("{s}    ", .{indent});
    try out.print(p.arena, "{s}if {s} {{\n", .{ indent, unparenthesised(p, t.cond) });
    var at = t;
    while (true) {
        try branchLines(p, out, at.then, inner, lead);
        switch (at.other) {
            .ternary => |next| {
                at = next;
                try out.print(p.arena, "{s}}} else if {s} {{\n", .{ indent, unparenthesised(p, next.cond) });
            },
            .value => {
                try out.print(p.arena, "{s}}} else {{\n", .{indent});
                try branchLines(p, out, at.other, inner, lead);
                return out.print(p.arena, "{s}}}\n", .{indent});
            },
        }
    }
}

fn branchLines(p: *Parser, out: *std.ArrayList(u8), b: Branch, indent: []const u8, lead: []const u8) Error!void {
    switch (b) {
        .value => |e| try out.print(p.arena, "{s}{s}{s}\n", .{ indent, lead, unparenthesised(p, e) }),
        .ternary => |t| try ternaryLines(p, out, t, indent, lead),
    }
}

/// The source of `e`, without the parentheses around it, if any.
fn unparenthesised(p: *Parser, e: *const Expr) []const u8 {
    return p.source(if (e.kind == .paren) e.kind.paren else e);
}

/// Zig's `x orelse y`, after the `orelse`, `op`. A value after it is a default, written
/// with `??`; a block, or a statement that leaves, is a test for null.
pub fn orElse(p: *Parser, e: *Expr, op: Token) Error!*Expr {
    const body, const braced = try p.parseElseBody();
    try p.noUnwrapWord(e, op, "unwrap", "there is no `orelse`", body, braced, if (endsStatement(p.peek().tag)) .value else .inner);
    return p.newExpr(e.start, p.tokens[p.pos - 1].end, .bad);
}
