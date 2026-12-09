//! Read declaration and member marks, their arguments, and export prefixes.

const std = @import("std");
const ast = @import("../ast.zig");
const lexer = @import("../lexer.zig");
const Token = lexer.Token;
const Error = @import("../parser.zig").Error;
const Parser = @import("../parser.zig").Parser;

/// What `exportPrefix` read: where the word is, and whether `pub` came after it.
const ExportPrefix = struct { at: u32, public: bool = false };

/// Reads `export` before a declaration at the top level, or a habit of another language
/// for it: Rust's `extern "C" fn` with a body, Zig's `@export` written before `fn`.
/// Returns where it is when a function, a struct or a constant follows, which is then
/// marked (`markExported`, `markExportedStruct`, `Const.exported`); what else follows it
/// is reported, and read as if `export` weren't there.
pub fn exportPrefix(p: *Parser) Error!?ExportPrefix {
    const kw = p.peek();
    if (kw.tag == .ident and std.mem.eql(u8, p.text(kw), "extern")) return externHabit(p);
    if (kw.tag == .invalid and std.mem.eql(u8, p.text(kw), "@") and p.isKeyword(p.peekNext(), "export")) {
        const word = p.peekNext();
        if (p.peekAt(2).tag == .kw_fn) {
            try p.reportEdit(kw.start, "export-habit", "there are no built-in functions with `@`: a function C calls is declared `export fn`", .{ kw.start, word.end }, "export", "");
            _ = p.advance();
            _ = p.advance();
            return .{ .at = kw.start };
        }
        try p.report(kw.start, "export-habit", "there is no `@export`: a function C calls is declared `export fn`, and C calls it by its own name", "remove this line, and write `export` before the function's `fn`");
        p.skipStatement();
        return null;
    }
    if (!p.isKeyword(kw, "export")) return null;
    _ = p.advance();
    var next = p.peek();
    var public = false;
    if (p.isKeyword(next, "pub")) {
        const what = if (p.peekNext().tag == .kw_struct) "see the struct, `export` that C has it too" else if (p.isKeyword(p.peekNext(), "const")) "see the constant, `export` that C has it too" else "see the function, `export` that C calls it too";
        try p.reportEdit(kw.start, "export-pub", try p.diags.print("`pub` comes first, then `export`: `pub` says which modules {s}", .{what}), .{ kw.start, next.end }, "pub export", "");
        _ = p.advance();
        public = true;
        next = p.peek();
    }
    try p.asyncPrefix();
    next = p.peek();
    if (p.isWord(next, "type")) {
        try p.report(kw.start, "export-place", "a type alias is another name for a Kova type, not a declaration for C", "remove `export`; name the alias in the signature of an `export fn` if its type can cross to C");
        return null;
    }
    switch (next.tag) {
        .kw_fn, .kw_struct => return .{ .at = kw.start, .public = public },
        .keyword => if (p.isKeyword(next, "const") or p.isKeyword(next, "iterator")) return .{ .at = kw.start, .public = public } else if (p.isKeyword(next, "interface")) {
            try p.report(kw.start, "export-place", "`export` goes on a function C calls, and an interface isn't exported in the first version", "remove `export`");
        } else {
            try p.report(kw.start, "syntax", try p.diags.print("expected `fn`, `struct` or `const` after `export`, found {s}", .{try p.describe(next)}), "`export` goes before the `fn` of a function C calls, or the `const` of an integer C reads, at the top level of a file");
        },
        .kw_test => try p.report(kw.start, "export-place", "a test is never called, by C either: `export` goes on a function C calls", "remove `export`"),
        .kw_enum => try p.report(kw.start, "export-place", "`export` goes on a function C calls, and an enum isn't exported in the first version: C sees an enum as an integer, which an `export fn` takes or returns", "remove `export`"),
        else => try p.report(kw.start, "syntax", try p.diags.print("expected `fn`, `struct` or `const` after `export`, found {s}", .{try p.describe(next)}), "`export` goes before the `fn` of a function C calls, or the `const` of an integer C reads, at the top level of a file"),
    }
    return null;
}

/// Rust's `extern "C" fn name(…) {`, a function C calls: reported, and read as `export fn`.
/// One with no body declares a C function, which isn't this habit: it is left to the
/// error the line gets. A run of lines of them is read in a loop.
fn externHabit(p: *Parser) Error!?ExportPrefix {
    while (true) {
        const kw = p.peek();
        // What follows a run of them may be another prefix.
        if (kw.tag != .ident or !std.mem.eql(u8, p.text(kw), "extern")) return p.exportPrefix();
        var i = p.pos + 1;
        if (p.tokens[i].tag == .string) i += 1;
        // Rust's `extern "C" { … }` and `extern fn f(…);`, C++'s `extern "C" { … }`: a C
        // function declared here, which `c.h` declares.
        const block = p.tokens[i].tag == .l_brace;
        if (!block and p.tokens[i].tag != .kw_fn) return null;
        const body = !block and for (p.tokens[i..]) |tok| {
            if (tok.tag == .l_brace) break true;
            if (tok.tag == .newline or tok.tag == .eof or tok.tag == .semicolon) break false;
        } else false;
        if (!body) {
            try p.report(kw.start, "c-habit", "there is no `extern`: a C function is declared in C, in the package's `c.h` beside `kova.toml`, and a file with `import c` calls it as `c::name(…)`", "remove this, and declare the function in `c.h`, or `#include` its library's header there");
            p.skipStatement();
            p.skipNewlines();
            continue;
        }
        try p.reportEdit(kw.start, "export-habit", "there is no `extern`: a function C calls is declared `export fn`, and C calls it by its own name", .{ kw.start, p.tokens[i].end }, "export fn", "");
        p.pos = i;
        return .{ .at = kw.start };
    }
}

/// Marks `f` as `export` written at `at`, unless it is attached to a type or generic,
/// which is reported: its name is the C symbol, and C sees one signature.
pub fn markExported(p: *Parser, f: *ast.Fn, at: u32) !void {
    if (f.operator != null) {
        try p.report(at, "export-place", "an operator has no C symbol to export", "remove `export` and write a named `export fn` that applies the operator");
        return;
    }
    if (f.owner) |o| {
        try p.report(at, "export-place", try p.diags.print("an `export fn` is a free function: its name is the C symbol, and `{s}` is attached to `{s}`", .{ f.name.text, o.text }), try p.diags.print("remove `export`, and write a free function C calls, as `export fn {s}_{s}(…)`, which calls this one", .{ try ast.toSnakeCase(p.arena, o.text[0 .. std.mem.indexOfScalar(u8, o.text, '<') orelse o.text.len]), f.name.text }));
        return;
    }
    if (f.type_params.len > 0) {
        try p.report(at, "export-place", try p.diags.print("an `export fn` has one C signature, and `{s}` has type parameters", .{f.name.text}), "remove `export`, and write an `export fn` for each type C calls it with, each calling this one");
        return;
    }
    f.exported = at;
}

/// Marks struct `st` as `export struct`, written at `at`, unless it is generic, which is
/// reported: C sees one layout under one name.
pub fn markExportedStruct(p: *Parser, st: *ast.Struct, at: u32) !void {
    if (st.params.len > 0) {
        try p.report(at, "export-place", try p.diags.print("an `export struct` has one layout in C, under one name, and `{s}` has type parameters", .{st.name.text}), "remove `export`, and write an `export struct` for each type C needs, with the fields of each");
        return;
    }
    st.exported = at;
}

/// Reads a mark, `#name` or `#name(…)`, whose parentheses hold names, alone or with a
/// text after a `:`, as `#used_up(finish, discard, what: "a buffered writer")`.
pub fn parseMark(p: *Parser) Error!ast.Mark {
    const hash = p.advance();
    // A comment of Python's or a shell's, as `# a note`.
    if (p.peek().start > hash.end or p.peek().tag == .newline or p.peek().tag == .eof) return p.fail(hash.start, "a comment starts with `//`, and a `#` starts none", "write `//` in place of `#`");
    // Rust's `#[should_panic]` over a test.
    if (p.peek().tag == .l_bracket and p.isWord(p.peekAt(1), "should_panic")) {
        try p.report(hash.start, "test-panics", "there are no attributes: a test that expects a panic says so in its header, with the start of the message, and passes only if it ends in a panic with that message", try p.shouldPanicFix());
        return error.Syntax;
    }
    // Rust's `#[no_mangle]`, above `pub extern "C" fn`.
    if (p.peek().tag == .l_bracket and p.isWord(p.peekAt(1), "no_mangle")) {
        try p.report(hash.start, "export-habit", "there are no attributes: a function C calls is declared `export fn`, and C calls it by its own name", "remove this line, and write `export fn`");
        return error.Syntax;
    }
    // Rust's attributes, as `#[derive(Debug)]`.
    if (p.peek().tag == .l_bracket) return p.fail(hash.start, "there are no attributes: a type or a function says what it is in its declaration, and the interfaces a type has follow `implements`", "remove this line");
    const name_token = try p.expect(.ident, "the name of a mark after `#`");
    const name: ast.Name = .{ .text = p.text(name_token), .start = name_token.start };
    // C's `#include <stdio.h>`.
    if (std.mem.eql(u8, name.text, "include")) {
        try p.report(hash.start, "c-habit", "a C header is included in the package's `c.h`, beside `kova.toml`, and not in a source file", "move this line to `c.h`, and write `import c` here: `c::name` is then a name of the header");
        return error.Syntax;
    }
    var mark: ast.Mark = .{ .start = hash.start, .name = name };
    // `#key("type")` above an enum with fields; the others of the walk are reported where
    // the declaration after them is known (`attachMarks`).
    if (p.peek().tag == .colon_colon) {
        try libraryMark(p, hash);
        p.skipStatement();
        return error.Syntax;
    }
    if (std.mem.eql(u8, name.text, "key") or std.mem.eql(u8, name.text, "value") or std.mem.eql(u8, name.text, "tag")) {
        mark.wire = try wireArgs(p, hash, name_token, false);
        mark.parens = true;
        const after = p.peek();
        if (after.tag != .newline and after.tag != .eof) {
            try p.report(after.start, "wire-mark", try p.diags.print("`#{s}(…)` above a declaration goes on a line of its own", .{name.text}), "end the line after the mark; put the enum on the next line");
            p.skipStatement();
        } else try p.endStatement();
        mark.wire_error = mark.wire == null;
        return mark;
    }
    if (std.mem.eql(u8, name.text, "also_mut")) {
        if (p.peek().tag == .l_paren) {
            try p.report(hash.start, "also-mut", "`#also_mut` takes no arguments", "write `#also_mut` alone on its line");
            p.skipStatement();
        } else try p.endStatement();
        return mark;
    }
    if (std.mem.eql(u8, name.text, "c")) {
        if (p.peek().tag == .l_paren and p.tokens[p.pos + 1].tag == .ident and
            std.meta.stringToEnum(ast.CCallMark, p.text(p.tokens[p.pos + 1])) != null and
            p.tokens[p.pos + 2].tag == .r_paren)
        {
            _ = p.advance();
            const word = p.advance();
            _ = p.advance();
            const after = p.peek();
            if (after.tag != .newline and after.tag != .eof) {
                try p.report(after.start, "c-call-mark", "`#c(…)` goes on a line of its own", "end the line after the mark; put the function or test on the next line");
            } else try p.endStatement();
            mark.parens = true;
            mark.args = try p.arena.dupe(ast.MarkArg, &.{.{ .name = .{ .text = p.text(word), .start = word.start }, .text = null }});
            return mark;
        }
        try p.report(hash.start, "c-call-mark", "`#c(…)` takes exactly one word: " ++ ast.CCallMark.choices, "write " ++ ast.CCallMark.choose);
        return error.Syntax;
    }
    if (std.mem.eql(u8, name.text, "blocks") or std.mem.eql(u8, name.text, "never_blocks")) {
        try p.report(hash.start, "syntax", try p.diags.print("`#{s}` is now written `#c({s})`", .{ name.text, name.text }), try p.diags.print("replace this line with `#c({s})` if the function calls or reaches C; otherwise remove it", .{name.text}));
        return error.Syntax;
    }
    if (std.mem.eql(u8, name.text, "compiler")) {
        if (!p.std_source) {
            try p.report(hash.start, "not-built", "only `std` can write `#compiler`: it documents a function supplied by the compiler", "remove this line; write a function body if this is your own function");
        } else if (p.peek().tag == .l_paren) {
            try p.report(hash.start, "compiler-mark", "`#compiler` takes no arguments", "write `#compiler` alone");
        }
        skipMarkArgs(p);
        try p.endStatement();
        return mark;
    }
    if (!std.mem.eql(u8, name.text, "must_use") and !std.mem.eql(u8, name.text, "used_up")) {
        try p.report(hash.start, "unknown-mark", try p.diags.print("there is no mark `#{s}`: the marks above a declaration are `#also_mut`, `#c(…)` and, above an enum with fields, `#key(\"…\")`", .{name.text}), "remove this line");
    } else if (!p.std_source) {
        try p.report(hash.start, "not-built", try p.diags.print("only `std` can write `#{s}`: packages can write `#c(…)` on functions that call C", .{name.text}), "remove this line");
    }
    if (p.tokens[p.pos].tag != .l_paren) {
        _ = try p.endStatement();
        return mark;
    }
    _ = p.advance();
    p.paren_depth += 1;
    var args: std.ArrayList(ast.MarkArg) = .empty;
    while (p.peek().tag != .r_paren) {
        const arg = try p.expect(.ident, "a name in the mark's parentheses");
        var said: ?[]const u8 = null;
        if (p.peek().tag == .colon) {
            _ = p.advance();
            const t = try p.expect(.string, "a text after the name's `:`");
            said = switch (try lexer.decodeString(p.arena, p.text(t))) {
                .bytes => |b| b,
                .bad_layout => |x| {
                    try p.badStringLayout(t, x);
                    return error.Syntax;
                },
                else => return p.fail(t.start, "a mark's text has no escape but `\\` and `\\\"`, and no `${…}`", null),
            };
        }
        try args.append(p.arena, .{ .name = .{ .text = p.text(arg), .start = arg.start }, .text = said });
        if (p.peek().tag != .comma) break;
        _ = p.advance();
    }
    _ = try p.expect(.r_paren, "`,` or `)` in the mark");
    p.paren_depth -= 1;
    _ = try p.endStatement();
    mark.args = args.items;
    mark.parens = true;
    return mark;
}

/// Puts `marks` on `d`, the declaration after them: a struct or a function.
pub fn attachMarks(p: *Parser, decl: ?*ast.Decl, all: []ast.Mark) !void {
    var marks = all;
    if (p.std_source) for (marks) |m| {
        if (!std.mem.eql(u8, m.name.text, "compiler")) continue;
        const allowed = if (decl) |d| d.* == .func and d.func.public and d.func.bodyless and !d.func.iterator and d.func.exported == null else false;
        if (!allowed or marks.len != 1) {
            try p.report(m.start, "compiler-mark", "`#compiler` goes alone above a bodyless `pub fn` that documents a compiler-provided function", "remove the mark from an ordinary declaration");
        }
    };
    for (marks) |m| if (std.mem.eql(u8, m.name.text, "also_mut")) {
        if (decl == null or decl.?.* != .func) try p.report(m.start, "also-mut", "`#also_mut` goes on a read-only function or iterator that returns a view of its receiver", "remove this mark, or move it above that declaration");
    };
    var has_c = false;
    for (marks) |m| if (m.cCall() != null) {
        const allowed = if (decl) |d| switch (d.*) {
            .func => |fun| !fun.iterator,
            .@"test" => true,
            else => false,
        } else false;
        if (!allowed) {
            try p.report(m.start, "c-call-mark", "`#c(…)` goes above a `fn` with a body or a `test` that calls C, not here", "remove this line, or move it above the function or test that calls C");
        } else if (has_c) {
            try p.report(m.start, "c-call-mark", "only one `#c(…)` is allowed: choose " ++ ast.CCallMark.choices, "keep " ++ ast.CCallMark.choose);
        }
        has_c = true;
    };
    // The walk's marks: only `#key("…")`, and only above an enum.
    var rest: std.ArrayList(ast.Mark) = .empty;
    for (marks) |m| {
        const w = m.wire orelse {
            if (!m.wire_error) {
                try rest.append(p.arena, m);
            } else if (decl) |d| if (d.* == .@"enum") {
                d.@"enum".marked = true;
            };
            continue;
        };
        const line = p.src.lineSpan(m.start);
        const is_enum = if (decl) |d| d.* == .@"enum" else false;
        if (std.mem.eql(u8, m.name.text, "value")) {
            try p.reportPiece(m.start, "wire-mark", "`#value(\"…\")` goes after a variant's name, as `Open #value(\"open\"),`, and names the text the variant is on the wire", "remove this line, and give each variant its `#value` after its name", line, "");
        } else if (!is_enum) {
            const what = if (decl) |d| switch (d.*) {
                .@"struct" => "a struct, whose keys are its fields': `name: String #key(\"name\"),`",
                .func => "a function",
                else => "this declaration",
            } else "nothing";
            try p.reportPiece(m.start, "wire-mark", try p.diags.print("`#{s}(\"…\")` above a declaration names the key of an enum's tag, and goes above an enum with fields, not {s}", .{ m.name.text, what }), "remove this line, and give each field its key after it", line, "");
        } else if (decl.?.@"enum".key) |first| {
            try p.reportPiece(m.start, "wire-mark", try p.diags.print("`{s}` already has a `#key`, on line {d}: an enum has one tag", .{ decl.?.@"enum".name.text, p.src.lineCol(first.start).line }), "remove this line", line, "");
        } else {
            // `#tag("kind")`, read as the `#key` it means.
            if (std.mem.eql(u8, m.name.text, "tag")) try p.reportEdit(m.start, "wire-mark", "there is no `#tag`: the key of an enum's tag is its `#key`", .{ m.start, w.end }, try p.diags.print("#key({s})", .{w.literal}), "");
            decl.?.@"enum".key = w;
        }
    }
    if (rest.items.len == 0) return;
    marks = rest.items;
    const d = decl orelse {
        if (p.std_source and marks[0].cCall() == null) try p.report(marks[0].start, "syntax", "a mark goes on the struct or the function declared after it, and none is", "declare the struct or the function after it, or remove it");
        return;
    };
    switch (d.*) {
        .@"struct" => |*st| st.marks = marks,
        .func => |*f| f.marks = marks,
        .@"test" => |*t| {
            t.marks = marks;
            for (marks) |m| if (p.std_source and m.cCall() == null) try p.report(m.start, "syntax", "only `#c(…)` goes on a test", "remove this line");
        },
        else => if (p.std_source and marks[0].cCall() == null) try p.report(marks[0].start, "syntax", "a mark goes on the struct or the function declared after it", "move it to the line before a struct or a function"),
    }
}

/// Skips a mark's parentheses and what they hold, if it has them.
fn skipMarkArgs(p: *Parser) void {
    if (p.peek().tag != .l_paren) return;
    var depth: u32 = 0;
    while (true) {
        const t = p.peek();
        switch (t.tag) {
            .eof, .l_brace, .r_brace => return,
            .l_paren => depth += 1,
            .r_paren => {
                depth -= 1;
                if (depth == 0) {
                    _ = p.advance();
                    return;
                }
            },
            else => {},
        }
        _ = p.advance();
    }
}

/// Reports `#name::mark`, a mark a library would declare: not built, and the form kept
/// free for them (design/encoding.md).
fn libraryMark(p: *Parser, hash: Token) !void {
    var end = p.tokens[p.pos - 1].end;
    while (p.peek().tag == .colon_colon) {
        _ = p.advance();
        if (p.peek().tag != .ident) break;
        end = p.advance().end;
    }
    try p.report(hash.start, "not-built", try p.diags.print("a library's own mark, `{s}`, is not built: the marks of the walk are the compiler's, `#key(\"…\")` after a field and `#value(\"…\")` after a variant's name", .{p.src.text[hash.start..end]}), "remove it, and name the field's key on the wire with `#key(\"…\")`");
}

/// What is in a walk mark's parentheses, after `#` (`hash`) and its name: a text, and
/// for a field's `#key`, `, omit_null` (`field`). Null once reported, its parentheses
/// skipped.
fn wireArgs(p: *Parser, hash: Token, name: Token, field: bool) Error!?ast.WireMark {
    const word = p.text(name);
    const shown = if (std.mem.eql(u8, word, "value")) "#value(\"open\")" else "#key(\"name\")";
    if (p.peek().tag != .l_paren) {
        try p.report(hash.start, "wire-mark", try p.diags.print("`#{s}` takes its text in parentheses, as `{s}`", .{ word, shown }), try p.diags.print("write the text it names on the wire: `{s}`", .{shown}));
        return null;
    }
    _ = p.advance();
    p.paren_depth += 1;
    defer p.paren_depth -= 1;
    const t = p.peek();
    if (t.tag != .string) {
        // `#key(name)`: the text without its quotes.
        if (t.tag == .ident and p.tokens[p.pos + 1].tag == .r_paren) {
            const close = p.tokens[p.pos + 1];
            try p.reportEdit(t.start, "wire-mark", try p.diags.print("`#{s}` takes a text in quotes, as written on the wire", .{word}), .{ hash.start, close.end }, try p.diags.print("#{s}(\"{s}\")", .{ word, p.text(t) }), "");
        } else try p.report(t.start, "wire-mark", try p.diags.print("`#{s}` takes a text in quotes, as written on the wire: `{s}`", .{ word, shown }), try p.diags.print("write `{s}`", .{shown}));
        skipToClose(p);
        return null;
    }
    _ = p.advance();
    const bytes = switch (try lexer.decodeString(p.arena, p.text(t))) {
        .bytes => |b| b,
        .interpolation => {
            try p.report(t.start, "wire-mark", try p.diags.print("a mark's text is the text on the wire, so `${{` starts no value in `#{s}(…)`", .{word}), "write `\\${` for the text `${`");
            skipToClose(p);
            return null;
        },
        .bad_escape => |x| {
            try p.report(t.start + x.at, "wire-mark", try p.diags.print("`{s}` starts no escape", .{p.text(t)[x.at..][0..x.len]}), "write `\\\\` for a `\\`, `\\\"` for a `\"`, `\\n` for a new line");
            skipToClose(p);
            return null;
        },
        .bad_layout => |x| {
            try p.badStringLayout(t, x);
            skipToClose(p);
            return null;
        },
    };
    var mark: ast.WireMark = .{ .start = hash.start, .end = 0, .text = bytes, .literal = p.text(t) };
    while (p.peek().tag == .comma) {
        const comma = p.advance();
        const opt = p.peek();
        if (opt.tag == .r_paren) {
            try p.reportPiece(comma.start, "wire-mark", "a mark's parentheses end with no `,`", "remove the `,`", .{ comma.start, comma.end }, "");
            skipToClose(p);
            return null;
        }
        if (opt.tag != .ident) {
            try p.report(opt.start, "wire-mark", try p.diags.print("`#{s}` takes its text, and for a field `, omit_null`", .{word}), "remove what follows the text");
            skipToClose(p);
            return null;
        }
        const opt_word = p.text(opt);
        _ = p.advance();
        if (std.mem.eql(u8, opt_word, "omit_null") and field and std.mem.eql(u8, word, "key")) {
            mark.omit_null = true;
            mark.omit_at = opt.start;
            continue;
        }
        const span: [2]u32 = .{ comma.start, opt.end };
        if (std.mem.eql(u8, opt_word, "omit_null")) {
            try p.reportPiece(opt.start, "wire-mark", try p.diags.print("`omit_null` leaves a field's null out, and goes in a field's `#key`, not in {s}", .{if (std.mem.eql(u8, word, "value")) "a variant's `#value`" else "an enum's `#key`"}), "remove `, omit_null`", span, "");
        } else if (p.peek().tag == .colon and std.mem.eql(u8, opt_word, "with")) {
            try p.report(opt.start, "not-built", "there is no `with:`: a field of a type with no `serialize` or `deserialize`, as a dependency's, is held in a struct of the program's own", "declare a struct around it, `struct Ref implements serde::Serialize, serde::Deserialize { value: uuid::Uuid }`, with the two functions written by hand, and give the field that type");
            skipToClose(p);
            return null;
        } else if (std.mem.startsWith(u8, opt_word, "omit") or std.mem.startsWith(u8, opt_word, "skip")) {
            try p.reportPiece(opt.start, "wire-mark", try p.diags.print("there is no `{s}`: the one choice a `#key` takes is `omit_null`, which leaves out a null of a `?T = null` field; every other value is written", .{opt_word}), "remove it", span, "");
        } else {
            try p.reportPiece(opt.start, "wire-mark", try p.diags.print("`#{s}` takes no `{s}`: it takes its text, and for a field `, omit_null`", .{ word, opt_word }), "remove it", span, "");
        }
        skipToClose(p);
        return null;
    }
    const close = p.peek();
    if (close.tag != .r_paren) {
        try p.report(close.start, "wire-mark", try p.diags.print("expected `)` after the text of `#{s}`, found {s}", .{ word, try p.describe(close) }), "close the mark with `)`");
        skipToClose(p);
        return null;
    }
    mark.end = p.advance().end;
    return mark;
}

/// Skips to just past the `)` that closes the mark's parentheses, already open.
fn skipToClose(p: *Parser) void {
    var depth: u32 = 1;
    while (true) {
        const t = p.peek();
        switch (t.tag) {
            .eof, .l_brace, .r_brace => return,
            .l_paren => depth += 1,
            .r_paren => {
                depth -= 1;
                if (depth == 0) {
                    _ = p.advance();
                    return;
                }
            },
            else => {},
        }
        _ = p.advance();
    }
}

/// The mark after a field (`#key("…")`) or after a variant's name (`#value("…")`), if it
/// has one. Any other mark there is reported, and skipped.
pub fn memberMark(p: *Parser, of: enum { field, variant }) Error!struct { mark: ?ast.WireMark, marked: bool } {
    var found: ?ast.WireMark = null;
    const errors = p.diags.items.items.len;
    while (p.peek().tag == .hash) {
        const hash = p.advance();
        const name = p.peek();
        if (name.tag != .ident) {
            if (name.tag == .l_bracket) {
                try p.report(hash.start, "wire-mark", "there are no attributes: a field's key on the wire is written after it, `name: String #key(\"name\")`", "write `#key(\"…\")` after the field's type");
            } else try p.report(hash.start, "wire-mark", "a `#` after a field starts a mark, as `#key(\"name\")`", "remove it, or write `#key(\"…\")`");
            while (p.peek().tag != .comma and p.peek().tag != .r_brace and p.peek().tag != .l_brace and p.peek().tag != .eof) _ = p.advance();
            continue;
        }
        _ = p.advance();
        if (p.peek().tag == .colon_colon) {
            try libraryMark(p, hash);
            skipMarkArgs(p);
            continue;
        }
        const word = p.text(name);
        const own = if (of == .field) "key" else "value";
        const other = if (of == .field) "value" else "key";
        if (std.mem.eql(u8, word, own) or std.mem.eql(u8, word, other)) {
            const mark = try wireArgs(p, hash, name, of == .field) orelse continue;
            if (std.mem.eql(u8, word, other)) {
                // Read as the mark it means.
                const fixed = try p.diags.print("#{s}({s})", .{ own, mark.literal });
                if (of == .field) {
                    try p.reportEdit(hash.start, "wire-mark", "`#value` names a variant's text on the wire, and goes after a variant's name; a field's key is its `#key`", .{ hash.start, mark.end }, fixed, "");
                } else {
                    try p.reportEdit(hash.start, "wire-mark", "`#key` names a field's key; a variant's text on the wire, after its name, is its `#value`", .{ hash.start, mark.end }, fixed, "");
                }
            }
            if (found) |first| {
                try p.reportPiece(hash.start, "wire-mark", try p.diags.print("this {s} already has a `#{s}`, `\"{s}\"`: it has one {s} on the wire", .{ if (of == .field) "field" else "variant", own, first.text, if (of == .field) "key" else "value" }), "remove one of them", .{ hash.start, mark.end }, "");
                continue;
            }
            found = mark;
            continue;
        }
        try unknownMemberMark(p, hash, name, of == .field);
    }
    return .{ .mark = found, .marked = p.diags.items.items.len > errors };
}

/// Reports `#name` after a field or a variant's name, which is no mark there, and skips
/// it: what other languages write there named.
fn unknownMemberMark(p: *Parser, hash: Token, name: Token, field: bool) !void {
    const word = p.text(name);
    const own = if (field) "#key(\"…\")" else "#value(\"…\")";
    // `#rename("customerName")`: the text, as `#key` names it.
    const renames = [_][]const u8{ "rename", "json", "serde", "name", "alias", "field", "tag", "wire" };
    const renaming = for (renames) |r| {
        if (std.mem.eql(u8, word, r)) break true;
    } else false;
    if (renaming) {
        const start = p.pos;
        const string: ?Token = if (p.peek().tag == .l_paren) blk: {
            var k = p.pos;
            while (k < p.tokens.len and p.tokens[k].tag != .r_paren and p.tokens[k].tag != .newline and p.tokens[k].tag != .eof) : (k += 1) {
                if (p.tokens[k].tag == .string) break :blk p.tokens[k];
            }
            break :blk null;
        } else null;
        skipMarkArgs(p);
        const end = if (p.pos > start) p.tokens[p.pos - 1].end else name.end;
        const message = try p.diags.print("there is no mark `#{s}`: {s} on the wire is its `{s}`", .{ word, if (field) "a field's key" else "a variant's text", own });
        if (string) |t| if (lexer.decodeString(p.arena, p.text(t)) catch null) |lit| if (lit == .bytes) {
            return p.reportEdit(hash.start, "unknown-mark", message, .{ hash.start, end }, try p.diags.print("#{s}({s})", .{ if (field) "key" else "value", p.text(t) }), "");
        };
        return p.report(hash.start, "unknown-mark", message, try p.diags.print("write `{s}`", .{own}));
    }
    skipMarkArgs(p);
    const message, const fix = if (std.mem.eql(u8, word, "skip") or std.mem.eql(u8, word, "ignore") or std.mem.eql(u8, word, "transient"))
        .{ try p.diags.print("there is no `#{s}`: every field of a type on the wire is written and read, so a secret isn't sent by a mark someone forgot", .{word}), "remove this field, or declare the type sent as a struct of its own, without it" }
    else if (std.mem.eql(u8, word, "default"))
        .{ "there is no `#default`: a field's default is written after its type, `retries: u32 = 3`, and a key left out reads as it", "remove the mark, and give the field its default with `=`" }
    else if (std.mem.eql(u8, word, "flatten"))
        .{ "there is no `#flatten`: a field's value is written under its own key, and fields shared by the variants of an enum are declared in each", "remove the mark" }
    else if (std.mem.eql(u8, word, "omit_null") or std.mem.eql(u8, word, "omitempty"))
        .{ try p.diags.print("there is no mark `#{s}`: a null left out is the `omit_null` of a field's `#key`", .{word}), "write `#key(\"…\", omit_null)` on a `?T = null` field" }
    else
        .{ try p.diags.print("there is no mark `#{s}` after {s}: the mark there is `{s}`", .{ word, if (field) "a field" else "a variant's name", own }), try p.diags.print("remove it, or write `{s}`", .{own}) };
    try p.report(hash.start, "unknown-mark", message, fix);
}
