//! Tokens to a syntax tree. On an error the parser reports it, skips to the end of the
//! statement (balancing braces, so a block it can't read is skipped whole) and goes on,
//! so one mistake gives one error: a `let`, `var` or `const` whose value it can't read
//! still declares its name, whose uses give none of their own.
//!
//! Subjects:
//! - `parser/declarations.zig` — Parse imports, named declarations, function signatures and tests.
//! - `parser/marks.zig` — Read declaration and member marks, their arguments, and export prefixes.
//! - `parser/types.zig` — Parse written types, including generic arguments, pointers and function
//!   types.
//! - `parser/statements.zig` — Parse blocks, bindings, assignments and control flow other than
//!   loops.
//! - `parser/loops.zig` — Parse loops, ranges and iteration headers.
//! - `parser/concurrency.zig` — Parse task groups, spawn, lock and hold.
//! - `parser/binary.zig` — Parse expression precedence from defaults and logic through arithmetic.
//! - `parser/unary.zig` — Parse unary operators and their operands.
//! - `parser/postfix.zig` — Parse calls, member access, indexing and type arguments on calls.
//! - `parser/primary.zig` — Parse expression atoms, including aggregate and numeric literals.
//! - `parser/functions.zig` — Parse anonymous and nested functions.
//! - `parser/strings.zig` — Read string and character literals, interpolation and format specs.
//! - `parser/recovery.zig` — Diagnose foreign syntax and read through it to avoid cascading errors.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const format = @import("format.zig");
const diag = @import("diag.zig");
const Type = @import("checked.zig").Type;
const literalType = @import("checker/helpers.zig").literalType;
const isOneOf = @import("checker/helpers.zig").isOneOf;
const mathName = @import("checker/habits/math.zig").mathName;
const indexSecond = @import("checker/tables.zig").indexSecond;
const Token = lexer.Token;
const Tag = lexer.Tag;
const Expr = ast.Expr;

pub const typedLiteral = @import("parser/primary.zig").typedLiteral;
const TypeNode = @import("parser/types.zig").TypeNode;
const isBinaryOperator = @import("parser/binary.zig").isBinaryOperator;

pub const Error = error{ Syntax, OutOfMemory };

/// How deep expressions, blocks and types may nest, counted as the parser reads them:
/// each operand inside another (a call's argument, a parenthesised operand, an operand
/// of a prefix operator), each block, each type inside another. Each level costs stack in
/// the parser and in every pass after it that recurses on the tree: an expression level
/// takes 30 to 34 KiB in a Debug compiler and about 11 KiB in an optimized one, a level of
/// `if` (two counted) about 53 KiB and 17 KiB. So the deepest file takes about half the
/// 64 MiB stack a command runs on (`fresh_stack`) in a Debug compiler, where 2000 levels
/// overflowed it. Written code nests a few dozen levels; code generated deeper names its
/// inner parts. A long run of one operator, as `a + b + c + …`, or of calls on one value,
/// as `b.add(1).add(2)…`, is read in a loop and counts once.
pub const max_depth = 1024;

/// Collect the inputs to body keys only when requested, or when indexing std.
pub threadlocal var collect_identifiers = false;

pub fn parse(arena: Allocator, src: *const diag.Source, diags: *diag.List) !ast.File {
    return parseIn(arena, src, (try lexer.tokenize(arena, src.text)).tokens, diags, .empty);
}

/// Parses a file of `std`'s own source, which may write the marks only `std` writes
/// (`#must_use`, `#used_up(…)`).
pub fn parseStd(arena: Allocator, src: *const diag.Source, diags: *diag.List) !ast.File {
    return parseStdTokens(arena, src, (try lexer.tokenize(arena, src.text)).tokens, diags);
}

pub fn parseStdTokens(arena: Allocator, src: *const diag.Source, tokens: []const Token, diags: *diag.List) !ast.File {
    var p: Parser = .{ .arena = arena, .src = src, .tokens = tokens, .diags = diags, .std_source = true };
    return p.parseFile();
}

/// Parses a file of `std`'s own source, `src.text` the text `entry` was made of at build
/// time (`std_index.zig`), without the bodies `entry` skips: each is read when a check needs
/// it (`pendingBody`). What the file holds besides its tree is the whole file's, from `entry`.
pub fn parseStdSkipping(arena: Allocator, src: *const diag.Source, entry: @import("std_index.zig").Entry, diags: *diag.List) !ast.File {
    const tokens = (try lexer.tokenizeSkipping(arena, src.text, entry.skips)).tokens;
    return parseSkipping(arena, src, tokens, entry, diags, true);
}

pub fn parseSkipping(arena: Allocator, src: *const diag.Source, tokens: []const Token, entry: @import("std_index.zig").Entry, diags: *diag.List, std_source: bool) !ast.File {
    var p: Parser = .{ .arena = arena, .src = src, .tokens = tokens, .diags = diags, .std_source = std_source, .skips = entry.skips };
    var file = try p.parseFile();
    std.debug.assert(p.next_skip == entry.skips.len);
    file.qualified = entry.qualified;
    file.identifiers = entry.identifiers;
    file.uses_c = entry.uses_c;
    file.names_lanes = entry.names_lanes;
    file.name_uses = entry.uses;
    return file;
}

/// Read a deferred body once. Only a successful whole parse with no declared habits
/// can supply a skip, so the imports and block kind suffice to restore its context.
pub fn pendingBody(arena: Allocator, src: *const diag.Source, pending: *ast.Fn.Pending, start: u32, end: u32, diags: *diag.List) error{OutOfMemory}!ast.Block {
    if (pending.read) |b| return b;
    const tokens = (try lexer.tokenizeSpan(arena, src.text, .{ pending.open, end })).tokens;
    const testing = pending.kind == .test_block;
    var p: Parser = .{ .arena = arena, .src = src, .tokens = tokens, .diags = diags, .std_source = src.in_std, .fn_start = if (testing) null else start };
    p.imports.items = @constCast(pending.imports);
    const kw: Token = .{ .tag = if (testing) .kw_test else .kw_fn, .start = start, .end = start };
    const read = switch (pending.kind) {
        .test_block => p.parseBlock(kw, "test", "`{` after the test's name"),
        .iterator => p.parseFnBlock(kw, "iterator", "`{` after the iterator's signature", false),
        .function, .place => p.parseFnBlock(kw, "function", "`{` after the function's signature", pending.kind == .place),
    };
    pending.read = read catch |err| switch (err) {
        error.Syntax => .{ .stmts = &.{}, .incomplete = true, .start = pending.open, .end = end },
        error.OutOfMemory => return error.OutOfMemory,
    };
    return pending.read.?;
}

/// Whether a name of `tokens`, of `text`, is a vector or a mask type, as `f32x8`
/// (`ast.File.names_lanes`).
fn namesLanes(text: []const u8, tokens: []const Token) bool {
    for (tokens) |t| {
        if (t.tag != .ident or t.end - t.start < 5 or t.end - t.start > 9) continue;
        const name = text[t.start..t.end];
        if (std.mem.indexOfScalar(u8, name, 'x') == null) continue;
        if (Type.fromName(name)) |ty| if (ty.isLanes()) return true;
    }
    return false;
}

/// Records the names before `::` (`ast.File.qualified`) in a file or an interpolation's
/// tokens. Inside brackets the parser skips newlines, so conservatively skip them here too.
fn qualifiedNames(arena: Allocator, text: []const u8, tokens: []const Token, out: *std.ArrayList(ast.Qualified)) !void {
    var prev: Tag = .eof;
    for (tokens, 0..) |t, i| {
        if (t.tag == .newline) continue;
        const after_colons = prev == .colon_colon;
        prev = t.tag;
        if (t.tag != .ident or after_colons) continue;
        var j = i + 1;
        while (tokens[j].tag == .newline) j += 1;
        if (tokens[j].tag != .colon_colon) continue;
        const head = text[t.start..t.end];
        if (!std.mem.eql(u8, head, "std")) {
            try out.append(arena, .{ .at = t.start, .module = head });
            continue;
        }
        j += 1;
        while (tokens[j].tag == .newline) j += 1;
        const second = tokens[j];
        if (second.tag != .ident) continue;
        j += 1;
        while (tokens[j].tag == .newline) j += 1;
        if (tokens[j].tag == .colon_colon)
            try out.append(arena, .{ .at = t.start, .module = try std.mem.concat(arena, u8, &.{ "std::", text[second.start..second.end] }) });
    }
}

/// The explicit imports that may bring more source files into a partial build.
/// The full parse reports errors once the input modules are known.
pub fn explicitImports(arena: Allocator, src: *const diag.Source, tokens: []const Token) ![]const ast.Import {
    var discard: diag.List = .{ .arena = arena };
    var p: Parser = .{ .arena = arena, .src = src, .tokens = tokens, .diags = &discard };
    var imports: std.ArrayList(ast.Import) = .empty;
    for (tokens, 0..) |token, i| {
        if (token.tag != .kw_import) continue;
        p.pos = i;
        const imp = p.parseImport() catch |err| switch (err) {
            error.Syntax => continue,
            error.OutOfMemory => return err,
        };
        try imports.append(arena, imp);
    }
    return imports.items;
}

/// Parses a file of a module whose files declare the types named after the habits in
/// `declared` (see `declaredHabits`).
pub fn parseIn(arena: Allocator, src: *const diag.Source, tokens: []const Token, diags: *diag.List, declared: Habits) !ast.File {
    var p: Parser = .{ .arena = arena, .src = src, .tokens = tokens, .diags = diags, .declared = declared };
    return p.parseFile();
}

/// The `let` or `var` that `tokens`, of `src`, start with, as a fix writes one
/// (`checker/typed_locals.zig`, `typeFixes`); what follows it is not read. Null where they
/// don't start with one, or it has an error.
pub fn parseLocalAlone(arena: Allocator, src: *const diag.Source, tokens: []const Token, diags: *diag.List) !?ast.Local {
    if (tokens.len == 0 or (tokens[0].tag != .kw_let and tokens[0].tag != .kw_var)) return null;
    for (tokens) |t| if (t.tag == .invalid) return null;
    const before = diags.items.items.len;
    var p: Parser = .{ .arena = arena, .src = src, .tokens = tokens, .diags = diags };
    const l = p.parseLocal() catch |err| switch (err) {
        error.Syntax => return null,
        else => |e| return e,
    };
    return if (diags.items.items.len > before) null else l;
}

/// The names whose uses with type arguments are read as the habits of Rust, `Box<T>`,
/// `Option<T>` and `Result<T, E>`, so no type can take one (design/generics.md).
pub const Habit = enum { Box, Option, Result, Pin };

pub const Habits = std.EnumSet(Habit);

/// The habits that `tokens`, a file's, declare a struct, an enum or an interface of. Such a
/// declaration has its error, and the module's uses of the name are read as its type, so
/// they give no second one.
pub fn declaredHabits(text: []const u8, tokens: []const Token) Habits {
    var found: Habits = .empty;
    for (tokens[0..tokens.len -| 1], tokens[@min(1, tokens.len)..]) |kw, name| {
        const decl = kw.tag == .kw_struct or kw.tag == .kw_enum or (kw.tag == .ident and std.mem.eql(u8, text[kw.start..kw.end], "type")) or (kw.tag == .keyword and std.mem.eql(u8, text[kw.start..kw.end], "interface"));
        if (decl and name.tag == .ident) if (std.meta.stringToEnum(Habit, text[name.start..name.end])) |h| found.insert(h);
    }
    return found;
}

pub const Parser = struct {
    arena: Allocator,
    src: *const diag.Source,
    tokens: []const Token,
    pos: usize = 0,
    diags: *diag.List,
    /// The file is `std`'s own source, which may write the marks only `std` writes.
    std_source: bool = false,
    /// The habits the module declares types of, whose uses with type arguments are read as
    /// those types.
    declared: Habits = .empty,
    /// Inside `( )` a newline doesn't end the statement, so `peek` skips it.
    paren_depth: u32 = 0,
    /// The levels of nesting the parser is inside (`max_depth`).
    depth: u32 = 0,
    /// The statement or declaration being read has had its error for nesting too deep,
    /// so the levels it skips past, as the block after a condition, give none of their own.
    deep_reported: bool = false,
    /// Advances when recovery loses statements, even in a nested block.
    skipped_statements: u32 = 0,
    /// The declaration being read follows `export`; in its body, an `export fn`'s
    /// parameters, whose `void *` a cast's fix declares as what C passes (`castFix`).
    exporting: bool = false,
    export_params: []const ast.Param = &.{},
    /// Set by a `break` in the body of the loop being read; null outside a loop body.
    loop_has_break: ?*bool = null,
    /// The new names the loop repairs gave their counters in the function `fn_start`
    /// (`loop_habits.counterName`).
    counter_names: struct { in: ?u32 = null, names: std.ArrayList([]const u8) = .empty } = .{},
    /// The name of the field whose type is being read, so a pointer or a box written there
    /// can be read as `indirect`, and its fix can write the field.
    field: ?[]const u8 = null,
    /// The type parameters of the enclosing functions (see `localFn`).
    type_params: []const ast.TypeParam = &.{},
    /// The start of the top-level function whose body is being read (see `ast.Fn.local`).
    fn_start: ?u32 = null,
    /// Set when the type of the field being read was written as a pointer, a reference, a
    /// box or `?indirect`, which have had their error. The field is read as `indirect`, so
    /// a type that holds itself through it gives no second error.
    field_indirect: bool = false,
    /// Where the current field had an optional `indirect` error, for its checker fix.
    field_optional_indirect: ?u32 = null,
    /// Where the type being read is written, other than a field's, for the error of an
    /// `own` in it: a return type, or the type of a local, `local` naming it as in `let x`.
    type_place: union(enum) { other, ret, local: []const u8 } = .other,
    /// Whether the type being read is inside a `*T` or after `as`, whose error's edit rewrites
    /// all of it, so a `*` inside it reports nothing of its own (see `typePrefix`).
    in_star: bool = false,
    /// Whether the header of an `if`, a `for` or a `match` is being read, outside any
    /// brackets. There `Name{}` is a name and an empty block, so an empty literal needs
    /// parentheses.
    in_header: bool = false,
    /// The raw string reported as Python's `r"…\"…"` (`pythonRaw`), whose line's other
    /// syntax errors it explains.
    python_raw: ?u32 = null,
    /// The last chain of bitwise operators reported as mixed, as `a | b & c`, which an
    /// operator after it, as `| x`, extends: its error's fix names the whole chain.
    chain: ?Chain = null,
    /// Whether a pattern of an arm is being read. There a literal's fields bind names, as in
    /// `Shape.Rect{ w: w, h: _ }`, and a `..` after them is read for the checker to report.
    in_pattern: bool = false,
    /// The reserved words a binding in scope was refused for (`reserved-word`), read as its
    /// name where it is used (`refusedNext`), so a use has no error of its own. A block, a
    /// `for`, a function and a top-level declaration drop those declared in them.
    refused: std.ArrayList([]const u8) = .empty,
    /// The `let`, `var` or assignment whose value is being read, so an error in a value
    /// that is the whole of it can name the local or the place in its fix.
    into: ?Into = null,
    /// Where the value of the `return` being read starts, so an error in a value that is
    /// the whole of it can return in its fix.
    return_value: ?u32 = null,
    /// The innermost function declares a writable result.
    returns_place: bool = false,
    /// Imports read before the declaration being parsed, also visible in interpolations.
    imports: std.ArrayList(ast.Import) = .empty,
    /// What the file's `ast.File` holds besides its imports and declarations, gathered as
    /// it is read. One field, so the parser of a `${…}` carries all of it (see `subExpr`).
    found: Found = .{},
    /// The `...` after each argument of the call being read, Go's spread as `sum(xs...)`,
    /// each reported once the call is read (`parseArgs`); null outside a call's arguments.
    spreads: ?*std.ArrayList(Spread) = null,
    /// The bodies the tokens skip (`parseStdSkipping`), and how many of them the declarations
    /// read so far have.
    skips: []const [2]u32 = &.{},
    next_skip: usize = 0,

    pub const Spread = struct { arg: *const Expr, dots: Token };

    const Found = struct {
        /// The functions declared inside a body, each reported, and read as declared at the
        /// top level, so their names and their bodies are still checked.
        hoisted: std.ArrayList(ast.Decl) = .empty,
        /// The offset of each `debug_print` statement read so far.
        debug_prints: std.ArrayList(u32) = .empty,
        /// Whether a `c::` name has been read, in a value or a type.
        uses_c: bool = false,
        /// Whether a vector or a mask type is named (`ast.File.names_lanes`).
        names_lanes: bool = false,
        identifiers: std.ArrayList([2]u32) = .empty,
        qualified: std.ArrayList(ast.Qualified) = .empty,
        constant_shaped_types: std.ArrayList(u32) = .empty,
        cast_targets: std.ArrayList(ast.Name) = .empty,
        range_draws: std.ArrayList(ast.RangeDraw) = .empty,
        anon_errors: std.ArrayList(*ast.Anon.Reported) = .empty,
        if_lets: std.ArrayList(*ast.Match.IfLet) = .empty,
        drain_ranges: std.ArrayList(ast.DrainRange) = .empty,
        powers: std.ArrayList(ast.Power) = .empty,
        counters: std.ArrayList(ast.Counter) = .empty,
        erred: std.ArrayList(ast.Name) = .empty,
    };

    pub const Into = struct {
        /// `let` or `var`; null for an assignment.
        keyword: ?[]const u8,
        /// The local's name, or the place assigned, as written.
        name: []const u8,
        /// The local's type, if it is written.
        type_text: ?[]const u8 = null,
        /// The operator of an assignment, as `=` or `+=`.
        symbol: []const u8 = "=",
        value_start: u32,
    };

    pub fn peek(p: *Parser) Token {
        if (p.paren_depth > 0) {
            while (p.tokens[p.pos].tag == .newline) p.pos += 1;
        }
        return p.tokens[p.pos];
    }

    pub fn peekNext(p: *Parser) Token {
        _ = p.peek();
        return p.tokens[@min(p.pos + 1, p.tokens.len - 1)];
    }

    pub fn advance(p: *Parser) Token {
        const t = p.peek();
        if (t.tag != .eof) p.pos += 1;
        return t;
    }

    pub fn text(p: *Parser, t: Token) []const u8 {
        return p.src.text[t.start..t.end];
    }

    pub fn isWord(p: *Parser, t: Token, word: []const u8) bool {
        return t.tag == .ident and std.mem.eql(u8, p.text(t), word);
    }

    /// Whether the next token is a reserved word a binding in scope was refused for, read
    /// here as its name: a word that starts a form of its own, as `match` or `for`, only
    /// where a name is all that can stand, as in `match.start`, `match == null` or
    /// `return match`; `return`, `break` and `continue` stand alone, so not before the end
    /// of a line or a block.
    pub fn refusedNext(p: *Parser) bool {
        const t = p.peek();
        if (!lexer.isReserved(t.tag)) return false;
        for (p.refused.items) |w| {
            if (std.mem.eql(u8, w, p.text(t))) break;
        } else return false;
        return switch (t.tag) {
            .keyword, .kw_test, .kw_true, .kw_false, .kw_null, .kw_panic => true,
            else => switch (p.tokens[p.pos + 1].tag) {
                .dot, .equal, .r_paren, .r_bracket, .comma => true,
                .newline, .r_brace, .eof => t.tag != .kw_return and t.tag != .kw_break and t.tag != .kw_continue,
                else => |tag| isBinaryOperator(tag) or ast.BinOp.fromAssignmentToken(tag) != null,
            },
        };
    }

    /// Whether `t` is the reserved word `word`, one with no tag of its own, as `export`.
    pub fn isKeyword(p: *Parser, t: Token, word: []const u8) bool {
        return t.tag == .keyword and std.mem.eql(u8, p.text(t), word);
    }

    /// How a token is named in "found ..." messages.
    pub fn describe(p: *Parser, t: Token) ![]const u8 {
        return switch (t.tag) {
            .newline => "the end of the line",
            .eof => "the end of the file",
            else => p.diags.print("`{s}`", .{p.text(t)}),
        };
    }

    pub fn report(p: *Parser, offset: u32, name: []const u8, message: []const u8, fix: ?[]const u8) !void {
        if (std.mem.eql(u8, name, "syntax") and try p.pythonRaw(offset)) return;
        try p.diags.add(p.src, offset, name, message, fix);
    }

    /// Reports an error whose fix, `fix` in words, writes `code` in place of the bytes
    /// `span`; words alone where `code` leaves a part to the writer (`…`).
    pub fn reportPiece(p: *Parser, offset: u32, name: []const u8, message: []const u8, fix: []const u8, span: [2]u32, code: []const u8) !void {
        if (std.mem.indexOf(u8, code, "…") != null) return p.report(offset, name, message, fix);
        try p.diags.addEdit(p.src, offset, name, message, fix, try p.arena.dupe(diag.Piece, &.{.{ .start = span[0], .end = span[1], .text = code }}));
    }

    /// The text of the type `node`, which has `depth` `?` before it in the source, without
    /// them: what a fix writes in place of the rest.
    pub fn typeAfter(p: *Parser, node: *TypeNode, depth: usize) ![]const u8 {
        const d = node.depth;
        defer node.depth = d;
        node.depth -= @intCast(depth);
        return node.text(p.arena);
    }

    /// The end of the last token read.
    pub fn lastEnd(p: *Parser) u32 {
        return p.tokens[p.pos - 1].end;
    }

    /// Reports an error whose fix writes `code` in place of the bytes `span`, "write `…`",
    /// with `note` after it (see `diag.Diagnostic.edit`).
    pub fn reportEdit(p: *Parser, offset: u32, name: []const u8, message: []const u8, span: [2]u32, code: []const u8, note: []const u8) !void {
        try p.diags.addEdit(p.src, offset, name, message, try p.diags.print("write `{s}`{s}", .{ code, note }), try p.arena.dupe(diag.Piece, &.{.{ .start = span[0], .end = span[1], .text = code }}));
    }

    /// Reports `dots`, the `...` of `<...Args>`, a pack's habit: there are no packs
    /// (design/generics.md, Alternatives considered).
    pub fn noPack(p: *Parser, dots: Token) !void {
        const next = p.peek();
        const name = if (next.tag == .ident) p.text(next) else "Args";
        try p.report(dots.start, "pack", try p.diags.print("there are no packs, as `...{s}`: a callback gets no arguments passed beside it, so a call always shows the call that runs", .{name}), ast.pack_take_fix);
    }

    pub fn fail(p: *Parser, offset: u32, message: []const u8, fix: ?[]const u8) Error {
        try p.report(offset, "syntax", message, fix);
        return error.Syntax;
    }

    /// Reports `t`, a string left open at the end of its line. The lines after it are most
    /// likely more of its text, read as code, so no error after it in the file is shown
    /// (`diag.Diagnostic.hides_rest`).
    pub fn openString(p: *Parser, t: Token) Error {
        const written = p.text(t);
        if (try p.pythonRaw(t.start)) return error.Syntax;
        if (lexer.isRaw(written)) {
            const fence = try lexer.closingFence(p.arena, written);
            try p.report(t.start, "syntax", try p.diags.print("this raw string has no closing `{s}`: a raw string on one line ends on the line it starts on, and the errors after it in this file show once it is closed", .{fence}), try p.diags.print("close it on this line with `{s}`; for text of several lines, open it with `r\"\"\"` at the end of a line", .{fence}));
        } else try p.report(t.start, "syntax", "this string has no closing `\"`: an ordinary string ends on the line it starts on, and the errors after it in this file show once it is closed", "close it on this line; for text of several lines, use a `\"\"\"` fence or write `\\n` as in `\"one\\ntwo\"`");
        p.diags.items.items[p.diags.items.items.len - 1].hides_rest = true;
        return error.Syntax;
    }

    pub fn expect(p: *Parser, tag: Tag, what: []const u8) Error!Token {
        const t = p.peek();
        if (tag == .string and t.tag == .foreign_string) {
            try p.foreignString(t);
            return error.Syntax;
        }
        if (t.tag != tag) return p.fail(t.start, try p.diags.print("expected {s}, found {s}", .{ what, try p.describe(t) }), null);
        return p.advance();
    }

    pub fn skipNewlines(p: *Parser) void {
        while (p.tokens[p.pos].tag == .newline) p.pos += 1;
    }

    /// Reports the `what` at `at`, one level past `max_depth`.
    pub fn tooDeep(p: *Parser, at: u32, what: enum { expression, block, type }) !void {
        if (p.deep_reported) return;
        p.deep_reported = true;
        try p.report(at, "nesting", try p.diags.print("this {s} is nested more than {d} levels deep, counting the expressions, blocks and types around it", .{ @tagName(what), max_depth }), switch (what) {
            .expression => "work out the inner values first, each named with `let`, or in functions of their own",
            .block => "move the inner blocks into functions of their own",
            .type => "name an inner part of it with a `type` alias at the top of the file, as in `type Inner = …`",
        });
    }

    /// The operand that starts at the next token, one level past `max_depth`: reported, and
    /// skipped to the `,`, the bracket or the end of the statement after it, as a value
    /// with an error. Each level outside it then reads on, so its brackets close it.
    pub fn tooDeepOperand(p: *Parser) Error!*Expr {
        const start = p.peek().start;
        try p.tooDeep(start, .expression);
        return p.newExpr(start, p.skipNested(true) orelse start, .bad);
    }

    /// A statement read inside another's line, as the one after Go's `defer` or the `return`
    /// of `a ?? return b`: a level deeper, as an operand is, so a chain of them is nesting.
    pub fn innerStmt(p: *Parser) Error!ast.Stmt {
        if (p.depth == max_depth) return .{ .expr = try p.tooDeepOperand() };
        p.depth += 1;
        defer p.depth -= 1;
        return p.parseStmtBody();
    }

    /// The type that starts at the next token, one level past `max_depth`: reported, and
    /// skipped with the types around it, to the bracket or the end of the statement after
    /// them, where reading goes on past the declaration or the statement that holds them.
    pub fn tooDeepType(p: *Parser) Error {
        try p.tooDeep(p.peek().start, .type);
        _ = p.skipNested(false);
        return error.Syntax;
    }

    /// Skips to the `)`, `]` or `}` of a bracket opened before the next token, the end of the
    /// statement, or with `items` a `,` between items; in a header, the `{` of its body.
    /// Gives the end of the last token skipped.
    fn skipNested(p: *Parser, items: bool) ?u32 {
        var end: ?u32 = null;
        var depth: u32 = 0;
        while (true) : (p.pos += 1) {
            const t = p.tokens[p.pos];
            switch (t.tag) {
                .eof => break,
                .l_paren, .l_bracket => depth += 1,
                .l_brace => if (depth == 0 and p.in_header) break else {
                    depth += 1;
                },
                .r_paren, .r_bracket, .r_brace => {
                    if (depth == 0) break;
                    depth -= 1;
                },
                .comma => if (depth == 0 and items) break,
                .newline => if (depth == 0 and p.paren_depth == 0) break,
                else => {},
            }
            end = t.end;
        }
        return end;
    }

    /// The block whose `{` is `open`, just read, one level past `max_depth`: reported, and
    /// skipped past its `}` as a block that lost its statements.
    pub fn tooDeepBlock(p: *Parser, open: Token) Error!ast.Block {
        try p.tooDeep(open.start, .block);
        p.skipped_statements += 1;
        var depth: u32 = 0;
        while (true) : (p.pos += 1) {
            const t = p.tokens[p.pos];
            switch (t.tag) {
                .eof => return .{ .stmts = &.{}, .incomplete = true, .start = open.start, .end = t.start },
                .l_brace => depth += 1,
                .r_brace => if (depth == 0) {
                    p.pos += 1;
                    return .{ .stmts = &.{}, .incomplete = true, .start = open.start, .end = t.start };
                } else {
                    depth -= 1;
                },
                else => {},
            }
        }
    }

    /// Skips to the start of the next line. A `{` on the way is skipped with its block.
    /// Stops before a `}` that closes an enclosing block.
    pub fn skipStatement(p: *Parser) void {
        p.skipped_statements += 1;
        p.paren_depth = 0;
        var depth: u32 = 0;
        while (true) {
            const t = p.tokens[p.pos];
            switch (t.tag) {
                .eof => return,
                .l_brace => depth += 1,
                .r_brace => {
                    if (depth == 0) return;
                    depth -= 1;
                },
                .newline => if (depth == 0) {
                    p.pos += 1;
                    return;
                },
                else => {},
            }
            p.pos += 1;
        }
    }

    /// Skips to the end of the line, and stops before the newline, or before a `}` that
    /// closes an enclosing block. A `{` on the way is skipped with its block.
    pub fn skipRestOfLine(p: *Parser) void {
        var depth: u32 = 0;
        while (true) : (p.pos += 1) switch (p.tokens[p.pos].tag) {
            .eof => return,
            .l_brace => depth += 1,
            .r_brace => {
                if (depth == 0) return;
                depth -= 1;
            },
            .newline => if (depth == 0) return,
            else => {},
        };
    }

    /// A statement ends at a newline, or before the `}` that closes its block.
    pub fn endStatement(p: *Parser) !void {
        while (true) {
            const t = p.peek();
            switch (t.tag) {
                .newline => {
                    _ = p.advance();
                    return;
                },
                .r_brace, .eof => return,
                .semicolon => {
                    try p.report(t.start, "syntax", "a statement ends at the end of its line; there is no `;`", "remove the `;`");
                    _ = p.advance();
                },
                else => {
                    const fix: ?[]const u8 = if (t.tag == .kw_let or t.tag == .kw_var or t.tag == .kw_return or t.tag == .kw_panic or t.tag == .ident) "put each statement on a line of its own" else null;
                    try p.report(t.start, "syntax", try p.diags.print("expected the end of the line, found {s}", .{try p.describe(t)}), fix);
                    p.skipStatement();
                    return;
                },
            }
        }
    }

    /// Records what `ast.File` takes from the tokens, not the tree, of `tokens`: the names
    /// before `::` and whether a vector or a mask type is named. Called on the file's tokens
    /// and on those of each `${…}`, lexed apart (`strings.zig`), so a name there counts.
    pub fn scanNames(p: *Parser, tokens: []const Token) !void {
        if (collect_identifiers and p.skips.len == 0) for (tokens) |t| {
            if (t.tag == .ident) try p.found.identifiers.append(p.arena, .{ t.start, t.end });
        };
        try qualifiedNames(p.arena, p.src.text, tokens, &p.found.qualified);
        if (!p.found.names_lanes) p.found.names_lanes = namesLanes(p.src.text, tokens);
    }

    /// Takes the reserved words a top-level function or constant is named, which
    /// `parseDeclName` reports where it reads them, as refused for the whole file, so a
    /// use in any function, before the declaration too, reads as that name. Not Zig's
    /// `const Self = @This()`: `Self` keeps its own meaning in the functions.
    fn refuseTopLevel(p: *Parser) !void {
        var depth: usize = 0;
        for (p.tokens[0..p.tokens.len -| 2], 0..) |t, i| switch (t.tag) {
            .l_brace => depth += 1,
            .r_brace => depth -|= 1,
            else => {
                const name = p.tokens[i + 1];
                if (depth > 0 or !lexer.isReserved(name.tag) or p.isKeyword(name, "Self")) continue;
                const after = p.tokens[i + 2].tag;
                const named = if (t.tag == .kw_fn) after == .l_paren or after == .less else (t.tag == .kw_let or t.tag == .kw_var or p.isKeyword(t, "const")) and (after == .colon or after == .equal);
                if (named) try p.refused.append(p.arena, p.text(name));
            },
        };
    }

    fn parseFile(p: *Parser) !ast.File {
        // A fenced string takes the rest of the file. Diagnose its fence before any
        // missing `)`, `}` or other syntax it swallowed.
        if (p.tokens.len >= 2) {
            const last = p.tokens[p.tokens.len - 2];
            if (last.tag == .unterminated_fenced_string) {
                const written = p.text(last);
                const fence = try lexer.closingFence(p.arena, written);
                try p.report(last.start, "syntax", try p.diags.print("this string has no closing `{s}`", .{fence}), try p.diags.print("close it with `{s}`; for text over several lines, put the closing fence on its own line", .{fence}));
                return .{ .imports = &.{}, .decls = &.{} };
            }
            if (last.tag == .foreign_string and last.end == p.src.text.len and lexer.foreignString(p.text(last), 0).?.close == null) {
                try p.foreignString(last);
                return .{ .imports = &.{}, .decls = &.{} };
            }
        }
        var decls: std.ArrayList(ast.Decl) = .empty;
        var seen_decl = false;
        // The first declaration `pub` was written before, which the next one read is.
        var public: ?usize = null;
        // The marks read since the last declaration, which go on the next one read, which
        // is the declaration at `marked`.
        var marks: std.ArrayList(ast.Mark) = .empty;
        var marked: usize = 0;
        try p.refuseTopLevel();
        const top_refused = p.refused.items.len;
        while (true) {
            p.deep_reported = false;
            // A parameter's refused name is the function's alone.
            p.refused.shrinkRetainingCapacity(top_refused);
            if (public) |k| for (decls.items[k..]) |*d| setPublic(d);
            public = null;
            if (marks.items.len > 0 and decls.items.len > marked) {
                try p.attachMarks(&decls.items[marked], marks.items);
                marks = .empty;
            }
            p.skipNewlines();
            if (p.peek().tag == .hash) {
                seen_decl = true;
                const mark = p.parseMark() catch |err| switch (err) {
                    error.Syntax => {
                        p.skipStatement();
                        continue;
                    },
                    else => |e| return e,
                };
                if (marks.items.len == 0) marked = decls.items.len;
                try marks.append(p.arena, mark);
                continue;
            }
            try p.unsafePrefix();
            try p.asyncPrefix();
            if (p.peek().tag == .keyword and std.mem.eql(u8, p.text(p.peek()), "pub")) {
                if (try p.pubPrefix()) public = decls.items.len;
                p.skipNewlines();
                try p.unsafePrefix();
                try p.asyncPrefix();
            }
            // `export`, or a habit read as it, before the function it marks.
            var exported: ?u32 = null;
            if (try p.exportPrefix()) |e| {
                exported = e.at;
                if (e.public) public = decls.items.len;
            }
            const t = p.peek();
            const decl_at = p.pos;
            const reported = p.diags.items.items.len;
            if (t.tag == .ident and std.mem.eql(u8, p.text(t), "use") and p.peekNext().tag == .ident) {
                if (seen_decl) try p.report(t.start, "import-placement", "an `import` must come before everything else in the file", "move it to the top of the file, with the other imports");
                if (try p.useHabit()) |imp| try p.imports.append(p.arena, imp);
                continue;
            }
            if (t.tag == .keyword and std.mem.eql(u8, p.text(t), "interface")) {
                seen_decl = true;
                const decl = p.parseInterface() catch |err| switch (err) {
                    error.Syntax => {
                        try p.erredDecl(decl_at, reported);
                        p.skipStatement();
                        continue;
                    },
                    else => |e| return e,
                };
                try decls.append(p.arena, decl);
                continue;
            }
            if (p.isWord(t, "builtin") and (p.peekNext().tag == .ident or p.peekNext().tag == .question)) {
                seen_decl = true;
                const decl = p.parseBuiltin() catch |err| switch (err) {
                    error.Syntax => {
                        p.skipStatement();
                        continue;
                    },
                    else => |e| return e,
                };
                try decls.append(p.arena, decl);
                continue;
            }
            if (p.isWord(t, "type")) {
                seen_decl = true;
                const decl = p.parseAlias() catch |err| switch (err) {
                    error.Syntax => {
                        try p.erredDecl(decl_at, reported);
                        p.skipStatement();
                        if (p.peek().tag == .r_brace) _ = p.advance();
                        continue;
                    },
                    else => |e| return e,
                };
                try decls.append(p.arena, decl);
                continue;
            }
            // `const`, and `let` or `var` read as one, which is reported.
            if (t.tag == .kw_let or t.tag == .kw_var or (t.tag == .keyword and std.mem.eql(u8, p.text(t), "const"))) {
                seen_decl = true;
                var decl = p.parseConst() catch |err| switch (err) {
                    error.Syntax => {
                        try p.erredDecl(decl_at, reported);
                        p.skipStatement();
                        continue;
                    },
                    else => |e| return e,
                };
                decl.@"const".exported = exported;
                try decls.append(p.arena, decl);
                continue;
            }
            if (p.isKeyword(t, "iterator")) {
                seen_decl = true;
                const decl = p.parseIterator() catch |err| switch (err) {
                    error.Syntax => {
                        try p.erredDecl(decl_at, reported);
                        p.skipStatement();
                        continue;
                    },
                    else => |e| return e,
                };
                try decls.append(p.arena, decl);
                // An iterator has no C signature: C can't call it.
                if (exported) |at| try p.report(at, "iterator-export", try p.diags.print("an iterator has no C signature: `{s}` gives its items to a `for` loop, and C has no such loop", .{decl.func.name.text}), "remove `export`, and write an `export fn` that loops over it and gives C what it needs, as a count or a list");
                continue;
            }
            if (try p.declHabit(t)) {
                seen_decl = true;
                continue;
            }
            if (p.isWord(t, "package") and p.peekNext().tag == .ident) {
                try p.packageLine(t);
                continue;
            }
            // Go's `func` and JavaScript's `function`, reported and read as `fn`.
            const fn_word = p.fnWordAt(t);
            if (fn_word) try p.fnWord(t);
            const tag: Tag = if (fn_word) .kw_fn else t.tag;
            switch (tag) {
                .eof => break,
                .kw_import => {
                    if (seen_decl) try p.report(t.start, "import-placement", "an `import` must come before everything else in the file", "move it to the top of the file, with the other imports");
                    const imp = p.parseImport() catch |err| switch (err) {
                        error.Syntax => {
                            p.skipStatement();
                            continue;
                        },
                        else => |e| return e,
                    };
                    try p.imports.append(p.arena, imp);
                },
                .kw_test, .kw_fn, .kw_struct, .kw_enum => {
                    seen_decl = true;
                    p.exporting = exported != null;
                    defer p.exporting = false;
                    const decl: ast.Decl = (switch (tag) {
                        .kw_test => p.parseTest(),
                        .kw_fn => p.parseFn(),
                        .kw_struct => p.parseStruct(),
                        else => p.parseEnum(),
                    }) catch |err| switch (err) {
                        error.Syntax => {
                            try p.erredDecl(decl_at, reported);
                            p.skipStatement();
                            continue;
                        },
                        else => |e| return e,
                    };
                    try decls.append(p.arena, decl);
                    if (exported) |at| switch (decls.items[decls.items.len - 1]) {
                        .func => |*f| try p.markExported(f, at),
                        .@"struct" => |*st| try p.markExportedStruct(st, at),
                        else => {},
                    };
                },
                else => {
                    seen_decl = true;
                    if (t.tag == .keyword) if (notBuiltPrefix(p.text(t))) |what| {
                        // The declaration after it is still read.
                        try p.report(t.start, "not-built", what, try p.diags.print("remove `{s}`", .{p.text(t)}));
                        _ = p.advance();
                        continue;
                    };
                    try p.report(t.start, "syntax", try p.diags.print("expected `import`, `struct`, `enum`, `interface`, `const`, `fn`, `iterator` or `test`, found {s}", .{try p.describe(t)}), "only `import` lines, structs, enums, interfaces, constants, functions, iterators and `test` blocks can be at the top of a file");
                    p.skipStatement();
                    // A stray `}` would stop the skip without moving.
                    if (p.peek().tag == .r_brace) _ = p.advance();
                },
            }
        }
        if (public) |k| for (decls.items[k..]) |*d| setPublic(d);
        if (marks.items.len > 0) {
            try p.attachMarks(if (decls.items.len > marked) &decls.items[marked] else null, marks.items);
        }
        try decls.appendSlice(p.arena, p.found.hoisted.items);
        // An invalid header is not a second declaration or an empty body to check.
        var i: usize = 0;
        while (i < decls.items.len) {
            const d = decls.items[i];
            if (d == .func and d.func.bodyless) {
                if (p.std_source and d.func.isCompiler()) {
                    i += 1;
                    continue;
                }
                // The mark already told a user package why its stub is invalid.
                if (!d.func.isCompiler()) try p.bodyless(d.func, decls.items);
                _ = decls.orderedRemove(i);
            } else i += 1;
        }
        // Interpolation lists come first, in parse order rather than token order.
        const interpolated = p.found.identifiers.items.len != 0;
        try p.scanNames(p.tokens);
        if (interpolated) std.mem.sort([2]u32, p.found.identifiers.items, {}, struct {
            fn before(_: void, a: [2]u32, b: [2]u32) bool {
                return a[0] < b[0];
            }
        }.before);
        return .{ .imports = p.imports.items, .decls = decls.items, .debug_prints = p.found.debug_prints.items, .uses_c = p.found.uses_c, .names_lanes = p.found.names_lanes, .qualified = p.found.qualified.items, .identifiers = p.found.identifiers.items, .constant_shaped_types = p.found.constant_shaped_types.items, .cast_targets = p.found.cast_targets.items, .range_draws = p.found.range_draws.items, .anon_errors = p.found.anon_errors.items, .drain_ranges = p.found.drain_ranges.items, .powers = p.found.powers.items, .counters = p.found.counters.items, .if_lets = p.found.if_lets.items, .erred = p.found.erred.items };
    }

    /// Records the name of the declaration whose keyword is token `at`, which failed to
    /// parse after the diagnostics were `reported` long: its error is the one a use of the
    /// name needs (`ast.File.erred`), so a name is recorded only beside an error. A test
    /// names nothing a use could write, and a function attached to a type, `fn Point.new`,
    /// `fn Box<T>.new` or the habit `fn Point::new`, no declaration of its own.
    fn erredDecl(p: *Parser, at: usize, reported: usize) !void {
        if (p.diags.items.items.len == reported or p.tokens[at].tag == .kw_test) return;
        if (at + 1 >= p.tokens.len or p.tokens[at + 1].tag != .ident) return;
        var k = at + 2;
        // Past the type parameters, `<T: std::Clone>`, on the header's line.
        if (k < p.tokens.len and p.tokens[k].tag == .less) {
            var depth: usize = 0;
            while (k < p.tokens.len) : (k += 1) switch (p.tokens[k].tag) {
                .less => depth += 1,
                .greater => {
                    depth -= 1;
                    if (depth == 0) {
                        k += 1;
                        break;
                    }
                },
                .newline, .eof, .l_brace => break,
                else => {},
            };
        }
        if (k < p.tokens.len and (p.tokens[k].tag == .dot or p.tokens[k].tag == .colon_colon)) return;
        const name = p.tokens[at + 1];
        try p.found.erred.append(p.arena, .{ .text = p.text(name), .start = name.start });
    }

    /// The offset of the end of the line the next token is on.
    pub fn lineEnd(p: *Parser) u32 {
        const from = p.peek().start;
        return @intCast(std.mem.indexOfScalarPos(u8, p.src.text, from, '\n') orelse p.src.text.len);
    }

    /// Skips to just past the `}` that closes the braces the parser is inside.
    pub fn skipPastClose(p: *Parser) void {
        p.paren_depth = 0;
        var depth: u32 = 0;
        while (true) {
            const t = p.tokens[p.pos];
            switch (t.tag) {
                .eof => return,
                .l_brace => depth += 1,
                .r_brace => {
                    if (depth == 0) {
                        p.pos += 1;
                        return;
                    }
                    depth -= 1;
                },
                else => {},
            }
            p.pos += 1;
        }
    }

    /// The token `n` places after the next one, skipping newlines, for a look ahead inside
    /// `( )`.
    pub fn peekAt(p: *Parser, n: usize) Token {
        var i = p.pos;
        var left = n;
        while (true) {
            while (p.tokens[i].tag == .newline) i += 1;
            if (left == 0 or p.tokens[i].tag == .eof) return p.tokens[i];
            i += 1;
            left -= 1;
        }
    }

    pub fn simpleName(name: []const u8) bool {
        if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
        for (name[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
        return true;
    }

    /// Whether a token can end a statement: the end of a line or of a block, or the `,`
    /// after an arm of a `match`. A `,` elsewhere is reported where the statement ends.
    pub fn endsStatement(tag: Tag) bool {
        return switch (tag) {
            .newline, .r_brace, .eof, .comma => true,
            else => false,
        };
    }

    pub fn newExpr(p: *Parser, start: u32, end: u32, kind: Expr.Kind) !*Expr {
        const e = try p.arena.create(Expr);
        e.* = .{ .start = start, .end = end, .kind = kind };
        return e;
    }

    const Chain = struct { diag: usize, node: *const Expr, operands: []const *const Expr, ops: []const ast.BinOp };

    pub fn source(p: *Parser, e: *const Expr) []const u8 {
        return p.src.text[e.start..e.end];
    }

    /// The index of the first token after the one at `k` that isn't a line break: the end
    /// of the file stays where it is.
    pub fn tokenAfter(p: *Parser, k: usize) usize {
        if (p.tokens[k].tag == .eof) return k;
        var j = k + 1;
        while (p.tokens[j].tag == .newline) j += 1;
        return j;
    }

    /// Expects the `)` that closes `open`. If the parser has gone past the end of the
    /// line looking for it, the error is about the `(`.
    pub fn closeParen(p: *Parser, open: Token) Error!Token {
        const t = p.peek();
        if (t.tag != .r_paren and p.src.lineCol(t.start).line != p.src.lineCol(open.start).line) {
            return p.fail(open.start, "this `(` is not closed", "add the `)` where the expression ends");
        }
        return p.expect(.r_paren, "`)`");
    }

    // parser/binary.zig
    pub const atDefault = @import("parser/binary.zig").atDefault;
    pub const binary = @import("parser/binary.zig").binary;
    pub const boundText = @import("parser/binary.zig").boundText;
    pub const catchDefault = @import("parser/binary.zig").catchDefault;
    pub const defaultBound = @import("parser/binary.zig").defaultBound;
    pub const defaultSide = @import("parser/binary.zig").defaultSide;
    pub const flatten = @import("parser/binary.zig").flatten;
    pub const isBitwise = @import("parser/binary.zig").isBitwise;
    pub const noElse = @import("parser/binary.zig").noElse;
    pub const noUnwrapWord = @import("parser/binary.zig").noUnwrapWord;
    pub const parseDefault = @import("parser/binary.zig").parseDefault;
    pub const parseElseBody = @import("parser/binary.zig").parseElseBody;
    pub const parseExpr = @import("parser/binary.zig").parseExpr;
    pub const parseValue = @import("parser/binary.zig").parseValue;
    pub const reportGuard = @import("parser/binary.zig").reportGuard;
    pub const guardWords = @import("parser/binary.zig").guardWords;

    // parser/concurrency.zig
    pub const goWaitGroup = @import("parser/concurrency.zig").goWaitGroup;
    pub const holdValue = @import("parser/concurrency.zig").holdValue;
    pub const limitBlock = @import("parser/concurrency.zig").limitBlock;
    pub const lineHasBrace = @import("parser/concurrency.zig").lineHasBrace;
    pub const lineHasKeyword = @import("parser/concurrency.zig").lineHasKeyword;
    pub const lineHasWord = @import("parser/concurrency.zig").lineHasWord;
    pub const lockValue = @import("parser/concurrency.zig").lockValue;
    pub const parseHold = @import("parser/concurrency.zig").parseHold;
    pub const parseLock = @import("parser/concurrency.zig").parseLock;
    pub const parseOldGroup = @import("parser/concurrency.zig").parseOldGroup;
    pub const parseSpawn = @import("parser/concurrency.zig").parseSpawn;
    pub const parseTaskGroup = @import("parser/concurrency.zig").parseTaskGroup;
    pub const startsGroupHeader = @import("parser/concurrency.zig").startsGroupHeader;
    pub const taskGroupValue = @import("parser/concurrency.zig").taskGroupValue;
    pub const tryHold = @import("parser/concurrency.zig").tryHold;
    pub const withBlock = @import("parser/concurrency.zig").withBlock;

    // parser/declarations.zig
    const bodyless = @import("parser/declarations.zig").bodyless;
    pub const fieldType = @import("parser/declarations.zig").fieldType;
    pub const finishFn = @import("parser/declarations.zig").finishFn;
    pub const isModeWord = @import("parser/declarations.zig").isModeWord;
    const parseAlias = @import("parser/declarations.zig").parseAlias;
    const parseBuiltin = @import("parser/declarations.zig").parseBuiltin;
    const parseConst = @import("parser/declarations.zig").parseConst;
    pub const parseConstraints = @import("parser/declarations.zig").parseConstraints;
    pub const parseDeclName = @import("parser/declarations.zig").parseDeclName;
    const parseEnum = @import("parser/declarations.zig").parseEnum;
    const parseFn = @import("parser/declarations.zig").parseFn;
    pub const parseFnHead = @import("parser/declarations.zig").parseFnHead;
    const parseImport = @import("parser/declarations.zig").parseImport;
    const parseInterface = @import("parser/declarations.zig").parseInterface;
    const parseIterator = @import("parser/declarations.zig").parseIterator;
    pub const parseParamsOf = @import("parser/declarations.zig").parseParamsOf;
    const parseStruct = @import("parser/declarations.zig").parseStruct;
    const parseTest = @import("parser/declarations.zig").parseTest;
    const setPublic = @import("parser/declarations.zig").setPublic;
    pub const shouldPanicFix = @import("parser/declarations.zig").shouldPanicFix;

    // parser/functions.zig
    pub const closingParen = @import("parser/functions.zig").closingParen;
    pub const habitAnonAhead = @import("parser/functions.zig").habitAnonAhead;
    pub const localFn = @import("parser/functions.zig").localFn;
    pub const parseAnon = @import("parser/functions.zig").parseAnon;
    pub const parseHabitAnon = @import("parser/functions.zig").parseHabitAnon;
    pub const parsePipes = @import("parser/functions.zig").parsePipes;

    // parser/loops.zig
    pub const bareRange = @import("parser/loops.zig").bareRange;
    pub const drainRange = @import("parser/loops.zig").drainRange;
    pub const parseFor = @import("parser/loops.zig").parseFor;
    pub const parseWhileLet = @import("parser/loops.zig").parseWhileLet;
    pub const parseZigWhile = @import("parser/loops.zig").parseZigWhile;
    pub const rangeDraw = @import("parser/loops.zig").rangeDraw;
    pub const patternRange = @import("parser/loops.zig").patternRange;
    pub const zigCaptureAhead = @import("parser/loops.zig").zigCaptureAhead;

    // parser/marks.zig
    const attachMarks = @import("parser/marks.zig").attachMarks;
    pub const exportPrefix = @import("parser/marks.zig").exportPrefix;
    const markExported = @import("parser/marks.zig").markExported;
    const markExportedStruct = @import("parser/marks.zig").markExportedStruct;
    pub const memberMark = @import("parser/marks.zig").memberMark;
    pub const parseMark = @import("parser/marks.zig").parseMark;

    // parser/postfix.zig
    pub const arrayLengthAt = @import("parser/postfix.zig").arrayLengthAt;
    pub const callTypeArgs = @import("parser/postfix.zig").callTypeArgs;
    pub const parseArgs = @import("parser/postfix.zig").parseArgs;
    pub const parsePostfix = @import("parser/postfix.zig").parsePostfix;
    pub const typeArgsAhead = @import("parser/postfix.zig").typeArgsAhead;
    pub const typeArgsUse = @import("parser/postfix.zig").typeArgsUse;

    // parser/primary.zig
    pub const arrayLiteral = @import("parser/primary.zig").arrayLiteral;
    pub const badInt = @import("parser/primary.zig").badInt;
    pub const cWord = @import("parser/primary.zig").cWord;
    pub const literalAfter = @import("parser/primary.zig").literalAfter;
    pub const parsePrimary = @import("parser/primary.zig").parsePrimary;
    pub const tuple = @import("parser/primary.zig").tuple;

    // parser/recovery.zig
    pub const afterQuestion = @import("parser/recovery.zig").afterQuestion;
    pub const asyncPrefix = @import("parser/recovery.zig").asyncPrefix;
    pub const castFix = @import("parser/recovery.zig").castFix;
    const declHabit = @import("parser/recovery.zig").declHabit;
    pub const fnWord = @import("parser/recovery.zig").fnWord;
    pub const fnWordAt = @import("parser/recovery.zig").fnWordAt;
    pub const goTypeAhead = @import("parser/recovery.zig").goTypeAhead;
    pub const goTypeColon = @import("parser/recovery.zig").goTypeColon;
    const packageLine = @import("parser/recovery.zig").packageLine;
    const notBuiltPrefix = @import("parser/recovery.zig").notBuiltPrefix;
    pub const orElse = @import("parser/recovery.zig").orElse;
    const pubPrefix = @import("parser/recovery.zig").pubPrefix;
    pub const returnArrow = @import("parser/recovery.zig").returnArrow;
    pub const ternary = @import("parser/recovery.zig").ternary;
    pub const ternaryAhead = @import("parser/recovery.zig").ternaryAhead;
    pub const topLevelHabit = @import("parser/recovery.zig").topLevelHabit;
    const unsafePrefix = @import("parser/recovery.zig").unsafePrefix;
    pub const unwrapHabit = @import("parser/recovery.zig").unwrapHabit;
    const useHabit = @import("parser/recovery.zig").useHabit;

    // parser/statements.zig
    pub const debugPrintValue = @import("parser/statements.zig").debugPrintValue;
    pub const declText = @import("parser/statements.zig").declText;
    pub const noAtPanic = @import("parser/statements.zig").noAtPanic;
    pub const parseBlock = @import("parser/statements.zig").parseBlock;
    pub const parseBody = @import("parser/statements.zig").parseBody;
    pub const parseIf = @import("parser/statements.zig").parseIf;
    pub const parseLocal = @import("parser/statements.zig").parseLocal;
    pub const parseMatch = @import("parser/statements.zig").parseMatch;
    pub const parsePanic = @import("parser/statements.zig").parsePanic;
    pub const parsePattern = @import("parser/statements.zig").parsePattern;
    pub const parseStmt = @import("parser/statements.zig").parseStmt;
    pub const parseFnBlock = @import("parser/statements.zig").parseFnBlock;
    pub const parseStmtBody = @import("parser/statements.zig").parseStmtBody;
    pub const takeMuts = @import("parser/statements.zig").takeMuts;
    pub const takeParens = @import("parser/statements.zig").takeParens;
    pub const zigPanic = @import("parser/statements.zig").zigPanic;

    // parser/strings.zig
    pub const badEscape = @import("parser/strings.zig").badEscape;
    pub const badStringEscape = @import("parser/strings.zig").badStringEscape;
    pub const badStringLayout = @import("parser/strings.zig").badStringLayout;
    pub const charLiteral = @import("parser/strings.zig").charLiteral;
    pub const foreignString = @import("parser/strings.zig").foreignString;
    pub const interpolation = @import("parser/strings.zig").interpolation;
    pub const quoteRawText = @import("parser/strings.zig").quoteRawText;
    pub const rawLine = @import("parser/strings.zig").rawLine;
    pub const pythonRaw = @import("parser/strings.zig").pythonRaw;
    pub const stringLiteral = @import("parser/strings.zig").stringLiteral;
    pub const unterminatedChar = @import("parser/strings.zig").unterminatedChar;

    // parser/types.zig
    pub const fnType = @import("parser/types.zig").fnType;
    pub const optionalIndirect = @import("parser/types.zig").optionalIndirect;
    pub const parsePath = @import("parser/types.zig").parsePath;
    pub const parseType = @import("parser/types.zig").parseType;
    pub const parseTypeArgs = @import("parser/types.zig").parseTypeArgs;
    pub const parseTypeParams = @import("parser/types.zig").parseTypeParams;
    pub const startsResult = @import("parser/types.zig").startsResult;
    pub const typeNode = @import("parser/types.zig").typeNode;
    pub const typePrefix = @import("parser/types.zig").typePrefix;

    // parser/unary.zig
    pub const afterDotIsField = @import("parser/unary.zig").afterDotIsField;
    pub const parseUnary = @import("parser/unary.zig").parseUnary;
    pub const spanHabit = @import("parser/unary.zig").spanHabit;
};
