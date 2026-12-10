//! Read string and character literals, interpolation and format specs.

const std = @import("std");
const ast = @import("../ast.zig");
const lexer = @import("../lexer.zig");
const diag = @import("../diag.zig");
const Token = lexer.Token;
const Expr = ast.Expr;
const Error = @import("../parser.zig").Error;
const Parser = @import("../parser.zig").Parser;
const simpleName = @import("../parser.zig").Parser.simpleName;

/// Reports the `\` at `at`, which starts no escape, quoting `len` bytes from it.
pub fn badEscape(p: *Parser, at: u32, len: u32) !void {
    const list = "the escapes are `\\n`, `\\r`, `\\t`, `\\0`, `\\\\`, `\\\"`, `\\'`, `\\xNN` for one byte and `\\u{1F600}` for a code point; a backslash itself is `\\\\`";
    // `\$` alone: only `${` needs the backslash.
    const fix = if (len != 2) list else switch (p.src.text[at + 1]) {
        '$' => "a `$` is written as it is: only the characters `${` are escaped, as `\\${`; " ++ list,
        // A backspace in C, Go, JavaScript and Python; a word boundary in a pattern.
        'b' => "for a pattern's word boundary write the string raw, `r\"\\b\"`, where nothing in it is an escape, or the backslash doubled, `\"\\\\b\"`; for a backspace, `\\x08`",
        else => list,
    };
    try p.report(at, "bad-escape", try p.diags.print("`{s}` is not an escape", .{p.src.text[at .. at + len]}), fix);
}

/// Syntax habits are refused here, not made into string expressions for the checker.
pub fn foreignString(p: *Parser, t: Token) !void {
    const written = p.text(t);
    const foreign = lexer.foreignString(written, 0).?;
    const advice = switch (foreign.kind) {
        .python => .{ "`f\"…\"` and `f\"\"\"…\"\"\"` are Python f-strings; Kova strings need no prefix to interpolate", "drop `f`, write `${x}` for `{x}`, and single braces for `{{` and `}}` in the text" },
        .backquote => .{ "backquotes are Go or JavaScript syntax, not Kova strings", "write `\"Hi ${name}\"` for interpolation, or `r\"…\"` for text in which nothing is an escape, `r#\"…\"#` where it holds a `\"`; write `\\${` for literal `${`" },
    };
    if (foreign.close) |close| {
        const body = written[foreign.start..close];
        const replacement: ?[]const u8 = switch (foreign.kind) {
            .python => try pythonStringEdit(p, written[1..foreign.start], body),
            .backquote => blk: {
                if (std.mem.indexOf(u8, body, "${") == null and std.mem.indexOfScalar(u8, body, '\r') == null) {
                    // Go's raw string: the same text, raw where it needs no `\n`, plain where
                    // it needs nothing.
                    if (std.mem.indexOfScalar(u8, body, '\n') != null) break :blk try p.quoteRawText(body);
                    if (std.mem.indexOfAny(u8, body, "\\\"") == null) break :blk try p.diags.print("\"{s}\"", .{body});
                    break :blk try rawLine(p, body) orelse try p.quoteRawText(body);
                }
                // Preserve a simple JavaScript template, without guessing at JavaScript escapes,
                // expressions or a Go raw string that happens to contain `${` and quotes.
                if (std.mem.indexOfAny(u8, body, "\"\\\r\n") != null) break :blk null;
                var from: usize = 0;
                while (std.mem.indexOfPos(u8, body, from, "${")) |open| {
                    const end = std.mem.indexOfScalarPos(u8, body, open + 2, '}') orelse break :blk null;
                    if (!simpleName(body[open + 2 .. end])) break :blk null;
                    from = end + 1;
                }
                break :blk try p.diags.print("\"{s}\"", .{body});
            },
        };
        if (replacement) |code| return p.reportEdit(t.start, "string-habit", advice[0], .{ t.start, t.end }, code, "");
    }
    try p.report(t.start, "string-habit", advice[0], advice[1]);
}

/// Keep an edit to f-strings whose fields are names and whose text needs no escape translation.
fn pythonStringEdit(p: *Parser, fence: []const u8, body: []const u8) !?[]const u8 {
    if (std.mem.indexOfAny(u8, body, "\\$\r") != null) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(p.arena, fence);
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const c = body[i];
        if (c == '{' or c == '}') {
            if (i + 1 < body.len and body[i + 1] == c) {
                i += 1;
            } else {
                if (c == '}') return null;
                const end = std.mem.indexOfScalarPos(u8, body, i + 1, '}') orelse return null;
                if (!simpleName(body[i + 1 .. end])) return null;
                try out.append(p.arena, '$');
                try out.appendSlice(p.arena, body[i .. end + 1]);
                i = end;
                continue;
            }
        }
        if (c == '\n') try out.appendSlice(p.arena, "\\n") else try out.append(p.arena, c);
    }
    try out.appendSlice(p.arena, fence);
    return out.items;
}

/// An inline fence makes the edit independent of the enclosing indentation, including in `${…}`.
pub fn quoteRawText(p: *Parser, body: []const u8) ![]const u8 {
    if (body.len == 0) return "\"\"";
    var out: std.ArrayList(u8) = .empty;
    var width: usize = 3;
    var run: usize = 0;
    for (body) |c| {
        run = if (c == '"') run + 1 else 0;
        width = @max(width, run + 1);
    }
    try out.appendNTimes(p.arena, '"', width);
    for (body, 0..) |c, i| switch (c) {
        '\\' => try out.appendSlice(p.arena, "\\\\"),
        '\n' => try out.appendSlice(p.arena, "\\n"),
        '\r' => try out.appendSlice(p.arena, "\\r"),
        '$' => try out.appendSlice(p.arena, if (i + 1 < body.len and body[i + 1] == '{') "\\$" else "$"),
        '"' => try out.appendSlice(p.arena, if (i == 0) "\\\"" else "\""),
        else => try out.append(p.arena, c),
    };
    try out.appendNTimes(p.arena, '"', width);
    return out.items;
}

pub fn badStringLayout(p: *Parser, t: Token, x: lexer.LayoutError) !void {
    const at = t.start + @as(u32, @intCast(x.at));
    if (x.kind == .raw_inline) {
        const raw = lexer.rawString(p.text(t), 0).?;
        const message = "`r\"\"\"` opens a raw string over lines, whose text starts on the next line";
        const fix = "write `r\"…\"`, or `r#\"…\"#` for text with a `\"`";
        const code = try p.rawLine(p.text(t)[raw.body..raw.close.?]) orelse return p.report(at, "string-layout", message, fix);
        return p.reportEdit(at, "string-layout", message, .{ t.start, t.end }, code, "");
    }
    if (x.kind == .quotes) {
        const written = p.text(t);
        const message = "too many consecutive quotes at the closing fence";
        if (std.mem.indexOfScalar(u8, written, '\n') != null) {
            return p.report(at, "string-layout", message, "put the exact closing fence on its own line; use a longer fence if the text contains that many quotes");
        }
        var replacement: std.ArrayList(u8) = .empty;
        const width = lexer.quoteWidth(written, 0);
        for (0..x.end - x.at) |i| {
            if (i % width == 0) try replacement.append(p.arena, '\\');
            try replacement.append(p.arena, '"');
        }
        return p.reportPiece(at, "string-layout", message, "escape a quote in each run as `\\\"`, or use a longer fence", .{ at, t.start + @as(u32, @intCast(x.end)) }, replacement.items);
    }
    const message, const fix, const code, const end = switch (x.kind) {
        .opening => .{ "a multi-line string's opening fence must end its line", "put a newline immediately after the opening fence, then indent the text like the closing fence", try p.diags.print("\n{s}", .{x.indent}), at },
        .closing => .{ "only indentation can precede a multi-line string's closing fence on its line", "move the closing fence to a new line with the same indentation as the text", try p.diags.print("\n{s}", .{x.indent}), at },
        .quotes, .raw_inline => unreachable,
        .indent => .{ "this line does not start with the closing fence's indentation", "indent this line at least as far as the closing fence, using the same spaces and tabs in the same order", x.indent, t.start + @as(u32, @intCast(x.end)) },
    };
    try p.reportPiece(at, "string-layout", message, fix, .{ at, end }, code);
}

pub fn badStringEscape(p: *Parser, t: Token, offset: u32, len: u32) !void {
    const written = p.text(t);
    const at = t.start + offset;
    if (lexer.quoteWidth(written, 0) >= 3 and std.mem.startsWith(u8, written[offset..], "\\(")) {
        const message = "`\\(…)` is Swift interpolation; Kova reads a value in `${…}`";
        const from = offset + 2;
        if (std.mem.indexOfScalarPos(u8, written, from, ')')) |close| {
            const value = written[from..close];
            if (simpleName(value)) {
                try p.reportEdit(at, "string-habit", message, .{ at, t.start + @as(u32, @intCast(close + 1)) }, try p.diags.print("${{{s}}}", .{value}), "");
                return;
            }
        }
        try p.report(at, "string-habit", message, "write `${x}` instead of `\\(x)`; for a literal backslash write `\\\\`");
        return;
    }
    if (try escapeEdit(p, t)) |edit| {
        try p.diags.addEdit(p.src, at, "bad-escape", try p.diags.print("`{s}` is not an escape", .{p.src.text[at .. at + len]}), edit.fix, edit.pieces);
        return;
    }
    try p.badEscape(at, len);
}

const EscapeEdit = struct { fix: []const u8, pieces: []const diag.Piece };

/// The fix for string `t` whose every `\` that starts no escape is one the writer meant as
/// a backslash (`backslashMeant`), or null: the string raw where it has no escape and no
/// `${…}` (`r"\d+"`), else those backslashes doubled, which keeps the escapes it has.
fn escapeEdit(p: *Parser, t: Token) !?EscapeEdit {
    const written = p.text(t);
    const escapes = try lexer.escapesOf(p.arena, written);
    for (escapes.bad) |b| if (!backslashMeant(written, b)) return null;
    const one_line = std.mem.indexOfScalar(u8, written, '\n') == null;
    if (!escapes.valid and !escapes.interpolation) {
        const fence = lexer.quoteWidth(written, 0);
        if (one_line) {
            if (try rawLine(p, written[fence .. written.len - fence])) |code|
                return .{ .fix = try p.diags.print("write `{s}`: nothing is an escape in `r\"…\"`", .{code}), .pieces = try p.arena.dupe(diag.Piece, &.{.{ .start = t.start, .end = t.end, .text = code }}) };
        } else {
            const hashes = try p.arena.alloc(u8, lexer.rawHashes(written[fence .. written.len - fence], 3));
            @memset(hashes, '#');
            const open = try p.diags.print("r{s}\"\"\"", .{hashes});
            const close = try p.diags.print("\"\"\"{s}", .{hashes});
            return .{
                .fix = try p.diags.print("write the fences `{s}` and `{s}`: nothing is an escape in a raw string, and its lines are taken as in `\"\"\"`", .{ open, close }),
                .pieces = try p.arena.dupe(diag.Piece, &.{
                    .{ .start = t.start, .end = t.start + @as(u32, @intCast(fence)), .text = open },
                    .{ .start = t.end - @as(u32, @intCast(fence)), .end = t.end, .text = close },
                }),
            };
        }
    }
    const doubled = "a backslash itself is `\\\\`";
    if (one_line) {
        var out: std.ArrayList(u8) = .empty;
        var from: usize = 0;
        for (escapes.bad) |b| {
            try out.appendSlice(p.arena, written[from..b[0]]);
            try out.append(p.arena, '\\');
            from = b[0];
        }
        try out.appendSlice(p.arena, written[from..]);
        return .{ .fix = try p.diags.print("write `{s}`: {s}", .{ out.items, doubled }), .pieces = try p.arena.dupe(diag.Piece, &.{.{ .start = t.start, .end = t.end, .text = out.items }}) };
    }
    const pieces = try p.arena.alloc(diag.Piece, escapes.bad.len);
    for (escapes.bad, pieces) |b, *piece| piece.* = .{ .start = t.start + b[0], .end = t.start + b[0], .text = "\\" };
    return .{ .fix = try p.diags.print("double each backslash that starts no escape: {s}", .{doubled}), .pieces = pieces };
}

/// Whether `b`, a `\` that starts no escape, is no escape in C, Go, Rust, Zig, JavaScript or
/// Python either, so the writer meant a backslash: `\d`, `\.`, `\[`. Not `\e`, `\u00e9`,
/// `\033` or `\b`, which stand for a byte there, nor Swift's `\(name)`.
fn backslashMeant(written: []const u8, b: [2]u32) bool {
    if (b[1] != 2) return false;
    const c = written[b[0] + 1];
    if (c < '!' or c > '~' or std.mem.indexOfScalar(u8, "abefvuUNx0123456789$", c) != null) return false;
    if (c == '(') if (std.mem.indexOfScalarPos(u8, written, b[0] + 2, ')')) |close| return !simpleName(written[b[0] + 2 .. close]);
    return true;
}

/// `text`, of one line, as a raw string with the fewest `#`s, or null where it starts with
/// `""`, which would open a raw string over lines.
pub fn rawLine(p: *Parser, text: []const u8) !?[]const u8 {
    if (std.mem.startsWith(u8, text, "\"\"")) return null;
    const hashes = try p.arena.alloc(u8, lexer.rawHashes(text, 1));
    @memset(hashes, '#');
    return try p.diags.print("r{s}\"{s}\"{s}", .{ hashes, text, hashes });
}

/// Reports the syntax error at `offset` as Python's `r"say \"hi\""` where a raw string
/// before it on its line ends at a `"` after a `\`, with text right after it, and Python's
/// rule, a `\` keeps the next `"` in the text, closes it later on the line. True where
/// that raw string explains the error, reported now or before.
pub fn pythonRaw(p: *Parser, offset: u32) !bool {
    const text = p.src.text;
    const line = if (std.mem.lastIndexOfScalar(u8, text[0..offset], '\n')) |nl| nl + 1 else 0;
    var lo: usize = 0;
    var hi: usize = p.tokens.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (p.tokens[mid].start < line) lo = mid + 1 else hi = mid;
    }
    for (p.tokens[lo..]) |t| {
        if (t.start >= offset) break;
        if (t.tag != .string) continue;
        const raw = lexer.rawString(text, t.start) orelse continue;
        const close = raw.close orelse continue;
        if (raw.hashes != 0 or raw.quotes != 1 or close + 1 >= text.len) continue;
        if (std.mem.indexOfScalar(u8, " \t\r\n,)]};:", text[close + 1]) != null) continue;
        var slash = close;
        while (slash > raw.body and text[slash - 1] == '\\') slash -= 1;
        if ((close - slash) % 2 == 0) continue;
        var i = raw.body;
        const python_close = while (i < text.len and text[i] != '\n') {
            if (text[i] == '"') break i;
            i += if (text[i] == '\\' and i + 1 < text.len and text[i + 1] != '\n') 2 else 1;
        } else continue;
        if (p.python_raw == t.start) return true;
        p.python_raw = t.start;
        const message = "in `r\"…\"` a `\\` is itself, so the `\"` after it ends the string, where Python's `r\"…\"` goes on";
        if (try rawLine(p, text[raw.body..python_close])) |code| {
            try p.diags.addEdit(p.src, t.start, "string-habit", message, try p.diags.print("write `{s}`: `#`s fence a text that holds a `\"`", .{code}), try p.arena.dupe(diag.Piece, &.{.{ .start = t.start, .end = @intCast(python_close + 1), .text = code }}));
        } else try p.diags.add(p.src, t.start, "string-habit", message, "`#`s fence a text that holds a `\"`, as `r#\"say \"hi\"\"#`");
        return true;
    }
    return false;
}

/// Reports the `\` at `at` in a character literal, which starts no escape of one,
/// quoting `len` bytes from it.
fn badCharEscape(p: *Parser, at: u32, len: u32) !void {
    try p.report(at, "bad-escape", try p.diags.print("`{s}` is not an escape of a character literal, which is one ASCII byte", .{p.src.text[at .. at + len]}), "the escapes of a character literal are `\\n`, `\\r`, `\\t`, `\\0`, `\\\\`, `\\\"`, `\\'` and `\\xNN` up to `\\x7F`; a backslash itself is `\\\\`");
}

/// Reports `t`, a character literal with no closing `'`.
pub fn unterminatedChar(p: *Parser, t: Token) Error {
    return p.fail(t.start, "this character literal has no closing `'`", "close it on the same line, as in `'a'`; a string is written in double quotes, as in `\"abc\"`");
}

/// A string literal, from its token: a `String`, or with `${…}` in it, an
/// interpolation. An escape that is none is reported.
pub fn stringLiteral(p: *Parser, t: Token) Error!*Expr {
    _ = p.advance();
    switch (try lexer.decodeString(p.arena, p.text(t))) {
        .bytes => |b| return p.newExpr(t.start, t.end, .{ .string = b }),
        .bad_layout => |x| try p.badStringLayout(t, x),
        .bad_escape => |x| try p.badStringEscape(t, x.at, x.len),
        .interpolation => if (try p.interpolation(t)) |pieces| return p.newExpr(t.start, t.end, .{ .interp = pieces }),
    }
    return p.newExpr(t.start, t.end, .bad);
}

/// The pieces of string literal `t`, which holds a `${`: its text, and each value with
/// its options. Null after an error, which is reported: one for the literal.
pub fn interpolation(p: *Parser, t: Token) Error!?[]const ast.Piece {
    const token = p.text(t);
    const layout = lexer.stringLayout(token).layout;
    var pieces: std.ArrayList(ast.Piece) = .empty;
    const plain = "for the characters `${`, write `\\${`";
    for (try lexer.splitString(p.arena, token)) |seg| switch (seg) {
        .text => |x| switch (try lexer.decodeText(p.arena, token, x.start, x.end, layout.indent)) {
            .bytes => |b| if (b.len > 0) try pieces.append(p.arena, .{ .bytes = b }),
            .bad_escape => |b| {
                try p.badStringEscape(t, b.at, b.len);
                return null;
            },
            .interpolation, .bad_layout => unreachable,
        },
        .unclosed => |at| {
            try p.report(t.start + at, "interpolation", "this `${` has no `}` that ends it", "close it on the same line, as in `${count}`, with every `(`, `[` and `{` inside it closed; " ++ plain);
            // A string that ends early, at a `"` inside the value, leaves the rest of the
            // line, up to the string that holds its end, as part of this mistake.
            if (lexer.quoteWidth(token, 0) == 1 and t.end < p.src.text.len and p.src.text[t.end] != '\n') while (true) switch (p.tokens[p.pos].tag) {
                .newline, .eof => break,
                .string, .unterminated_string => {
                    p.pos += 1;
                    break;
                },
                else => p.pos += 1,
            };
            return null;
        },
        .value => |x| {
            if (x.multiline_literal) |at| {
                try p.report(t.start + at, "interpolation", "a nested string inside `${…}` must close on the same line it opens", "bind the multi-line string with `let`, then interpolate the name, as in `${text}`");
                return null;
            }
            const start = t.start + x.start;
            const inside = token[x.start..x.end];
            if (std.mem.trim(u8, inside, " ").len == 0) {
                try p.report(start - 2, "interpolation", "`${}` holds no value", "write the value inside, as in `${count}`; " ++ plain);
                return null;
            }
            if (x.strays.len > 0) {
                // `${pad(\"rank\", 3)}`: the quotes of a nested string are not escaped.
                const edit = try p.arena.alloc(diag.Piece, x.strays.len);
                var unescaped: std.ArrayList(u8) = .empty;
                var from: usize = x.start;
                for (x.strays, edit) |k, *piece| {
                    piece.* = .{ .start = t.start + k, .end = t.start + k + 1, .text = "" };
                    try unescaped.appendSlice(p.arena, token[from..k]);
                    from = k + 1;
                }
                try unescaped.appendSlice(p.arena, token[from..x.end]);
                try p.diags.addEdit(p.src, t.start + x.strays[0], "interpolation", "the value inside `${…}` is code, not text: the quotes of a string in it are written as they are, not as `\\\"`", try p.diags.print("remove the backslashes, as in `${{{s}}}`; {s}", .{ unescaped.items, plain }), edit);
                return null;
            }
            // The options follow the first `:` outside brackets, braces and nested literals
            // that is not half of a `::` (`lexer.valueEnd`).
            const colon: ?usize = if (x.colon) |k| k - x.start else null;
            const expr_end = colon orelse inside.len;
            var spec: ast.Spec = .{};
            var spec_start: u32 = 0;
            if (colon) |k| {
                spec_start = start + @as(u32, @intCast(k + 1));
                // The fixes of the options name the value: `${:6}` has none.
                if (std.mem.trim(u8, inside[0..k], " ").len == 0) {
                    try p.report(start - 2, "interpolation", "`${…}` holds no value before its options", try p.diags.print("write the value before the `:`, as in `${{count:{s}}}`; {s}", .{ inside[k + 1 ..], plain }));
                    return null;
                }
                spec = try parseSpec(p, std.mem.trim(u8, inside[0..k], " "), inside[k + 1 ..], spec_start) orelse return null;
            }
            const e = try subExpr(p, start, inside[0..expr_end]) orelse return null;
            try pieces.append(p.arena, .{ .value = .{ .expr = e, .spec = spec, .spec_start = spec_start } });
        },
    };
    return pieces.items;
}

/// The expression `text`, which starts at `start` in the file, read by a parser of its
/// own: the inside of a `${…}`. Null after an error, which is reported.
fn subExpr(p: *Parser, start: u32, src_text: []const u8) Error!?*Expr {
    const lexed = try lexer.tokenize(p.arena, src_text);
    const tokens = try p.arena.dupe(Token, lexed.tokens);
    for (tokens) |*tok| {
        tok.start += start;
        tok.end += start;
    }
    var sub: Parser = .{ .arena = p.arena, .src = p.src, .tokens = tokens, .diags = p.diags, .std_source = p.std_source, .declared = p.declared, .paren_depth = 1, .depth = p.depth, .deep_reported = p.deep_reported, .imports = p.imports, .found = p.found };
    defer {
        p.found = sub.found;
        p.skipped_statements += sub.skipped_statements;
        p.deep_reported = sub.deep_reported;
    }
    try sub.scanNames(tokens);
    const e = sub.parseExpr() catch |err| switch (err) {
        error.Syntax => return null,
        else => |x| return x,
    };
    const next = sub.peek();
    if (next.tag != .eof) {
        try p.report(next.start, "interpolation", try p.diags.print("expected the `}}` that ends `${{…}}` after `{s}`, found {s}", .{ p.source(e), try sub.describe(next) }), "write one value inside `${…}`; work out anything more first, and name it with `let`");
        return null;
    }
    return e;
}

/// The options after the `:` of `${x:…}`, `src_text`, which starts at `start` in the file:
/// In Rust's order, `[[fill]align][+][#][0][width][.places][type]`, or `?` alone (design/strings.md).
/// A width says its side: `<6`, `^6`, `>6`, or `06` for a number's zeros. `x` is the value
/// as written, for the fixes. Null after an error, which is reported.
fn parseSpec(p: *Parser, x: []const u8, src_text: []const u8, start: u32) Error!?ast.Spec {
    const no_dot_zero = "no_dot_zero";
    const options = "write options in this order: fill and side (`<`, `^` or `>`), `+`, `#`, `0`, width, `.places`, then `x`, `X`, `o`, `b`, `e`, `E`, `p` or `no_dot_zero`. For example: `${s:*^10}`, `${n:#010x}`, `${price:>8.2}` or `${price:no_dot_zero}` to drop a whole float's `.0`. For the literal form, use `?`, with `#` before it for multiple lines or `x` for hex, as in `${point:#?}`";
    var spec: ast.Spec = .{};
    if (src_text.len == 0) {
        try p.report(start - 1, "format-spec", "nothing follows the `:` of this `${…}`", "remove the `:`, or write the options after it; " ++ options);
        return null;
    }
    // `?`, the literal form, after `#`, which lays it out over lines, and `x` or `X`, which
    // write its integers in hex, takes no other option. A `?` before a side is a fill.
    const fill_q = src_text.len > 1 and src_text[0] == '?' and alignOf(src_text[1]) != null;
    if (std.mem.indexOfScalarPos(u8, src_text, @intFromBool(fill_q), '?')) |q| {
        var from = q;
        if (from > 0 and (src_text[from - 1] == 'x' or src_text[from - 1] == 'X')) from -= 1;
        if (from > 0 and src_text[from - 1] == '#') from -= 1;
        const debug = src_text[from .. q + 1];
        if (from == 0 and q + 1 == src_text.len) return .{
            .literal = true,
            .alt = debug[0] == '#',
            .form = if (std.mem.indexOfScalar(u8, debug, 'x') != null) .hex else if (std.mem.indexOfScalar(u8, debug, 'X') != null) .upper_hex else .plain,
        };
        const others = try std.mem.concat(p.arena, u8, &.{ src_text[0..from], src_text[q + 1 ..] });
        // `?x` and `x#?`: the options `?` takes, out of Rust's order, `#`, then `x` or `X`.
        const hashes = std.mem.count(u8, src_text, "#");
        const hexes = std.mem.count(u8, src_text, "x") + std.mem.count(u8, src_text, "X");
        if (hashes + hexes + 1 == src_text.len and hashes <= 1 and hexes <= 1) {
            const hex: []const u8 = if (std.mem.indexOfAny(u8, src_text, "xX")) |k| src_text[k .. k + 1] else "";
            const ordered = try p.diags.print("{s}{s}?", .{ if (hashes == 1) "#" else "", hex });
            try p.report(start + @as(u32, @intCast(q)), "format-spec", try p.diags.print("`{s}` has the options of the literal form out of order: `#`, then `x` or `X`, go before the `?`", .{src_text}), try p.diags.print("write `${{{s}:{s}}}`", .{ x, ordered }));
            return null;
        }
        const message = try p.diags.print("`{s}` writes the literal form of `{s}`, and takes no other option but `#`, `x` and `X`: `{s}` has `{s}` too", .{ debug, x, src_text, others });
        // Only a width pads the string the literal form is; `.2` or `06` are for a
        // number, which `?` writes as `${…}` does.
        const fix = if (alignOf(others[0]) != null or (others.len > 1 and alignOf(others[1]) != null))
            try p.diags.print("write `${{{s}:{s}}}`; to pad it, make that string first, as in `let text = \"${{{s}:{s}}}\"`, and write `${{text:{s}}}`", .{ x, debug, x, debug, others })
        else
            try p.diags.print("write `${{{s}:{s}}}` for its literal form, or `${{{s}:{s}}}` for the other options alone", .{ x, debug, x, others });
        try p.report(start + @as(u32, @intCast(q)), "format-spec", message, fix);
        return null;
    }
    const n = src_text.len;
    var i: usize = 0;
    // A fill is any one character before a side.
    const first = std.unicode.utf8ByteSequenceLength(src_text[0]) catch 1;
    if (first < n and alignOf(src_text[first]) != null) {
        spec.fill = std.unicode.utf8Decode(src_text[0..first]) catch src_text[0];
        i = first;
    }
    if (alignOf(src_text[i])) |a| {
        spec.align_ = a;
        i += 1;
    }
    const align_end = i;
    if (i < n and src_text[i] == '+') {
        spec.plus = true;
        i += 1;
    }
    const hash_at = i;
    if (i < n and src_text[i] == '#') {
        spec.alt = true;
        i += 1;
    }
    const digits_start = i;
    while (i < n and std.ascii.isDigit(src_text[i])) i += 1;
    var digits = src_text[digits_start..i];
    // Rust's `1$`, a width from the argument at a position.
    if (digits.len > 0 and i < n and src_text[i] == '$') {
        try positional(p, x, src_text, digits_start, i + 1, "w$", start);
        return null;
    }
    // A width from a name, `w$`, or after zeros, `0w$`.
    const name_end = identEnd(src_text, i);
    if ((digits.len == 0 or std.mem.eql(u8, digits, "0")) and name_end > i and name_end < n and src_text[name_end] == '$') {
        spec.zero = digits.len == 1;
        spec.width_name = try subExpr(p, start + @as(u32, @intCast(i)), src_text[i..name_end]) orelse return null;
        digits = src_text[digits_start .. name_end + 1];
        i = name_end + 1;
    } else if (digits.len == 0 and spec.align_ != .none and isName(src_text[i..name_end]) and !std.mem.eql(u8, src_text[i..name_end], no_dot_zero)) {
        // `${x:<w}`: a name where the width goes, without its `$`.
        const name = src_text[i..name_end];
        try p.report(start + @as(u32, @intCast(i)), "format-spec", try p.diags.print("a width from a name takes a `$` after the name, as Rust's: `{s}` has none", .{name}), try p.diags.print("write `${{{s}:{s}${s}}}`, where `{s}` is a `usize`", .{ x, src_text[0..name_end], src_text[name_end..], name }));
        return null;
    }
    const zeros = digits.len > 1 and digits[0] == '0';
    const number = if (zeros) digits[1..] else digits;
    if (digits.len > 0 and spec.width_name == null) {
        const number_at = start + @as(u32, @intCast(digits_start + @intFromBool(zeros)));
        spec.width = std.fmt.parseInt(u32, number, 10) catch 1000;
        spec.zero = zeros;
        if (spec.width == 0) {
            try p.report(number_at, "format-spec", "a width of 0 pads nothing", try p.diags.print("remove it, or write the least number of characters after its side, as in `${{{s}:>6}}`", .{x}));
            return null;
        }
        if (spec.width >= 1000) {
            try p.report(number_at, "format-spec", try p.diags.print("the width `{s}` is too large", .{number}), "write a width below 1000");
            return null;
        }
    }
    if (i < n and src_text[i] == '.') {
        const dot = i;
        i += 1;
        const places_start = i;
        // Rust's `.*`, places from the next argument.
        if (i < n and src_text[i] == '*') {
            try positional(p, x, src_text, dot, i + 1, ".p$", start);
            return null;
        }
        while (i < n and std.ascii.isDigit(src_text[i])) i += 1;
        if (i > places_start and i < n and src_text[i] == '$') {
            try positional(p, x, src_text, dot, i + 1, ".p$", start);
            return null;
        }
        const end = identEnd(src_text, i);
        if (i == places_start and end > i and end < n and src_text[end] == '$') {
            spec.places_name = try subExpr(p, start + @as(u32, @intCast(i)), src_text[i..end]) orelse return null;
            i = end + 1;
        } else if (i == places_start and isName(src_text[i..end])) {
            const name = src_text[i..end];
            try p.report(start + @as(u32, @intCast(i)), "format-spec", try p.diags.print("places from a name take a `$` after the name, as Rust's: `{s}` has none", .{name}), try p.diags.print("write `${{{s}:{s}${s}}}`, where `{s}` is a `usize`", .{ x, src_text[0..end], src_text[end..], name }));
            return null;
        } else if (i == places_start) {
            try p.report(start + @as(u32, @intCast(dot)), "format-spec", "a `.` in the options is followed by the number of places after the point", try p.diags.print("write it, as in `${{{s}:.2}}`", .{x}));
            return null;
        } else {
            spec.places = std.fmt.parseInt(u32, src_text[places_start..i], 10) catch std.math.maxInt(u32);
        }
    }
    if (std.mem.startsWith(u8, src_text[i..], no_dot_zero)) {
        spec.form = .no_dot_zero;
        i += no_dot_zero.len;
    } else if (i < n) {
        const form: ?@FieldType(ast.Spec, "form") = switch (src_text[i]) {
            'x' => .hex,
            'X' => .upper_hex,
            'o' => .octal,
            'b' => .bin,
            'e' => .exp,
            'E' => .upper_exp,
            'p' => .pointer,
            else => null,
        };
        if (form) |f| {
            spec.form = f;
            i += 1;
        }
    }
    if (i < n) {
        const at = start + @as(u32, @intCast(i));
        const rest = src_text[i..];
        const message = try p.diags.print("`{s}` is not an option of `${{…}}`", .{rest});
        const fix = if (rest[0] == '-')
            "Rust keeps `-` for later, and it does nothing: `<` before a width puts the value on the left of it, as in `${name:<10}`; " ++ options
        else if (rest[0] == 'f' or rest[0] == 'd' or rest[0] == 's')
            try p.diags.print("a value is written as its type writes it, with no letter for it: remove `{c}`; {s}", .{ rest[0], options })
        else
            options;
        try p.report(at, "format-spec", message, fix);
        return null;
    }
    // A width says its side, and zeros have none.
    if (spec.align_ != .none and !spec.padded()) {
        const c = src_text[align_end - 1];
        try p.report(start, "format-spec", try p.diags.print("`{c}` says the side a width pads `{s}` on, and no width follows it", .{ c, x }), try p.diags.print("write the width after it, as in `${{{s}:{s}6{s}}}`, or remove the `{c}`", .{ x, src_text[0..digits_start], src_text[digits_start..], c }));
        return null;
    }
    // `>06`, `<06` and `^06`: the zeros are on the left already.
    if (spec.zero and spec.align_ != .none) {
        const c = src_text[align_end - 1];
        const message = switch (spec.align_) {
            .right => try p.diags.print("`0` pads a number with zeros on the left, after its sign, so `>` says nothing more in `{s}`", .{src_text}),
            .left => try p.diags.print("`<` pads on the right and `0` pads a number with zeros on the left, so `{s}` names two sides", .{src_text}),
            else => try p.diags.print("`^` centres and `0` pads a number with zeros on the left, so `{s}` names two sides", .{src_text}),
        };
        const fill = if (align_end > 1) try p.diags.print("`{s}`", .{src_text[0 .. align_end - 1]}) else "spaces";
        const where = if (c == '<') "on the right" else "on both sides";
        const other = if (c == '>') "" else try p.diags.print("; or `${{{s}:{s}{s}}}` to pad it with {s} {s}", .{ x, src_text[0..digits_start], src_text[digits_start + 1 ..], fill, where });
        try p.report(start, "format-spec", message, try p.diags.print("write `${{{s}:{s}}}`: a width with zeros has no side{s}", .{ x, src_text[align_end..], other }));
        return null;
    }
    if (spec.padded() and !spec.zero and spec.align_ == .none) {
        const zeroed = try std.mem.concat(p.arena, u8, &.{ src_text[0..digits_start], "0", src_text[digits_start..] });
        try p.report(start, "format-spec", try p.diags.print("the width `{s}` doesn't say which side of `{s}` it pads", .{ number, x }), try p.diags.print("write `${{{s}:<{s}}}` to pad on the right, or `${{{s}:>{s}}}` to pad on the left; `${{{s}:{s}}}` pads a number with zeros", .{ x, src_text, x, src_text, x, zeroed }));
        return null;
    }
    if (spec.alt) switch (spec.form) {
        .hex, .upper_hex, .octal, .bin => {},
        else => {
            const without = try std.mem.concat(p.arena, u8, &.{ src_text[0..hash_at], src_text[hash_at + 1 ..] });
            const fixed = if (without.len == 0) try p.diags.print("`${{{s}}}`", .{x}) else try p.diags.print("`${{{s}:{s}}}`", .{ x, without });
            // `#p` pads an address with zeros to the size of a pointer (provisional).
            const message = if (spec.form == .pointer)
                "`#p` pads an address with zeros to the size of a pointer, which is not built"
            else
                try p.diags.print("`#` writes `0x`, `0o` or `0b` before the digits of `x`, `X`, `o` or `b`, and changes nothing in `{s}`", .{src_text});
            // With no option left, the `:` goes too.
            const span: [2]u32 = .{ if (without.len == 0) start - 1 else start, start + @as(u32, @intCast(src_text.len)) };
            try p.reportPiece(start + @as(u32, @intCast(hash_at)), "format-spec", message, try p.diags.print("remove the `#`: {s}", .{fixed}), span, without);
            return null;
        },
    };
    return spec;
}

/// Reports Rust's argument by position, `1$` or `.*`, at `from` up to `to` in `src_text`,
/// the options of `${x:…}` at `start`: the fix names a `usize` in its place, `name`.
fn positional(p: *Parser, x: []const u8, src_text: []const u8, from: usize, to: usize, name: []const u8, start: u32) !void {
    const what = if (std.mem.eql(u8, name, "w$")) "a width" else "places";
    try p.report(start + @as(u32, @intCast(from)), "format-spec", try p.diags.print("`{s}` takes {s} from Rust's argument by position, and `${{…}}` has no list of arguments", .{ src_text[from..to], what }), try p.diags.print("name a `usize` before a `$`, as in `${{{s}:{s}{s}{s}}}`", .{ x, src_text[0..from], name, src_text[to..] }));
}

/// The end of the name that starts at `i` in `s`, or `i`.
fn identEnd(s: []const u8, i: usize) usize {
    var end = i;
    while (end < s.len and (std.ascii.isAlphanumeric(s[end]) or s[end] == '_')) end += 1;
    return end;
}

/// Whether `s`, from `identEnd`, is a name and not a type letter, as `x`.
fn isName(s: []const u8) bool {
    return s.len > 1 or (s.len == 1 and std.mem.indexOfScalar(u8, "xXobeEp", s[0]) == null);
}

/// The side a width pads on, of `<`, `^` and `>`.
fn alignOf(c: u8) ?@FieldType(ast.Spec, "align_") {
    return switch (c) {
        '<' => .left,
        '^' => .center,
        '>' => .right,
        else => null,
    };
}

/// A character literal, from its token: one ASCII byte, a `u8`.
pub fn charLiteral(p: *Parser, t: Token) Error!*Expr {
    _ = p.advance();
    const lit = p.text(t);
    switch (try lexer.decodeChar(p.arena, lit)) {
        .byte => |b| return p.newExpr(t.start, t.end, .{ .char = b }),
        .empty => try p.report(t.start, "char-literal", "`''` is empty, and a character literal is one byte, a `u8`", "write the byte, as in `'a'`, or `' '` for a space; an empty `String` is `\"\"`"),
        .several => |b| try p.report(t.start, "char-literal", try p.diags.print("`{s}` holds {d} characters, and a character literal is one byte, a `u8`", .{ lit, std.unicode.utf8CountCodepoints(b) catch b.len }), try p.diags.print("for a `String`, write it in double quotes: `\"{s}\"`", .{lit[1 .. lit.len - 1]})),
        .not_ascii => |b| if (b.len == 1) {
            try p.report(t.start, "char-literal", try p.diags.print("`{s}` is not ASCII: a character literal is one ASCII byte, up to `\\x7F`", .{lit}), try p.diags.print("write the number, `0x{X:0>2}`, which is a `u8` where one is wanted", .{b[0]}));
        } else {
            const cp = std.unicode.utf8Decode(b) catch 0;
            try p.report(t.start, "char-literal", try p.diags.print("`{s}` is not ASCII: a character literal is one ASCII byte, a `u8`, and `{s}` is {d} bytes in UTF-8", .{ lit, b, b.len }), try p.diags.print("for its bytes, write a `String`: `\"{s}\"`; for its code point, write the number, `0x{X}`, as a `u32`", .{ b, cp }));
        },
        .bad_escape => |x| try badCharEscape(p, t.start + x.at, x.len),
    }
    return p.newExpr(t.start, t.end, .bad);
}
