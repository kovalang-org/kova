//! Parse imports, named declarations, function signatures and tests.

const std = @import("std");
const ast = @import("../ast.zig");
const lexer = @import("../lexer.zig");
const format = @import("../format.zig");
const diag = @import("../diag.zig");
const Type = @import("../checked.zig").Type;
const Token = lexer.Token;
const Error = @import("../parser.zig").Error;
const Habit = @import("../parser.zig").Habit;
const Parser = @import("../parser.zig").Parser;
const TypeNode = @import("types.zig").TypeNode;
const isModeHabit = @import("types.zig").isModeHabit;
const startsType = @import("types.zig").startsType;

pub fn bodyless(p: *Parser, f: ast.Fn, decls: []const ast.Decl) !void {
    const message = "a function or iterator outside an interface needs a body; `#also_mut` declares a writable twin without a second header";
    const line = p.src.lineCol(if (f.marks.len > 0) f.marks[0].start else f.start).line;
    const last = p.src.lineCol(f.end).line;
    // Remove its separating blank line as well, keeping the migration formatted.
    const first = if (line > 1 and p.src.lineText(line - 1).len == 0) line - 1 else line;
    const remove: diag.Piece = .{ .start = p.src.line_starts[first - 1], .end = if (last < p.src.line_starts.len) p.src.line_starts[last] else @intCast(p.src.text.len), .text = "" };
    if (f.arrow and f.marks.len == 0) for (decls) |d| {
        if (d != .func or d.func.public != f.public) continue;
        const dot = d.func;
        const twin = dot.writableHeader() orelse continue;
        if (!std.mem.eql(u8, f.name.text, dot.name.text) or !std.mem.eql(u8, try p.diags.print("{f}", .{twin}), try p.diags.print("{f}", .{ast.FnHeader.of(f)}))) continue;
        const at = p.src.line_starts[p.src.lineCol(dot.start).line - 1];
        const insert: diag.Piece = .{ .start = at, .end = at, .text = "#also_mut\n" };
        const edits = try p.arena.dupe(diag.Piece, if (dot.alsoMut() == null) &.{ remove, insert } else &.{remove});
        try p.diags.addEdit(p.src, f.name.start, "also-mut", message, try p.diags.print("delete this header; `#also_mut` above `.{s}` declares both", .{dot.name.text}), edits);
        return;
    };
    try p.report(f.name.start, "also-mut", message, "give it a body, or delete this header; for a writable twin put `#also_mut` above the read-only declaration");
}

pub fn setPublic(d: *ast.Decl) void {
    switch (d.*) {
        .@"test" => {},
        inline else => |*x| x.public = true,
    }
}

/// `type Name = Existing`. `type` is contextual, so it can still name a value.
pub fn parseAlias(p: *Parser) Error!ast.Decl {
    const kw = p.advance();
    const name = try p.parseDeclName("type", "`type`");
    const eq = p.peek();
    // Go's `type Point struct {` and `type Shape interface {`: the keyword comes first.
    if (eq.tag == .kw_struct or eq.tag == .kw_enum or p.isKeyword(eq, "interface")) {
        const word = p.text(eq);
        try p.reportEdit(kw.start, "type-declaration", try p.diags.print("{f} is declared with `{s}` and its name, and `type` names an alias", .{ diag.an(word), word }), .{ kw.start, eq.end }, try p.diags.print("{s} {s}", .{ word, name.text }), "");
        // Read from the `type`, where the declaration starts.
        return switch (p.advance().tag) {
            .kw_struct => structAfter(p, kw, name),
            .kw_enum => enumAfter(p, kw, name),
            else => interfaceAfter(p, kw, name),
        };
    }
    if (eq.tag == .less) return p.fail(eq.start, "a type alias takes no type parameters: it names one existing type", "leave out the parameters and give a concrete type, as in `type Scores = List<u32>`");
    if (eq.tag != .equal) return p.fail(eq.start, "a type alias has `=` before the type it names", try p.diags.print("write `type {s} = T`, with the existing type in place of `T`", .{name.text}));
    _ = p.advance();
    const target = try p.parseType("the type after `=`");
    try p.endStatement();
    return .{ .alias = .{ .start = kw.start, .name = name, .target = target } };
}

/// `const name: Type = value`, from the `const`. A `let` or a `var` at the top level is
/// reported and read as a constant, so its uses give no errors of their own.
pub fn parseConst(p: *Parser) Error!ast.Decl {
    const kw = p.advance();
    const keyword = p.text(kw);
    const habit = kw.tag != .keyword;
    // `let mut x`, `var mut x`: the `mut` is dropped, and the line reported as at any
    // top-level `let` or `var`; `const mut x` once its value is read.
    const muts = p.takeMuts();
    if (!habit and p.peek().tag == .l_paren) return constBlock(p);
    const reserved = lexer.isReserved(p.peek().tag);
    const name = try p.parseDeclName("constant", try p.diags.print("`{s}`", .{keyword}));
    // A `let` or `var` line with no type is reported once its value is read, whose
    // type the fix names where its literals show it.
    var untyped_habit = false;
    // Go's `const MAX int = 10`, read as `const MAX: int = 10`.
    const go_typed = p.peek().tag != .colon and p.goTypeAhead();
    if (habit) {
        if (p.peek().tag == .colon or go_typed) try p.topLevelHabit(kw, name, true, null) else untyped_habit = true;
    }
    var type_name: ?ast.Name = null;
    var type_node: ?*TypeNode = null;
    if (p.peek().tag == .colon or go_typed) {
        if (!go_typed) _ = p.advance();
        const first = p.peek();
        type_node = try p.typeNode("a type after `:`");
        type_name = .{ .text = try type_node.?.text(p.arena), .start = first.start };
        // A `let` or a `var` here has had its error, whose fix writes the `:`.
        if (go_typed and !habit) try p.goTypeColon(name, first.start, "constant");
    }
    const eq = p.peek();
    if (eq.tag != .equal) {
        if (untyped_habit) try p.topLevelHabit(kw, name, false, null);
        // A constant's value is a literal: a number, a `bool` or a string has one to name.
        const value = if (type_node) |n| (if (n.depth == 0 and n.kind == .name and n.args.len == 0) try n.startValue(p.arena) else null) orelse "…" else "0";
        const example = try p.diags.print("const {s}: {s} = {s}", .{ name.text, if (type_name) |t| t.text else "usize", value });
        return p.fail(eq.start, try p.diags.print("expected `=` and the value of `{s}`, found {s}: a constant is declared with its value", .{ name.text, try p.describe(eq) }), try p.diags.print("give it its value, as in `{s}`", .{example}));
    }
    _ = p.advance();
    const value = p.parseValue() catch |err| {
        if (untyped_habit) try p.topLevelHabit(kw, name, false, null);
        if (err != error.Syntax) return err;
        // A value that can't be read has had its error, the line's one. The constant
        // is still declared, of its type if it is written, so its uses give no errors
        // of their own; the rest of the line is skipped.
        p.skipStatement();
        const bad = try p.newExpr(eq.end, eq.end, .bad);
        return .{ .@"const" = .{ .start = kw.start, .name = name, .name_reported = true, .type_name = if (kw.tag == .kw_var) null else type_name, .value = bad } };
    };
    if (untyped_habit) try p.topLevelHabit(kw, name, false, value);
    // With no type, the checker reports it (`missing-type`), naming the value's type,
    // which only it knows.
    const missing_type = type_name == null and !habit;
    if (muts != null and !habit) {
        const message = "`mut` is Rust's, and a constant never changes: it is declared with `const` alone";
        // With no type, the fix leaves the name in its place, where `missing-type` is.
        if (missing_type) {
            try p.reportPiece(muts.?, "let-mut", message, "remove `mut`", .{ muts.?, name.start }, "");
        } else {
            const decl = try p.declText("const", name, type_name, value);
            try p.reportPiece(muts.?, "let-mut", message, try p.diags.print("write `{s}`", .{decl}), .{ kw.start, value.end }, decl);
        }
    }
    try p.endStatement();
    // A `var` is changed where it is used, which a constant can't be: with no type, its
    // uses meet the error type silently.
    if (kw.tag == .kw_var) type_name = null;
    return .{ .@"const" = .{ .start = kw.start, .name = name, .name_reported = habit or reserved, .missing_type = missing_type, .type_name = type_name, .value = value } };
}

/// Go's grouped constants, `const (`, from the `(`: one error, and the block skipped. Its
/// names are recorded as erred (`ast.File.erred`), so their uses give no errors of their
/// own. Go's `iota` numbers names, which an enum's variants are.
fn constBlock(p: *Parser) Error {
    const open = p.advance();
    var first: ?[]const u8 = null;
    var value: []const u8 = "…";
    var iota = false;
    var depth: u32 = 0;
    var line_start = true;
    while (true) : (p.pos += 1) {
        const t = p.tokens[p.pos];
        switch (t.tag) {
            .eof => break,
            .l_paren => depth += 1,
            .r_paren => if (depth == 0) {
                p.pos += 1;
                break;
            } else {
                depth -= 1;
            },
            .newline => {
                line_start = true;
                continue;
            },
            .ident => {
                if (p.isWord(t, "iota")) iota = true;
                if (line_start and depth == 0) {
                    try p.found.erred.append(p.arena, .{ .text = p.text(t), .start = t.start });
                    if (first == null) {
                        first = p.text(t);
                        // `A = 1`: its value, to the end of the line.
                        const next = p.tokens[p.pos + 1];
                        if (next.tag == .equal) value = std.mem.trim(u8, p.src.text[next.end..p.src.lineSpan(next.end)[1]], " \t\r\n");
                    }
                }
            },
            else => {},
        }
        line_start = false;
    }
    const name = first orelse "MAX";
    const fix = if (iota)
        "for Go's `iota`, declare an `enum` with a variant for each name, as `enum Color { Red, Green, Blue }`: its variants are the values, with no numbers to keep apart; where a number is needed, a `const` for each, with its value written"
    else
        try p.diags.print("remove `const (` and its `)`, and write each on a line of its own, with its type: `const {s}: u32 = {s}`", .{ name, value });
    try p.report(open.start, "const-block", "there are no grouped constants: a constant is declared on a line of its own, `const NAME: T = v`", fix);
    return error.Syntax;
}

/// `struct Name { field: Type, … }`. A field list that can't be read is skipped to its
/// `}`, so the rest of the file is still read.
pub fn parseStruct(p: *Parser) Error!ast.Decl {
    return structAfter(p, p.advance(), null);
}

/// The rest of a struct after its keyword `kw`, and its name if it is `named` already.
fn structAfter(p: *Parser, kw: Token, named: ?ast.Name) Error!ast.Decl {
    const head = try parseTypeHead(p, "struct", named);
    const fields = parseFields(p, kw, .@"struct") catch |err| switch (err) {
        error.Syntax => {
            p.skipPastClose();
            return error.Syntax;
        },
        else => |e| return e,
    };
    const close = p.tokens[p.pos - 1];
    try p.endStatement();
    return .{ .@"struct" = .{ .start = kw.start, .name = head.name, .params = head.params, .implements = head.implements, .conditions = head.conditions, .fields = fields, .end = close.start } };
}

/// `enum Name { Variant, … }`, read as a struct is.
pub fn parseEnum(p: *Parser) Error!ast.Decl {
    return enumAfter(p, p.advance(), null);
}

/// The rest of an enum after its keyword `kw`, and its name if it is `named` already.
fn enumAfter(p: *Parser, kw: Token, named: ?ast.Name) Error!ast.Decl {
    const head = try parseTypeHead(p, "enum", named);
    const variants = parseVariants(p, kw) catch |err| switch (err) {
        error.Syntax => {
            p.skipPastClose();
            return error.Syntax;
        },
        else => |e| return e,
    };
    const close = p.tokens[p.pos - 1];
    try p.endStatement();
    return .{ .@"enum" = .{ .start = kw.start, .name = head.name, .params = head.params, .implements = head.implements, .conditions = head.conditions, .variants = variants, .end = close.start } };
}

/// The name of a struct or an enum, after `keyword`, and its `implements` list, up to
/// and with the `{`.
fn parseTypeHead(p: *Parser, keyword: []const u8, named: ?ast.Name) Error!struct { name: ast.Name, params: []ast.TypeParam, implements: []ast.Path, conditions: []ast.Condition } {
    const name = named orelse try p.parseDeclName(keyword, try p.diags.print("`{s}`", .{keyword}));
    const lt = p.peek();
    const params: []ast.TypeParam = if (lt.tag == .less) try p.parseTypeParams() else &.{};
    try habitName(p, keyword, name, if (params.len > 0) p.src.text[lt.start..p.tokens[p.pos - 1].end] else "");
    const after = p.peek();
    var implements: std.ArrayList(ast.Path) = .empty;
    // Java's and TypeScript's `class Buffer extends Writer`, read as `implements`.
    if (after.tag == .keyword and std.mem.eql(u8, p.text(after), "extends")) {
        try p.report(after.start, "syntax", try p.diags.print("a {s} implements an interface, and only an interface extends another; there is no inheritance between types", .{keyword}), try p.diags.print("write `{s} {s} implements {s} {{`; to reuse another type's fields, hold it in a field", .{ keyword, name.text, if (p.peekNext().tag == .ident) p.text(p.peekNext()) else "Writer" }));
    }
    var conditions: std.ArrayList(ast.Condition) = .empty;
    if (after.tag == .keyword and (std.mem.eql(u8, p.text(after), "implements") or std.mem.eql(u8, p.text(after), "extends"))) {
        _ = p.advance();
        // Past the width, one interface a line after `implements`, each with a `,`, and
        // `{` on a line of its own (design/generics.md).
        p.skipNewlines();
        try implements.append(p.arena, try p.parsePath("an interface after `implements`"));
        try parseCondition(p, &conditions, @intCast(implements.items.len - 1));
        while (p.peek().tag == .comma) {
            _ = p.advance();
            p.skipNewlines();
            if (p.peek().tag == .l_brace) break;
            try implements.append(p.arena, try p.parsePath("an interface after `,`"));
            try parseCondition(p, &conditions, @intCast(implements.items.len - 1));
        }
        p.skipNewlines();
    }
    _ = try p.expect(.l_brace, if (implements.items.len > 0) "`,` or `{` after an interface" else try p.diags.print("`{{` after the {s}'s name", .{keyword}));
    return .{ .name = name, .params = params, .implements = implements.items, .conditions = conditions.items };
}

/// `builtin ?T implements I if T: I, …`, `std`'s line of a built-in type: the type, one name
/// or `?` and one, then its `implements` list, to the end of the line. Past the width, one
/// interface a line after `implements`, each with a `,`: the list goes on after a line
/// break while the next line starts an interface.
pub fn parseBuiltin(p: *Parser) Error!ast.Decl {
    const kw = p.advance();
    const first = p.peek();
    if (first.tag == .question) _ = p.advance();
    const last = p.peek();
    if (last.tag != .ident) return p.fail(last.start, try p.diags.print("expected a built-in type after `builtin`, found {s}", .{try p.describe(last)}), "write `builtin String implements std::Equality`");
    _ = p.advance();
    const name: ast.Name = .{ .text = p.src.text[first.start..last.end], .start = first.start };
    const kw_implements = p.peek();
    if (kw_implements.tag != .keyword or !std.mem.eql(u8, p.text(kw_implements), "implements")) return p.fail(kw_implements.start, try p.diags.print("expected `implements` after `builtin {s}`, found {s}", .{ name.text, try p.describe(kw_implements) }), try p.diags.print("write `builtin {s} implements std::Equality`", .{name.text}));
    _ = p.advance();
    p.skipNewlines();
    var implements: std.ArrayList(ast.Path) = .empty;
    var conditions: std.ArrayList(ast.Condition) = .empty;
    try implements.append(p.arena, try p.parsePath("an interface after `implements`"));
    try parseCondition(p, &conditions, @intCast(implements.items.len - 1));
    while (p.peek().tag == .comma) {
        _ = p.advance();
        if (p.peek().tag == .newline) {
            // An interface starts `module::Name` or `Name`; the next declaration doesn't.
            const at = p.peekAt(0);
            const after = p.peekAt(1).tag;
            if (at.tag != .ident or !(after == .colon_colon or after == .comma or after == .kw_if or after == .eof)) break;
            p.skipNewlines();
        }
        try implements.append(p.arena, try p.parsePath("an interface after `,`"));
        try parseCondition(p, &conditions, @intCast(implements.items.len - 1));
    }
    try p.endStatement();
    return .{ .builtin = .{ .start = kw.start, .name = name, .implements = implements.items, .conditions = conditions.items } };
}

/// `if T: A & B && U: C` after the interface `implements[on]` of a type's line: the type
/// implements it for the instances whose type arguments implement those (design/generics.md).
/// `&&` joins the parts, one per type parameter; `&` the interfaces of one. Swift's and
/// Rust's `where`, and `when`, are read as `if`; `||` and `!` say what no condition says.
fn parseCondition(p: *Parser, out: *std.ArrayList(ast.Condition), on: u32) Error!void {
    const w = p.peek();
    const habit = p.isWord(w, "where") or p.isWord(w, "when");
    if (w.tag != .kw_if and !habit) return;
    if (habit) try p.reportEdit(w.start, "syntax", try p.diags.print("a condition on a type's line is written with `if`, not `{s}`: the type implements the interface if its type arguments implement these", .{p.text(w)}), .{ w.start, w.end }, "if", "");
    var after = p.lastEnd();
    var start = w.start;
    _ = p.advance();
    const first = out.items.len;
    while (true) {
        const t = p.peek();
        if (t.tag == .bang) return p.fail(t.start, "a condition says which interfaces a type argument implements, and never one it doesn't: there is no `!` in it", "write the interfaces the type's functions need of it, as `if T: std::Equality`");
        if (t.tag != .ident) return p.fail(t.start, try p.diags.print("expected a type parameter after `{s}`, found {s}", .{ p.src.text[start..p.tokens[p.pos - 1].end], try p.describe(t) }), "write a condition as `if T: Interface`");
        _ = p.advance();
        if (p.peek().tag != .colon) return p.fail(p.peek().start, try p.diags.print("expected `:` after `{s}`, the type parameter of a condition, found {s}", .{ p.text(t), try p.describe(p.peek()) }), try p.diags.print("write a condition as `if {s}: Interface`, which names the interfaces `{s}` must implement", .{ p.text(t), p.text(t) }));
        if (p.peekNext().tag == .bang) return p.fail(p.peekNext().start, "a condition says which interfaces a type argument implements, and never one it doesn't: there is no `!` in it", try p.diags.print("write the interfaces the type's functions need of `{s}`, as `if {s}: std::Equality`", .{ p.text(t), p.text(t) }));
        const constraints = try p.parseConstraints();
        const end = p.lastEnd();
        const twice = for (out.items[first..]) |*c| {
            if (std.mem.eql(u8, c.param.name.text, p.text(t))) break c;
        } else null;
        if (twice) |c| {
            // `T: A && T: B` says `T: A & B`, which the fix writes.
            var joined: std.ArrayList(u8) = .empty;
            for (constraints) |q| try joined.print(p.arena, " & {s}", .{q.text});
            c.param.constraints = try std.mem.concat(p.arena, ast.Path, &.{ c.param.constraints, constraints });
            var whole: std.ArrayList(u8) = .empty;
            try whole.print(p.arena, "{s}:", .{p.text(t)});
            for (c.param.constraints, 0..) |q, k| try whole.print(p.arena, "{s} {s}", .{ if (k == 0) "" else " &", q.text });
            try p.reportPiece(t.start, "syntax", try p.diags.print("`{s}` is named twice in this condition: `&&` joins the parts for different type parameters, and `&` the interfaces of one", .{p.text(t)}), try p.diags.print("write one part for `{s}`, `{s}`", .{ p.text(t), whole.items }), .{ c.end, end }, joined.items);
            c.end = end;
        } else try out.append(p.arena, .{ .on = on, .param = .{ .name = .{ .text = p.text(t), .start = t.start }, .constraints = constraints }, .start = start, .end = end, .after = after });
        const next = p.peek();
        if (next.tag == .pipe_pipe) return p.fail(next.start, "a condition holds when each of its parts does, joined with `&&`: there is no `||` in it, as a type implements an interface one way", "write the condition that the type's functions need, its parts joined with `&&`");
        if (next.tag != .amp_amp) return;
        after = end;
        start = next.start;
        _ = p.advance();
    }
}

/// `: A & B` after a type parameter, the interfaces that constrain it, if it is there.
/// Rust's `+` between them is reported, and read as `&`.
pub fn parseConstraints(p: *Parser) Error![]ast.Path {
    if (p.peek().tag != .colon) return &.{};
    _ = p.advance();
    var list: std.ArrayList(ast.Path) = .empty;
    try list.append(p.arena, try p.parsePath("an interface after `:`"));
    while (true) {
        const t = p.peek();
        const amp = t.tag == .amp;
        if (!amp and t.tag != .plus) break;
        _ = p.advance();
        const next = try p.parsePath("an interface after `&`");
        if (!amp) try p.report(t.start, "syntax", "constraints are combined with `&`, not `+`", try p.diags.print("write `{s} & {s}`", .{ list.items[list.items.len - 1].text, next.text }));
        try list.append(p.arena, next);
    }
    return list.items;
}

/// The variants of an enum, after its `{`, and the `}`. A newline inside the braces is
/// layout: each variant ends with `,`, the last one optionally. A variant's fields are
/// read as a struct's are. Braces with no fields in them are reported.
fn parseVariants(p: *Parser, kw: Token) Error![]ast.Variant {
    const paren_depth = p.paren_depth;
    defer p.paren_depth = paren_depth;
    p.paren_depth += 1;
    var variants: std.ArrayList(ast.Variant) = .empty;
    while (p.peek().tag != .r_brace) {
        if (p.peek().tag == .eof) return p.fail(kw.start, "this enum has no closing `}`", "add `}` after its last variant");
        const name = try p.parseDeclName("variant", "`{` or `,`");
        const mark = try p.memberMark(.variant);
        var fields: []ast.Field = &.{};
        const open = p.peek();
        if (open.tag == .l_brace) {
            _ = p.advance();
            fields = try parseFields(p, kw, .variant);
            if (fields.len == 0) try p.report(open.start, "syntax", try p.diags.print("`{s}` has braces and no fields: a variant with no fields is written without braces", .{name.text}), try p.diags.print("write `{s},`", .{name.text}));
        } else if (open.tag == .l_paren) fields = try tuplePayload(p, name);
        if (p.peek().tag == .equal) try variantValue(p, name);
        try variants.append(p.arena, .{ .name = name, .fields = fields, .value = mark.mark, .marked = mark.marked, .tuple = open.tag == .l_paren });
        const next = p.peek();
        if (next.tag == .r_brace) break;
        if (next.tag != .comma) return p.fail(next.start, try p.diags.print("expected `,` or `}}` after a variant, found {s}", .{try p.describe(next)}), "end each variant with `,`");
        _ = p.advance();
    }
    _ = p.advance();
    return variants.items;
}

/// C's, Rust's, TypeScript's and Python's `A = 1` and `A = "a"`: reported, and read as `A`,
/// which the edit writes. A text's note names the `#value` mark, which only an enum that
/// implements `serde`'s interfaces reads, so the edit doesn't write it.
fn variantValue(p: *Parser, name: ast.Name) Error!void {
    const eq = p.advance();
    const from: u32 = @intCast(std.mem.trimEnd(u8, p.src.text[0..eq.start], " \t").len);
    const value = try p.parseValue();
    const fix = if (value.kind == .string)
        try p.diags.print("write `{s}`; its text on the wire, if it has one, is its mark `{s} #value({s})`", .{ name.text, name.text, p.src.text[value.start..value.end] })
    else
        try p.diags.print("write `{s}`", .{name.text});
    try p.reportPiece(eq.start, "enum-value", "a variant has no value after `=`: an enum doesn't convert to a number or a text, and a `match` on it says what each variant stands for", fix, .{ from, value.end }, "");
}

/// Rust's and Swift's tuple variant, `Good(u64)`: its `(`, the types and the `)`, reported
/// and read as the named fields its edit writes, so the enum and its uses are checked, and
/// the uses' fixes write the same names. Swift's label, `Move(x: i32, y: i32)`, names its
/// field; else one field is `value`, several `a`, `b`, … (none a label takes), which the fix
/// asks the writer to rename.
fn tuplePayload(p: *Parser, name: ast.Name) Error![]ast.Field {
    const before = p.lastEnd();
    const open = p.advance();
    const paren_depth = p.paren_depth;
    defer p.paren_depth = paren_depth;
    p.paren_depth += 1;
    // The names come first, so a type's own error, as `Box<T>`'s, names its field as the
    // fix does: the labels, and whether there is one type, up to the `)`.
    var labels: std.ArrayList([]const u8) = .empty;
    var single = true;
    var depth: u32 = 0;
    for (p.tokens[p.pos..], p.pos..) |t, i| switch (t.tag) {
        .l_paren, .l_bracket, .less => depth += 1,
        .r_paren, .r_bracket, .greater => if (depth == 0) break else {
            depth -= 1;
        },
        .comma => if (depth == 0 and p.tokens[i + 1].tag != .r_paren) {
            single = false;
        },
        .ident => if (depth == 0 and p.tokens[i + 1].tag == .colon) try labels.append(p.arena, p.text(t)),
        .eof => break,
        else => {},
    };
    var fields: std.ArrayList(ast.Field) = .empty;
    var letters: u32 = 0;
    var lettered = false;
    while (p.peek().tag != .r_paren) {
        const label = p.peek().tag == .ident and p.peekNext().tag == .colon;
        const field_name: ast.Name = if (label) named: {
            const t = p.advance();
            _ = p.advance();
            break :named .{ .text = p.text(t), .start = t.start };
        } else .{ .text = if (single) "value" else letter: while (true) : (letters += 1) {
            const text = if (letters < 26) try p.diags.print("{c}", .{@as(u8, @intCast('a' + letters))}) else try p.diags.print("field{d}", .{letters});
            for (labels.items) |l| {
                if (std.mem.eql(u8, l, text)) break;
            } else {
                letters += 1;
                lettered = true;
                break :letter text;
            }
        }, .start = p.peek().start };
        var field = try p.fieldType(field_name);
        field.mark_at = p.lastEnd();
        try fields.append(p.arena, field);
        if (p.peek().tag == .r_paren) break;
        _ = try p.expect(.comma, "`,` or `)` after a variant's type");
    }
    const close = p.advance();
    var named: std.ArrayList(u8) = .empty;
    for (fields.items, 0..) |f, k| try named.print(p.arena, "{s}{s}: {s}{s}", .{ if (k == 0) "" else ", ", f.name.text, if (f.indirect) "indirect " else "", f.type_name.text });
    // The name and its marks, which the edit keeps.
    const written = p.src.text[name.start..before];
    const message = "there are no tuple variants, as there are no tuples: a variant's payload is named fields, as a struct's, and a `match` arm reads them by name";
    const fix = if (fields.items.len == 0)
        try p.diags.print("write `{s},`: a variant with no fields is written without parentheses", .{written})
    else
        try p.diags.print("write `{s} {{ {s} }},`{s}", .{ written, named.items, if (lettered) ", then rename each lettered field for what it holds, here and where it is read" else "" });
    const code = if (fields.items.len == 0) "" else try p.diags.print(" {{ {s} }}", .{named.items});
    try p.reportPiece(open.start, "tuple-variant", message, fix, .{ before, close.end }, code);
    return fields.items;
}

/// The fields of a struct or of a variant, after its `{`, and the `}`. A newline inside
/// the braces is layout: each field ends with `,`, the last one optionally.
fn parseFields(p: *Parser, kw: Token, of: enum { @"struct", variant }) Error![]ast.Field {
    // Restored, not decremented: a literal skipped after a syntax error resets the depth.
    const paren_depth = p.paren_depth;
    defer p.paren_depth = paren_depth;
    p.paren_depth += 1;
    var fields: std.ArrayList(ast.Field) = .empty;
    // A mark above the field had an error.
    var marked = false;
    while (p.peek().tag != .r_brace) {
        const t = p.peek();
        if (t.tag == .eof) return p.fail(kw.start, if (of == .@"struct") "this struct has no closing `}`" else "this enum has no closing `}`", "add `}` after its last field");
        var public = false;
        if (t.tag == .keyword and std.mem.eql(u8, p.text(t), "pub")) {
            if (of == .variant) {
                try p.report(t.start, "misplaced-pub", "the fields of a variant are as visible as its enum, because a `match` has to see them, so they take no `pub`", "remove `pub`; a `pub` enum shows its variants' fields to other modules");
            } else public = true;
            _ = p.advance();
        }
        // Rust's `#[serde(rename = "…")]` on the line above a field.
        if (t.tag == .hash) {
            try p.report(t.start, "wire-mark", "a field's mark is written after it, on its line: `customer_name: String #key(\"customerName\"),`", "remove this line, and write `#key(\"…\")` after the field's type");
            while (p.tokens[p.pos].tag != .newline and p.tokens[p.pos].tag != .eof and p.tokens[p.pos].tag != .r_brace) p.pos += 1;
            marked = true;
            continue;
        }
        const misplaced = modeBeforeName(p);
        const name = try p.parseDeclName("field", "`{` or `,`");
        _ = try p.expect(.colon, try p.diags.print("`:` and a type after `{s}`, as in `{s}: u32`", .{ name.text, name.text }));
        var field = try p.fieldType(name);
        if (misplaced) |m| {
            const message = try p.diags.print("`{s}` is a parameter mode; a field holds its value and has no mode", .{p.text(m)});
            const fix = try p.diags.print("remove `{s}` and write `{s}`", .{ p.text(m), p.src.text[name.start..p.lastEnd()] });
            // Join the field if only layout separates its name from the mode. With a
            // comment, leave its indentation and remove the spacing before `//`.
            const tail = p.src.text[m.end..name.start];
            const remove_end = if (std.mem.trim(u8, tail, " \t\r\n").len == 0)
                name.start
            else
                name.start - @as(u32, @intCast(std.mem.trimStart(u8, tail, " \t").len));
            try p.reportPiece(m.start, "field-mode", message, fix, .{ m.start, remove_end }, "");
            p.diags.items.items[p.diags.items.items.len - 1].verify_edit = .compile;
        }
        field.public = public;
        if (p.peek().tag == .equal) {
            const eq = p.advance();
            const value = try p.parseValue();
            if (of == .variant) {
                try p.reportPiece(eq.start, "variant-default", "an enum variant's fields do not declare defaults", "remove the default and give the value in each variant literal", .{ @intCast(std.mem.trimEnd(u8, p.src.text[0..eq.start], " \t").len), value.end }, "");
            } else field.default = value;
        }
        field.mark_at = p.lastEnd();
        const mark = try p.memberMark(.field);
        field.key = mark.mark;
        field.marked = mark.marked or marked;
        marked = false;
        try fields.append(p.arena, field);
        const next = p.peek();
        if (next.tag == .r_brace) break;
        if (next.tag != .comma) return p.fail(next.start, try p.diags.print("expected `,` or `}}` after a field, found {s}", .{try p.describe(next)}), "end each field with `,`");
        _ = p.advance();
    }
    _ = p.advance();
    return fields.items;
}

/// The type of field `name`, after its `:`: `indirect` and a struct or an enum, or a type
/// held in place. `indirect` before a number, a `bool` or an optional is reported, and so
/// are a pointer, a reference and a box written instead of it, which are read as it.
pub fn fieldType(p: *Parser, name: ast.Name) Error!ast.Field {
    const kw = p.peek();
    // Another language's word for a value at one address, `pinned T`: `indirect`'s job.
    const pinned = kw.tag == .ident and std.mem.eql(u8, p.text(kw), "pinned") and switch (p.tokens[p.pos + 1].tag) {
        .ident, .keyword, .question, .l_bracket, .star => true,
        else => false,
    };
    if (pinned) try p.reportEdit(kw.start, "pinned", "there is no `pinned`: a field whose value stays at one address, as a C struct the library points back into, is marked `indirect`", .{ kw.start, kw.end }, "indirect", ", which holds the value on the heap, where it stays as its holder moves");
    const indirect = pinned or (kw.tag == .keyword and std.mem.eql(u8, p.text(kw), "indirect"));
    if (indirect) _ = p.advance();
    p.field = name.text;
    p.field_indirect = false;
    p.field_optional_indirect = null;
    defer p.field = null;
    // `indirect [4]Node`: an `indirect` array is not built. Read as `indirect Node`.
    const open = p.peek();
    if (indirect and open.tag == .l_bracket) {
        while (p.peek().tag != .eof and p.peek().tag != .newline and p.peek().tag != .r_bracket) _ = p.advance();
        if (p.peek().tag == .r_bracket) _ = p.advance();
        const item = try p.parseType("a type");
        try p.report(open.start, "not-built", try p.diags.print("an `indirect` array, `indirect {s}{s}`, is not built yet: `indirect` holds one struct or enum elsewhere", .{ p.src.text[open.start..item.start], item.text }), try p.diags.print("for now, give each value a field of its own, as in `first: indirect {s}`", .{item.text}));
        return .{ .name = name, .type_name = item, .indirect = true };
    }
    const first = p.peek();
    const node = try p.typeNode("a type");
    const type_name: ast.Name = .{ .text = try node.text(p.arena), .start = first.start };
    if (indirect and !p.field_indirect) {
        if (node.depth > 0) {
            try p.optionalIndirect(kw.start, node);
        } else if (node.kind == .pointer or (node.kind == .name and (Type.fromName(node.kind.name) != null or std.mem.eql(u8, node.kind.name, "AnyPtr") or std.mem.eql(u8, node.kind.name, "String")))) {
            const t = type_name.text;
            const raw = node.kind == .pointer or std.mem.eql(u8, node.kind.name, "AnyPtr");
            const what = if (raw) try p.diags.print("a raw pointer, `{s}`,", .{t}) else try p.diags.print("{f}", .{diag.an(t)});
            try p.report(kw.start, "indirect-type", try p.diags.print("`indirect` holds a field's value elsewhere, so that a struct or an enum can hold itself, and {s} never holds one", .{what}), try p.diags.print("remove `indirect`: `{s}: {s}`", .{ name.text, t }));
        }
    }
    return .{ .name = name, .type_name = type_name, .indirect = indirect or p.field_indirect, .optional_indirect = p.field_optional_indirect };
}

pub fn parseImport(p: *Parser) Error!ast.Import {
    _ = p.advance();
    if (p.peek().tag == .dot or p.peek().tag == .dot_dot or p.peek().tag == .string) return relativeImport(p);
    const first = try p.expect(.ident, "a module path, as in `import std::testing`,");
    // The path is rebuilt from its segments, so spaces around `::` don't change it.
    var path: std.ArrayList(u8) = .empty;
    try path.appendSlice(p.arena, p.text(first));
    var last = first;
    while (p.peek().tag == .colon_colon) {
        _ = p.advance();
        if (p.peek().tag == .star or p.peek().tag == .l_brace) {
            const what = p.peek();
            try p.report(what.start, "import-names", try p.diags.print("an import names a module, and nothing in it: there are no wildcards and no lists of names, so what `{s}` declares is reached through its last name, as `{s}::name`", .{ path.items, p.text(last) }), try p.diags.print("write `import {s}`", .{path.items}));
            p.skipStatement();
            return .{ .start = first.start, .path = path.items, .last = p.text(last) };
        }
        last = try p.expect(.ident, "a name after `::`");
        try path.print(p.arena, "::{s}", .{p.text(last)});
    }
    var alias: ?ast.Name = null;
    if (p.peek().tag == .keyword and std.mem.eql(u8, p.text(p.peek()), "as")) {
        _ = p.advance();
        const name = try p.expect(.ident, "the name the module goes by after `as`");
        alias = .{ .text = p.text(name), .start = name.start };
    }
    try p.endStatement();
    return .{ .start = first.start, .path = path.items, .last = p.text(last), .alias = alias };
}

/// Reports an import by a file's path, as `import "./text"` or `import ./text`, and
/// skips it: a module is imported by its path from the package's root.
fn relativeImport(p: *Parser) Error!ast.Import {
    const at = p.peek();
    // Go's cgo, `import "C"`.
    if (at.tag == .string and std.mem.eql(u8, p.text(at), "\"C\"")) {
        const kw = p.tokens[p.pos - 1];
        try p.reportEdit(at.start, "c-habit", "`import \"C\"` is Go's: here a package's C declarations are in its `c.h`, beside `kova.toml`, and `import c` binds them", .{ kw.start, at.end }, "import c", "");
        return error.Syntax;
    }
    const end = p.lineEnd();
    const written = std.mem.trim(u8, p.src.text[at.start..end], " \t\r\"");
    // The directory's name, as `text` of `./text` or `../text/`.
    const trimmed = std.mem.trim(u8, written, "./");
    const dir = if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |k| trimmed[k + 1 ..] else trimmed;
    const package = if (std.mem.indexOf(u8, p.src.module, "::")) |k| p.src.module[0..k] else p.src.module;
    const fix = if (package.len > 0 and dir.len > 0 and !std.mem.eql(u8, package, "std"))
        try p.diags.print("write the module's whole path, as `import {s}::{s}` for `src/{s}/`", .{ package, dir, dir })
    else
        "write the module's whole path, from its package's name, as `import std::testing`";
    try p.report(at.start, "import-path", try p.diags.print("an import names a module by its path from the package's root, joined by `::`, and never by a file's path, as `{s}`", .{written}), fix);
    return error.Syntax;
}

pub fn parseTest(p: *Parser) Error!ast.Decl {
    const kw = p.advance();
    const name = p.peek();
    if (name.tag == .foreign_string) {
        try p.foreignString(name);
        return error.Syntax;
    }
    if (name.tag != .string) return p.fail(name.start, try p.diags.print("expected the test's name in quotes, found {s}", .{try p.describe(name)}), "write `test \"what it checks\" {`");
    _ = p.advance();
    const written_name = p.text(name);
    const label = switch (lexer.stringLayout(written_name)) {
        .layout => |x| blk: {
            // The lexer bounds a malformed interpolation containing a nested fence for
            // recovery. A test name is a label and never parses that interpolation.
            if (x.indent == null and std.mem.indexOfScalar(u8, written_name, '\n') != null) {
                try p.report(name.start, "string-layout", "a test name in ordinary quotes must fit on one line", "write the name on one line, or enclose the lines in a quote fence");
                break :blk "";
            }
            break :blk try lexer.stringLabel(p.arena, written_name, x);
        },
        .invalid => |x| blk: {
            try p.badStringLayout(name, x);
            break :blk "";
        },
    };
    // A test that needs the real OS takes `(io: std::Io)`.
    var params: []ast.Param = if (p.peek().tag == .l_paren) try parseParams(p) else &.{};
    // On one line, for a fix, as a header past the width breaks its parameter onto lines.
    const head = try format.oneLine(p.arena, p.src.text[kw.start..p.tokens[p.pos - 1].end]);
    const panics = try testPanics(p, kw.start, head);
    if (panics != null and params.len == 0 and p.peek().tag == .l_paren) {
        const open = p.peek();
        params = try parseParams(p);
        const code = try p.diags.print("{s} {s} panics {s}", .{ head, try format.oneLine(p.arena, p.src.text[open.start..p.tokens[p.pos - 1].end]), panics.?.written });
        try p.reportPiece(open.start, "test-panics", "a test's parameter comes before `panics`, as a function's parameters come before its result", try p.diags.print("write `{s} {{`", .{code}), .{ kw.start, p.lastEnd() }, code);
    }
    const body = try p.parseBlock(kw, "test", if (panics != null) "`{` after the start of the message" else if (params.len > 0) "`{` after the test's parameters" else "`{` after the test's name");
    try p.endStatement();
    return .{ .@"test" = .{
        .start = kw.start,
        .name = label,
        .name_start = name.start,
        .params = params,
        .panics = panics,
        .pending = try skippedBody(p, body, .test_block),
        .body = body.stmts,
        .body_incomplete = body.incomplete,
        .open = body.start,
        .end = body.end,
    } };
}

/// Reports a test's header from `kw`, its `test`, to the last token read, with the fix
/// `panicsHeader` gives, `note` after it, as an edit where the message is `written`.
fn reportPanics(p: *Parser, offset: u32, message: []const u8, note: []const u8, kw: u32, head: []const u8, written: ?[]const u8) !void {
    const fix = try p.diags.print("{s}{s}", .{ try panicsHeader(p, head, written), note });
    const w = written orelse return p.report(offset, "test-panics", message, fix);
    try p.reportPiece(offset, "test-panics", message, fix, .{ kw, p.lastEnd() }, try p.diags.print("{s} panics {s}", .{ head, w }));
}

/// The fix that gives a test's header, `head` (`test "…"` and its parameters), with
/// `panics` and `written`, a string literal, or a stand-in for one.
fn panicsHeader(p: *Parser, head: []const u8, written: ?[]const u8) ![]const u8 {
    if (written) |w| return p.diags.print("write `{s} panics {s} {{`", .{ head, w });
    return p.diags.print("write `{s} panics \"…\" {{`, with the first words of the message it must panic with, as the panic prints them after `panic: `", .{head});
}

/// The fix for Rust's `#[should_panic]` or `#[should_panic(expected = "…")]`, whose
/// `[` is next: the header of the test it is over, if any, with `panics` and the text.
pub fn shouldPanicFix(p: *Parser) ![]const u8 {
    var i = p.pos;
    var expected: ?[]const u8 = null;
    while (p.tokens[i].tag != .newline and p.tokens[i].tag != .eof) : (i += 1) {
        if (p.tokens[i].tag == .string and expected == null) expected = p.text(p.tokens[i]);
    }
    // The next line that is no other attribute, as `#[test]`.
    while (true) {
        while (p.tokens[i].tag == .newline) i += 1;
        if (p.tokens[i].tag != .hash) break;
        while (p.tokens[i].tag != .newline and p.tokens[i].tag != .eof) i += 1;
    }
    const kw = p.tokens[i];
    const head = if (kw.tag == .kw_test and p.tokens[i + 1].tag == .string) head: {
        var end = p.tokens[i + 1].end;
        var k = i + 2;
        // A parameter list may span lines, a header past the width's.
        var depth: usize = 0;
        while (p.tokens[k].tag != .eof and !(depth == 0 and (p.tokens[k].tag == .l_brace or p.tokens[k].tag == .newline))) : (k += 1) {
            switch (p.tokens[k].tag) {
                .l_paren => depth += 1,
                .r_paren => depth -|= 1,
                .newline => continue,
                else => {},
            }
            end = p.tokens[k].end;
        }
        break :head try format.oneLine(p.arena, p.src.text[kw.start..end]);
    } else "test \"…\"";
    return p.diags.print("{s}, and remove this line", .{try panicsHeader(p, head, expected)});
}

/// Reads `panics "…"` after a test's name and parameters, `head`: the start of the
/// message the test must panic with (design/tooling.md, Tests). Null when there is none,
/// or after an error, which is reported: no string, an empty one, one with `${…}`, one in
/// parentheses, or `panic` for `panics`.
fn testPanics(p: *Parser, kw: u32, head: []const u8) !@FieldType(ast.Test, "panics") {
    const word = p.peek();
    if (!p.isWord(word, "panics") and word.tag != .kw_panic) return null;
    _ = p.advance();
    // `panics("…")`, as a call.
    const open = p.peek();
    const parens = open.tag == .l_paren and (p.peekAt(1).tag == .string or p.peekAt(1).tag == .foreign_string) and p.peekAt(2).tag == .r_paren;
    if (parens) _ = p.advance();
    const lit = p.peek();
    if (lit.tag == .foreign_string) {
        _ = p.advance();
        if (parens) _ = p.advance();
        try p.foreignString(lit);
        return null;
    }
    const written: ?[]const u8 = if (lit.tag == .string) p.text(lit) else null;
    if (written != null) {
        _ = p.advance();
        if (parens) _ = p.advance();
    } else {
        // What stands in for the string, up to the body's `{`, is part of this mistake.
        while (p.peek().tag != .l_brace and p.peek().tag != .newline and p.peek().tag != .eof) _ = p.advance();
    }
    if (word.tag == .kw_panic) {
        try reportPanics(p, word.start, "a test that expects a panic says so with `panics` in its header: `panic` is the statement that panics", "", kw, head, written);
        return null;
    }
    if (written == null) {
        try p.report(lit.start, "test-panics", try p.diags.print("`panics` is followed by the start of the message the test must panic with, in quotes, and found {s}", .{try p.describe(lit)}), try panicsHeader(p, head, null));
        return null;
    }
    if (parens) {
        try reportPanics(p, open.start, "`panics` is no call: the start of the message follows it with no parentheses", "", kw, head, written);
        return null;
    }
    switch (try lexer.decodeString(p.arena, written.?)) {
        .bytes => |b| {
            if (b.len == 0) {
                try p.report(lit.start, "test-panics", "`panics \"\"` would pass on any panic, a failed `testing::expect` before the line that should panic among them: the string is the start of the message the test must panic with", try panicsHeader(p, head, null));
                return null;
            }
            return .{ .text = b, .written = written.? };
        },
        .bad_layout => |x| try p.badStringLayout(lit, x),
        .bad_escape => |x| try p.badEscape(lit.start + x.at, x.len),
        // Provisional: nothing in the header is a value to read.
        .interpolation => |at| {
            const token = written.?;
            const layout = lexer.stringLayout(token).layout;
            const before: ?[]const u8 = if (lexer.quoteWidth(token, 0) == 1)
                if (at > 1) try p.diags.print("{s}\"", .{token[0..at]}) else null
            else switch (try lexer.decodeText(p.arena, token, layout.start, at, layout.indent)) {
                .bytes => |bytes| if (bytes.len > 0) try p.quoteRawText(bytes) else null,
                else => unreachable,
            };
            try reportPanics(p, lit.start + at, "the start of the message a test must panic with is plain text: there is no value in a test's header for `${…}` to read", "; for the characters `${`, write `\\${`", kw, head, before);
        },
    }
    return null;
}

/// Reports a type declared with the name of a habit, as `struct Option<T>`, whose
/// `params` are written as given, as `<T>`, or empty.
fn habitName(p: *Parser, keyword: []const u8, name: ast.Name, params: []const u8) !void {
    const h = std.meta.stringToEnum(Habit, name.text) orelse return;
    // A `Pin` of the program's, as a pin of a chip, is a type, and `Pin<T>` then names it.
    if (h == .Pin) return;
    const read, const instead, const renamed, const other = switch (h) {
        .Box => .{ "Box<T>", "a field that holds its value elsewhere is marked `indirect`", "Crate", "to hold a value elsewhere, remove it and mark the field `indirect`, as in `next: indirect Node`" },
        .Option => .{ "Option<T>", "an optional is written `?T`", "Choice", "for an optional, remove it and write `?T`" },
        .Result => .{ "Result<T, E>", "a value or an error is written `T!E`", "Outcome", "for a value or an error, remove it and write `T!E`" },
        .Pin => unreachable,
    };
    const fix = try p.diags.print("rename it, and each use, as in `{s} {s}{s}`", .{ keyword, renamed, params });
    try p.report(
        name.start,
        "reserved-name",
        try p.diags.print("`{s}` names no type, so no type can take the name: `{s}` is read as Rust's, and here {s}", .{ name.text, read, instead }),
        if (params.len > 0) try p.diags.print("{s}; or, {s}", .{ fix, other }) else fix,
    );
}

/// A name a declaration gives. A reserved word is reported and then read as a name, so
/// the rest of the declaration is still checked; a binding's uses in its scope read it
/// as the name too (`Parser.refused`).
pub fn parseDeclName(p: *Parser, what: []const u8, after: []const u8) Error!ast.Name {
    const t = p.peek();
    if (lexer.isReserved(t.tag)) {
        const binding = for ([_][]const u8{ "local", "parameter", "counter", "item" }) |w| {
            if (std.mem.eql(u8, what, w)) break true;
        } else false;
        if (binding) try refuseBinding(p, t, what) else try p.report(t.start, "reserved-word", try reservedMessage(p, t, what), "choose another name");
    } else if (t.tag != .ident) {
        return p.fail(t.start, try p.diags.print("expected a name after {s}, found {s}", .{ after, try p.describe(t) }), null);
    }
    _ = p.advance();
    return .{ .text = p.text(t), .start = t.start };
}

/// Reports the reserved word `t` where the name of a binding, `what`, was due, with Go's
/// doubled letter, as `tt` for `test`, which no reserved word is, and reads its uses in
/// scope as that name.
fn refuseBinding(p: *Parser, t: Token, what: []const u8) !void {
    const first = std.ascii.toLower(p.text(t)[0]);
    try p.report(t.start, "reserved-word", try reservedMessage(p, t, what), try p.diags.print("choose another name, as `{c}{c}`", .{ first, first }));
    try p.refused.append(p.arena, p.text(t));
}

fn reservedMessage(p: *Parser, t: Token, what: []const u8) ![]const u8 {
    return p.diags.print("`{s}` is a reserved word, so it can't name {s} {s}", .{ p.text(t), diag.article(what), what });
}

/// `fn name(params) ret { body }`, `fn Type.name(…)` or `fn (value: Type).name(…)`.
pub fn parseFn(p: *Parser) Error!ast.Decl {
    const kw = p.peek();
    const f = try p.parseFnHead(null);
    // Rust's `fn iter(&self) -> Iter<T>`: a function that gives an iterator value.
    if (f.on_value and std.mem.eql(u8, f.name.text, "iter")) {
        const v = f.params[0];
        try p.report(f.name.start, "iterator", "`iter` gives another language's iterator value, and there is none: a type is walked by an `iterator` declared on it, whose body gives each item with `yield`, and a `for` names it", try p.diags.print("declare it `iterator ({s}: {s}).iter() V in {s} {{`, with `yield x` for each item, and loop with `for x in {s}.iter() {{`", .{ v.name.text, v.type_name.text, v.name.text, v.name.text }));
    }
    p.export_params = if (p.exporting) f.params else &.{};
    defer p.export_params = &.{};
    p.exporting = false;
    return p.finishFn(kw, f);
}

/// `iterator (c: C).name(params) Item in c { … }`, from `iterator`: a function's header
/// and body (design/control-flow.md, Loops over items).
pub fn parseIterator(p: *Parser) Error!ast.Decl {
    const kw = p.peek();
    var f = try p.parseFnHead(null);
    f.iterator = true;
    return p.finishFn(kw, f);
}

pub fn finishFn(p: *Parser, kw: Token, head: ast.Fn) Error!ast.Decl {
    var f = head;
    // Keep a bodyless header until we can point at its read-only declaration.
    var next = p.pos;
    while (p.tokens[next].tag == .newline) next += 1;
    if ((p.peek().tag == .newline or p.peek().tag == .eof) and p.tokens[next].tag != .l_brace) {
        f.bodyless = true;
        f.end = p.tokens[p.pos - 1].end;
        try p.endStatement();
        return .{ .func = f };
    }
    p.fn_start = kw.start;
    defer p.fn_start = null;
    const body = if (f.iterator)
        try p.parseFnBlock(kw, "iterator", "`{` after the iterator's signature", false)
    else
        try p.parseFnBlock(kw, "function", "`{` after the function's signature", f.place != null);
    try p.endStatement();
    f.body = body.stmts;
    f.body_incomplete = body.incomplete;
    f.open = body.start;
    f.end = body.end;
    f.pending = try skippedBody(p, body, if (f.iterator) .iterator else if (f.place != null) .place else .function);
    return .{ .func = f };
}

fn skippedBody(p: *Parser, body: ast.Block, kind: @FieldType(ast.Fn.Pending, "kind")) !?*ast.Fn.Pending {
    if (p.next_skip == p.skips.len or p.skips[p.next_skip][1] != body.end) return null;
    std.debug.assert(p.skips[p.next_skip][0] == body.start);
    p.next_skip += 1;
    const pending = try p.arena.create(ast.Fn.Pending);
    pending.* = .{ .open = body.start, .imports = p.imports.items, .kind = kind };
    return pending;
}

/// `interface Name extends A, B { … }`: the signature of each function, one to a line,
/// with no body. A body, type parameters on the interface or on a function, and a line
/// that is not a signature are reported.
pub fn parseInterface(p: *Parser) Error!ast.Decl {
    return interfaceAfter(p, p.advance(), null);
}

/// The rest of an interface after its keyword `kw`, and its name if it is `named` already.
fn interfaceAfter(p: *Parser, kw: Token, named: ?ast.Name) Error!ast.Decl {
    const name = named orelse try p.parseDeclName("interface", "`interface`");
    try habitName(p, "interface", name, "");
    if (p.peek().tag == .less) {
        const lt = p.peek();
        _ = try p.parseTypeParams();
        try p.report(lt.start, "not-built", try p.diags.print("an interface with type parameters, as `{s}`, is not built yet", .{p.src.text[lt.start..p.tokens[p.pos - 1].end]}), try p.diags.print("remove `{s}`, and name the types its functions take", .{p.src.text[lt.start..p.tokens[p.pos - 1].end]}));
    }
    var extends: std.ArrayList(ast.Path) = .empty;
    const after = p.peek();
    if (after.tag == .keyword and (std.mem.eql(u8, p.text(after), "extends") or std.mem.eql(u8, p.text(after), "implements"))) {
        _ = p.advance();
        if (std.mem.eql(u8, p.text(after), "implements")) {
            try p.report(after.start, "syntax", "an interface extends another, and only a struct or an enum implements one", try p.diags.print("write `interface {s} extends {s} {{`", .{ name.text, p.text(p.peek()) }));
        }
        try extends.append(p.arena, try p.parsePath("an interface after `extends`"));
        while (p.peek().tag == .comma) {
            _ = p.advance();
            try extends.append(p.arena, try p.parsePath("an interface after `,`"));
        }
    }
    _ = try p.expect(.l_brace, if (extends.items.len > 0) "`,` or `{` after an interface" else "`{` after the interface's name");
    var fns: std.ArrayList(ast.Fn) = .empty;
    var end: u32 = undefined;
    while (true) {
        p.skipNewlines();
        const t = p.peek();
        if (t.tag == .r_brace) {
            _ = p.advance();
            end = t.start;
            break;
        }
        if (t.tag == .eof) {
            try p.report(kw.start, "syntax", "this interface has no closing `}`", "add `}` after its last function");
            end = t.start;
            break;
        }
        if (t.tag == .hash and p.isWord(p.peekNext(), "also_mut")) {
            _ = try p.parseMark();
            try p.report(t.start, "not-built", "an interface requiring a writable twin is not built", "remove `#also_mut` and require the read-only function alone");
            continue;
        }
        // Rust's habit from `impl` blocks: an interface's functions are as visible as it.
        if (t.tag == .keyword and std.mem.eql(u8, p.text(t), "pub") and p.peekNext().tag == .kw_fn) {
            try p.report(t.start, "misplaced-pub", "the functions of an interface are as visible as the interface, because a type that implements it gives every one", "remove `pub`; a `pub` interface shows its functions to other modules");
            _ = p.advance();
            continue;
        }
        if (p.isKeyword(t, "iterator")) {
            try p.report(t.start, "iterator-interface", try p.diags.print("an iterator is no member of an interface: `{s}` calls its functions through a table, and an iterator is no function, but the loop over a type's items, named in a `for`", .{name.text}), "remove it from the interface, and declare it on each type that implements it, as in `iterator (x: T).name() V { … }`; a loop that takes the interface walks it by a position, as an index, and a function of the interface that gives the item at it, in a `for let`");
            p.skipStatement();
            if (p.peek().tag == .l_brace) {
                _ = p.advance();
                p.skipPastClose();
            }
            continue;
        }
        if (t.tag != .kw_fn) {
            try p.report(t.start, "syntax", try p.diags.print("expected `fn` or `}}` in an interface, found {s}: an interface holds the signatures of its functions, and nothing else", .{try p.describe(t)}), "write each function's signature on a line of its own, as in `fn (w: mut Self)->write(text: String) !IoError`; a value belongs in a struct that implements the interface");
            p.skipStatement();
            continue;
        }
        var f = p.parseFnHead(name.text) catch |err| switch (err) {
            error.Syntax => {
                p.skipStatement();
                continue;
            },
            else => |e| return e,
        };
        f.end = p.tokens[p.pos - 1].end;
        const open = p.peek();
        if (open.tag == .l_brace) {
            _ = p.advance();
            p.skipPastClose();
            try p.report(open.start, "not-built", try p.diags.print("a function of an interface has no body: `{s}` is written by each type that implements `{s}`, and default bodies are not built", .{ f.name.text, name.text }), try p.diags.print("remove the body, and give each type that implements `{s}` its own `{s}`; code they share goes in a plain function that takes the interface, as in `fn {s}_of(x: {s}, …)`", .{ name.text, f.name.text, f.name.text, name.text }));
        }
        try fns.append(p.arena, f);
        try p.endStatement();
    }
    try p.endStatement();
    return .{ .interface = .{ .start = kw.start, .name = name, .extends = extends.items, .fns = fns.items, .end = end } };
}

/// A function's header, from `fn` to its return type and `in`, without its body. In an
/// interface, named `iface`, type parameters after its name are reported, and the rest
/// of the line is skipped.
pub fn parseFnHead(p: *Parser, iface: ?[]const u8) Error!ast.Fn {
    const kw = p.advance();
    var owner: ?ast.Name = null;
    var values: []ast.Param = &.{};
    var name: ast.Name = undefined;
    var sep: Sep = .{ .start = 0, .arrow = false };
    var type_params: []ast.TypeParam = &.{};
    var operator: ?ast.Operator = null;
    if (p.isWord(p.peek(), "operator")) {
        if (ast.BinOp.fromToken(null, p.peekNext().tag)) |bin| if (ast.Operator.fromBinary(bin)) |op| {
            try @import("recovery.zig").operatorHabit(p, p.peek().start, op, "T", "C++'s `operator` name");
            return error.Syntax;
        };
    }
    if (p.peek().tag == .minus) {
        const symbol = p.advance();
        operator = .neg;
        name = .{ .text = p.text(symbol), .start = symbol.start };
    } else if (p.peek().tag == .l_paren) {
        var reported = false;
        values = try parseValues(p, &reported);
        const symbol = p.peek();
        if (ast.BinOp.fromAssignmentToken(symbol.tag)) |op| {
            return p.fail(symbol.start, "an assignment operator is derived from its binary operator, not declared separately", try p.diags.print("declare `{s}` returning the left operand's type; use `{s}` on a writable place", .{ op.symbol(), p.text(symbol) }));
        }
        if (ast.BinOp.fromToken(null, symbol.tag)) |op| {
            if (ast.Operator.comparison(op)) |form| if (op != form.base.binary().?) {
                return p.fail(symbol.start, "this comparison is derived, not declared separately", try p.diags.print("declare `{s}` instead", .{form.base.symbol()}));
            };
            operator = ast.Operator.fromBinary(op) orelse return p.fail(symbol.start, "this symbol cannot be declared as an operator", "declare `+`, `-`, `*`, `/`, `==` or `<`, or give this operation a function name");
            _ = p.advance();
            name = .{ .text = p.text(symbol), .start = symbol.start };
            if (values.len != 1) return operatorArity(p, symbol.start);
        } else {
            owner = values[0].type_name;
            name = try parseNameAfterValue(p, values[0], reported, &sep);
        }
    } else if (p.peek().tag == .question or (p.std_source and p.peek().tag == .l_bracket)) {
        // `fn ?T.f(…)`, `fn ?(T: serde::Deserialize).f(…)`, or `fn [N]T.filled(…)`: a function
        // on a built-in type, which only `std` declares (the checker says so).
        const at = p.peek().start;
        const what = if (p.peek().tag == .question) "a type after `fn ?`" else "a type after `fn [`";
        const node = try p.typePrefix(what);
        owner = .{ .text = try node.text(p.arena), .start = at };
        _ = try p.expect(.dot, "`.` and the function's name after the type");
        name = try p.parseDeclName("function", "`.`");
    } else {
        // `fn Self.new()`: a function an interface requires of the type itself.
        // Outside an interface `fn Self.new()` attaches to no type, which the checker reports.
        const self_owner = p.peek().tag == .keyword and std.mem.eql(u8, p.text(p.peek()), "Self") and (p.peekNext().tag == .dot or p.peekNext().tag == .arrow);
        const on_self = iface != null and self_owner;
        if (on_self and p.peekNext().tag == .arrow) {
            const arrow = p.peekNext();
            try p.report(arrow.start, "interface-value", "a function an interface requires of the type itself, `fn Self.f(…)`, takes no value, so it has no `->`, which marks a call that changes the value it is made on", "write `.` for `->`; or declare it on a value, as `fn (x: mut Self)->f(…)`");
            return error.Syntax;
        }
        name = if (on_self or (self_owner and p.peekNext().tag == .dot)) .{ .text = p.text(p.peek()), .start = p.advance().start } else try p.parseDeclName("function", "`fn`");
        // `fn text::Word.new`: a type of another module, which the checker reports.
        while (p.peek().tag == .colon_colon and p.peekNext().tag == .ident and std.ascii.isUpper(p.text(p.peekNext())[0])) {
            _ = p.advance();
            const seg = p.advance();
            name = .{ .text = p.src.text[name.start..seg.end], .start = name.start };
        }
        if (p.peek().tag == .less) type_params = try p.parseTypeParams();
        if (p.peek().tag == .dot) {
            _ = p.advance();
            // `fn Pair<A, B>.new`: the type with its parameters, as a type is written.
            var spelled: std.ArrayList(u8) = .empty;
            try spelled.appendSlice(p.arena, name.text);
            for (type_params, 0..) |t, k| {
                try spelled.print(p.arena, "{s}{s}", .{ if (k == 0) "<" else ", ", t.name.text });
                for (t.constraints, 0..) |c, n| try spelled.print(p.arena, "{s}{s}", .{ if (n == 0) ": " else " & ", c.text });
            }
            if (type_params.len > 0) try spelled.append(p.arena, '>');
            owner = .{ .text = spelled.items, .start = name.start };
            type_params = &.{};
            name = try p.parseDeclName("function", "`.`");
        }
    }
    if (operator != null) {
        if ((iface != null and !operator.?.isComparison()) or kw.tag != .kw_fn) return p.fail(name.start, "an operator is a module-level function, not an interface requirement or iterator", "declare it with `fn` outside the interface, or give the requirement or iterator a name");
        if (p.peek().tag == .less) return p.fail(name.start, "an operator has no type parameters of its own", "write the type's own parameters and any added constraints on the operand type, as in `fn -(a: Vector<T: std::Signed>) Vector<T>`");
    }
    if (iface != null and p.peek().tag == .less) {
        const lt = p.peek();
        if (values.len == 0 and owner != null and std.mem.eql(u8, owner.?.text, "Self")) {
            try p.report(lt.start, "interface-generic", try p.diags.print("a function an interface requires of the type itself has no type parameters: a call on a type parameter, `T.{s}(…)`, names the type's own function, which takes none", .{name.text}), "remove them, and name a concrete type where each is written");
            return error.Syntax;
        }
        try p.report(lt.start, "interface-generic", try p.diags.print("a function of an interface has no type parameters: the interface's table holds one address for each function, and `{s}` would need one for each type it is called with", .{name.text}), try p.diags.print("write a plain function that takes the interface as a parameter and calls its functions, as in `fn {s}<T>(x: {s}, …)`", .{ name.text, iface.? }));
        return error.Syntax;
    }
    if (p.peek().tag == .less) type_params = try p.parseTypeParams();
    const open = p.peek();
    if (open.tag != .l_paren) return p.fail(open.start, try p.diags.print("expected `(` after the function's name, found {s}", .{try p.describe(open)}), try p.diags.print("write `fn {s}() {{` for a function with no parameters", .{name.text}));
    const rest = try parseParams(p);
    if (operator != null and rest.len != 1) return operatorArity(p, name.start);
    try p.returnArrow();
    // C's and Zig's `void` is read as a type; the checker names the fix.
    var ret: ?ast.Name = null;
    // `mut V`, `mut ?V` or `?mut V`: a place handed out (design/memory.md, Names for
    // places); the checker says whether `in` names a `mut` parameter.
    var place: ?ast.Place = null;
    const lead = p.peek();
    if (lead.tag == .keyword and std.mem.eql(u8, p.text(lead), "mut")) {
        place = .{ .start = p.advance().start };
    } else if (lead.tag == .question and p.peekNext().tag == .keyword and std.mem.eql(u8, p.text(p.peekNext()), "mut")) {
        _ = p.advance();
        place = .{ .start = p.advance().start, .maybe = true };
    }
    const r = p.peek();
    // C's `*T` and Rust's `&T` and `indirect T` are read for their errors.
    const habit = r.tag == .star or r.tag == .amp or (r.tag == .keyword and std.mem.eql(u8, p.text(r), "indirect"));
    // `own` before it is read for its error too.
    const own = r.tag == .keyword and std.mem.eql(u8, p.text(r), "own");
    if (r.tag == .l_paren and goResultsAhead(p)) {
        ret = try goResults(p);
    } else if (habit or own or r.tag == .ellipsis or r.tag == .ident or r.tag == .question or r.tag == .l_paren or r.tag == .l_bracket or r.tag == .kw_fn or r.tag == .bang or (r.tag == .keyword and (std.mem.eql(u8, p.text(r), "Self") or std.mem.eql(u8, p.text(r), "export")))) {
        p.type_place = .ret;
        defer p.type_place = .other;
        ret = try p.parseType("a type");
    }
    if (place) |pl| if (ret) |t| {
        if (pl.maybe) {
            // `?mut V!E`, a place that may be absent, or an error: a lookup that may fail is not built.
            if (std.mem.indexOfScalar(u8, t.text, '!')) |bang| try p.report(pl.start, "not-built", try p.diags.print("`?mut {s}` is a place that may be absent, and one beside an error is not built", .{t.text}), try p.diags.print("hand out a place that holds an optional, or the error, `mut ?{s}{s}`, which the caller sets to null or tests; or keep the error and the place apart, a function that may fail and a lookup", .{ t.text[0..bang], t.text[bang..] }));
            ret = .{ .text = try p.diags.print("?{s}", .{t.text}), .start = lead.start };
        }
    } else {
        try p.report(pl.start, "syntax", "`mut` on a result stands before its type, as in `mut V in m`", "give the type after `mut`, and name the `mut` parameter it lies in after it: `mut V in m`");
        place = null;
    };
    // Every value after the first is read as a parameter, so the body is still checked.
    const params = try std.mem.concat(p.arena, ast.Param, &.{ values, rest });
    const view = try parseView(p, name, params, ret);
    if (values.len > 1) {
        const fixed: ast.FnHeader = .{ .value = values[0], .name = name.text, .params = params[1..], .ret = if (ret) |t| t.text else null };
        try p.report(values[1].name.start, "syntax", try p.diags.print("a function is declared on one value, and this one names {d}", .{values.len}), try p.diags.print("keep one value before the dot, and give the others in the parentheses after the name: `{f}`", .{fixed}));
    }
    return .{
        .start = kw.start,
        .owner = owner,
        .type_params = type_params,
        .on_value = operator == null and values.len > 0,
        .operator = operator,
        .sep_start = sep.start,
        .arrow = sep.arrow,
        .name = name,
        .params = params,
        .ret = ret,
        .view = view,
        .place = place,
        .body = &.{},
        .end = 0,
    };
}

/// Whether Go's results, as `(u32, bool)`, start at the `(` next: a `,` inside it.
fn goResultsAhead(p: *Parser) bool {
    var depth: u32 = 0;
    var i = p.pos;
    while (true) : (i += 1) switch (p.tokens[i].tag) {
        .l_paren, .l_bracket, .less => depth += 1,
        .r_paren, .r_bracket, .greater => {
            depth -|= 1;
            if (depth == 0) return false;
        },
        .comma => if (depth == 1) return true,
        .l_brace, .newline, .eof => return false,
        else => {},
    };
}

/// Go's results, `(u32, bool)` or `(n u32, err error)`, from the `(`: reported, and read
/// as the first, so the body is still checked.
fn goResults(p: *Parser) Error!ast.Name {
    const open = p.advance();
    p.paren_depth += 1;
    var types: std.ArrayList([]const u8) = .empty;
    var first: ?ast.Name = null;
    while (true) {
        // A named result, `err error`: the name before the type.
        if (p.peek().tag == .ident and switch (p.peekNext().tag) {
            .ident, .l_bracket, .star => true,
            else => false,
        }) _ = p.advance();
        const start = p.peek().start;
        const t = try p.parseType("a type");
        if (first == null) first = t;
        try types.append(p.arena, p.src.text[start..p.lastEnd()]);
        if (p.peek().tag != .comma) break;
        _ = p.advance();
    }
    const close = try p.expect(.r_paren, "`)` after the results");
    p.paren_depth -= 1;
    const t0 = types.items[0];
    const last = types.items[types.items.len - 1];
    const fix = if (std.mem.eql(u8, last, "error") and types.items.len == 2)
        try p.diags.print("for a result or an error, write `{s}!E`, with `E` an enum of the ways it fails: Go's `return v, nil` is then `return v`, and `return 0, err` is `return err`", .{t0})
    else if (std.mem.eql(u8, last, "error"))
        "for results or an error, declare a struct with a field for each result, and return it or an error, `S!E`, with `E` an enum of the ways it fails"
    else if (std.mem.eql(u8, last, "bool") and types.items.len == 2)
        try p.diags.print("for a value that may be absent, write `?{s}`: Go's `return v, true` is then `return v`, and `return 0, false` is `return null`; for two values, a struct with a field for each", .{t0})
    else
        "declare a struct with a field for each value, and return it";
    try p.report(open.start, "multi-result", try p.diags.print("a function returns one value, and `{s}` is {d}", .{ p.src.text[open.start..close.end], types.items.len }), fix);
    return first.?;
}

fn operatorArity(p: *Parser, at: u32) Error {
    return p.fail(at, "each pair of parentheses in an operator declaration holds exactly one operand", "write `fn (a: T) + (b: T) T` for two operands, or `fn -(a: T) T` for negation");
}

/// `in s` after the return type `ret` of function `name`, if it is there: the parameter
/// a returned view lies in. Two names, or `in` on a function that returns nothing, are
/// reported, and the first name is read.
fn parseView(p: *Parser, name: ast.Name, params: []const ast.Param, ret: ?ast.Name) Error!?ast.Name {
    if (p.peek().tag != .kw_in) return null;
    const kw = p.advance();
    const t = p.peek();
    if (t.tag != .ident) return p.fail(t.start, try p.diags.print("expected the name of a parameter after `in`, found {s}: `in` names the parameter a returned view lies in", .{try p.describe(t)}), "write the parameter's name, as in `fn (s: String).trim() String in s`");
    _ = p.advance();
    const view: ast.Name = .{ .text = p.text(t), .start = t.start };
    if (p.peek().tag == .comma) {
        var names: std.ArrayList(u8) = .empty;
        try names.appendSlice(p.arena, view.text);
        while (p.peek().tag == .comma and p.peekAt(1).tag == .ident) {
            _ = p.advance();
            try names.print(p.arena, ", {s}", .{p.text(p.advance())});
        }
        try p.report(kw.start, "view-two", try p.diags.print("`in {s}` names more than one parameter, and a returned view lies in one: a view into whichever of several arguments is not built", .{names.items}), try p.diags.print("name the one it lies in, as in `in {s}`; for a result that may come from either, take them with `own` or return an owner, a `.clone()`", .{view.text}));
    }
    if (ret == null) {
        // A view of the whole parameter has its type.
        const ty = for (params) |q| {
            if (std.mem.eql(u8, q.name.text, view.text)) break q.type_name.text;
        } else "String";
        try p.report(kw.start, "view-no-result", try p.diags.print("`in {s}` names the parameter a returned view lies in, and `{s}` returns nothing", .{ view.text, name.text }), try p.diags.print("give the type it returns before `in`, as in `fn {s}(…) {s} in {s}`; or remove `in {s}`", .{ name.text, ty, view.text, view.text }));
    }
    return view;
}

/// `(p: Point)` after `fn`: the value a function is declared on. More than one is read
/// too, and the caller reports them. `reported` is set when the error given here also
/// covers a missing `.` before the function's name.
fn parseValues(p: *Parser, reported: *bool) Error![]ast.Param {
    const t = p.peekAt(1);
    const name = nameAfter(p);
    if (t.tag == .r_paren) {
        return p.fail(t.start, "the parentheses after `fn` hold the value the function is declared on, and these are empty", try p.diags.print("name the value and its type, as in `fn (p: Point).{s}(…)`; a function called on the type is declared `fn Point.{s}(…)`", .{ name, name }));
    }
    if (t.tag == .ident and p.peekAt(2).tag == .r_paren) {
        const word = p.text(t);
        if (std.ascii.isUpper(word[0])) {
            return p.fail(t.start, try p.diags.print("the value has no name: `{s}` is a type, and a value is written with its name and its type", .{word}), try p.diags.print("write `fn ({c}: {s}).{s}(…)`, or `fn {s}.{s}(…)` for a function called on the type", .{ std.ascii.toLower(word[0]), word, name, word, name }));
        }
        return p.fail(p.peekAt(2).start, try p.diags.print("the value `{s}` has no type: it is a parameter, and a parameter is written with its type", .{word}), try p.diags.print("write `fn ({s}: Point).{s}(…)`, with the struct that `{s}` belongs to in place of `Point`", .{ word, name, name }));
    }
    // Go's `(p Point)` and `(p *Point)`, read as `p: Point`, or `p: mut Point` where the
    // body changes `p`, so the body is still checked. `(Point p)` is left to the parameter
    // error, since `p: Point` would be a guess at the order.
    const star = p.peekAt(2).tag == .star;
    const ty = p.peekAt(if (star) 3 else 2);
    if (t.tag == .ident and ty.tag == .ident and p.peekAt(if (star) 4 else 3).tag == .r_paren and
        !(std.ascii.isUpper(p.text(t)[0]) and !std.ascii.isUpper(p.text(ty)[0])))
    {
        const open = p.advance();
        p.paren_depth += 1;
        _ = p.advance();
        const star_at = if (star) p.advance().start else 0;
        _ = p.advance();
        const close = p.advance();
        p.paren_depth -= 1;
        // A pointer receiver changes the value where the body does: `mut`, and `->`.
        const changes = star and changesBody(p, p.text(t));
        const mode: ?ast.Mode = if (changes) .{ .kind = .mut, .start = ty.start } else null;
        const value: ast.Param = .{ .name = .{ .text = p.text(t), .start = t.start }, .mode = mode, .type_name = .{ .text = p.text(ty), .start = ty.start } };
        const after = p.peek();
        reported.* = after.tag == .ident;
        const sep = if (changes) "->" else ".";
        const shown = try p.diags.print("({f}){s}", .{ value, sep });
        // Over the separator written, or up to the name where there is none.
        const end = if (after.tag == .dot or after.tag == .arrow) after.end else if (after.tag == .ident) after.start else close.end;
        const code = if (end == close.end) try p.diags.print("({f})", .{value}) else shown;
        const fix = try p.diags.print("write `fn {s}{s}(…)`", .{ shown, name });
        if (star) {
            const message = if (changes)
                try p.diags.print("a function that changes the value it is declared on takes it with `mut`, and its name follows `->`: Go's `({s} *{s})` is `({f})`", .{ value.name.text, value.type_name.text, value })
            else
                try p.diags.print("a function reads the value it is declared on as a parameter, with no pointer: Go's `({s} *{s})` is `({f})`, or `({s}: mut {s})` with `->` where it changes it", .{ value.name.text, value.type_name.text, value, value.name.text, value.type_name.text });
            try p.reportPiece(star_at, "syntax", message, fix, .{ open.start, end }, code);
        } else {
            const dot = if (reported.*) ", and `.` before the function's name, as in its call" else "";
            try p.reportPiece(ty.start, "syntax", try p.diags.print("expected `:` between the value `{s}` and its type `{s}`{s}", .{ value.name.text, value.type_name.text, dot }), fix, .{ open.start, end }, code);
        }
        const values = try p.arena.alloc(ast.Param, 1);
        values[0] = value;
        return values;
    }
    return parseParams(p);
}

/// Whether the body of the function whose header is being read changes `name`: assigns
/// it or a part of it, or calls a method on it with `->` (`changedFrom`).
fn changesBody(p: *Parser, name: []const u8) bool {
    var i = p.pos;
    while (p.tokens[i].tag != .l_brace) : (i += 1) switch (p.tokens[i].tag) {
        .newline, .eof => return false,
        else => {},
    };
    return @import("statements.zig").changedFrom(p, i + 1, name);
}

/// The function's name after the value it is declared on, whose `(` is next, for a fix
/// to show: `f` in `fn ().f()`, and `name` when there is none.
fn nameAfter(p: *Parser) []const u8 {
    var i = p.pos;
    while (p.tokens[i].tag != .r_paren) : (i += 1) {
        switch (p.tokens[i].tag) {
            .eof, .l_brace, .r_brace => return "name",
            else => {},
        }
    }
    const sep = p.tokens[i + 1].tag;
    const n = if (sep == .dot or sep == .arrow) p.tokens[i + 2] else p.tokens[i + 1];
    return if (n.tag == .ident) p.text(n) else "name";
}

/// The `.` or `->` between the value a function is declared on and its name.
const Sep = struct { start: u32, arrow: bool };

/// The `.` or `->` and the function's name after the value it is declared on. Whether
/// the separator agrees with the value's mode is the checker's to say. `reported` is
/// set when a missing `.` has had its error.
fn parseNameAfterValue(p: *Parser, value: ast.Param, reported: bool, sep: *Sep) Error!ast.Name {
    const t = p.peek();
    sep.start = t.start;
    switch (t.tag) {
        .dot => _ = p.advance(),
        .arrow => {
            _ = p.advance();
            sep.arrow = true;
        },
        // Read as the separator the value's mode asks for, so it gets no second error.
        .ident => {
            sep.arrow = value.isMut();
            const s = if (sep.arrow) "->" else ".";
            const what = if (sep.arrow) "a function declared on a `mut` value has a `->`" else "a function declared on a value has a `.`";
            if (!reported) try p.report(t.start, "syntax", try p.diags.print("{s} before its name, as its call does", .{what}), try p.diags.print("write `fn ({f}){s}{s}(…)`", .{ value, s, p.text(t) }));
        },
        else => return p.fail(t.start, try p.diags.print("expected `{s}` and the function's name after the value it is declared on, found {s}", .{ if (value.isMut()) "->" else ".", try p.describe(t) }), try p.diags.print("write `fn ({f}){s}name(…)`", .{ value, if (value.isMut()) "->" else "." })),
    }
    return p.parseDeclName("function", if (sep.arrow) "`->`" else "`.`");
}

/// `(params)`, from the `(` to the `)`.
fn parseParams(p: *Parser) Error![]ast.Param {
    return p.parseParamsOf(false);
}

/// `parseParams`; for an anonymous function's, with `untyped`, a name alone is read as a
/// parameter whose type is left out, with an empty `type_name`.
pub fn parseParamsOf(p: *Parser, untyped: bool) Error![]ast.Param {
    const open = p.advance();
    p.paren_depth += 1;
    var params: std.ArrayList(ast.Param) = .empty;
    const NullableBuffer = struct { param: usize, start: u32, end: u32 };
    var buffers: std.ArrayList(NullableBuffer) = .empty;
    while (p.peek().tag != .r_paren) {
        const misplaced = modeBeforeName(p);
        var param_name = try p.parseDeclName("parameter", "`(` or `,`");
        // Go's `a, b int`: the names before the one its type follows, which share it.
        var group: std.ArrayList(ast.Name) = .empty;
        if (goGroupAhead(p)) {
            while (p.peek().tag == .comma) {
                _ = p.advance();
                try group.append(p.arena, param_name);
                param_name = try p.parseDeclName("parameter", "`,`");
            }
        }
        if (untyped and (p.peek().tag == .comma or p.peek().tag == .r_paren)) {
            try params.append(p.arena, .{ .name = param_name, .mode = null, .type_name = .{ .text = "", .start = param_name.start } });
            if (p.peek().tag == .comma) _ = p.advance();
            continue;
        }
        // Go's `n int`, read as `n: int`, and reported once the type is read.
        const go_typed = misplaced == null and p.goTypeAhead();
        if (!go_typed) _ = try p.expect(.colon, try p.diags.print("`:` and a type after `{s}`, as in `{s}: u32`", .{ param_name.text, param_name.text }));
        const type_start = p.peek().start;
        var mode: ?ast.Mode = null;
        const optional_mut = blk: {
            const q = p.peek();
            if (misplaced != null or q.tag != .question or !p.isKeyword(p.peekAt(1), "mut")) break :blk null;
            _ = p.advance();
            break :blk q;
        };
        const m = misplaced orelse p.peek();
        // A second mode, as `mut own`, or a mode of another language, as `consume`: the
        // word, and the type after it, for the error.
        var second: ?Token = null;
        var habit: ?Token = null;
        if (isModeWord(p, m)) {
            if (misplaced == null) _ = p.advance();
            mode = .{ .kind = if (std.mem.eql(u8, p.text(m), "own")) .own else .mut, .start = m.start };
            // `mut own` and `own mut` are read as the first.
            if (isModeWord(p, p.peek())) second = p.advance();
        } else if (m.tag == .ident and isModeHabit(p.text(m)) and startsType(p.peekAt(1))) {
            // Read as `own`.
            habit = p.advance();
            mode = .{ .kind = .own, .start = m.start };
        }
        var ty = try p.parseType("a type");
        if (misplaced != null) {
            const word = p.text(m);
            const remove = modePrefix(p, m, param_name);
            const fix = try p.diags.print("write `{s}: {s} {s}`", .{ param_name.text, word, ty.text });
            if (second == null) {
                const pieces = try p.arena.dupe(diag.Piece, &.{ remove, .{ .start = ty.start, .end = ty.start, .text = try p.diags.print("{s} ", .{word}) } });
                try p.diags.addEdit(p.src, m.start, "parameter-mode", try p.diags.print("a parameter's mode `{s}` goes after its name and `:`, before its type", .{word}), fix, pieces);
            } else if (std.mem.eql(u8, word, p.text(second.?))) {
                try p.reportPiece(m.start, "parameter-mode", try p.diags.print("`{s}` already has its mode `{s}` after `:`", .{ param_name.text, word }), fix, .{ remove.start, remove.end }, "");
                second = null;
            }
        }
        if (optional_mut) |q| {
            if (p.exporting and std.mem.eql(u8, ty.text, "[]u8")) {
                try buffers.append(p.arena, .{ .param = params.items.len, .start = q.start, .end = p.lastEnd() });
                ty = .{ .text = "?Ptr<u8>", .start = q.start };
                mode = null;
            } else {
                try p.reportPiece(q.start, "parameter-mode", optional_mut_parameter, try p.diags.print("write `{s}: mut {s}` for a place the caller must supply; `mut ?T` instead means a place holding an optional", .{ param_name.text, ty.text }), .{ q.start, m.start }, "");
            }
        }
        if (second) |w| {
            const words = if (misplaced != null)
                try p.diags.print("`{s}` has both `{s}` and `{s}`", .{ param_name.text, p.text(m), p.text(w) })
            else
                try p.diags.print("`{s} {s}` gives `{s}` two modes", .{ p.text(m), p.text(w), param_name.text });
            try p.report(w.start, "parameter-mode", try p.diags.print("{s}, and a parameter has one: `mut` lets the function borrow it to change it, and `own` gives it away", .{words}), try p.diags.print("write `{s}: mut {s}` for the caller to see the changes, or `{s}: own {s}` for the function to take the value", .{ param_name.text, ty.text, param_name.text, ty.text }));
        }
        if (habit) |w| {
            try p.report(w.start, "parameter-mode", try p.diags.print("`{s}` is not a mode: a parameter whose value the function takes is marked `own`", .{p.text(w)}), try p.diags.print("write `{s}: own {s}`", .{ param_name.text, ty.text }));
        }
        if (group.items.len > 0) {
            try goGroup(p, group.items, param_name, type_start);
            for (group.items) |n| try params.append(p.arena, .{ .name = n, .mode = mode, .type_name = ty });
        } else if (go_typed) try p.goTypeColon(param_name, type_start, "parameter");
        try params.append(p.arena, .{ .name = param_name, .mode = mode, .type_name = ty });
        const next = p.peek();
        if (next.tag == .ident) return p.fail(next.start, try p.diags.print("expected `,` or `)` after a parameter, found {s}", .{try p.describe(next)}), "separate the parameters with `,`");
        if (next.tag != .comma) break;
        _ = p.advance();
    }
    _ = try p.closeParen(open);
    p.paren_depth -= 1;
    // Recover as the C signature the edit writes. Reuse an explicit length rather than
    // adding a second one. Insert from the end so each buffer keeps its original index.
    var i = buffers.items.len;
    while (i > 0) {
        i -= 1;
        const buf = buffers.items[i];
        const name = params.items[buf.param].name.text;
        const len_name = try p.diags.print("{s}_len", .{name});
        const has_len = for (params.items) |param| {
            if (std.mem.eql(u8, param.name.text, len_name)) break true;
        } else false;
        const code = if (has_len) "?Ptr<u8>" else try p.diags.print("?Ptr<u8>, {s}: usize", .{len_name});
        const fix = try p.diags.print("write `{s}: {s}` for a C buffer that may be NULL; use `import std::ptr`, test `{s}` for `null`, then write with `ptr::write(ptr::add({s}, i), value)` for indices below `{s}`", .{ name, code, name, name, len_name });
        try p.reportPiece(buf.start, "parameter-mode", optional_mut_parameter, fix, .{ buf.start, buf.end }, code);
        if (!has_len) try params.insert(p.arena, buf.param + 1, .{ .name = .{ .text = len_name, .start = buf.start }, .mode = null, .type_name = .{ .text = "usize", .start = buf.start } });
    }
    return params.items;
}

/// Whether Go's `a, b int` comes next, after the first name: names after `,`, the last
/// with a type after it on its line and no `:`.
fn goGroupAhead(p: *Parser) bool {
    var i = p.pos;
    while (p.tokens[i].tag == .comma and p.tokens[i + 1].tag == .ident) i += 2;
    if (i == p.pos) return false;
    const saved = p.pos;
    defer p.pos = saved;
    p.pos = i;
    return p.goTypeAhead();
}

/// Reports Go's `a, b int`, `names` before `last`, whose type starts at `type_start` and
/// was the last read: the edit gives each name the type.
fn goGroup(p: *Parser, names: []const ast.Name, last: ast.Name, type_start: u32) !void {
    const written = p.src.text[type_start..p.lastEnd()];
    var pieces: std.ArrayList(diag.Piece) = .empty;
    var shown: std.ArrayList(u8) = .empty;
    for (names) |n| {
        const end: u32 = n.start + @as(u32, @intCast(n.text.len));
        try pieces.append(p.arena, .{ .start = end, .end = end, .text = try p.diags.print(": {s}", .{written}) });
        try shown.print(p.arena, "{s}: {s}, ", .{ n.text, written });
    }
    try pieces.append(p.arena, .{ .start = last.start + @as(u32, @intCast(last.text.len)), .end = type_start, .text = ": " });
    try shown.print(p.arena, "{s}: {s}", .{ last.text, written });
    const first_end = names[0].start + @as(u32, @intCast(names[0].text.len));
    try p.diags.addEdit(p.src, first_end, "type-colon", "each parameter is written with its own type, after its name and `:`: Go's `a, b int` gives one to several", try p.diags.print("write `{s}`", .{shown.items}), pieces.items);
}

/// A parameter mode before `name:`, instead of in the type or absent on a field.
fn modeBeforeName(p: *Parser) ?Token {
    const first = p.peek();
    return if (isModeWord(p, first) and p.peekAt(1).tag == .ident and p.peekAt(2).tag == .colon) p.advance() else null;
}

/// Drop the mode and its spacing, but not a newline or comment before the name.
fn modePrefix(p: *Parser, mode: Token, name: ast.Name) diag.Piece {
    return .{ .start = mode.start, .end = if (std.mem.trim(u8, p.src.text[mode.end..name.start], " \t").len == 0) name.start else mode.end, .text = "" };
}

const optional_mut_parameter = "`?mut` describes a result that may return no writable place; it is not a parameter mode";

/// Whether `t` is `own` or `mut`, a parameter's mode.
pub fn isModeWord(p: *Parser, t: Token) bool {
    return t.tag == .keyword and (std.mem.eql(u8, p.text(t), "own") or std.mem.eql(u8, p.text(t), "mut"));
}
