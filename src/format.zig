//! The formatter. It builds a document (see `doc.zig`) from the syntax tree, the tokens and
//! the comments, and prints it in 100 columns. It reads the writer's layout for two things
//! only: comments, and a blank line between statements.
//!
//! The tree gives the structure, and the tokens give the place of everything printed:
//! printing a token takes the next one from the file, so each comment comes out before the
//! token it came before, and nothing is lost or reordered.

const std = @import("std");
const arena_backing = @import("arena_backing.zig");
const fresh_stack = @import("host/fresh_stack.zig");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const diag = @import("diag.zig");
const doc = @import("doc.zig");
const Doc = doc.Doc;
const Expr = ast.Expr;
const Tag = lexer.Tag;
const Token = lexer.Token;
const Type = @import("checked.zig").Type;

pub const width = 100;

/// The tree and the text don't match: a bug in the formatter.
const Error = error{ Mismatch, OutOfMemory };

// The unspaced range operator makes the nearest operand look like the whole bound.
fn rangeBoundNeedsParens(e: *const Expr) bool {
    return e.stripParens().kind == .binary;
}

/// The spelling of a generated binary bound (a literal example or a print template).
pub fn binaryRangeBound(comptime text: []const u8) []const u8 {
    return "(" ++ text ++ ")";
}

/// Copy a bound into a diagnostic, keeping written grouping and adding the pair the
/// formatter requires when the expression came from outside a range.
pub fn rangeBoundText(arena: Allocator, source: []const u8, e: *const Expr) ![]const u8 {
    const text = source[e.start..e.end];
    if (e.kind != .paren and rangeBoundNeedsParens(e)) return std.fmt.allocPrint(arena, binaryRangeBound("{s}"), .{text});
    return text;
}

/// Formats a file that parsed without errors.
pub fn format(arena: Allocator, text: []const u8, file: ast.File) Error![]const u8 {
    return formatLexed(arena, text, file, try lexer.tokenize(arena, text));
}

fn formatLexed(arena: Allocator, text: []const u8, file: ast.File, lexed: lexer.Lexed) Error![]const u8 {
    var f = try Formatter.init(arena, text, lexed);
    var docs: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer docs.deinit();
    f.arena = docs.allocator();
    var printer: doc.Printer = .{ .arena = arena, .width = width };
    try printer.out.ensureTotalCapacityPrecise(arena, text.len);
    try f.printFile(file, &printer, &docs);
    if (f.next().tag != .eof) return error.Mismatch;
    return printer.out.items;
}

/// Lay out a replacement statement at its original indentation. A habit fix may
/// supply braces to make the replacement parse; the formatter owns their layout.
pub fn replacementStmt(arena: Allocator, text: []const u8, indent: u32, std_source: bool) error{OutOfMemory}!?[]const u8 {
    var scratch: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const src = try diag.Source.init(a, "", text);
    const lexed = try lexer.tokenize(a, text);
    var diags: diag.List = .{ .arena = a };
    var p: parser.Parser = .{ .arena = a, .src = &src, .tokens = lexed.tokens, .diags = &diags, .std_source = std_source };
    const stmt = p.parseStmt() catch |err| switch (err) {
        error.Syntax => return null,
        else => |e| return e,
    };
    p.skipNewlines();
    if (p.peek().tag != .eof or diags.items.items.len != 0) return null;
    var f = try Formatter.init(a, text, lexed);
    const d = f.stmt(stmt) catch |err| switch (err) {
        error.Mismatch => return null,
        else => |e| return e,
    };
    if (f.next().tag != .eof or f.ci != f.comments.len) return null;
    var printer: doc.Printer = .{ .arena = a, .width = width, .line_indent = indent };
    try printer.write(.{ .from_line = &.{d} });
    return try arena.dupe(u8, printer.out.items[indent..]);
}

/// Gives `sink` each `pub` declaration's header and its public members, using the
/// ordinary formatter's syntax without comments, bodies or the column limit.
pub fn surface(arena: Allocator, text: []const u8, lexed: lexer.Lexed, file: ast.File, sink: anytype) !void {
    var f = try Formatter.init(arena, text, lexed);
    f.comments = &.{};
    f.flat_members = true;
    for (file.decls) |d| {
        const at = switch (d) {
            .@"test" => continue,
            inline else => |x| if (x.public) x.start else continue,
        };
        const exported = isExported(d);
        try f.seek(at, 1 + @as(usize, @intFromBool(exported)));
        const start = f.next().start;
        var head: std.ArrayList(Doc) = .empty;
        try f.declPrefix(&head, true, exported);
        switch (d) {
            .@"struct" => |st| {
                try f.typeHead(&head, .kw_struct, st.params, st.implements, st.conditions, false);
                try sink.add(.@"struct", null, st.name, start, st.end + 1, st.marks, try f.surfaceLine(head));
                for (st.fields, 0..) |field, k| {
                    if (!field.public) continue;
                    try f.seek(field.name.start, 1);
                    const field_start = f.next().start;
                    head = .empty;
                    try (Formatter.FieldItems{ .fields = st.fields }).item(&f, &head, k);
                    try sink.add(.field, st.name.text, field.name, field_start, f.last_end, &.{}, try f.surfaceLine(head));
                }
            },
            .@"enum" => |en| {
                try f.typeHead(&head, .kw_enum, en.params, en.implements, en.conditions, false);
                try sink.add(.@"enum", null, en.name, start, en.end + 1, &.{}, try f.surfaceLine(head));
                for (en.variants, 0..) |variant, k| {
                    try f.seek(variant.name.start, 0);
                    head = .empty;
                    try (Formatter.VariantItems{ .variants = en.variants }).item(&f, &head, k);
                    try sink.add(.variant, en.name.text, variant.name, variant.name.start, f.last_end, &.{}, try f.surfaceLine(head));
                }
            },
            .interface => |it| {
                try f.interfaceHead(&head, it);
                try sink.add(.interface, null, it.name, start, it.end + 1, &.{}, try f.surfaceLine(head));
                for (it.fns) |fun| {
                    try f.seek(fun.start, 0);
                    head = .empty;
                    try f.fnHead(&head, fun);
                    try sink.add(.requirement, it.name.text, fun.name, fun.start, f.last_end, &.{}, try f.surfaceLine(head));
                }
            },
            .alias => |a| {
                try f.aliasDecl(&head, a);
                try sink.add(.alias, null, a.name, start, f.last_end, &.{}, try f.surfaceLine(head));
            },
            .@"const" => |c| {
                try head.append(arena, try f.constDecl(c));
                try sink.add(.@"const", null, c.name, start, f.last_end, &.{}, try f.surfaceLine(head));
            },
            .builtin => |b| {
                try f.builtinDecl(&head, b);
                try sink.add(.builtin, null, b.name, start, f.last_end, &.{}, try f.surfaceLine(head));
            },
            .func => |fun| {
                try f.fnHead(&head, fun);
                try sink.function(fun, start, if (fun.bodyless) fun.end else fun.end + 1, try f.surfaceLine(head));
            },
            .@"test" => unreachable,
        }
    }
}

fn isExported(d: ast.Decl) bool {
    return switch (d) {
        inline .func, .@"struct", .@"const" => |x| x.exported != null,
        else => false,
    };
}

/// `text`, a formatted expression, on one line, as the formatter prints it when it fits:
/// where it broke a line, a space, or nothing after `(` or `[` and before `)` or `]`, and
/// the comma it adds before the closing bracket of a broken list goes. Comments go too.
/// A fenced string's newlines stay. A function body of more
/// than one statement, which no line holds, is shortened to `{ … }`, as an error shortens
/// an `if`: joined, its statements would read as one.
pub fn oneLine(arena: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\n') == null) return text;
    const lexed = try lexer.tokenize(arena, text);
    var tokens: std.ArrayList(Token) = .empty;
    for (lexed.tokens) |t| if (t.tag != .newline and t.tag != .eof) try tokens.append(arena, t);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < tokens.items.len) : (i += 1) {
        const t = tokens.items[i];
        if (i > 0) {
            const gap = text[tokens.items[i - 1].end..t.start];
            if (std.mem.indexOfScalar(u8, gap, '\n') == null) {
                try out.appendSlice(arena, gap);
            } else if (!(isOpen(tokens.items[i - 1].tag) or t.tag == .r_paren or t.tag == .r_bracket)) {
                try out.append(arena, ' ');
            }
        }
        const closes_next = i + 1 < tokens.items.len and isClose(tokens.items[i + 1].tag);
        if (t.tag == .comma and closes_next and std.mem.indexOfScalar(u8, text[t.end..tokens.items[i + 1].start], '\n') != null) continue;
        // A block's `{` follows a space, a struct literal's its type name.
        if (t.tag == .l_brace and i > 0 and tokens.items[i - 1].end < t.start) {
            if (statementsEnd(text, tokens.items, i)) |end| {
                try out.appendSlice(arena, "{ … }");
                i = end;
                continue;
            }
        }
        try out.appendSlice(arena, text[t.start..t.end]);
    }
    return out.items;
}

/// The index of the `}` that closes the block opened at `tokens[open]`, if a line break
/// inside it, outside any bracket, separates two statements.
fn statementsEnd(text: []const u8, tokens: []const Token, open: usize) ?usize {
    var depth: usize = 0;
    var breaks = false;
    for (tokens[open + 1 ..], open + 1..) |t, k| {
        if (isClose(t.tag) and depth == 0) return if (breaks) k else null;
        if (depth == 0 and k > open + 1 and std.mem.indexOfScalar(u8, text[tokens[k - 1].end..t.start], '\n') != null) breaks = true;
        if (isClose(t.tag)) depth -= 1;
        if (isOpen(t.tag) or t.tag == .l_brace) depth += 1;
    }
    return null;
}

fn isOpen(tag: Tag) bool {
    return tag == .l_paren or tag == .l_bracket;
}

fn isClose(tag: Tag) bool {
    return tag == .r_paren or tag == .r_bracket or tag == .r_brace;
}

pub const Outcome = union(enum) {
    /// The file is in its formatted form already.
    unchanged,
    /// The formatted text, which passed every check, and its tree.
    changed: struct { src: *diag.Source, file: ast.File },
    /// The formatter failed, or its text failed a check: a bug in the formatter.
    bug,
};

/// Formats a file that parsed without errors, and checks the result before anyone uses it:
/// the new text must parse to the same tree, ignoring parentheses, with the same comments
/// in the same order, and formatting it again must give the same text.
pub fn formatChecked(arena: Allocator, src: *const diag.Source, file: ast.File, lexed: ?lexer.Lexed, scratch: Allocator) !Outcome {
    const tokens = lexed orelse try lexer.tokenize(scratch, src.text);
    const new_text = formatLexed(scratch, src.text, file, tokens) catch |err| switch (err) {
        error.Mismatch => return .bug,
        else => |e| return e,
    };
    if (std.mem.eql(u8, new_text, src.text)) return .unchanged;

    const new_src = try arena.create(diag.Source);
    // The same file, its module, package and door to `std` (`internals`) with it.
    const text: diag.Source = try .init(arena, src.name, try arena.dupe(u8, new_text));
    new_src.* = src.*;
    new_src.text = text.text;
    new_src.line_starts = text.line_starts;
    var diags: diag.List = .{ .arena = arena };
    // The new text is lexed once, for the parse, the comments and the second formatting.
    const new_lexed = try lexer.tokenize(arena, new_src.text);
    // `std`'s own source may write what only it may, as `Ptr<T>`.
    const new_file = try if (src.in_std) parser.parseStdTokens(arena, new_src, new_lexed.tokens, &diags) else parser.parseIn(arena, new_src, new_lexed.tokens, &diags, .empty);
    if (diags.items.items.len > 0) {
        // The parentheses the formatter puts around a value that breaks across lines can
        // take a file nested to the parser's limit past it (`parser.max_depth`): such a
        // file stays as it is written.
        for (diags.items.items) |d| if (!std.mem.eql(u8, d.name, "nesting")) return .bug;
        return .unchanged;
    }
    if (!sameFile(file, new_file)) return .bug;
    if (!sameComments(src.text, tokens.comments, new_src.text, new_lexed.comments)) return .bug;
    const again = formatLexed(scratch, new_src.text, new_file, new_lexed) catch |err| switch (err) {
        error.Mismatch => return .bug,
        else => |e| return e,
    };
    if (!std.mem.eql(u8, again, new_text)) return .bug;
    return .{ .changed = .{ .src = new_src, .file = new_file } };
}

/// How the line before something on a line of its own is chosen.
const Gap = enum {
    /// No blank line.
    none,
    /// A blank line if the writer left one or more.
    keep,
    /// Always one blank line.
    one,
};

const Formatter = struct {
    arena: Allocator,
    text: []const u8,
    /// Every token but newlines. The last is `eof`.
    tokens: []const Token,
    comments: []const lexer.Comment,
    /// The next token and comment to print.
    ti: usize = 0,
    ci: usize = 0,
    /// The end of the last token or comment printed. A token taken unprinted doesn't move it.
    last_end: u32 = 0,
    /// Whether the header of an `if` or a `for` is being printed, outside any brackets.
    /// There an empty literal takes parentheses, or `Name{}` would read as a name and a block.
    in_header: bool = false,

    /// Put the payload fields of an API variant on its own line with the variant.
    flat_members: bool = false,

    fn init(arena: Allocator, text: []const u8, lexed: lexer.Lexed) !Formatter {
        const tokens = try arena.alloc(Token, lexed.tokens.len);
        var len: usize = 0;
        for (lexed.tokens) |t| {
            if (t.tag == .newline) continue;
            tokens[len] = t;
            len += 1;
        }
        return .{ .arena = arena, .text = text, .tokens = tokens[0..len], .comments = lexed.comments };
    }

    /// Moves to an API item's keyword or name and backs up over its modifiers.
    fn seek(f: *Formatter, at: u32, modifiers: usize) Error!void {
        while (f.next().start < at) f.ti += 1;
        if (f.next().start != at or f.ti < modifiers) return error.Mismatch;
        f.ti -= modifiers;
        f.last_end = f.next().start;
    }

    fn surfaceLine(f: *Formatter, parts: std.ArrayList(Doc)) ![]const u8 {
        return oneLine(f.arena, try doc.print(f.arena, .{ .list = parts.items }, std.math.maxInt(u32)));
    }

    fn next(f: *Formatter) Token {
        return f.tokens[f.ti];
    }

    /// Finalize a run in the document arena. No builder may write to it after this.
    fn list(docs: []const Doc) Doc {
        return if (docs.len == 1) docs[0] else .{ .list = docs };
    }

    /// Save a run assembled on the stack, with the given layout.
    fn save(f: *Formatter, comptime layout: std.meta.Tag(Doc), docs: []const Doc) Error!Doc {
        return @unionInit(Doc, @tagName(layout), try f.arena.dupe(Doc, docs));
    }

    fn commentDoc(f: *Formatter, c: lexer.Comment) Doc {
        f.last_end = c.end;
        f.ci += 1;
        return .{ .comment = std.mem.trimEnd(u8, f.text[c.start..c.end], " \t\r") };
    }

    /// The comments before the next token, inside an expression. One that was on a line of
    /// its own stays on a line of its own.
    fn pending(f: *Formatter, out: *std.ArrayList(Doc)) !void {
        const start = f.next().start;
        while (f.hasPending(start)) {
            const c = f.comments[f.ci];
            if (f.newlineBefore(c.start)) try out.append(f.arena, .hardline);
            try out.append(f.arena, f.commentDoc(c));
        }
    }

    fn hasPending(f: *const Formatter, start: u32) bool {
        return f.ci < f.comments.len and f.comments[f.ci].start < start;
    }

    /// The comment after the last token on its line, if there is one before the next token.
    /// Taken before a place where the line may break, so it stays on its line.
    fn trailing(f: *Formatter, out: *std.ArrayList(Doc)) !void {
        if (f.hasPending(f.next().start) and !f.newlineBefore(f.comments[f.ci].start)) {
            try out.append(f.arena, f.commentDoc(f.comments[f.ci]));
        }
    }

    /// Whether nothing was printed yet on the line `offset` is on.
    fn newlineBefore(f: *Formatter, offset: u32) bool {
        if (f.ti == 0 and f.ci == 0) return true;
        return std.mem.indexOfScalar(u8, f.text[f.last_end..offset], '\n') != null;
    }

    /// Takes the next token, which must have tag `tag`, with the comments before it.
    /// `print` says whether the token itself is printed: parentheses and commas the
    /// formatter removes are taken but not printed, and leave the comments before them to
    /// what is printed next, as if they weren't there. So a comment never lands where a
    /// removed token was, glued to text the caller puts there, as the `,` after an argument.
    fn take(f: *Formatter, out: *std.ArrayList(Doc), tag: Tag, print: bool) !void {
        const t = f.next();
        if (t.tag != tag) return error.Mismatch;
        if (!print) {
            f.ti += 1;
            return;
        }
        try f.pending(out);
        try out.append(f.arena, try f.tokenDoc(t));
    }

    /// Consume a printed token after its comments have been taken.
    fn tokenDoc(f: *Formatter, t: Token) Error!Doc {
        f.ti += 1;
        f.last_end = t.end;
        var written = f.text[t.start..t.end];
        if (t.tag == .string) {
            // A raw string keeps its kind and its text; only `#`s its text doesn't need go.
            if (lexer.isRaw(written)) written = try lexer.fewestHashes(f.arena, written);
            if (std.mem.indexOfScalar(u8, written, '\n')) |first_break| {
                const prefix = switch (lexer.stringLayout(written)) {
                    .layout => |x| x.indent orelse return error.Mismatch,
                    .invalid => return error.Mismatch,
                };
                const fenced = try f.arena.create(Doc.Fenced);
                fenced.* = .{ .text = written, .first_break = first_break, .prefix = prefix };
                return .{ .fenced = fenced };
            }
        }
        return .{ .text = written };
    }

    /// What follows a `:` of a field or a parameter, after `colon`.
    const AfterColon = struct {
        docs: std.ArrayList(Doc) = .empty,
        /// Whether comments end the `:`'s line, so what follows goes one indent deeper.
        deeper: bool,
    };

    /// Takes a `:` and the comments after it. Then what follows it goes in the result's
    /// `docs`, which `endColon` adds after the `:`.
    fn colon(f: *Formatter, out: *std.ArrayList(Doc)) Error!AfterColon {
        try f.take(out, .colon, true);
        var rest: AfterColon = .{ .deeper = false };
        try f.pending(&rest.docs);
        rest.deeper = rest.docs.items.len > 0;
        if (!rest.deeper) try out.append(f.arena, .{ .text = " " });
        return rest;
    }

    fn endColon(f: *Formatter, out: *std.ArrayList(Doc), rest: AfterColon) Error!void {
        try out.append(f.arena, if (rest.deeper) .{ .indent = rest.docs.items } else list(rest.docs.items));
    }

    fn token(f: *Formatter, tag: Tag) Error!Doc {
        const t = f.next();
        if (t.tag != tag) return error.Mismatch;
        if (!f.hasPending(t.start)) return f.tokenDoc(t);
        var out: std.ArrayList(Doc) = .empty;
        try f.pending(&out);
        try out.append(f.arena, try f.tokenDoc(t));
        return list(out.items);
    }

    /// Comments on lines of their own before `before`, each after the line `gap` asks
    /// for, and a comment that ends the line of the code before them. Returns the gap for
    /// what follows: once a comment is on a line of its own, the writer's blank line is kept.
    fn ownLineComments(f: *Formatter, out: *std.ArrayList(Doc), before: u32, gap: Gap) !Gap {
        var g = gap;
        while (f.hasPending(before)) {
            const c = f.comments[f.ci];
            if (f.newlineBefore(c.start)) {
                try f.lineBefore(out, c.start, g);
                g = .keep;
            }
            try out.append(f.arena, f.commentDoc(c));
        }
        return g;
    }

    /// The line break before something on a line of its own that starts at `start`.
    fn lineBefore(f: *Formatter, out: *std.ArrayList(Doc), start: u32, gap: Gap) !void {
        const blank = switch (gap) {
            .none => false,
            .one => true,
            .keep => blankLine(f.text[f.last_end..start]),
        };
        if (blank) try out.append(f.arena, .blank);
        try out.append(f.arena, .hardline);
    }

    fn printFile(f: *Formatter, file_: ast.File, printer: *doc.Printer, docs: *std.heap.ArenaAllocator) Error!void {
        var out: std.ArrayList(Doc) = .empty;
        var gap: Gap = .none;
        for (file_.imports) |_| {
            gap = try f.ownLineComments(&out, f.next().start, gap);
            try f.lineBefore(&out, f.next().start, gap);
            try printPart(printer, docs, &out);
            try f.take(&out, .kw_import, true);
            try out.append(f.arena, .{ .text = " " });
            try f.take(&out, .ident, true);
            while (f.next().tag == .colon_colon) {
                try f.take(&out, .colon_colon, true);
                try f.take(&out, .ident, true);
            }
            if (f.next().tag == .keyword and std.mem.eql(u8, f.text[f.next().start..f.next().end], "as")) {
                try out.append(f.arena, .{ .text = " " });
                try f.take(&out, .keyword, true);
                try out.append(f.arena, .{ .text = " " });
                try f.take(&out, .ident, true);
            }
            gap = .none;
        }
        for (file_.decls, 0..) |d, i| {
            const first = file_.imports.len == 0 and i == 0;
            // Constants in a row keep the writer's blank lines, as statements do, and so
            // do the lines of built-in types.
            const in_row = i > 0 and ((d == .@"const" and file_.decls[i - 1] == .@"const") or (d == .builtin and file_.decls[i - 1] == .builtin));
            gap = try f.ownLineComments(&out, f.next().start, if (first) .none else if (in_row) .keep else .one);
            try f.lineBefore(&out, f.next().start, gap);
            try printPart(printer, docs, &out);
            // A mark on a line of its own above the declaration.
            const marks: []const ast.Mark = switch (d) {
                .@"struct" => |st| st.marks,
                .func => |fun| fun.marks,
                .@"test" => |t| t.marks,
                else => &.{},
            };
            if (d == .@"enum") if (d.@"enum".key) |w| {
                var line: std.ArrayList(Doc) = .empty;
                try f.wireMark(&line, w);
                try out.append(f.arena, list(line.items));
                _ = try f.ownLineComments(&out, f.next().start, .none);
                try out.append(f.arena, .hardline);
            };
            for (marks) |m| {
                try out.append(f.arena, try f.mark(m));
                _ = try f.ownLineComments(&out, f.next().start, .none);
                try out.append(f.arena, .hardline);
            }
            const public = switch (d) {
                .@"test" => false,
                inline else => |x| x.public,
            };
            try f.declPrefix(&out, public, isExported(d));
            try out.append(f.arena, switch (d) {
                .@"struct" => |st| try f.typeDecl(.kw_struct, st.params, st.implements, st.conditions, st.fields.len, FieldItems{ .fields = st.fields }),
                .@"enum" => |en| try f.typeDecl(.kw_enum, en.params, en.implements, en.conditions, en.variants.len, VariantItems{ .variants = en.variants }),
                .interface => |it| try f.interfaceDecl(it),
                .alias => |a| alias: {
                    var line: std.ArrayList(Doc) = .empty;
                    try f.aliasDecl(&line, a);
                    break :alias list(line.items);
                },
                .@"const" => |c| try f.constDecl(c),
                .func => |fun| try f.fnDecl(fun),
                .@"test" => |t| try f.testDecl(t),
                .builtin => |b| builtin: {
                    var line: std.ArrayList(Doc) = .empty;
                    try f.builtinDecl(&line, b);
                    break :builtin list(line.items);
                },
            });
        }
        _ = try f.ownLineComments(&out, f.next().start, .keep);
        try out.append(f.arena, .hardline);
        try printer.write(.{ .list = out.items });
    }

    /// Print the preceding item with its trailing comments and the break before the next
    /// item. No group can look past that break, so its document can be recycled now.
    fn printPart(printer: *doc.Printer, docs: *std.heap.ArenaAllocator, out: *std.ArrayList(Doc)) Error!void {
        try printer.write(.{ .list = out.items });
        out.* = .empty;
        // Keep enough capacity to reuse pages for ordinary function bodies, without
        // keeping the storage for an unusually large declaration for the rest of the file.
        _ = docs.reset(.{ .retain_with_limit = 256 * 1024 });
    }

    fn declPrefix(f: *Formatter, out: *std.ArrayList(Doc), public: bool, exported: bool) Error!void {
        for ([_]bool{ public, exported }) |present| if (present) {
            try f.take(out, .keyword, true);
            try out.append(f.arena, .{ .text = " " });
        };
    }

    fn aliasDecl(f: *Formatter, out: *std.ArrayList(Doc), a: ast.Alias) Error!void {
        try f.take(out, .ident, true);
        try out.append(f.arena, .{ .text = " " });
        try f.take(out, .ident, true);
        try out.append(f.arena, .{ .text = " " });
        try f.take(out, .equal, true);
        try out.append(f.arena, .{ .text = " " });
        try f.typeName(out, a.target.text);
    }

    /// `const name: Type = value`. The parser reports one without its type.
    fn constDecl(f: *Formatter, c: ast.Const) Error!Doc {
        var out: std.ArrayList(Doc) = .empty;
        try f.take(&out, .keyword, true);
        try out.append(f.arena, .{ .text = " " });
        try f.take(&out, .ident, true);
        // With no type, the checker's error (`missing-type`).
        if (c.type_name) |t| {
            try f.take(&out, .colon, true);
            try out.append(f.arena, .{ .text = " " });
            try f.typeName(&out, t.text);
        }
        try out.append(f.arena, .{ .text = " " });
        try f.take(&out, .equal, true);
        try out.append(f.arena, .{ .text = " " });
        try out.append(f.arena, try f.bracketedValue(c.value));
        return list(out.items);
    }

    fn testDecl(f: *Formatter, t: ast.Test) Error!Doc {
        var out: std.ArrayList(Doc) = .empty;
        try f.take(&out, .kw_test, true);
        try out.append(f.arena, .{ .text = " " });
        try f.take(&out, .string, true);
        try out.append(f.arena, .{ .text = " " });
        // `(io: std::Io)`; empty parentheses mean nothing, and go.
        if (t.params.len > 0) {
            try out.append(f.arena, try f.bracketList(t.params.len, true, ParamItems{ .params = t.params }));
            try out.append(f.arena, .{ .text = " " });
        } else if (f.next().tag == .l_paren) {
            try f.take(&out, .l_paren, false);
            try f.take(&out, .r_paren, false);
        }
        if (t.panics != null) {
            try f.take(&out, .ident, true);
            try out.append(f.arena, .{ .text = " " });
            try f.take(&out, .string, true);
            try out.append(f.arena, .{ .text = " " });
        }
        try out.append(f.arena, try f.block(t.body));
        return list(out.items);
    }

    /// `struct Name {` or `enum Name {`, with its type parameters, as in `struct Pair<A, B> {`,
    /// then its fields or variants (see `members`).
    fn typeDecl(f: *Formatter, keyword: Tag, params: []const ast.TypeParam, implements: []const ast.Path, conditions: []const ast.Condition, count: usize, items: anytype) Error!Doc {
        var out: std.ArrayList(Doc) = .empty;
        try f.typeHead(&out, keyword, params, implements, conditions, true);
        if (implements.len == 0) try out.append(f.arena, .{ .text = " " });
        try out.append(f.arena, try f.members(count, items));
        return list(out.items);
    }

    /// The line of a struct or an enum up to its `{`. Its `implements` list stays on the
    /// line where the line fits in the width; past it, one interface a line after
    /// `implements`, each with a `,`, and the `{` on a line of its own (design/generics.md).
    /// `brace`: the space or line break before the `{` is part of it.
    fn typeHead(f: *Formatter, out: *std.ArrayList(Doc), keyword: Tag, params: []const ast.TypeParam, implements: []const ast.Path, conditions: []const ast.Condition, brace: bool) Error!void {
        try f.take(out, keyword, true);
        try out.append(f.arena, .{ .text = " " });
        try f.take(out, .ident, true);
        try f.typeParams(out, params);
        try f.implementsList(out, implements, conditions, brace);
    }

    /// `builtin String implements …`, `std`'s line of a built-in type: as a type's line,
    /// with no `{` (see `typeHead`).
    fn builtinDecl(f: *Formatter, out: *std.ArrayList(Doc), b: ast.Builtin) Error!void {
        try f.take(out, .ident, true);
        try out.append(f.arena, .{ .text = " " });
        try f.typeName(out, b.name.text);
        try f.implementsList(out, b.implements, b.conditions, false);
    }

    /// ` implements A, B if T: B`, the list of a type's line (see `typeHead`).
    fn implementsList(f: *Formatter, out: *std.ArrayList(Doc), implements: []const ast.Path, conditions: []const ast.Condition, brace: bool) Error!void {
        if (implements.len == 0) return;
        try out.append(f.arena, .{ .text = " " });
        try f.take(out, .keyword, true);
        var items: std.ArrayList(Doc) = .empty;
        for (implements, 0..) |path, k| {
            try items.append(f.arena, .line);
            try f.pathDoc(&items, path);
            for (conditions) |c| if (c.on == k) {
                try items.append(f.arena, .{ .text = " " });
                try f.take(&items, if (f.next().tag == .kw_if) .kw_if else .amp_amp, true);
                try items.append(f.arena, .{ .text = " " });
                try f.take(&items, .ident, true);
                for (c.param.constraints, 0..) |q, n| {
                    if (n == 0) {
                        try f.take(&items, .colon, true);
                    } else {
                        try items.append(f.arena, .{ .text = " " });
                        try f.take(&items, .amp, true);
                    }
                    try items.append(f.arena, .{ .text = " " });
                    try f.pathDoc(&items, q);
                }
            };
            if (k + 1 < implements.len) {
                try f.take(&items, .comma, true);
                try f.trailing(&items);
            } else if (f.next().tag == .comma) try f.take(&items, .comma, false);
        }
        try items.append(f.arena, .{ .if_break = "," });
        var whole: std.ArrayList(Doc) = .empty;
        try whole.append(f.arena, .{ .indent = items.items });
        if (brace) try whole.append(f.arena, .line);
        try out.append(f.arena, .{ .group = whole.items });
    }

    /// `{`, one field or variant to a line with a comma after each, and `}`. Comments and
    /// blank lines between them are kept as between statements. `items.item(f, out, k)`
    /// prints item `k`, without its comma.
    fn members(f: *Formatter, count: usize, items: anytype) Error!Doc {
        var out: std.ArrayList(Doc) = .empty;
        try f.take(&out, .l_brace, true);
        if (f.flat_members) {
            for (0..count) |k| {
                try out.append(f.arena, .{ .text = if (k == 0) " " else ", " });
                try items.item(f, &out, k);
                if (f.next().tag == .comma) try f.take(&out, .comma, false);
            }
            if (count > 0) try out.append(f.arena, .{ .text = " " });
            try f.take(&out, .r_brace, true);
            return list(out.items);
        }
        var body: std.ArrayList(Doc) = .empty;
        var gap: Gap = .none;
        for (0..count) |k| {
            gap = try f.ownLineComments(&body, f.next().start, gap);
            try f.lineBefore(&body, f.next().start, gap);
            var item: std.ArrayList(Doc) = .empty;
            try items.item(f, &item, k);
            try item.append(f.arena, .{ .text = "," });
            if (f.next().tag == .comma) try f.take(&item, .comma, false);
            try body.append(f.arena, list(item.items));
            gap = .keep;
        }
        _ = try f.ownLineComments(&body, f.next().start, gap);
        if (body.items.len > 0) {
            try out.append(f.arena, .{ .indent = body.items });
            try out.append(f.arena, .hardline);
        }
        try f.take(&out, .r_brace, true);
        return .{ .from_line = out.items };
    }

    /// A field of a struct or of a variant: `name: Type`, or `name: indirect Type`.
    const FieldItems = struct {
        fields: []const ast.Field,

        fn item(items: FieldItems, f: *Formatter, out: *std.ArrayList(Doc), k: usize) Error!void {
            if (items.fields[k].public) {
                try f.take(out, .keyword, true);
                try out.append(f.arena, .{ .text = " " });
            }
            try f.take(out, .ident, true);
            var rest = try f.colon(out);
            if (items.fields[k].indirect) {
                try f.take(&rest.docs, .keyword, true);
                try rest.docs.append(f.arena, .{ .text = " " });
            }
            try f.typeName(&rest.docs, items.fields[k].type_name.text);
            if (items.fields[k].default) |value| {
                try rest.docs.append(f.arena, .{ .text = " " });
                try f.take(&rest.docs, .equal, true);
                try rest.docs.append(f.arena, .{ .text = " " });
                try rest.docs.append(f.arena, try f.bracketedValue(value));
            }
            if (items.fields[k].key) |w| {
                try rest.docs.append(f.arena, .{ .text = " " });
                try f.wireMark(&rest.docs, w);
            }
            try f.endColon(out, rest);
        }
    };

    /// A variant of an enum: its name, and its fields as a struct's are, one to a line.
    const VariantItems = struct {
        variants: []const ast.Variant,

        fn item(items: VariantItems, f: *Formatter, out: *std.ArrayList(Doc), k: usize) Error!void {
            try f.take(out, .ident, true);
            if (items.variants[k].value) |w| {
                try out.append(f.arena, .{ .text = " " });
                try f.wireMark(out, w);
            }
            const fields = items.variants[k].fields;
            if (fields.len == 0) return;
            try out.append(f.arena, .{ .text = " " });
            try out.append(f.arena, try f.members(fields.len, FieldItems{ .fields = fields }));
        }
    };

    /// `interface Name extends A, B {`, then the signature of each function on a line of
    /// its own, and `}`. Comments and blank lines between them are kept as between
    /// statements.
    fn interfaceDecl(f: *Formatter, it: ast.Interface) Error!Doc {
        var out: std.ArrayList(Doc) = .empty;
        try f.interfaceHead(&out, it);
        try out.append(f.arena, .{ .text = " " });
        try f.take(&out, .l_brace, true);
        var body: std.ArrayList(Doc) = .empty;
        var gap: Gap = .none;
        for (it.fns) |fun| {
            gap = try f.ownLineComments(&body, f.next().start, gap);
            try f.lineBefore(&body, f.next().start, gap);
            var head: std.ArrayList(Doc) = .empty;
            try f.fnHead(&head, fun);
            try body.append(f.arena, list(head.items));
            gap = .keep;
        }
        _ = try f.ownLineComments(&body, f.next().start, gap);
        if (body.items.len > 0) {
            try out.append(f.arena, .{ .indent = body.items });
            try out.append(f.arena, .hardline);
        }
        try f.take(&out, .r_brace, true);
        return list(out.items);
    }

    fn interfaceHead(f: *Formatter, out: *std.ArrayList(Doc), it: ast.Interface) Error!void {
        try f.take(out, .keyword, true);
        try out.append(f.arena, .{ .text = " " });
        try f.take(out, .ident, true);
        if (it.extends.len > 0) {
            try out.append(f.arena, .{ .text = " " });
            try f.take(out, .keyword, true);
            for (it.extends, 0..) |path, k| {
                if (k > 0) try f.take(out, .comma, true);
                try out.append(f.arena, .{ .text = " " });
                try f.pathDoc(out, path);
            }
        }
    }

    /// A name with its module, as `std::Order`.
    fn pathDoc(f: *Formatter, out: *std.ArrayList(Doc), p: ast.Path) Error!void {
        try f.take(out, .ident, true);
        for (1..p.segments) |_| {
            try f.take(out, .colon_colon, true);
            try f.take(out, .ident, true);
        }
    }

    fn fnDecl(f: *Formatter, fun: ast.Fn) Error!Doc {
        var out: std.ArrayList(Doc) = .empty;
        try f.fnHead(&out, fun);
        if (!fun.bodyless) {
            try out.append(f.arena, .{ .text = " " });
            try out.append(f.arena, try f.block(fun.body));
        }
        return list(out.items);
    }

    /// A header, from `fn` or `iterator` to its result type and `in`.
    fn fnHead(f: *Formatter, out: *std.ArrayList(Doc), fun: ast.Fn) Error!void {
        try f.take(out, if (fun.iterator) .keyword else .kw_fn, true);
        try out.append(f.arena, .{ .text = " " });
        // The value a function is declared on stays on the first line; only the parameters
        // after the name break.
        var params = fun.params;
        if (fun.operator) |op| {
            if (op.binary() != null) {
                try f.take(out, .l_paren, true);
                try out.append(f.arena, try f.param(params[0]));
                try f.take(out, .r_paren, true);
                try out.append(f.arena, .{ .text = " " });
                params = params[1..];
            }
            try f.take(out, op.token(), true);
            if (op.binary() != null) try out.append(f.arena, .{ .text = " " });
        } else if (fun.on_value) {
            try f.take(out, .l_paren, true);
            try out.append(f.arena, try f.param(params[0]));
            try f.take(out, .r_paren, true);
            try f.take(out, if (fun.arrow) .arrow else .dot, true);
            params = params[1..];
        } else if (fun.owner) |o| {
            try f.typeName(out, o.text);
            try f.take(out, .dot, true);
        }
        if (fun.operator == null) try f.take(out, .ident, true);
        try f.typeParams(out, fun.type_params);
        try out.append(f.arena, try f.bracketList(params.len, true, ParamItems{ .params = params }));
        if (fun.ret) |r| {
            try out.append(f.arena, .{ .text = " " });
            try f.placeType(out, r.text, fun.place);
        }
        if (fun.view != null) {
            try out.append(f.arena, .{ .text = " " });
            try f.take(out, .kw_in, true);
            try out.append(f.arena, .{ .text = " " });
            try f.take(out, .ident, true);
        }
    }

    fn placeType(f: *Formatter, out: *std.ArrayList(Doc), text: []const u8, place: ?ast.Place) Error!void {
        if (place) |pl| {
            if (pl.maybe) try f.take(out, .question, true);
            try f.take(out, .keyword, true);
            try out.append(f.arena, .{ .text = " " });
            try f.typeName(out, if (pl.maybe) text[1..] else text);
        } else try f.typeName(out, text);
    }

    fn param(f: *Formatter, p: ast.Param) Error!Doc {
        var out: std.ArrayList(Doc) = .empty;
        try f.take(&out, .ident, true);
        var rest = try f.colon(&out);
        if (p.mode != null) {
            try f.take(&rest.docs, .keyword, true);
            try rest.docs.append(f.arena, .{ .text = " " });
        }
        try f.typeName(&rest.docs, p.type_name.text);
        try f.endColon(&out, rest);
        return list(out.items);
    }

    /// `<A, B>`, the type parameters of a declaration, if it has any.
    fn typeParams(f: *Formatter, out: *std.ArrayList(Doc), params: []const ast.TypeParam) Error!void {
        if (params.len == 0) return;
        try f.take(out, .less, true);
        for (params, 0..) |tp, k| {
            if (k > 0) {
                try f.take(out, .comma, true);
                try out.append(f.arena, .{ .text = " " });
            }
            try f.take(out, .ident, true);
            for (tp.constraints, 0..) |c, n| {
                if (n == 0) {
                    try f.take(out, .colon, true);
                } else {
                    try out.append(f.arena, .{ .text = " " });
                    try f.take(out, .amp, true);
                }
                try out.append(f.arena, .{ .text = " " });
                try f.pathDoc(out, c);
            }
        }
        try f.take(out, .greater, true);
    }

    const TypeGroup = union(enum) {
        both,
        canonical,
        // An extra source pair: null if dropped, else where its contents go on close.
        source: ?*std.ArrayList(Doc),
    };

    /// Print the parser's canonical type spelling. Grouping may move, for instance
    /// from `([2]fn())!E` to `[2](fn())!E`. Keep extra source groups only when they
    /// shelter comments. Function parameters (including their delimiters) are a list.
    fn typeName(f: *Formatter, out: *std.ArrayList(Doc), written: []const u8) Error!void {
        var at: usize = 0;
        var cur = out;
        var groups: std.ArrayList(TypeGroup) = .empty;
        while (at < written.len or groups.items.len > 0) {
            const c = if (at < written.len) written[at] else 0;
            const t = f.next();
            if (c == ' ') {
                try cur.append(f.arena, .{ .text = " " });
                at += 1;
            } else if (c == '(' or t.tag == .l_paren) {
                const close = if (t.tag == .l_paren and (c == '(' or f.ci < f.comments.len)) f.closing(f.ti) else f.ti;
                // When both open here, the one that reaches farther goes outside.
                const order = if (c != '(') .gt else if (t.tag != .l_paren) .lt else f.typeGroupOrder(close, written[at..]);
                switch (order) {
                    .eq => {
                        try f.take(cur, .l_paren, true);
                        try groups.append(f.arena, .both);
                        at += 1;
                    },
                    .lt => {
                        try cur.append(f.arena, .{ .text = "(" });
                        try groups.append(f.arena, .canonical);
                        at += 1;
                    },
                    .gt => {
                        const keep = f.commentIn(t.start, f.tokens[close].start);
                        try f.take(cur, .l_paren, keep);
                        try groups.append(f.arena, .{ .source = if (keep) cur else null });
                        if (keep) {
                            cur = try f.arena.create(std.ArrayList(Doc));
                            cur.* = .empty;
                            try cur.append(f.arena, .softline);
                        }
                    },
                }
            } else if (c == ')' or t.tag == .r_paren) {
                switch (groups.pop() orelse return error.Mismatch) {
                    .both => {
                        if (c != ')') return error.Mismatch;
                        try f.take(cur, .r_paren, true);
                        at += 1;
                    },
                    .canonical => {
                        if (c != ')') return error.Mismatch;
                        try cur.append(f.arena, .{ .text = ")" });
                        at += 1;
                    },
                    .source => |outer| if (outer) |parent| {
                        try f.pending(cur);
                        const close = try f.token(.r_paren);
                        try parent.append(f.arena, try f.save(.group, &.{ .{ .indent = cur.items }, .softline, close }));
                        cur = parent;
                    } else try f.take(cur, .r_paren, false),
                }
            } else {
                const s = f.text[t.start..t.end];
                if (c == 0 or s.len == 0 or !std.mem.startsWith(u8, written[at..], s)) return error.Mismatch;
                try f.take(cur, t.tag, true);
                at += s.len;
                if (t.tag == .kw_fn and at < written.len and written[at] == '(') {
                    at += try f.fnTypeParams(cur, written[at..]);
                }
            }
        }
    }

    /// Compare two groups starting at the same place by how much type text each
    /// contains. Spaces, parentheses and trailing parameter commas don't count.
    fn typeGroupOrder(f: *Formatter, close: usize, written: []const u8) std.math.Order {
        var source_len: usize = 0;
        for (f.tokens[f.ti + 1 .. close]) |t| switch (t.tag) {
            .l_paren, .r_paren, .comma => {},
            else => source_len += t.end - t.start,
        };
        var canonical_len: usize = 0;
        var depth: usize = 0;
        for (written) |c| switch (c) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) break;
            },
            ' ', ',' => {},
            else => canonical_len += 1,
        };
        return std.math.order(source_len, canonical_len);
    }

    /// Split the canonical `(...)` spelling at its parameter separators, not at commas
    /// in a nested signature or type argument list. The source's trailing comma, if any,
    /// belongs to `bracketList`, not to the spelling.
    fn fnTypeParams(f: *Formatter, out: *std.ArrayList(Doc), written: []const u8) Error!usize {
        var items: std.ArrayList([]const u8) = .empty;
        var start: usize = 1;
        var depth: usize = 0;
        for (written[1..], 1..) |c, at| {
            if (depth == 0 and (c == ',' or c == ')')) {
                if (at > start) try items.append(f.arena, written[start..at]);
                if (c == ')') {
                    try out.append(f.arena, try f.bracketList(items.items.len, true, FnTypeItems{ .types = items.items }));
                    return at + 1;
                }
                start = at + 2; // `, ` in the canonical spelling.
            } else switch (c) {
                '(', '<' => depth += 1,
                ')', '>' => depth -= 1,
                else => {},
            }
        }
        return error.Mismatch;
    }

    const FnTypeItems = struct {
        types: []const []const u8,

        fn item(items: FnTypeItems, f: *Formatter, i: usize) Error!Doc {
            var out: std.ArrayList(Doc) = .empty;
            try f.typeName(&out, items.types[i]);
            return list(out.items);
        }
    };

    /// `<u32, Order>` after a function's name, as the parser spells them, or Rust's `::<u32>`,
    /// whose `::` the checker reports.
    fn typeArgs(f: *Formatter, out: *std.ArrayList(Doc), type_args: ?*const ast.TypeArgs) Error!void {
        const t = type_args orelse return;
        if (t.colons) try f.take(out, .colon_colon, true);
        try f.typeName(out, t.text);
    }

    /// The index of the `)` that closes the `(` at token `open`.
    fn closing(f: *Formatter, open: usize) usize {
        var depth: usize = 0;
        for (f.tokens[open..], open..) |t, i| {
            switch (t.tag) {
                .l_paren => depth += 1,
                .r_paren => {
                    depth -= 1;
                    if (depth == 0) return i;
                },
                else => {},
            }
        }
        return f.tokens.len - 1;
    }

    /// Whether a comment not taken yet starts between offsets `from` and `to`.
    fn commentIn(f: *Formatter, from: u32, to: u32) bool {
        for (f.comments[f.ci..]) |c| {
            if (c.start >= to) return false;
            if (c.start >= from) return true;
        }
        return false;
    }

    /// `#name`, or `#name(…)` with its names and texts, as a call's arguments are.
    fn mark(f: *Formatter, m: ast.Mark) Error!Doc {
        var out: std.ArrayList(Doc) = .empty;
        try f.take(&out, .hash, true);
        try f.take(&out, .ident, true);
        if (m.parens) try out.append(f.arena, try f.bracketList(m.args.len, true, MarkItems{ .args = m.args }));
        return list(out.items);
    }

    /// `#key("…")`, `#key("…", omit_null)` or `#value("…")`.
    fn wireMark(f: *Formatter, out: *std.ArrayList(Doc), w: ast.WireMark) Error!void {
        try f.take(out, .hash, true);
        try f.take(out, .ident, true);
        try f.take(out, .l_paren, true);
        try f.take(out, .string, true);
        if (w.omit_null) {
            try f.take(out, .comma, true);
            try out.append(f.arena, .{ .text = " " });
            try f.take(out, .ident, true);
        }
        try f.take(out, .r_paren, true);
    }

    const MarkItems = struct {
        args: []const ast.MarkArg,

        fn item(items: MarkItems, f: *Formatter, i: usize) Error!Doc {
            var out: std.ArrayList(Doc) = .empty;
            try f.take(&out, .ident, true);
            if (items.args[i].text != null) {
                try f.take(&out, .colon, true);
                try out.append(f.arena, .{ .text = " " });
                try f.take(&out, .string, true);
            }
            return list(out.items);
        }
    };

    const ParamItems = struct {
        params: []const ast.Param,

        fn item(items: ParamItems, f: *Formatter, i: usize) Error!Doc {
            return f.param(items.params[i]);
        }
    };

    const ArgItems = struct {
        values: []const *Expr,

        /// Each argument is a whole value, so its own parentheses belong to the formatter.
        fn item(items: ArgItems, f: *Formatter, i: usize) Error!Doc {
            return f.wholeValue(items.values[i], .enclosed);
        }
    };

    /// Go's `x, err := f()`, which the checker reports, as written, and the test after it
    /// read with it, `if err != nil {`, `return 0, err`, `}`. In the header of an `if`,
    /// `if x := v;` up to the condition, or Go's `if err := f(); err != nil { … }` whole.
    fn goShort(f: *Formatter, out: *std.ArrayList(Doc), l: ast.Local) Error!void {
        const go = l.go.?;
        // `if err := f(); err != nil {`: read as `_, err := f()`, the `_` at the `if`.
        const folded = go.header != null and go.check != null;
        if (folded) {
            try f.take(out, .kw_if, true);
            try out.append(f.arena, .{ .text = " " });
        }
        // The `_` of `if _, err := f();` is written, that of `if err := f();` isn't.
        const written = !folded or l.name.start != go.header.?.at;
        for (0..go.more.len + @intFromBool(written)) |k| {
            if (k > 0) {
                try f.take(out, .comma, true);
                try out.append(f.arena, .{ .text = " " });
            }
            try f.take(out, .ident, true);
        }
        try out.append(f.arena, .{ .text = " " });
        try f.take(out, .colon, true);
        try f.take(out, .equal, true);
        try out.append(f.arena, .{ .text = " " });
        try out.append(f.arena, try f.bracketedValue(l.value.?));
        if (go.header != null) {
            try f.take(out, .semicolon, true);
            try out.append(f.arena, .{ .text = " " });
        }
        const check = go.check orelse return;
        if (!folded) {
            try out.append(f.arena, .hardline);
            try f.take(out, .kw_if, true);
            try out.append(f.arena, .{ .text = " " });
        }
        for ([_]Tag{ .ident, .bang_equal, .ident }) |tag| {
            try f.take(out, tag, true);
            try out.append(f.arena, .{ .text = " " });
        }
        var test_: std.ArrayList(Doc) = .empty;
        try f.take(&test_, .l_brace, true);
        var ret: std.ArrayList(Doc) = .empty;
        try ret.append(f.arena, .hardline);
        try f.take(&ret, .kw_return, true);
        try ret.append(f.arena, .{ .text = " " });
        if (check.zero) |zero| {
            try ret.append(f.arena, try f.bracketedValue(zero));
            try f.take(&ret, .comma, true);
            try ret.append(f.arena, .{ .text = " " });
        }
        try f.take(&ret, .ident, true);
        try test_.appendSlice(f.arena, &.{ .{ .indent = ret.items }, .hardline });
        try f.take(&test_, .r_brace, true);
        try out.append(f.arena, .{ .from_line = test_.items });
    }

    /// `{`, the statements one indent deeper, `}`, indented from the line the `{` is on.
    fn block(f: *Formatter, stmts: []const ast.Stmt) Error!Doc {
        const in_header = f.bracketed();
        defer f.in_header = in_header;
        var out: std.ArrayList(Doc) = .empty;
        try f.take(&out, .l_brace, true);
        var body: std.ArrayList(Doc) = .empty;
        var gap: Gap = .none;
        for (stmts) |s| {
            // Go's `if x := v; cond {`: its `if` writes the local (`ast.If.Branch.go`).
            if (s == .local) if (s.local.go) |go| if (go.header != null and go.check == null) continue;
            gap = try f.ownLineComments(&body, f.next().start, gap);
            try f.lineBefore(&body, f.next().start, gap);
            try body.append(f.arena, try f.stmt(s));
            gap = .keep;
        }
        // Comments before the `}` belong to the block, and are indented with it.
        _ = try f.ownLineComments(&body, f.next().start, gap);
        if (body.items.len > 0) {
            try out.append(f.arena, .{ .indent = body.items });
            try out.append(f.arena, .hardline);
        }
        try f.take(&out, .r_brace, true);
        return .{ .from_line = out.items };
    }

    fn stmt(f: *Formatter, s: ast.Stmt) Error!Doc {
        var out: std.ArrayList(Doc) = .empty;
        switch (s) {
            .expr => |e| return f.exprStmt(e),
            .@"for" => |l| return f.forStmt(l),
            .@"break" => return f.token(.kw_break),
            .@"continue" => return f.token(.kw_continue),
            // A `panic` never breaks: its reason is one literal.
            .panic => return f.save(.list, &.{ try f.token(.kw_panic), try f.token(.l_paren), try f.token(.string), try f.token(.r_paren) }),
            // Its one value, as a conversion's, has no trailing comma.
            .debug_print => |d| return f.save(.list, &.{ try f.token(.keyword), try f.argList(&.{d.value}, false, d.end) }),
            .unsafe => |u| return f.save(.list, &.{ try f.token(.keyword), .{ .text = " " }, try f.block(u.body.stmts) }),
            // `taskgroup (io, limit: n) {`: the limit is a value inside the parentheses.
            .taskgroup => |g| {
                try f.take(&out, .keyword, true);
                try out.append(f.arena, .{ .text = " " });
                try f.take(&out, .l_paren, true);
                const in_header = f.bracketed();
                try out.append(f.arena, try f.wholeValue(g.cap, .bare));
                if (g.limit) |limit| {
                    try f.take(&out, .comma, true);
                    try out.append(f.arena, .{ .text = " " });
                    try f.take(&out, .ident, true);
                    try f.take(&out, .colon, true);
                    try out.append(f.arena, .{ .text = " " });
                    try out.append(f.arena, try f.closedValue(limit));
                }
                f.in_header = in_header;
                try f.take(&out, .r_paren, true);
                try out.append(f.arena, .{ .text = " " });
                try out.append(f.arena, try f.block(g.body.stmts));
            },
            .lock => |l| {
                try f.take(&out, .keyword, true);
                try out.append(f.arena, .{ .text = " " });
                if (l.mut != null) {
                    try f.take(&out, .keyword, true);
                    try out.append(f.arena, .{ .text = " " });
                }
                try out.append(f.arena, try f.header(l.mutex));
                try out.append(f.arena, .{ .text = " " });
                try out.append(f.arena, try f.block(l.body.stmts));
            },
            // `hold try X {`: its value as a `lock`'s mutex, `try` and all.
            .hold => |h| {
                try f.take(&out, .keyword, true);
                try out.append(f.arena, .{ .text = " " });
                try out.append(f.arena, try f.header(h.value));
                try out.append(f.arena, .{ .text = " " });
                try out.append(f.arena, try f.block(h.body.stmts));
            },
            .local => |l| if (l.go != null) {
                try f.goShort(&out, l);
            } else {
                try f.take(&out, if (l.mutable) .kw_var else .kw_let, true);
                try out.append(f.arena, .{ .text = " " });
                try f.take(&out, .ident, true);
                if (f.typedLiteral(l)) |typed| {
                    try f.typedLocal(&out, l, typed);
                    return list(out.items);
                }
                if (l.type_name != null) {
                    try f.take(&out, .colon, true);
                    try out.append(f.arena, .{ .text = " " });
                    try f.placeType(&out, l.type_name.?.text, l.place);
                }
                // `let size: u8`, which is assigned on each path after it, ends at its type.
                const value = l.value orelse return list(out.items);
                try out.append(f.arena, .{ .text = " " });
                try f.take(&out, .equal, true);
                try out.append(f.arena, .{ .text = " " });
                try out.append(f.arena, try f.bracketedValue(value));
            },
            .assign => |a| {
                try out.append(f.arena, try f.expr(a.target));
                // Go's `a, b = b, a`, which the checker reports.
                const more: ast.Assign.GoMore = if (a.go_more) |m| m.* else .{ .targets = &.{}, .values = &.{} };
                for (more.targets) |t| {
                    try f.take(&out, .comma, true);
                    try out.append(f.arena, .{ .text = " " });
                    try out.append(f.arena, try f.expr(t));
                }
                try out.append(f.arena, .{ .text = " " });
                try f.take(&out, if (a.op) |op| op.syntax().assignment.? else .equal, true);
                try out.append(f.arena, .{ .text = " " });
                try out.append(f.arena, try f.bracketedValue(a.value));
                for (more.values) |v| {
                    try f.take(&out, .comma, true);
                    try out.append(f.arena, .{ .text = " " });
                    try out.append(f.arena, try f.bracketedValue(v));
                }
            },
            .yield => |y| {
                try f.take(&out, .keyword, true);
                try out.append(f.arena, .{ .text = " " });
                try out.append(f.arena, try f.bracketedValue(y.value));
            },
            .ret => |r| {
                try f.take(&out, .kw_return, true);
                if (r.value) |v| {
                    try out.append(f.arena, .{ .text = " " });
                    try out.append(f.arena, try f.bracketedValue(v));
                }
                // Go's `return 0, err`, which the checker reports.
                for (r.go_more) |v| {
                    try f.take(&out, .comma, true);
                    try out.append(f.arena, .{ .text = " " });
                    try out.append(f.arena, try f.bracketedValue(v));
                }
            },
        }
        return list(out.items);
    }

    /// The literal a `let` or `var` gives a type with a conversion, as `u8(5)` in
    /// `let z = u8(5)`, to be written with the type on the name (see `literalTyped`),
    /// unless a comment is among the tokens that move.
    fn typedLiteral(f: *Formatter, l: ast.Local) ?Typed {
        const typed = literalTyped(l.type_name, l.value) orelse return null;
        for (f.comments[f.ci..]) |c| {
            if (c.start >= l.value.?.end) break;
            if (c.start >= l.name.start) return null;
        }
        return typed;
    }

    /// The rest of `let z = u8(5)` or `let z: u8 = u8(5)`, after the name, as
    /// `: u8 = 5`: the type on the name, the literal alone after the `=`.
    fn typedLocal(f: *Formatter, out: *std.ArrayList(Doc), l: ast.Local, typed: Typed) Error!void {
        // Tokens taken and not printed: a type written twice, and parentheses.
        var dropped: std.ArrayList(Doc) = .empty;
        if (l.type_name != null) try f.take(out, .colon, true) else try out.append(f.arena, .{ .text = ":" });
        try out.append(f.arena, .{ .text = " " });
        if (l.type_name) |t| try f.typeName(out, t.text);
        const eq = try f.token(.equal);
        for (0..typed.depth) |_| try f.take(&dropped, .l_paren, false);
        try f.typeName(if (l.type_name != null) &dropped else out, typed.type);
        try out.appendSlice(f.arena, &.{ .{ .text = " " }, eq, .{ .text = " " } });
        try f.take(&dropped, .l_paren, false);
        try out.append(f.arena, try f.bracketedValue(typed.arg));
        if (f.next().tag == .comma) try f.take(&dropped, .comma, false);
        try f.take(&dropped, .r_paren, false);
        for (0..typed.depth) |_| try f.take(&dropped, .r_paren, false);
    }

    /// `for`, the header, then the block. No spaces around the range operator.
    fn forStmt(f: *Formatter, l: ast.For) Error!Doc {
        const in_header = f.in_header;
        defer f.in_header = in_header;
        f.in_header = true;
        var out: std.ArrayList(Doc) = .empty;
        try f.take(&out, .kw_for, true);
        try out.append(f.arena, .{ .text = " " });
        // `for let x = value {`: the `let` and the null test the parser put first in the
        // body are the header.
        if (l.pull()) |head| {
            try out.append(f.arena, try f.stmt(.{ .local = head }));
            try out.append(f.arena, .{ .text = " " });
            f.in_header = in_header;
            try out.append(f.arena, try f.block(l.body.stmts[2..]));
            return list(out.items);
        }
        switch (l.header) {
            .endless => {},
            .cond => |cond| {
                try out.append(f.arena, try f.bracketedValue(cond));
                try out.append(f.arena, .{ .text = " " });
            },
            .range => |r| {
                try f.take(&out, .ident, true);
                try out.append(f.arena, .{ .text = " " });
                try f.take(&out, .kw_in, true);
                try out.append(f.arena, .{ .text = " " });
                if (r.reversed) try f.take(&out, .l_paren, true);
                const layout: BoundLayout = if (r.reversed) .enclosed else .value;
                try out.append(f.arena, try f.bound(r.start, layout));
                try f.take(&out, if (r.inclusive) .dot_dot_equal else .dot_dot_less, true);
                try out.append(f.arena, try f.bound(r.end, layout));
                if (r.reversed) {
                    for ([_]Tag{ .r_paren, .dot, .ident, .l_paren, .r_paren }) |tag| try f.take(&out, tag, true);
                }
                try out.append(f.arena, .{ .text = " " });
            },
            // What the loop is over is a whole value, as a condition is.
            // Go's `for i, x := range xs`, which the checker reports, as written.
            .each => |x| if (x.go_range) |word| {
                if (x.item.start < word) {
                    if (x.position != null) {
                        try f.take(&out, .ident, true);
                        try f.take(&out, .comma, true);
                        try out.append(f.arena, .{ .text = " " });
                    }
                    try f.take(&out, .ident, true);
                    try out.append(f.arena, .{ .text = " " });
                    try f.take(&out, .colon, true);
                    try f.take(&out, .equal, true);
                    try out.append(f.arena, .{ .text = " " });
                }
                try f.take(&out, .ident, true);
                try out.append(f.arena, .{ .text = " " });
                try out.append(f.arena, try f.bracketedValue(x.items));
                try out.append(f.arena, .{ .text = " " });
            } else {
                // `mut` goes before the list: `for x in mut xs`. Rust's spelling, before a
                // name, is an error, and its file isn't formatted; were it, the word stays
                // where it is.
                const lead_mut = if (x.mut) |m| m < (x.position orelse x.item).start else false;
                const in_mut = if (x.mut) |m| m > x.item.start else false;
                if (lead_mut) {
                    try f.take(&out, .keyword, true);
                    try out.append(f.arena, .{ .text = " " });
                }
                if (x.position != null) {
                    try f.take(&out, .ident, true);
                    try f.take(&out, .comma, true);
                    try out.append(f.arena, .{ .text = " " });
                }
                if (x.mut != null and !lead_mut and !in_mut) {
                    try f.take(&out, .keyword, true);
                    try out.append(f.arena, .{ .text = " " });
                }
                try f.take(&out, .ident, true);
                try out.append(f.arena, .{ .text = " " });
                try f.take(&out, .kw_in, true);
                try out.append(f.arena, .{ .text = " " });
                if (in_mut) {
                    try f.take(&out, .keyword, true);
                    try out.append(f.arena, .{ .text = " " });
                }
                try out.append(f.arena, try f.bracketedValue(x.items));
                try out.append(f.arena, .{ .text = " " });
            },
        }
        f.in_header = in_header;
        try out.append(f.arena, try f.block(l.body.stmts));
        return list(out.items);
    }

    const BoundLayout = enum { value, enclosed, pattern };

    /// The range operator has no spaces, so parentheses show where a binary bound ends.
    /// A slice or reversed range can already span lines within its brackets.
    fn bound(f: *Formatter, e: *const Expr, layout: BoundLayout) Error!Doc {
        if (rangeBoundNeedsParens(e)) return f.paren(e);
        return switch (layout) {
            .value => f.bracketedValue(e),
            .enclosed => f.valueLayout(e),
            .pattern => f.closedValue(e),
        };
    }

    /// The condition of an `if`, printed as a value in a header.
    fn header(f: *Formatter, cond: *const Expr) Error!Doc {
        const in_header = f.in_header;
        defer f.in_header = in_header;
        f.in_header = true;
        return f.bracketedValue(cond);
    }

    /// Leaves the header, as brackets do, and returns whether it was in one.
    fn bracketed(f: *Formatter) bool {
        const was = f.in_header;
        f.in_header = false;
        return was;
    }

    /// The value of a `let`, a `var`, an assignment or a `return`. It gets parentheses
    /// when it breaks, unless the break is already inside brackets, as in a call's
    /// arguments. A name or literal with nowhere to break can overhang.
    fn bracketedValue(f: *Formatter, e: *const Expr) Error!Doc {
        if (e.kind == .paren and f.commentNeedsParens(e, e.stripParens())) return f.paren(e);
        return f.valueLayout(e);
    }

    /// Lay out a whole value without requiring a new pair for comment breaks that
    /// are already enclosed by brackets.
    fn valueLayout(f: *Formatter, e: *const Expr) Error!Doc {
        if ((f.in_header or hasMethodChain(e)) and f.commentBeforeClose(e)) return f.paren(e);
        var inner = e.stripParens();
        // `try` and `spawn` before a call break where the call does: a `spawn` stands bare
        // after its `=`, never in parentheses.
        while (true) inner = switch (inner.kind) {
            .@"try", .spawn => |x| x.stripParens(),
            else => break,
        };
        // An `if` or a `match` breaks at its braces.
        switch (inner.kind) {
            .call, .path_call, .method_call, .struct_lit, .array_lit, .@"if", .match, .anon => return f.wholeValue(e, .bare),
            .index => |x| if (hasMethodChain(x.index)) return f.wholeValue(e, .bare),
            else => if (!canBreak(inner)) return f.wholeValue(e, .bare),
        }
        return f.wrapBroken(try f.wholeValue(e, .bare));
    }

    fn wrapBroken(f: *Formatter, contents: Doc) Error!Doc {
        return f.save(.group, &.{
            .{ .if_break = "(" },
            try f.save(.indent, &.{ .softline, contents }),
            .softline,
            .{ .if_break = ")" },
        });
    }

    /// A line comment can force a break outside a value's own delimiters, as between a
    /// receiver and its `.`. Keep grouping parentheses around such a break. Skip all
    /// the outer `(` tokens that would be dropped, and leave trailing comments to the
    /// caller: they don't interrupt the value.
    fn commentNeedsParens(f: *Formatter, e: *const Expr, inner: *const Expr) bool {
        var i = f.ti;
        var depth: usize = 0;
        for (f.comments[f.ci..]) |c| {
            if (c.start < e.start) continue;
            if (c.start >= inner.end) break;
            while (f.tokens[i].start < c.start) : (i += 1) {
                if (f.tokens[i].start < inner.start) continue;
                switch (f.tokens[i].tag) {
                    .l_paren, .l_bracket, .l_brace => depth += 1,
                    .r_paren, .r_bracket, .r_brace => depth -= 1,
                    else => {},
                }
            }
            if (depth == 0) return true;
        }
        return false;
    }

    /// A whole value that text follows on its line, as the `=>` after a pattern
    /// (see `commentBeforeClose`).
    fn closedValue(f: *Formatter, e: *const Expr) Error!Doc {
        return if (f.commentBeforeClose(e)) f.paren(e) else f.wholeValue(e, .bare);
    }

    /// Whether `e` is in parentheses with a comment before a `)` that `wholeValue` would
    /// drop. Where text follows the value on its line, as the `{` after a header or the
    /// `=>` after a pattern, the comment would end that line too soon, so one pair stays,
    /// as the writer's own parentheses do (`paren`).
    fn commentBeforeClose(f: *Formatter, e: *const Expr) bool {
        return e.kind == .paren and f.commentIn(e.stripParens().end, e.end);
    }

    /// Take a whole value's outer parentheses without printing them. A chain in an
    /// enclosed position, such as an argument, can use those surrounding delimiters.
    fn wholeValue(f: *Formatter, e: *const Expr, layout: ValueLayout) Error!Doc {
        var unused: std.ArrayList(Doc) = .empty;
        var inner = e;
        var depth: usize = 0;
        while (inner.kind == .paren) : (depth += 1) {
            try f.take(&unused, .l_paren, false);
            inner = inner.kind.paren;
        }
        const value = if (layout == .enclosed and isMethodChain(inner))
            try f.methodChain(inner, .enclosed)
        else if (layout == .enclosed and inner.kind == .@"try")
            try f.tryExpr(inner.kind.@"try", .enclosed)
        else
            try f.expr(inner);
        for (0..depth) |_| try f.take(&unused, .r_paren, false);
        // A comment after the last `)` on its line trails the value, as it does after the
        // pair the formatter writes around a broken value, so formatting twice agrees.
        if (depth > 0 and !f.hasPending(f.tokens[f.ti - 1].start)) f.last_end = f.tokens[f.ti - 1].end;
        return value;
    }

    fn expr(f: *Formatter, e: *const Expr) Error!Doc {
        // A run of calls or fields, as `b.add(1).add(2)…`, nests as long as it is written
        // (`fresh_stack`); other nesting is bounded (`parser.max_depth`).
        if (fresh_stack.low()) return fresh_stack.call(expr, .{ f, e });
        switch (e.kind) {
            inline .int, .float, .span => |lit, kind| {
                const tag: Tag = if (kind == .float) .float else .int;
                if (!lit.negative) return f.token(tag);
                return f.save(.list, &.{ try f.token(.minus), try f.token(tag) });
            },
            .bool => |b| return f.token(if (b) .kw_true else .kw_false),
            .string, .interp => return f.token(.string),
            .char => return f.token(.char),
            // Python's `struct.pack(…)`, which the checker reports, as written.
            .name => |n| if (std.mem.eql(u8, n, "struct")) return f.token(.kw_struct) else {
                // A generic type with its type arguments, as `Pair<u32, u8>` in `Pair<u32, u8>.new()`.
                var out: std.ArrayList(Doc) = .empty;
                try f.typeName(&out, n);
                return list(out.items);
            },
            // The index is a whole value, inside brackets, so its own parentheses go.
            .index => |x| {
                var out: std.ArrayList(Doc) = .empty;
                try out.append(f.arena, try f.expr(x.object));
                if (hasMethodChain(x.index)) {
                    try out.append(f.arena, try f.bracketListOf(.l_bracket, .r_bracket, 1, false, ArgItems{ .values = &.{x.index} }, .group));
                    return list(out.items);
                }
                const in_header = f.bracketed();
                defer f.in_header = in_header;
                try f.take(&out, .l_bracket, true);
                try out.append(f.arena, try f.wholeValue(x.index, .bare));
                try f.take(&out, .r_bracket, true);
                return list(out.items);
            },
            // A slice range uses the same bound layout as a loop range.
            .slice => |x| {
                var out: std.ArrayList(Doc) = .empty;
                try out.append(f.arena, try f.expr(x.object));
                const in_header = f.bracketed();
                defer f.in_header = in_header;
                try f.take(&out, .l_bracket, true);
                if (x.start) |s| try out.append(f.arena, if (x.colon != null) try f.valueLayout(s) else try f.bound(s, .enclosed));
                // Go's `b[i:j]`, which the checker reports, as written.
                try f.take(&out, if (x.colon != null) .colon else if (x.end == null) .dot_dot else if (x.inclusive) .dot_dot_equal else .dot_dot_less, true);
                if (x.end) |s| try out.append(f.arena, if (x.colon != null) try f.valueLayout(s) else try f.bound(s, .enclosed));
                try f.take(&out, .r_bracket, true);
                return list(out.items);
            },
            .paren => return f.paren(e),
            // Zig's `p.*`, which has its error, as written.
            .unary => |u| if (u.op == .deref_after) return f.save(.list, &.{ try f.expr(u.operand), try f.token(.dot), try f.token(.star) }) else return f.save(.list, &.{
                try f.token(switch (u.op) {
                    .neg => .minus,
                    .not => .bang,
                    .bit_not => .tilde,
                    // C's `*p`, which has its error.
                    .deref => .star,
                    .deref_after => unreachable,
                }),
                try f.expr(u.operand),
            }),
            .binary => return f.chain(e),
            // A conversion has one value, not a list, so it never gets a trailing comma.
            .call => |c| {
                const is_conversion = Type.fromName(c.callee.text) != null or std.mem.startsWith(u8, c.callee.text, "[");
                var callee: std.ArrayList(Doc) = .empty;
                // JavaScript's `new X(…)` and Swift's `.x(…)`, which the checker reports, as written.
                if (e.start < c.callee.start) {
                    if (f.next().tag == .dot) try callee.append(f.arena, try f.token(.dot)) else try callee.appendSlice(f.arena, &.{ try f.token(.ident), .{ .text = " " } });
                }
                try f.typeName(&callee, c.callee.text);
                try f.typeArgs(&callee, c.type_args);
                return f.save(.list, &.{ list(callee.items), try f.argList(c.args, !is_conversion, e.end) });
            },
            // `module::name(…)`, or a path of three parts, as `std::mem::swap(…)`.
            .path_call => |c| {
                var out: std.ArrayList(Doc) = .empty;
                try out.append(f.arena, try f.token(.ident));
                for (0..std.mem.count(u8, c.module.text, "::")) |_| {
                    try out.append(f.arena, try f.token(.colon_colon));
                    try out.append(f.arena, try f.token(.ident));
                }
                try out.append(f.arena, try f.token(.colon_colon));
                // After `c::`, C's name may be a reserved word here.
                try out.append(f.arena, try f.token(f.next().tag));
                try f.typeArgs(&out, c.type_args);
                if (!c.value) try out.append(f.arena, try f.argList(c.args, true, e.end));
                return list(out.items);
            },
            .method_call => |c| return if (isMethodChain(e)) f.methodChain(e, .bare) else f.methodCall(e, try f.expr(c.object)),
            .typed_value => |v| {
                const value = try f.expr(v.value);
                var type_args: std.ArrayList(Doc) = .empty;
                try f.typeArgs(&type_args, v.type_args);
                return f.save(.list, &.{ value, list(type_args.items) });
            },
            // `mut` or `own` and one space, then the value, whose own parentheses go. `own`
            // takes what follows it as `try` does, so a pair around a value that would read
            // otherwise without it stays: `own (a ?? d)` is not `own a ?? d`.
            .borrow_mut, .give => |x| {
                var out: std.ArrayList(Doc) = .empty;
                try f.take(&out, .keyword, true);
                try out.append(f.arena, .{ .text = " " });
                const loose = switch (x.stripParens().kind) {
                    .binary, .@"if", .match, .anon => true,
                    else => false,
                };
                try out.append(f.arena, if (e.kind == .give and x.kind == .paren and loose) try f.expr(x) else try f.wholeValue(x, .bare));
                return list(out.items);
            },
            .field => |fl| {
                const object = try f.expr(fl.object);
                const dot = try f.token(if (fl.colons) .colon_colon else if (fl.arrow != null) .arrow else .dot);
                // A reserved word is a field's name after `.`, as C's `ev.in`.
                const name = f.next().tag;
                return f.save(.list, &.{ object, dot, try f.token(if (lexer.isReserved(name)) name else .ident) });
            },
            .struct_lit => |lit| return f.structLit(lit.type_name.text, lit.variant != null, lit.fields, lit.rest != null),
            .array_lit => |items| return f.bracketListOf(.l_bracket, .r_bracket, items.len, true, ArgItems{ .values = items }, .group),
            // The checker reports this habit with the element type; keep its tokens
            // while formatting so it can still produce that diagnostic.
            .repeat => |r| return f.save(.list, &.{ try f.token(.l_bracket), try f.expr(r.item), try f.token(.semicolon), .{ .text = " " }, try f.expr(r.count), try f.token(.r_bracket) }),
            .tuple => |items| return f.save(.list, &.{ try f.token(.dot), try f.bracketListOf(.l_brace, .r_brace, items.len, true, ArgItems{ .values = items }, .group) }),
            .dot_variant => return f.save(.list, &.{ try f.token(.dot), try f.token(.ident) }),
            // `...x`, which the checker reports, as written.
            .spread => |x| return f.save(.list, &.{ try f.token(.ellipsis), try f.expr(x) }),
            .@"if" => |i| return f.ifExpr(i),
            .match => |m| return f.matchExpr(m),
            .null => return f.token(.kw_null),
            .@"try" => |x| return f.tryExpr(x, .bare),
            // Rust's `x?`, which the checker reports by the type of `x`.
            .question => |q| return f.save(.list, &.{ try f.expr(q.operand), try f.token(.question) }),
            .spawn => |x| return f.save(.list, &.{ try f.token(.keyword), .{ .text = " " }, try f.expr(x) }),
            .anon => |a| return f.anon(a),
            // Go's `Point{1, 2}` and C's `{1, 2}`, which the checker reports, as written.
            .positional => |p| {
                var written: std.ArrayList(Doc) = .empty;
                if (p.type_name) |n| try f.typeName(&written, n.text);
                if (p.variant != null) {
                    try f.take(&written, .dot, true);
                    try f.take(&written, .ident, true);
                }
                try written.append(f.arena, try f.bracketListOf(.l_brace, .r_brace, p.items.len, true, ArgItems{ .values = p.items }, .group));
                return f.save(.list, written.items);
            },
            // Python's `x = 1`, C's `.x = 1` and TypeScript's `x: 1` in braces, which the
            // checker reports, as written.
            .named_arg => |a| {
                var written: std.ArrayList(Doc) = .empty;
                if (f.next().tag == .dot) try written.append(f.arena, try f.token(.dot));
                try written.append(f.arena, try f.token(.ident));
                if (f.next().tag == .colon)
                    try written.append(f.arena, try f.token(.colon))
                else
                    try written.appendSlice(f.arena, &.{ .{ .text = " " }, try f.token(.equal) });
                try written.appendSlice(f.arena, &.{ .{ .text = " " }, try f.expr(a.value) });
                return f.save(.list, written.items);
            },
            .bad => return error.Mismatch,
        }
    }

    const ValueLayout = enum { bare, enclosed };

    fn tryExpr(f: *Formatter, x: *const Expr, layout: ValueLayout) Error!Doc {
        const prefix = try f.token(.kw_try);
        const value = if (!isMethodChain(x.stripParens()))
            try f.expr(x)
        else if (layout == .bare)
            try f.bracketedValue(x)
        else
            try f.wholeValue(x, .enclosed);
        return f.save(.list, &.{ prefix, .{ .text = " " }, value });
    }

    /// `fn(a: u32, b: u32) bool {`, the block, `}`: the header as a declaration's, whose
    /// parameters break as a declaration's do. Another language's form has had an error,
    /// so the file isn't formatted.
    fn anon(f: *Formatter, a: ast.Anon) Error!Doc {
        if (a.reported != null) return error.Mismatch;
        var out: std.ArrayList(Doc) = .empty;
        try f.take(&out, .kw_fn, true);
        try out.append(f.arena, try f.bracketList(a.params.len, true, ParamItems{ .params = a.params }));
        if (a.ret) |r| {
            try out.append(f.arena, .{ .text = " " });
            try f.typeName(&out, r.text);
        }
        try out.append(f.arena, .{ .text = " " });
        try out.append(f.arena, try f.block(a.body.stmts));
        return list(out.items);
    }

    /// `Name{ field: value, … }`: a list, on one line with a space inside each brace if it
    /// fits, and otherwise one field to a line with a comma after each. An empty one is
    /// `Name{}`, in parentheses in a header. A variant's is `Name.Variant{ … }`. A pattern's
    /// `..` after the fields, which the checker reports, is the last item, with no comma.
    fn structLit(f: *Formatter, type_name: []const u8, variant: bool, fields: []const ast.FieldInit, rest: bool) Error!Doc {
        const count = fields.len + @intFromBool(rest);
        const lead = try f.leading();
        var written: std.ArrayList(Doc) = .empty;
        try f.typeName(&written, type_name);
        if (variant) {
            try f.take(&written, .dot, true);
            try f.take(&written, .ident, true);
        }
        const name = list(written.items);
        const parens = count == 0 and f.in_header;
        const in_header = f.bracketed();
        defer f.in_header = in_header;
        const open = try f.token(.l_brace);
        var body: std.ArrayList(Doc) = .empty;
        for (0..count) |i| {
            try body.append(f.arena, .line);
            if (i == fields.len) {
                try f.take(&body, .dot_dot, true);
                if (f.next().tag == .comma) try f.take(&body, .comma, false);
                try f.trailing(&body);
                break;
            }
            var field: std.ArrayList(Doc) = .empty;
            try f.take(&field, .ident, true);
            var value = try f.colon(&field);
            try value.docs.append(f.arena, try f.wholeValue(fields[i].value, .enclosed));
            try f.endColon(&field, value);
            try body.append(f.arena, list(field.items));
            if (i + 1 < count) {
                try body.append(f.arena, .{ .text = "," });
                try f.take(&body, .comma, false);
            } else {
                try body.append(f.arena, .{ .if_break = "," });
                if (f.next().tag == .comma) try f.take(&body, .comma, false);
            }
            try f.trailing(&body);
        }
        try f.pending(&body);
        const close = try f.token(.r_brace);
        const lit = if (count == 0)
            try f.save(.list, &.{ name, open, list(body.items), close })
        else
            try f.save(.list, &.{ name, try f.save(.group, &.{ open, .{ .indent = body.items }, .line, close }) });
        if (parens) return f.save(.list, &.{ lead, .{ .text = "(" }, lit, .{ .text = ")" } });
        return f.save(.list, &.{ lead, lit });
    }

    /// `if cond {`, the block, then `} else if cond {` and `} else {` each on the line of the
    /// `}` before it. A condition is a whole value: its parentheses are the formatter's.
    fn ifExpr(f: *Formatter, i: ast.If) Error!Doc {
        var out: std.ArrayList(Doc) = .empty;
        for (i.branches, 0..) |b, k| {
            if (k > 0) {
                try out.append(f.arena, .{ .text = " " });
                try f.take(&out, .kw_else, true);
                try out.append(f.arena, .{ .text = " " });
            }
            try f.take(&out, .kw_if, true);
            try out.append(f.arena, .{ .text = " " });
            if (b.go) |l| try f.goShort(&out, l.*);
            try out.append(f.arena, try f.header(b.cond));
            try out.append(f.arena, .{ .text = " " });
            try out.append(f.arena, try f.block(b.block.stmts));
        }
        if (i.else_block) |b| {
            try out.append(f.arena, .{ .text = " " });
            try f.take(&out, .kw_else, true);
            try out.append(f.arena, .{ .text = " " });
            try out.append(f.arena, try f.block(b.stmts));
        }
        return list(out.items);
    }

    /// The outer block always breaks. Pattern lists and single-statement bodies
    /// have independent groups, so a long statement needn't split its patterns.
    fn matchExpr(f: *Formatter, m: ast.Match) Error!Doc {
        var out: std.ArrayList(Doc) = .empty;
        // Go's `switch x := v; x {`, which the checker reports, as written.
        try f.take(&out, if (m.go != null) .ident else .kw_match, true);
        try out.append(f.arena, .{ .text = " " });
        if (m.go) |l| try f.goShort(&out, l.*);
        try out.append(f.arena, try f.header(m.subject));
        try out.append(f.arena, .{ .text = " " });
        const in_header = f.bracketed();
        defer f.in_header = in_header;
        try f.take(&out, .l_brace, true);
        var body: std.ArrayList(Doc) = .empty;
        for (m.arms) |arm| {
            _ = try f.ownLineComments(&body, f.next().start, .none);
            try body.append(f.arena, .hardline);
            var patterns: std.ArrayList(Doc) = .empty;
            for (arm.patterns, 0..) |pat, k| {
                try patterns.append(f.arena, try f.pattern(pat));
                if (k + 1 < arm.patterns.len) {
                    try f.take(&patterns, .comma, true);
                    _ = try f.ownLineComments(&patterns, f.next().start, .none);
                    try patterns.append(f.arena, .line);
                }
            }
            try body.append(f.arena, .{ .group = patterns.items });
            try body.append(f.arena, .{ .text = " " });
            try f.take(&body, .fat_arrow, true);
            try body.append(f.arena, .{ .text = " " });
            try body.append(f.arena, try f.armBody(arm.body));
        }
        _ = try f.ownLineComments(&body, f.next().start, if (m.arms.len == 0) .none else .keep);
        try out.append(f.arena, .{ .indent = body.items });
        try out.append(f.arena, .hardline);
        try f.take(&out, .r_brace, true);
        return .{ .from_line = out.items };
    }

    fn armBody(f: *Formatter, body: ast.Block) Error!Doc {
        const braced = f.next().tag == .l_brace;
        const comments = f.ci < f.comments.len and f.comments[f.ci].start < body.end;
        if (braced and (body.stmts.len != 1 or !body.stmts[0].inlineInArm() or comments))
            return f.block(body.stmts);

        var unused: std.ArrayList(Doc) = .empty;
        if (braced) try f.take(&unused, .l_brace, false);
        const start = f.ti;
        const statement = try f.stmt(body.stmts[0]);
        // A fenced string is already broken, even if its opening line fits.
        const fenced = for (f.tokens[start..f.ti]) |t| {
            if (t.tag == .string and std.mem.indexOfScalar(u8, f.text[t.start..t.end], '\n') != null) break true;
        } else false;
        if (braced) {
            // A following comment stays after this arm, even when a preceding
            // line break separated the last statement from the closing brace.
            f.last_end = f.next().end;
            try f.take(&unused, .r_brace, false);
        }
        const inside = try f.save(.indent, &.{ if (fenced) .hardline else .softline, statement });
        return f.save(.group, &.{ .{ .if_break = "{" }, inside, .softline, .{ .if_break = "}" } });
    }

    /// A range pattern uses the same parentheses and spacing as a loop range. A range
    /// with a bound left out keeps its operator, `..` too: the checker reports it.
    fn pattern(f: *Formatter, p: ast.Pattern) Error!Doc {
        switch (p.kind) {
            .value => |v| return f.closedValue(v),
            .range => |r| {
                var out: std.ArrayList(Doc) = .empty;
                if (r.start) |s| try out.append(f.arena, try f.bound(s, .pattern));
                try f.take(&out, if (r.bare) .dot_dot else if (r.inclusive) .dot_dot_equal else .dot_dot_less, true);
                if (r.end) |e| try out.append(f.arena, try f.bound(e, .pattern));
                return list(out.items);
            },
        }
    }

    /// Print one pair, whether the writer put parentheses around `e` or not. Contents
    /// that don't fit go one indent deeper, between the `(` and `)` on lines of their own.
    fn paren(f: *Formatter, e: *const Expr) Error!Doc {
        return f.parenLayout(e, .value);
    }

    fn parenLayout(f: *Formatter, e: *const Expr, layout: enum { value, statement_receiver }) Error!Doc {
        const lead = try f.leading();
        const in_header = f.bracketed();
        defer f.in_header = in_header;
        const written = e.kind == .paren;
        const open: Doc = if (written) try f.token(.l_paren) else .{ .text = "(" };
        var body: std.ArrayList(Doc) = .empty;
        try body.append(f.arena, .softline);
        var inner = if (written) e.kind.paren else e;
        var extra: usize = 0;
        while (inner.kind == .paren) : (extra += 1) {
            try f.take(&body, .l_paren, false);
            inner = inner.kind.paren;
        }
        try body.append(f.arena, if (layout == .statement_receiver or isMethodChain(inner)) try f.methodChain(inner, .grouped) else try f.expr(inner));
        for (0..extra) |_| try f.take(&body, .r_paren, false);
        // A comment before a written `)` belongs inside; one after a bare bound doesn't.
        if (written) try f.pending(&body);
        const close: Doc = if (written) try f.token(.r_paren) else .{ .text = ")" };
        // An `if` or a `match` breaks at its braces, so its parentheses hug it: `(if c {` … `})`.
        if (inner.kind == .@"if" or inner.kind == .match) return f.save(.list, &.{ lead, open, list(body.items[1..]), close });
        return f.save(.list, &.{ lead, try f.save(.group, &.{ open, .{ .indent = body.items }, .softline, close }) });
    }

    /// The comments before the next token, to print before a group that starts with it,
    /// so they don't break the group.
    fn leading(f: *Formatter) Error!Doc {
        var out: std.ArrayList(Doc) = .empty;
        try f.pending(&out);
        return list(out.items);
    }

    /// A list in parentheses: the parameters of a function or the arguments of a call; or
    /// in brackets, with `brackets`, the items of an array literal. It is on one line if it
    /// fits. If not, each item goes on a line of its own, one indent
    /// deeper, and if `commas` the last one is followed by a comma too, so adding an item
    /// changes one line. A trailing comma the writer left is layout, and taken unprinted.
    /// `items.item(f, i)` gives item `i`.
    fn bracketList(f: *Formatter, count: usize, commas: bool, items: anytype) Error!Doc {
        return f.bracketListOf(.l_paren, .r_paren, count, commas, items, .group);
    }

    /// `bracketList` with brackets of `open_tag` and `close_tag`, in a group of `kind` (see
    /// `doc.Doc.head`). Comments before the opening bracket go before the group, so they
    /// don't break it.
    fn bracketListOf(f: *Formatter, open_tag: Tag, close_tag: Tag, count: usize, commas: bool, items: anytype, kind: enum { group, head }) Error!Doc {
        const lead = try f.leading();
        const in_header = f.bracketed();
        defer f.in_header = in_header;
        const open = try f.token(open_tag);
        var body: std.ArrayList(Doc) = .empty;
        for (0..count) |i| {
            try body.append(f.arena, if (i == 0) .softline else .line);
            try body.append(f.arena, try items.item(f, i));
            // The comma is printed before any comment that came before it.
            if (i + 1 < count) {
                try body.append(f.arena, .{ .text = "," });
                try f.take(&body, .comma, false);
            } else {
                if (commas) try body.append(f.arena, .{ .if_break = "," });
                if (f.next().tag == .comma) try f.take(&body, .comma, false);
            }
            try f.trailing(&body);
        }
        try f.pending(&body);
        const close = try f.token(close_tag);
        if (count == 0) return f.save(.list, &.{ lead, open, list(body.items), close });
        const inner = try f.arena.dupe(Doc, &.{ open, .{ .indent = body.items }, .softline, close });
        return f.save(.list, &.{ lead, if (kind == .head) .{ .head = inner } else .{ .group = inner } });
    }

    /// The arguments of a call, which ends at `end` (see `bracketList`). A call whose last
    /// argument is an anonymous function hugs it while the call's line fits: the arguments
    /// before it and its header on the line of the call, its block breaking at its braces,
    /// and `)` after its `}`, as in `xs->sort_by(fn(a: u32, b: u32) bool {`; past the width,
    /// the arguments break as any call's (see `doc.Doc.head`). One with an anonymous
    /// function before the last argument breaks its arguments, one to a line, as its block
    /// breaks. A call whose one argument is
    /// an array literal that isn't empty hugs it always, breaking at its brackets:
    /// `List<u32>.from([` … `])`.
    fn argList(f: *Formatter, values: []const *Expr, commas: bool, end: u32) Error!Doc {
        const hugs = values.len > 0 and values[values.len - 1].kind == .anon and for (values[0 .. values.len - 1]) |v| {
            if (v.kind == .anon) break false;
        } else true;
        if (hugs) return f.bracketListOf(.l_paren, .r_paren, values.len, commas, ArgItems{ .values = values }, .head);
        if (!f.hugsArray(values, end)) return f.bracketList(values.len, commas, ArgItems{ .values = values });
        const in_header = f.bracketed();
        defer f.in_header = in_header;
        var out: std.ArrayList(Doc) = .empty;
        try f.take(&out, .l_paren, true);
        for (values, 0..) |v, i| {
            try out.append(f.arena, try f.wholeValue(v, .enclosed));
            if (i + 1 < values.len) {
                try f.take(&out, .comma, true);
                try out.append(f.arena, .{ .text = " " });
            } else if (f.next().tag == .comma) try f.take(&out, .comma, false);
        }
        try f.take(&out, .r_paren, true);
        return list(out.items);
    }

    /// Whether `values`, the arguments of a call that ends at `end`, are one array literal
    /// with items, and no comment is between `(` and `[` or `]` and `)`, where a hug would
    /// leave it no line of its own.
    fn hugsArray(f: *Formatter, values: []const *Expr, end: u32) bool {
        if (values.len != 1) return false;
        const lit = values[0].stripParens();
        if (lit.kind != .array_lit or lit.kind.array_lit.len == 0) return false;
        for (f.comments[f.ci..]) |c| {
            if (c.start >= end) break;
            if (c.start < lit.start or c.start >= lit.end) return false;
        }
        return true;
    }

    fn exprStmt(f: *Formatter, e: *const Expr) Error!Doc {
        if (e.kind != .method_call) return f.expr(e);
        const object = e.kind.method_call.object;
        if (object.stripParens().kind != .method_call) return f.expr(e);
        // The final call is a statement, not a value: only its receiver gets brackets.
        const receiver = if (object.kind == .paren) try f.parenLayout(object, .statement_receiver) else try f.methodChain(object, .bare);
        return f.methodCall(e, receiver);
    }

    fn methodCall(f: *Formatter, e: *const Expr, receiver: Doc) Error!Doc {
        var out: std.ArrayList(Doc) = .empty;
        try out.append(f.arena, receiver);
        try f.methodSuffix(&out, e);
        return list(out.items);
    }

    fn methodSuffix(f: *Formatter, out: *std.ArrayList(Doc), e: *const Expr) Error!void {
        const c = e.kind.method_call;
        try f.take(out, if (c.arrow) .arrow else .dot, true);
        // `m.lock()`, read as a call for the checker to report.
        try f.take(out, if (f.next().tag == .keyword) .keyword else .ident, true);
        try f.typeArgs(out, c.type_args);
        try out.append(f.arena, try f.argList(c.args, true, e.end));
    }

    /// Give consecutive method calls one group, so it breaks between calls before
    /// any one call needs to break its arguments. Outside brackets the group supplies
    /// its own parentheses when it breaks.
    fn methodChain(f: *Formatter, e: *const Expr, layout: enum { bare, enclosed, grouped }) Error!Doc {
        var calls: std.ArrayList(*const Expr) = .empty;
        var receiver = e;
        while (receiver.kind == .method_call) : (receiver = receiver.kind.method_call.object) {
            try calls.append(f.arena, receiver);
        }
        const lead = try f.leading();
        var out: std.ArrayList(Doc) = .empty;
        try out.append(f.arena, try f.expr(receiver));
        var i = calls.items.len;
        while (i > 0) {
            i -= 1;
            try f.trailing(&out);
            try out.append(f.arena, .softline);
            try f.methodSuffix(&out, calls.items[i]);
        }
        const chain_doc: Doc = switch (layout) {
            .bare => try f.wrapBroken(list(out.items)),
            .enclosed => .{ .group = out.items },
            .grouped => list(out.items), // `paren` supplies the group as well as the brackets.
        };
        return f.save(.list, &.{ lead, chain_doc });
    }

    /// A run of binary operators of one precedence, such as `a + b - c`. When it doesn't
    /// fit, each operand goes on a line of its own, and each operator leads its line. An
    /// operand that is itself such a run breaks the same way, one indent deeper.
    fn chain(f: *Formatter, e: *const Expr) Error!Doc {
        const op = e.kind.binary.op;
        const op_group = op.syntax().group;
        var rest: std.ArrayList(*const Expr) = .empty;
        var first = e;
        while (first.kind == .binary) {
            const left_op = first.kind.binary.op;
            // Bitwise operators have no shared precedence: a chain uses only one of them.
            if (left_op != op and (op_group == .bitwise or left_op.syntax().group != op_group)) break;
            try rest.append(f.arena, first);
            first = first.kind.binary.lhs;
        }
        std.mem.reverse(*const Expr, rest.items);

        const lead = try f.leading();
        if (rest.items.len == 1 and f.nullFirst(e)) return f.save(.list, &.{ lead, try f.nullLast(e) });
        var out: std.ArrayList(Doc) = .empty;
        try out.append(f.arena, try f.operand(first));
        for (rest.items) |b| {
            try f.trailing(&out);
            try out.append(f.arena, .line);
            if (b.kind.binary.@"catch") {
                // Zig's `catch`, read as `??`, which the checker reports.
                try f.take(&out, .ident, true);
            } else try f.takeBinaryOp(&out, b.kind.binary.op);
            // A comment after the operator ends the line, so no space follows the operator.
            const len = out.items.len;
            try f.trailing(&out);
            if (out.items.len == len) try out.append(f.arena, .{ .text = " " });
            try out.append(f.arena, try f.operand(b.kind.binary.rhs));
        }
        return f.save(.list, &.{ lead, .{ .group = out.items } });
    }

    fn takeBinaryOp(f: *Formatter, out: *std.ArrayList(Doc), op: ast.BinOp) Error!void {
        for (op.syntax().tokens) |tag| try f.take(out, tag, true);
    }

    fn operand(f: *Formatter, e: *const Expr) Error!Doc {
        if (e.kind == .binary) return f.save(.indent, &.{try f.chain(e)});
        return f.expr(e);
    }

    /// Whether `e` is a test for null written with `null` first, as `null == x`, that the
    /// formatter turns around. Not `null == null`, nor one with a comment inside, which
    /// would have to move.
    fn nullFirst(f: *Formatter, e: *const Expr) bool {
        const b = e.kind.binary;
        if (!isEquality(e) or b.lhs.kind != .null or b.rhs.stripParens().kind == .null) return false;
        return !(f.ci < f.comments.len and f.comments[f.ci].start < b.rhs.end);
    }

    /// `null == x` written as `x == null`: `null` goes on the right of a test. `null` does
    /// nothing when it is evaluated, so the order doesn't matter.
    fn nullLast(f: *Formatter, e: *const Expr) Error!Doc {
        const b = e.kind.binary;
        const nul = try f.token(.kw_null);
        const tags = b.op.syntax().tokens;
        std.debug.assert(tags.len == 1); // `==` or `!=`.
        const op = try f.token(tags[0]);
        const value = try f.operand(b.rhs);
        return f.save(.group, &.{ value, .line, op, .{ .text = " " }, nul });
    }
};

/// Whether a line strictly inside `text` is empty. A line that holds only a token the
/// formatter removes, as a `)` it drops, isn't.
fn blankLine(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.first();
    while (lines.next()) |line| {
        if (lines.peek() == null) return false;
        if (std.mem.trim(u8, line, " \t\r").len == 0) return true;
    }
    return false;
}

fn isMethodChain(e: *const Expr) bool {
    return e.kind == .method_call and e.kind.method_call.object.kind == .method_call;
}

/// Whether a whole value is a chain, with or without a leading `try`.
fn hasMethodChain(e: *const Expr) bool {
    const inner = e.stripParens();
    return isMethodChain(if (inner.kind == .@"try") inner.kind.@"try".stripParens() else inner);
}

/// Whether the formatter has a place to break `e` across lines: anything but a name or a
/// literal, with or without prefix operators and fields.
fn canBreak(e: *const Expr) bool {
    return switch (e.kind) {
        .int, .float, .bool, .string, .interp, .char, .name, .null, .bad => false,
        .unary => |u| canBreak(u.operand),
        .field => |fl| canBreak(fl.object),
        .borrow_mut, .give => |x| canBreak(x),
        else => true,
    };
}

/// A literal given a type by a conversion, the value of a `let` or `var` (design/tooling.md).
const Typed = struct {
    /// The conversion's type, as `u8` or `[_]u32`.
    type: []const u8,
    /// The number or array literal inside it, and the argument that is it, in parentheses or not.
    literal: *const Expr,
    arg: *const Expr,
    /// The parentheses around the conversion.
    depth: usize,
};

/// The literal `value` gives a type with a conversion, as `u8(5)` or `[_]u32([5, 1, 4])`,
/// when the local's type, `type_name`, is that one or none: `let z = u8(5)` and `let z: u8
/// = u8(5)` both mean `let z: u8 = 5`, which is how the formatter writes them, and the tree
/// check reads them as one.
fn literalTyped(type_name: ?ast.Name, value: ?*const Expr) ?Typed {
    const v = value orelse return null;
    const call = parser.typedLiteral(v) orelse return null;
    if (type_name) |t| if (!std.mem.eql(u8, t.text, call.callee.text)) return null;
    var depth: usize = 0;
    var x = v;
    while (x.kind == .paren) : (depth += 1) x = x.kind.paren;
    return .{ .type = call.callee.text, .literal = call.args[0].stripParens(), .arg = call.args[0], .depth = depth };
}

fn isEquality(e: *const Expr) bool {
    return e.kind == .binary and (e.kind.binary.op == .eq or e.kind.binary.op == .ne);
}

/// The fields of the tree that hold an offset into the text, which formatting moves, so the
/// tree check skips them: a field of one of these names whose type is an offset, `u32`. Of
/// an optional offset, as the `mut` of `lock mut m` or the `->` of C's `p->x`, it compares whether there is one, and of
/// a list, how many. `break` and `continue` are statements whose payload is their offset. A
/// field of one of these names that is no offset, as a slice's `start`, is compared.
const positions = [_][]const u8{ "start", "end", "type_end", "op_start", "sep_start", "name_start", "spec_start", "open", "at", "around", "mut", "rest", "rest_comma", "debug_prints", "break", "continue", "exported", "arrow", "mark_at", "omit_at", "after", "colon", "go_range" };

fn isPosition(comptime T: type, comptime name: []const u8) bool {
    if (T != u32 and T != ?u32 and T != []const u32) return false;
    for (positions) |p| if (std.mem.eql(u8, p, name)) return true;
    return false;
}

/// Whether two trees are the same: every field of every node, by reflection, but the
/// `positions`, and what the formatter rewrites without changing the meaning: parentheses
/// and `null == x` (`sameExpr`), and a literal's conversion (`sameLocal`). Trailing commas
/// are not in the tree.
fn sameFile(a: ast.File, b: ast.File) bool {
    // Ignore the indexes for std reach: the rest of the tree holds their meaning,
    // and only the original file may have been indexed for publication.
    var x = a;
    var y = b;
    x.qualified = &.{};
    y.qualified = &.{};
    x.name_uses = null;
    y.name_uses = null;
    return sameNode(ast.File, x, y);
}

fn sameNode(comptime T: type, a: T, b: T) bool {
    if (T == *Expr or T == *const Expr) return sameExpr(a, b);
    if (T == ast.Local) return sameLocal(a, b);
    // The words of an error, which quote the text: formatting respaces them as it does the
    // expression they quote, which the tree holds besides.
    if (T == ast.Unwrap) return true;
    return sameParts(T, a, b);
}

/// Whether `a` and `b` are the same, field by field, item by item.
fn sameParts(comptime T: type, a: T, b: T) bool {
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types) |name, F| {
                if (!sameField(F, name, @field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return switch (a) {
                inline else => |x, tag| sameField(@TypeOf(x), @tagName(tag), x, @field(b, @tagName(tag))),
            };
        },
        .optional => {
            const x = a orelse return b == null;
            return sameNode(@TypeOf(x), x, b orelse return false);
        },
        .pointer => |info| switch (info.size) {
            .one => return sameNode(info.child, a.*, b.*),
            .slice => {
                if (info.child == u8) return std.mem.eql(u8, a, b);
                if (a.len != b.len) return false;
                for (a, b) |x, y| if (!sameNode(info.child, x, y)) return false;
                return true;
            },
            else => @compileError("the tree check compares no " ++ @typeName(T)),
        },
        .void => return true,
        .bool, .int, .@"enum" => return a == b,
        else => @compileError("the tree check compares no " ++ @typeName(T)),
    }
}

fn sameField(comptime T: type, comptime name: []const u8, a: T, b: T) bool {
    if (comptime T == []const [2]u32 and std.mem.eql(u8, name, "identifiers")) return true;
    if (comptime T == ?*const ast.Digests) return true;
    if (comptime !isPosition(T, name)) return sameNode(T, a, b);
    return switch (@typeInfo(T)) {
        .optional => (a == null) == (b == null),
        .pointer => a.len == b.len,
        else => true,
    };
}

/// Whether two locals are the same, where a literal given a type by a conversion is the
/// literal under a type on the name: `let z = u8(5)` is `let z: u8 = 5` (see `literalTyped`).
fn sameLocal(a: ast.Local, b: ast.Local) bool {
    return sameParts(ast.Local, typeOnName(a), typeOnName(b));
}

fn typeOnName(l: ast.Local) ast.Local {
    const typed = literalTyped(l.type_name, l.value) orelse return l;
    var moved = l;
    moved.type_name = .{ .text = typed.type, .start = 0 };
    moved.value = @constCast(typed.literal);
    return moved;
}

/// Whether two expressions are the same, ignoring parentheses, and `null == x` the same as
/// `x == null`, which the formatter writes. One the parser reported is the same as no other.
pub fn sameExpr(a_: *const Expr, b_: *const Expr) bool {
    // An expression nests as deep as it is written (`fresh_stack`).
    if (fresh_stack.low()) return fresh_stack.call(sameExpr, .{ a_, b_ });
    const a = a_.stripParens();
    const b = b_.stripParens();
    if (a.kind == .bad or b.kind == .bad) return false;
    if (sameParts(Expr.Kind, a.kind, b.kind)) return true;
    if (!isEquality(a) or a.kind.binary.lhs.kind != .null) return false;
    var turned = a.kind.binary;
    turned.lhs = a.kind.binary.rhs;
    turned.rhs = a.kind.binary.lhs;
    return sameParts(Expr.Kind, .{ .binary = turned }, b.kind);
}

/// Whether two texts have the same comments in the same order, ignoring trailing spaces.
fn sameComments(a: []const u8, ca: []const lexer.Comment, b: []const u8, cb: []const lexer.Comment) bool {
    if (ca.len != cb.len) return false;
    for (ca, cb) |x, y| {
        const tx = std.mem.trimEnd(u8, a[x.start..x.end], " \t\r");
        const ty = std.mem.trimEnd(u8, b[y.start..y.end], " \t\r");
        if (!std.mem.eql(u8, tx, ty)) return false;
    }
    return true;
}

fn testFormat(arena: Allocator, text: []const u8) ![]const u8 {
    const src = try arena.create(diag.Source);
    src.* = try .init(arena, "t.test.kova", text);
    var diags: diag.List = .{ .arena = arena };
    const file = try parser.parse(arena, src, &diags);
    try std.testing.expectEqual(0, diags.items.items.len);
    return format(arena, text, file);
}

test "format" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "import std::testing\n\ntest \"t\" {\n    let x: u32 = 5  // five\n\n    testing::expect(x == 5)\n}\n",
        try testFormat(a, "\n\nimport std :: testing\ntest   \"t\"{\n\n let x:u32=((5))   // five  \n\n\n\ttesting::expect( (x==5) )\n\n}"),
    );
    // Imports sit together; a comment block keeps the writer's blank line, and is attached
    // to what follows it.
    try std.testing.expectEqualStrings(
        "// header\n\nimport a::b\n// about c\nimport c\n\n// about t\ntest \"t\" {}\n",
        try testFormat(a, "// header\n\nimport a::b\n\n// about c\nimport c\n// about t\ntest \"t\" {\n\n}\n\n\n"),
    );
    // `null` goes on the right of a test, but not when both sides are `null`.
    try std.testing.expectEqualStrings(
        "test \"t\" {\n    let x = a == null || f(b) != null || null == null\n}\n",
        try testFormat(a, "test \"t\" {\n    let x = null == a || null != f(b) || null == null\n}\n"),
    );
}

test "comments and blank lines at top-level boundaries" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(
        "import a::b  // import\n\nconst first: u32 = sum(1, 2)  // first\nconst second: u32 = sum(3, 4)\n\n// next\nfn main() {\n    return\n}  // main\n// eof\n",
        try testFormat(arena.allocator(), "import a::b   // import\nconst first:u32=sum(1,2) // first\nconst second:u32=sum(3,4)\n\n// next\nfn main( ){\nreturn\n} // main\n// eof"),
    );
}

test "a group at the width limit does not see the next top-level item" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argument: [73]u8 = @splat('x');
    const first = "const first: u32 = sum(" ++ argument ++ ", 2)";
    try std.testing.expectEqual(width, first.len);
    const second = "const second: u32 = sum(3, 4)";
    try std.testing.expectEqualStrings(first ++ "\n" ++ second ++ "\n", try testFormat(a, first ++ "  \r\n" ++ second ++ " \t"));
    try std.testing.expectEqualStrings(first ++ "  // trailing\n\n// leading\n" ++ second ++ "\n", try testFormat(a, first ++ " \t// trailing \t\r\n \t\r\n// leading \t\r\n" ++ second));
    try std.testing.expectEqualStrings(first ++ "\n", try testFormat(a, first));
}

test "format files without top-level items" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("", try testFormat(a, ""));
    try std.testing.expectEqualStrings("", try testFormat(a, " \t\r\n\r\n   "));
    try std.testing.expectEqualStrings("// first\n\n// last\n", try testFormat(a, "\r\n// first \t\r\n \t\r\n// last \t"));
}

test "formatting a fenced string rebases indentation, not content" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const literal = "\"\"\"\r\n\t  kept  \r\n\t\"\"\"";
    const formatted = "const TEXT: String = \"\"\"\r\n      kept  \r\n    \"\"\"\n";
    try std.testing.expectEqualStrings(formatted, try testFormat(a, "const TEXT:String=" ++ literal ++ "\n"));
    try std.testing.expectEqualStrings(formatted, try testFormat(a, formatted));
    try std.testing.expectEqualStrings("f(" ++ literal ++ ")", try oneLine(a, "f(\n    " ++ literal ++ ",\n)"));
}

test "a nested fenced string keeps each byte through reformatting" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = "fn text() String {\n if true {\n return \"\"\"\r\n" ++
        "\t  hi\\0  \r\n\r\n \r\n\t \r\n\t\"\"\"\n }\n}\n";
    const after = try testFormat(a, before);
    try std.testing.expect(!std.mem.eql(u8, before, after));
    try std.testing.expect(std.mem.indexOf(u8, after, "\n            \"\"\"\n") != null);
    try std.testing.expectEqualStrings(after, try testFormat(a, after));
    for ([_][]const u8{ before, after }) |text| {
        const lexed = try lexer.tokenize(a, text);
        for (lexed.tokens) |t| {
            if (t.tag != .string) continue;
            try std.testing.expectEqualStrings("  hi\x00  \n\n\n ", (try lexer.decodeString(a, text[t.start..t.end])).bytes);
            break;
        } else return error.MissingString;
    }
}

test "the guard rejects a change of meaning" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parse = struct {
        fn f(al: Allocator, text: []const u8) !ast.File {
            const src = try al.create(diag.Source);
            src.* = try .init(al, "t.test.kova", text);
            var diags: diag.List = .{ .arena = al };
            return parser.parse(al, src, &diags);
        }
    }.f;
    const one = try parse(a, "test \"t\" {\n    let x: u32 = (1 + 2) * 3\n}\n");
    const same = try parse(a, "test \"t\" {\n    let x: u32 = ((1 + 2)) * (3)\n}\n");
    const other = try parse(a, "test \"t\" {\n    let x: u32 = 1 + 2 * 3\n}\n");
    try std.testing.expect(sameFile(one, same));
    try std.testing.expect(!sameFile(one, other));
    // The formatter turns a test with `null` first around, and nothing else.
    const null_first = try parse(a, "test \"t\" {\n    let x = null != a && b == c\n}\n");
    try std.testing.expect(sameFile(null_first, try parse(a, "test \"t\" {\n    let x = a != null && b == c\n}\n")));
    try std.testing.expect(!sameFile(null_first, try parse(a, "test \"t\" {\n    let x = a != null && c == b\n}\n")));
    try std.testing.expect(!sameFile(null_first, try parse(a, "test \"t\" {\n    let x = a == null && b == c\n}\n")));
    const x = "// a  \n// b\n";
    const y = "// a\n  // b";
    const z = "// b\n// a\n";
    const cx = (try lexer.tokenize(a, x)).comments;
    try std.testing.expect(sameComments(x, cx, y, (try lexer.tokenize(a, y)).comments));
    try std.testing.expect(!sameComments(x, cx, z, (try lexer.tokenize(a, z)).comments));
}

test "the guard treats a trailing comma as layout, and sees the new syntax" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parse = struct {
        fn f(al: Allocator, text: []const u8) !ast.File {
            const src = try al.create(diag.Source);
            src.* = try .init(al, "t.test.kova", text);
            var diags: diag.List = .{ .arena = al };
            const file = try parser.parse(al, src, &diags);
            try std.testing.expectEqual(0, diags.items.items.len);
            return file;
        }
    }.f;
    const base = "fn f(a: u32, b: u32) u32 {\n    var x: u32 = g(a, b)\n    x += 1\n    return x\n}\n";
    var original = try parse(a, base);
    original.name_uses = (try @import("std_index.zig").indexFile(a, original, null)).uses;
    try std.testing.expect(sameFile(original, try parse(a, "fn f(a: u32, b: u32,) u32 {\n    var x: u32 = g(a, b,)\n    x += 1\n    return (x)\n}\n")));
    const others = [_][]const u8{
        "fn f(a: u32, b: u32) u32 {\n    let x: u32 = g(a, b)\n    x += 1\n    return x\n}\n",
        "fn f(a: u32, b: u32) u32 {\n    var x: u32 = g(a, b)\n    x -= 1\n    return x\n}\n",
        "fn f(a: u32, b: u32) u32 {\n    var x: u32 = g(a, b)\n    x = 1\n    return x\n}\n",
        "fn f(a: u32, b: u32) u32 {\n    var x: u32 = g(a, b)\n    x += 1\n    return\n}\n",
        "fn f(a: u32, b: u64) u32 {\n    var x: u32 = g(a, b)\n    x += 1\n    return x\n}\n",
        "fn f(a: u32, b: own u32) u32 {\n    var x: u32 = g(a, b)\n    x += 1\n    return x\n}\n",
        "fn f(a: u32, b: u32) u64 {\n    var x: u32 = g(a, b)\n    x += 1\n    return x\n}\n",
        "fn f(a: u32, b: u32) {\n    var x: u32 = g(a, b)\n    x += 1\n    return x\n}\n",
        "fn f(a: u32) u32 {\n    var x: u32 = g(a, b)\n    x += 1\n    return x\n}\n",
        "fn f(a: u32, b: u32) u32 {\n    var x: u32 = g(b, a)\n    x += 1\n    return x\n}\n",
        "test \"f\" {\n    var x: u32 = g(a, b)\n    x += 1\n    return x\n}\n",
    };
    for (others) |o| try std.testing.expect(!sameFile(original, try parse(a, o)));
    // C's `p->x`, kept for the checker's error: where `->` stands moves, and `.` is no `->`.
    const arrow = try parse(a, "fn f(p: P) u32 {\n    return p->x\n}\n");
    try std.testing.expect(sameFile(arrow, try parse(a, "fn f(p: P) u32 {\n    return (p)->x\n}\n")));
    try std.testing.expect(!sameFile(arrow, try parse(a, "fn f(p: P) u32 {\n    return p.x\n}\n")));
    // Go's `b[i:j]` and Rust's `x?`, kept for the checker's errors: where the `:` stands
    // moves, and the words of `?`'s error quote the text as written.
    const colon = try parse(a, "fn f(b: []u8) []u8 in b {\n    return b[1:3]\n}\n");
    try std.testing.expect(sameFile(colon, try parse(a, "fn f(b: []u8) []u8 in b {\n    return b[1 : 3]\n}\n")));
    try std.testing.expect(!sameFile(colon, try parse(a, "fn f(b: []u8) []u8 in b {\n    return b[1..<3]\n}\n")));
    const question = try parse(a, "fn f(c: u8) ?u8 {\n    let p = m(c)?\n    return p\n}\n");
    try std.testing.expect(sameFile(question, try parse(a, "fn f(c: u8) ?u8 {\n    let p = m( c )?\n    return p\n}\n")));
    try std.testing.expect(!sameFile(question, try parse(a, "fn f(c: u8) ?u8 {\n    let p = m(c)\n    return p\n}\n")));
}

test "an expression on one line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("f(a, \"x  y\")", try oneLine(a, "f(a, \"x  y\")"));
    try std.testing.expectEqualStrings("total(Point{ x: 1, y: 2 }, [1, 2], a + b)", try oneLine(a, "total(\n    Point{\n        x: 1,\n        y: 2,\n    },\n    [\n        1, // one\n        2,\n    ],\n    a\n        + b,\n)"));
    try std.testing.expectEqualStrings("xs->sort_by(fn(a: u32, b: u32) bool { return a > b })", try oneLine(a, "xs->sort_by(fn(a: u32, b: u32) bool {\n        return a > b\n    })"));
    try std.testing.expectEqualStrings("apply(1, fn(x: u32) u32 { return f(x, Point{ x: 1 }) })", try oneLine(a, "apply(1, fn(x: u32) u32 {\n    return f(\n        x,\n        Point{\n            x: 1,\n        },\n    )\n})"));
    try std.testing.expectEqualStrings("apply(1, fn(x: u32) u32 { … }) + g(\"{ a\\n b }\")", try oneLine(a, "apply(1, fn(x: u32) u32 {\n    let y = x + 1 // one\n    return y\n})\n+ g(\"{ a\\n b }\")"));
}

test "format functions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "fn f(a: u32, b: u32) u32 {\n    var x: u32 = g(a, b)\n    x += 1\n    return x\n}\n\nfn h() {}\n",
        try testFormat(a, "fn f(\n  a:u32,\n  b:u32,\n)u32{\nvar x:u32=g(a,b,)\nx+=1\nreturn (x)\n}\nfn h(){\n}"),
    );
}

fn expectFormatRoundTrip(before: []const u8, after: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try diag.Source.init(a, "t.test.kova", before);
    var diags: diag.List = .{ .arena = a };
    const file = try parser.parse(a, &src, &diags);
    try std.testing.expectEqual(0, diags.items.items.len);
    // The guard reparses the output, compares the tree and comments, and formats again.
    const formatted = try formatChecked(a, &src, file, null, a);
    try std.testing.expectEqual(std.meta.Tag(Outcome).changed, std.meta.activeTag(formatted));
    try std.testing.expectEqualStrings(after, formatted.changed.src.text);
}

test "short function types format the same with or without trailing commas" {
    const flat =
        \\type Callback = fn(mut []u8, own Item)
        \\
        \\struct Callbacks {
        \\    f: ?export fn(i64) i64,
        \\    fs: [2]export fn(i64) i64,
        \\    nested: Wrap<fn(fn(i64) i64, Pair<u8, u16>) i64>,
        \\}
        \\
        \\fn get(f: fn(u32) u32) (fn() fn(u32) u32)!E {
        \\    let g: export fn(i64, i64) i64 = add
        \\    let fs = [2]export fn(i64, i64) i64.filled(g)
        \\    return h
        \\}
    ;
    try expectFormatRoundTrip(flat, flat ++ "\n");
    try expectFormatRoundTrip(
        \\type Callback = fn(mut []u8, own Item,)
        \\struct Callbacks {
        \\    f: ?export fn(
        \\        i64,
        \\    ) i64,
        \\    fs: [2](export fn(i64,) i64),
        \\    nested: Wrap<fn(fn(i64,) i64, Pair<u8, u16>,) i64>,
        \\}
        \\fn get(f: fn(u32,) u32) (fn() fn(u32,) u32)!E {
        \\    let g: export fn(
        \\        i64,
        \\        i64,
        \\    ) i64 = add
        \\    let fs = [2](export fn(i64, i64,) i64).filled(g)
        \\    return h
        \\}
    , flat ++ "\n");
}

test "long and commented function type parameter lists round trip" {
    try expectFormatRoundTrip(
        \\fn get() fn(FirstLongArgumentType, SecondLongArgumentType, ThirdLongArgumentType, FourthLongArgumentType) {
        \\    use<fn(FirstLongArgumentType, SecondLongArgumentType, ThirdLongArgumentType, FourthLongArgumentType)>()
        \\}
        \\struct S {
        \\    f: fn(Wrap<fn( // argument
        \\        u8,
        \\    ) u8>, Pair<u16, u32>) u8,
        \\}
    ,
        \\fn get() fn(
        \\    FirstLongArgumentType,
        \\    SecondLongArgumentType,
        \\    ThirdLongArgumentType,
        \\    FourthLongArgumentType,
        \\) {
        \\    use<fn(
        \\        FirstLongArgumentType,
        \\        SecondLongArgumentType,
        \\        ThirdLongArgumentType,
        \\        FourthLongArgumentType,
        \\    )>()
        \\}
        \\
        \\struct S {
        \\    f: fn(
        \\        Wrap<fn(
        \\            // argument
        \\            u8,
        \\        ) u8>,
        \\        Pair<u16, u32>,
        \\    ) u8,
        \\}
        \\
    );
}

test "function type results keep only the grouping that binds the bang" {
    try expectFormatRoundTrip(
        \\fn array_or_error() (([2]fn()))!E {}
        \\fn slice_or_error() (([]fn(u8,) u8))!E {}
        \\fn callback_or_error() (fn()
        \\    !E) {}
        \\fn optional_or_error() (?fn() u8)!E {}
        \\fn callback_returning_result() fn() (u8!E) {}
        \\fn result_returning_callback() ((fn() u8)!E) {}
        \\fn prefix_returning_result() [2]?(fn() (u8!E)) {}
        \\fn error_side() u8!([2](fn())) {}
        \\fn nested_result() ((?(u8!E))!(!E)) {}
        \\fn view_of_callbacks(a: [2](fn())) [](fn()) in a {}
        \\fn place_of_callback(a: mut [2](fn())) ?mut (fn()) in a {}
    ,
        \\fn array_or_error() [2](fn())!E {}
        \\
        \\fn slice_or_error() [](fn(u8) u8)!E {}
        \\
        \\fn callback_or_error() (fn())!E {}
        \\
        \\fn optional_or_error() ?(fn() u8)!E {}
        \\
        \\fn callback_returning_result() fn() u8!E {}
        \\
        \\fn result_returning_callback() (fn() u8)!E {}
        \\
        \\fn prefix_returning_result() [2]?fn() u8!E {}
        \\
        \\fn error_side() u8![2]fn() {}
        \\
        \\fn nested_result() ?(u8!E)!(!E) {}
        \\
        \\fn view_of_callbacks(a: [2]fn()) []fn() in a {}
        \\
        \\fn place_of_callback(a: mut [2]fn()) ?mut fn() in a {}
        \\
    );
}

test "moving function type grouping keeps a comment inside its source group" {
    try expectFormatRoundTrip(
        \\fn get() (fn() // callback on success
        \\    !E) {}
    ,
        \\fn get() (
        \\    (fn())  // callback on success
        \\    !E
        \\) {}
        \\
    );
}

test "type wrappers round trip in every two-level combination" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Wrapper = enum {
        function,
        array,
        optional,
        result,
        view,
        mut,

        fn wrap(w: @This(), allocator: Allocator, child: []const u8, grouped: bool) ![]const u8 {
            const parts: [2][]const u8 = switch (w) {
                .function => .{ "fn() ", "" },
                .array => .{ "[2]", "" },
                .optional => .{ "?", "" },
                .result => .{ "", "!E" },
                .view => .{ "[]", "" },
                // `mut` is a parameter mode, not a freestanding type prefix.
                .mut => .{ "fn(mut ", ")" },
            };
            return std.mem.concat(allocator, u8, &.{ parts[0], if (grouped) "(" else "", child, if (grouped) ")" else "", parts[1] });
        }
    };
    const wrappers = std.enums.values(Wrapper);
    for (wrappers) |outer| for (wrappers) |inner| {
        const before = try outer.wrap(a, try inner.wrap(a, "u8", true), true);
        const grouped = switch (outer) {
            .function, .mut => false,
            .array, .optional, .view => inner == .result,
            .result => inner == .result or inner == .function or inner == .mut,
        };
        const after = try outer.wrap(a, try inner.wrap(a, "u8", false), grouped);
        try expectFormatRoundTrip(
            try std.fmt.allocPrint(a, "type T = {s}", .{before}),
            try std.fmt.allocPrint(a, "type T = {s}\n", .{after}),
        );
    };
}

test "format a marked iterator and its following declaration" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const formatted = try testFormat(a, "#also_mut\npub iterator (m:Map<K,V>).values( ) V in m {yield m.value}\nfn f(){}\n");
    try std.testing.expectEqualStrings("#also_mut\npub iterator (m: Map<K, V>).values() V in m {\n    yield m.value\n}\n\nfn f() {}\n", formatted);
    try std.testing.expectEqualStrings(formatted, try testFormat(a, formatted));
}

test "format own: its value's parentheses go, but those a value needs after it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "fn f() {\n    let x = own (a ?? d)\n    let y = own a ?? own d\n    keep(own s, own p.x, (own d).finish())\n}\n",
        try testFormat(a, "fn f() {\n    let x = own (a ?? d)\n    let y = own (a) ?? own d\n    keep(own (s), own p.x, (own d).finish())\n}\n"),
    );
}

test "format try in expressions and keep parentheses around its call" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\fn f() {
        \\    xs->push(try parse(try input()))
        \\    var i = try start()
        \\    for try check(i) {
        \\        hold make_guard(try (input())) {
        \\            total += -try n() + try m()
        \\        }
        \\        i += try step()
        \\    }
        \\    return x ?? try fallback()
        \\}
        \\
    ;
    try std.testing.expectEqualStrings(source, try testFormat(a, source));
}

test "format the bitwise and wrapping operators" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "fn f(cp: u32, h: u64) u32 {\n    var x: u32 = (cp >> 6) & 0x3F\n    x |= ~cp ^ (cp << 2)\n    x >>= 1\n    x <<= 2\n    x +%= cp *% 3 -% 1\n    let l: List<List<u8>> = g(h)\n    return x | cp | 1\n}\n",
        try testFormat(a, "fn f(cp:u32,h:u64)u32{\nvar x:u32=(cp>>6)&0x3F\nx|=~cp^(cp<<2)\nx>>=1\nx<<=2\nx+%=cp*%3-%1\nlet l:List<List<u8>> =g(h)\nreturn (x|cp|1)\n}"),
    );
}

test "format if" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "fn f(n: u32) u32 {\n    if n == 0 {\n        return 1\n    } else if n < 3 {}\n    let x: u32 = if n > 1 {\n        n\n    } else {\n        2\n    }\n    return x\n}\n",
        try testFormat(a, "fn f(n: u32) u32 {\n    if (n == 0) { return 1 }   else if n < 3 {}\n    let x: u32 = (if n > 1 { n } else { 2 })\n    return x\n}\n"),
    );
}

test "format anonymous functions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The last argument hugs the call while its line fits; another breaks the list.
    try std.testing.expectEqualStrings(
        "fn f() {\n    xs->sort_by(fn(a: u32, b: u32) bool {\n        return a > b\n    })\n    g(fn() {}, 1)\n}\n",
        try testFormat(a, "fn f() {\n    xs->sort_by(fn(a:u32,b:u32,)bool{return a>b})\n    g(fn(){},1)\n}\n"),
    );
    // Past the width the call's arguments break, then the parameters, as a declaration's.
    const long = "AVeryVeryLongTypeName2, b: AVeryVeryLongTypeName2, c: AVeryVeryLongTypeName2";
    try std.testing.expectEqualStrings(
        "fn f() {\n    g(\n        xyz,\n        fn(a: " ++ long ++ ") bool {\n            return true\n        },\n    )\n}\n",
        try testFormat(a, "fn f() {\n    g(xyz, fn(a: " ++ long ++ ") bool {\n        return true\n    })\n}\n"),
    );
    try std.testing.expectEqualStrings(
        "fn f() {\n    g(\n        xyz,\n        fn(\n            a: AVeryVeryLongTypeName2,\n            b: AVeryVeryLongTypeName2,\n            c: AVeryVeryLongTypeName2,\n            d: AVeryVeryLongTypeName2,\n        ) bool {\n            return true\n        },\n    )\n}\n",
        try testFormat(a, "fn f() {\n    g(xyz, fn(a: " ++ long ++ ", d: AVeryVeryLongTypeName2) bool {\n        return true\n    })\n}\n"),
    );
    // A comment in the header breaks it; one after the `{` doesn't.
    try std.testing.expectEqualStrings(
        "fn f() {\n    g(\n        1,\n        fn(\n            // why\n            a: u32,\n        ) {},\n    )\n    g(1, fn(a: u32) {  // after\n        h(a)\n    })\n}\n",
        try testFormat(a, "fn f() {\n    g(1, fn(\n        // why\n        a: u32,\n    ) {})\n    g(1, fn(a: u32) { // after\n        h(a)\n    })\n}\n"),
    );
}

test "format C wrapper marks in a package" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(
        "import c\n\n#c(blocks)  // May wait.\npub fn read() i32 {\n    return c::read()\n}\n\n#c(never_blocks)\nfn size() i32 {\n    return c::size()\n}\n",
        try testFormat(arena.allocator(), "import c\n#c( blocks ) // May wait.\npub fn read() i32 { return c::read() }\n#c(never_blocks)\nfn size() i32 {return c::size()}\n"),
    );
}

test "the guard sees an if" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parse = struct {
        fn f(al: Allocator, text: []const u8) !ast.File {
            const src = try al.create(diag.Source);
            src.* = try .init(al, "t.test.kova", text);
            var diags: diag.List = .{ .arena = al };
            const file = try parser.parse(al, src, &diags);
            try std.testing.expectEqual(0, diags.items.items.len);
            return file;
        }
    }.f;
    const base = "test \"t\" {\n    if a { f() } else if b { g() } else { h() }\n}\n";
    try std.testing.expect(sameFile(try parse(a, base), try parse(a, "test \"t\" {\n    if (a) {\n        f()\n    } else if ((b)) {\n        g()\n    } else {\n        h()\n    }\n}\n")));
    const others = [_][]const u8{
        "test \"t\" {\n    if b { f() } else if b { g() } else { h() }\n}\n",
        "test \"t\" {\n    if a { g() } else if b { g() } else { h() }\n}\n",
        "test \"t\" {\n    if a { f() } else if b { g() }\n}\n",
        "test \"t\" {\n    if a { f() } else { if b { g() } else { h() } }\n}\n",
        "test \"t\" {\n    if a { f()\n g() } else if b { g() } else { h() }\n}\n",
        "test \"t\" {\n    if a { f() } else if b { g() } else {}\n}\n",
    };
    for (others) |o| try std.testing.expect(!sameFile(try parse(a, base), try parse(a, o)));
}

test "format for" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "test \"t\" {\n    for {\n        break\n    }\n    for n > 0 {\n        continue\n    }\n    for i in 0..<n {\n        f(i)\n    }\n    for _ in 1..=n {}\n    for i in (0..<n).reversed() {}\n    for let x = xs->pop() {\n        f(x)\n    }\n    for let y = try r->next() {}\n}\n",
        try testFormat(a, "test \"t\" {\nfor{ break }\nfor ((n > 0)) { continue }\nfor i in 0 ..< n { f(i) }\nfor _ in (1)..= (n) {\n}\nfor i in (0 ..< n) . reversed ( ){}\nfor let  x=xs->pop(){ f(x) }\nfor let y = (try r->next()) {\n}\n}\n"),
    );
}

test "the guard sees a for" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parse = struct {
        fn f(al: Allocator, text: []const u8) !ast.File {
            const src = try al.create(diag.Source);
            src.* = try .init(al, "t.test.kova", text);
            var diags: diag.List = .{ .arena = al };
            const file = try parser.parse(al, src, &diags);
            try std.testing.expectEqual(0, diags.items.items.len);
            return file;
        }
    }.f;
    const wrap = struct {
        fn f(al: Allocator, loop: []const u8) ![]const u8 {
            return std.fmt.allocPrint(al, "test \"t\" {{\n    {s} {{\n        f()\n        break\n    }}\n}}\n", .{loop});
        }
    }.f;
    const range = try parse(a, try wrap(a, "for i in 0..<n"));
    try std.testing.expect(sameFile(range, try parse(a, try wrap(a, "for i in (0)..<((n))"))));
    const reversed = try parse(a, try wrap(a, "for i in (0..<n).reversed()"));
    try std.testing.expect(sameFile(reversed, try parse(a, try wrap(a, "for i in ((0)..<(n)).reversed()"))));
    const others = [_][]const u8{
        "for i in 0..=n",
        "for j in 0..<n",
        "for _ in 0..<n",
        "for i in 1..<n",
        "for i in 0..<m",
        "for i < n",
        "for",
    };
    for (others) |o| {
        const other = try parse(a, try wrap(a, o));
        try std.testing.expect(!sameFile(range, other) and !sameFile(reversed, other));
    }
    try std.testing.expect(!sameFile(range, try parse(a, "test \"t\" {\n    for i in 0..<n {\n        f()\n        continue\n    }\n}\n")));
}

test "format structs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "struct P {\n    x: i32,\n    y: i32,\n}\n\nstruct M {}\n\nfn P.new(x: i32) P {\n    if m == (M{}) {\n        return P{ x: x, y: p.x }\n    }\n    return q.f(1).g\n}\n\nfn (p: P).len(k: i32) i32 {\n    return p.x + k\n}\n",
        try testFormat(a, "struct P{x:i32\n,y:i32,}\nstruct M{\n}\nfn P . new(x:i32)P{\nif (m==M{}) { return P {x:x,y:p . x,} }\nreturn q.f(1,).g\n}\nfn  ( p :P ) . len ( k:i32, )i32{ return p.x+k }\n"),
    );
    try std.testing.expectEqualStrings(
        "struct P implements std::Order {\n    x: i32,\n}\n\nstruct M implements std::Order, Other {}\n",
        try testFormat(a, "struct P implements std :: Order{x:i32}\nstruct M implements std::Order ,Other{}\n"),
    );
}

test "format the lines of built-in types" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One-line lines in a row keep no blank line between them; one past the width takes an
    // interface a line, and the next line starts after it.
    try std.testing.expectEqualStrings(
        "pub builtin bool implements std::Equality, std::Hash\npub builtin u8 implements std::Equality\n\npub builtin ?T implements\n    std::Equality if T: std::Equality,\n    serde::Serialize if T: serde::Serialize,\n    serde::Deserialize if T: serde::Deserialize,\npub builtin f64 implements std::Order\n\nfn ?(T: serde::Deserialize).f(d: u32) ?T {}\n",
        try testFormat(a, "pub  builtin bool implements std::Equality ,std::Hash\npub builtin u8 implements std::Equality\n\npub builtin ?T implements std::Equality if T: std::Equality, serde::Serialize if T: serde::Serialize, serde::Deserialize if T :serde::Deserialize\npub builtin f64 implements\n    std::Order,\nfn ?( T : serde::Deserialize ) . f(d:u32) ?T {}\n"),
    );
}

test "format interfaces and constraints" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "interface Shape extends Named, Sized {\n    fn (s: Self).area() u32\n\n    fn (s: mut Self)->scale(by: u32)\n}\n\ninterface Named {}\n\nfn f<T: Shape & Named, U>(a: T, b: T) {}\n\nfn (b: Crate<T: Named>).g() {}\n",
        try testFormat(a, "interface Shape extends Named ,Sized{\n fn (s:Self).area()u32\n\n\n    fn(s : mut Self)->scale(by:u32)}\ninterface Named{\n}\nfn f<T:Shape&Named,U>(a:T,b:T){}\nfn (b: Crate<T :Named>).g(){}\n"),
    );
}

test "format the type of a value or an error" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // No spaces; parentheses only where they group; doubled ones collapse.
    try std.testing.expectEqualStrings(
        "fn f(x: u8) ?u8!E {\n    let y: ?(u8!E) = g()\n}\n\nfn h() !E {}\n",
        try testFormat(a, "fn f(x: (u8)) ( (?u8) ) ! (E) {\n    let y: ?((u8 ! E)) = g()\n}\nfn h() (!E) {}\n"),
    );
    // `?(u8!E)` keeps its pair, for the checker to report.
    const one = try testFormat(a, "fn f() ?u8!E {}\n");
    const other = try testFormat(a, "fn f() ?(u8!E) {}\n");
    try std.testing.expect(!std.mem.eql(u8, one, other));
}

test "the guard sees structs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parse = struct {
        fn f(al: Allocator, text: []const u8) !ast.File {
            const src = try al.create(diag.Source);
            src.* = try .init(al, "t.test.kova", text);
            var diags: diag.List = .{ .arena = al };
            const file = try parser.parse(al, src, &diags);
            try std.testing.expectEqual(0, diags.items.items.len);
            return file;
        }
    }.f;
    const base = "struct P {\n    x: i32,\n}\n\nfn (p: P).f() P {\n    return P{ x: p.g(1).x }\n}\n";
    try std.testing.expect(sameFile(try parse(a, base), try parse(a, "struct P { x: i32 }\nfn (p: P).f() P {\n    return (P{ x: (p.g(1)).x, })\n}\n")));
    const others = [_][]const u8{
        "struct P {\n    x: i32,\n}\n\nfn P.f(p: P) P {\n    return P{ x: p.g(1).x }\n}\n",
        "struct P {\n    x: i32,\n}\n\nfn (p: Q).f() P {\n    return P{ x: p.g(1).x }\n}\n",
        "struct P {\n    x: i32,\n}\n\nfn (q: P).f() P {\n    return P{ x: p.g(1).x }\n}\n",
        "struct P {\n    x: i32,\n}\n\nfn (p: P).f(q: P) P {\n    return P{ x: p.g(1).x }\n}\n",
        "struct Q {\n    x: i32,\n}\n\nfn (p: P).f() P {\n    return P{ x: p.g(1).x }\n}\n",
        "struct P {\n    y: i32,\n}\n\nfn (p: P).f() P {\n    return P{ x: p.g(1).x }\n}\n",
        "struct P {\n    x: u32,\n}\n\nfn (p: P).f() P {\n    return P{ x: p.g(1).x }\n}\n",
        "struct P {\n    x: i32,\n}\n\nfn f(p: P) P {\n    return P{ x: p.g(1).x }\n}\n",
        "struct P {\n    x: i32,\n}\n\nfn (p: P).f() P {\n    return Q{ x: p.g(1).x }\n}\n",
        "struct P {\n    x: i32,\n}\n\nfn (p: P).f() P {\n    return P{ y: p.g(1).x }\n}\n",
        "struct P {\n    x: i32,\n}\n\nfn (p: P).f() P {\n    return P{ x: p.h(1).x }\n}\n",
        "struct P {\n    x: i32,\n}\n\nfn (p: P).f() P {\n    return P{ x: p.g(2).x }\n}\n",
        "struct P {\n    x: i32,\n}\n\nfn (p: P).f() P {\n    return P{ x: p.g(1).y }\n}\n",
        "struct P {\n    x: i32,\n}\n\nfn (p: P).f() P {\n    return P{ x: q.g(1).x }\n}\n",
        "struct P implements std::Order {\n    x: i32,\n}\n\nfn (p: P).f() P {\n    return P{ x: p.g(1).x }\n}\n",
    };
    for (others) |o| try std.testing.expect(!sameFile(try parse(a, base), try parse(a, o)));
}

test "the guard sees enums and matches" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parse = struct {
        fn f(al: Allocator, text: []const u8) !ast.File {
            const src = try al.create(diag.Source);
            src.* = try .init(al, "t.test.kova", text);
            var diags: diag.List = .{ .arena = al };
            const file = try parser.parse(al, src, &diags);
            try std.testing.expectEqual(0, diags.items.items.len);
            return file;
        }
    }.f;
    const base = "enum E { A, B }\nfn f(e: E) u32 {\nmatch e {\nE.A => return 1\n_ => return 2\n}\n}\n";
    const same = "enum E { A, B }\nfn f(e: E) u32 {\nmatch (e) {\n(E.A) => return (1)\n_ => return 2\n}\n}\n";
    try std.testing.expect(sameFile(try parse(a, base), try parse(a, same)));
    const others = [_][]const u8{
        "enum E { A, C }\nfn f(e: E) u32 {\nmatch e {\nE.A => return 1\n_ => return 2\n}\n}\n",
        "enum E { A, B }\nfn f(e: E) u32 {\nmatch e {\nE.B => return 1\n_ => return 2\n}\n}\n",
        "enum E { A, B }\nfn f(e: E) u32 {\nmatch e {\nE.A => return 3\n_ => return 2\n}\n}\n",
        "enum E { A, B }\nfn f(e: E) u32 {\nmatch e {\nE.A, E.B => return 1\n}\n}\n",
        "enum E { A, B }\nfn f(e: E) u32 {\nmatch e {\nE.A => return 1\n_ => {}\n}\n}\n",
    };
    for (others) |other| try std.testing.expect(!sameFile(try parse(a, base), try parse(a, other)));
    // A variant's declaration and its uses in match arms.
    const fields = "enum E {\n    A,\n    B {\n        x: u8,\n    },\n}\n\nfn f(e: E) u8 {\n    match e {\n        E.B => return e.x\n        _ => return 0\n    }\n}\n";
    try std.testing.expect(sameFile(try parse(a, fields), try parse(a, "enum E { A, B { x: u8, } }\nfn f(e: E) u8 {\n    match e {\n        (E.B) => return (e.x)\n        _ => return 0\n    }\n}\n")));
    const other_fields = [_][]const u8{
        "enum E {\n    A,\n    B {\n        y: u8,\n    },\n}\n\nfn f(e: E) u8 {\n    match e {\n        E.B => return e.x\n        _ => return 0\n    }\n}\n",
        "enum E {\n    A,\n    B {\n        x: u16,\n    },\n}\n\nfn f(e: E) u8 {\n    match e {\n        E.B => return e.x\n        _ => return 0\n    }\n}\n",
        "enum E {\n    A,\n    B,\n}\n\nfn f(e: E) u8 {\n    match e {\n        E.B => return e.x\n        _ => return 0\n    }\n}\n",
        "enum E {\n    A,\n    B {\n        x: u8,\n    },\n}\n\nfn f(e: E) u8 {\n    match e {\n        E.B => return e.y\n        _ => return 0\n    }\n}\n",
        "enum E {\n    A,\n    B {\n        x: u8,\n    },\n}\n\nfn f(e: E) u8 {\n    match e {\n        E.B => return 1\n        _ => return 0\n    }\n}\n",
    };
    for (other_fields) |o| try std.testing.expect(!sameFile(try parse(a, fields), try parse(a, o)));
}

test "format enums and matches" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "enum E {\n    A,\n    B,\n}\n\nfn f(e: E) u32 {\n    match e {\n        E.A, E.B => return 1\n    }\n}\n",
        try testFormat(a, "enum E{A,B}\nfn f(e: E) u32 {\nmatch (e) {\n(E.A), E.B => return (1)\n}\n}\n"),
    );
}

test "the guard sees std's marks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parse = struct {
        fn f(al: Allocator, text: []const u8) !ast.File {
            const src = try al.create(diag.Source);
            src.* = try .init(al, "t.kova", text);
            var diags: diag.List = .{ .arena = al };
            const file = try parser.parseStd(al, src, &diags);
            try std.testing.expectEqual(0, diags.items.items.len);
            return file;
        }
    }.f;
    const base = "#used_up(finish, what: \"a\")\nstruct S {}\n\n#must_use\nfn (s: S).finish() u32 {\n    return 1\n}\n";
    try std.testing.expect(sameFile(try parse(a, base), try parse(a, "#used_up(\n    finish,\n    what: \"a\",\n)\nstruct S {}\n#must_use\nfn (s: S).finish() u32 { return 1 }\n")));
    const others = [_][]const u8{
        "#used_up(cut, what: \"a\")\nstruct S {}\n\n#must_use\nfn (s: S).finish() u32 {\n    return 1\n}\n",
        "#used_up(finish, what: \"b\")\nstruct S {}\n\n#must_use\nfn (s: S).finish() u32 {\n    return 1\n}\n",
        "#used_up(finish, what)\nstruct S {}\n\n#must_use\nfn (s: S).finish() u32 {\n    return 1\n}\n",
        "#used_up(finish, what: \"a\")\nstruct S {}\n\nfn (s: S).finish() u32 {\n    return 1\n}\n",
        "#used_up(finish, what: \"a\")\nstruct S {}\n\n#must_use()\nfn (s: S).finish() u32 {\n    return 1\n}\n",
        "#used_up(finish, what: \"a\")\n#must_use\nstruct S {}\n\nfn (s: S).finish() u32 {\n    return 1\n}\n",
    };
    for (others) |o| try std.testing.expect(!sameFile(try parse(a, base), try parse(a, o)));
}

test "formatChecked keeps a compiler stub bodyless and its doc comment attached" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "// Fill an array.\n#compiler\npub fn [N]T.filled( x:T ) [N]T\n";
    var src = try diag.Source.init(a, "std/std.kova", text);
    src.in_std = true;
    var diags: diag.List = .{ .arena = a };
    const file = try parser.parseStd(a, &src, &diags);
    try std.testing.expectEqual(0, diags.items.items.len);
    const result = try formatChecked(a, &src, file, null, a);
    try std.testing.expect(result == .changed);
    try std.testing.expectEqualStrings("// Fill an array.\n#compiler\npub fn [N]T.filled(x: T) [N]T\n", result.changed.src.text);
}
