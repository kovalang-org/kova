//! Parse blocks, bindings, assignments and control flow other than loops.

const std = @import("std");
const ast = @import("../ast.zig");
const lexer = @import("../lexer.zig");
const diag = @import("../diag.zig");
const Token = lexer.Token;
const Tag = lexer.Tag;
const Expr = ast.Expr;
const Error = @import("../parser.zig").Error;
const Parser = @import("../parser.zig").Parser;
const max_depth = @import("../parser.zig").max_depth;
const endsStatement = @import("../parser.zig").Parser.endsStatement;
const isLimitWord = @import("concurrency.zig").isLimitWord;
const isRange = @import("loops.zig").isRange;
const exitDoes = @import("primary.zig").exitDoes;
const isPlacePath = @import("primary.zig").isPlacePath;
const startsValue = @import("primary.zig").startsValue;
const TypeNode = @import("types.zig").TypeNode;

/// `{`, statements, `}`. `kw` starts the construct, where a missing `}` is reported.
pub fn parseFnBlock(p: *Parser, kw: Token, what: []const u8, open_what: []const u8, returns_place: bool) Error!ast.Block {
    const outer = p.returns_place;
    defer p.returns_place = outer;
    p.returns_place = returns_place;
    return p.parseBlock(kw, what, open_what);
}

const Separator = struct { start: u32, end: u32, line_break: bool };

/// Inside the braces a newline ends a statement again, even if the block is inside `( )`.
pub fn parseBlock(p: *Parser, kw: Token, what: []const u8, open_what: []const u8) Error!ast.Block {
    const open = try expectBrace(p, open_what);
    if (p.depth == max_depth) return p.tooDeepBlock(open);
    p.depth += 1;
    defer p.depth -= 1;
    const open_pos = p.pos - 1;
    const skipped = p.skipped_statements;
    var separators: std.ArrayList(Separator) = .empty;
    var split_at: ?u32 = null;
    const paren_depth = p.paren_depth;
    defer p.paren_depth = paren_depth;
    p.paren_depth = 0;
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = false;
    const refused = p.refused.items.len;
    defer p.refused.shrinkRetainingCapacity(refused);
    var body: std.ArrayList(ast.Stmt) = .empty;
    var end: u32 = undefined;
    while (true) {
        p.skipNewlines();
        const t = p.peek();
        if (t.tag == .r_brace or t.tag == .eof) {
            if (separators.items.len > 0) try fixSeparators(p, open_pos, t, separators.items, split_at);
            if (t.tag == .r_brace) {
                _ = p.advance();
            } else {
                p.skipped_statements += 1;
                try p.report(kw.start, "syntax", try p.diags.print("this {s} has no closing `}}`", .{what}), "add `}` after its last statement");
            }
            end = t.start;
            break;
        }
        p.paren_depth = 0;
        p.deep_reported = false;
        // Go's `if x := v; cond {`: its locals go before it.
        const go_if = t.tag == .kw_if and goIfAt(p, p.pos);
        // Go's `switch x := v; x {`: its local goes before it, as an `if`'s.
        const go_switch = p.isWord(t, "switch") and goShortAt(p, p.pos + 1);
        const stmt = (if (go_if) goIf(p, &body) else if (go_switch) goSwitch(p, &body) else p.parseStmtBody()) catch |err| switch (err) {
            error.Syntax => {
                p.skipStatement();
                continue;
            },
            else => |e| return e,
        };
        try body.append(p.arena, stmt);
        const semi = p.peek();
        if (semi.tag == .semicolon) {
            const prev_end = p.lastEnd();
            while (p.peek().tag == .semicolon) _ = p.advance();
            const next = p.peek();
            if (!endsStatement(next.tag)) {
                // Read the next statement rather than skipping it.
                if (split_at == null) split_at = semi.start;
                try separators.append(p.arena, .{ .start = prev_end, .end = next.start, .line_break = true });
                continue;
            }
            try separators.append(p.arena, .{ .start = semi.start, .end = p.lastEnd(), .line_break = false });
        }
        try p.endStatement();
    }
    return .{ .stmts = body.items, .start = open.start, .end = end, .incomplete = p.skipped_statements != skipped };
}

fn fixSeparators(p: *Parser, open_pos: usize, close: Token, separators: []const Separator, split_at: ?u32) Error!void {
    const at = split_at orelse {
        for (separators) |semi| try p.reportPiece(semi.start, "syntax", "a statement ends at the end of its line; there is no `;`", "remove the `;`", .{ semi.start, semi.end }, "");
        return;
    };
    const open = p.tokens[open_pos];
    const first = p.tokens[open_pos + 1];
    const line = p.src.lineSpan(open.start);
    const head = p.src.text[line[0]..open.start];
    const indent = head[0 .. head.len - std.mem.trimStart(u8, head, " \t").len];
    const next_line = try p.diags.print("\n{s}    ", .{indent});
    var edits: std.ArrayList(diag.Piece) = .empty;
    if (first.tag != .newline)
        try edits.append(p.arena, .{ .start = open.end, .end = first.start, .text = next_line });
    for (separators) |semi| try edits.append(p.arena, .{ .start = semi.start, .end = semi.end, .text = if (semi.line_break) next_line else "" });
    if (close.tag == .r_brace and p.tokens[p.pos - 1].tag != .newline)
        try edits.append(p.arena, .{ .start = p.lastEnd(), .end = close.start, .text = try p.diags.print("\n{s}", .{indent}) });
    try p.diags.addEdit(p.src, at, "syntax", "a statement ends at the end of its line; `;` does not separate statements", "put each statement on a line of its own", edits.items);
}

/// The block of an `if`, an `else` or a `for`, `body_of`, whose header starts at
/// `head_start`. A body on the line of the header with no braces, as in C's
/// `if (n == 0) return 1` or Python's `if n == 0: return 1`, is reported with the braces
/// in the fix, and its statement read as the block, so the rest is still checked.
pub fn parseBody(p: *Parser, kw: Token, what: []const u8, open_what: []const u8, head_start: u32, body_of: []const u8) Error!ast.Block {
    if (!bracelessAhead(p)) return p.parseBlock(kw, what, open_what);
    const head = p.src.text[head_start..p.tokens[p.pos - 1].end];
    const at = p.tokens[p.pos];
    if (at.tag == .colon) p.pos += 1;
    const first_pos = p.pos;
    const first = p.tokens[first_pos];
    const paren_depth = p.paren_depth;
    defer p.paren_depth = paren_depth;
    p.paren_depth = 0;
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = false;
    const diags_len = p.diags.items.items.len;
    var stmt: ?ast.Stmt = p.parseStmtBody() catch |err| switch (err) {
        error.Syntax => null,
        else => |e| return e,
    };
    // A `;` after it is reported where the statement ends.
    switch (p.tokens[p.pos].tag) {
        .newline, .eof, .r_brace, .semicolon => {},
        else => stmt = null,
    }
    // A rest of the line that doesn't read as one statement gets this error alone, and
    // is skipped.
    if (stmt == null) {
        p.skipped_statements += 1;
        p.diags.items.shrinkRetainingCapacity(diags_len);
        p.paren_depth = 0;
        p.pos = first_pos;
        p.skipRestOfLine();
    }
    const end = p.tokens[p.pos - 1].end;
    const lead = if (std.mem.startsWith(u8, head, "else")) "} " else "";
    const detail = try p.diags.print("    {s}{s} {{\n        {s}\n    }}\n", .{ lead, head, p.src.text[first.start..end] });
    const fix = if (at.tag == .colon) "remove the `:`, and put the body in braces, on a line of its own:" else "put the body in braces, on a line of its own:";
    try p.diags.addDetail(p.src, at.start, "block-braces", try p.diags.print("the body of {s} is a block in braces, with each statement on a line of its own", .{body_of}), fix, detail);
    const stmts = try p.arena.alloc(ast.Stmt, 1);
    stmts[0] = stmt orelse .{ .expr = try p.newExpr(first.start, end, .bad) };
    return .{ .stmts = stmts, .start = first.start, .end = end, .incomplete = stmt == null };
}

/// Whether code follows on the line where the `{` of a body is expected, and the line
/// doesn't end in a `{`, which would open the block after something else that is wrong.
/// A `:` alone at the end of the line, Python's habit with the body below it, is not.
fn bracelessAhead(p: *Parser) bool {
    const t = p.tokens[p.pos];
    switch (t.tag) {
        .l_brace, .r_brace, .newline, .eof => return false,
        else => {},
    }
    var i = p.pos;
    while (p.tokens[i + 1].tag != .newline and p.tokens[i + 1].tag != .eof) i += 1;
    if (p.tokens[i].tag == .l_brace) return false;
    return i != p.pos or t.tag != .colon;
}

/// The `{` that opens a block or the arms of a `match`. One on the next line is
/// reported, and read as if it ended this one.
fn expectBrace(p: *Parser, open_what: []const u8) Error!Token {
    if (p.tokens[p.pos].tag == .newline) {
        var i = p.pos;
        while (p.tokens[i].tag == .newline) i += 1;
        if (p.tokens[i].tag == .l_brace) {
            try p.report(p.tokens[p.pos].start, "syntax", try p.diags.print("expected {s}, found the end of the line", .{open_what}), "put `{` at the end of this line, not on a line of its own");
            p.pos = i;
        }
    }
    return p.expect(.l_brace, open_what);
}

/// Statement-only exhaustive selection, with comma-grouped patterns and scoped
/// statement bodies. Parse it in expression positions too to give an actionable error.
pub fn parseMatch(p: *Parser) Error!*Expr {
    return matchIn(p, null);
}

/// Go's `switch x := v; x {`, a statement of a block, whose local `body` gets before it,
/// as declared on the line before the `match` (`ast.Local.Go.header`).
fn goSwitch(p: *Parser, body: *std.ArrayList(ast.Stmt)) Error!ast.Stmt {
    return .{ .expr = try p.noElse(try matchIn(p, body), .statement) };
}

/// A `match`, or with `inits`, Go's `switch x := v; x {`, whose local `inits` gets.
fn matchIn(p: *Parser, inits: ?*std.ArrayList(ast.Stmt)) Error!*Expr {
    const paren_depth = p.paren_depth;
    defer p.paren_depth = paren_depth;
    p.paren_depth = 0;
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = true;
    const kw = p.advance();
    var go: ?*ast.Local = null;
    if (inits) |list| {
        // Its error, the local's, writes `match` too.
        go = try p.arena.create(ast.Local);
        go.?.* = try parseGoShort(p, .{ .at = kw.start, .after = 0, .first = true, .match = true });
        try list.append(p.arena, .{ .local = go.?.* });
    } else if (kw.tag != .kw_match) {
        const edit = try p.diags.arena.dupe(diag.Piece, &.{.{ .start = kw.start, .end = kw.end, .text = "match" }});
        try p.diags.addEdit(p.src, kw.start, "match-form", try p.diags.print("`{s}` isn't a selection statement in Kova", .{p.text(kw)}), "write `match`", edit);
    }
    const at_mut = p.peek();
    const old_mut = if (at_mut.tag == .keyword and std.mem.eql(u8, p.text(at_mut), "mut")) p.advance() else null;
    const value = try p.parseValue();
    // Recovery only: the checker knows the subject's type for a writable view fix.
    const subject = if (old_mut) |mut| try p.newExpr(mut.start, value.end, .{ .borrow_mut = value }) else value;
    _ = try expectBrace(p, "`{` after the value the `match` is on");
    p.in_header = false;
    var arms: std.ArrayList(ast.Match.Arm) = .empty;
    var skipped = false;
    var inline_body: ?InlineArm = null;
    while (true) {
        p.skipNewlines();
        const t = p.peek();
        if (t.tag == .r_brace or t.tag == .eof) {
            if (inline_body) |body| try body.finish(p, &arms.items[arms.items.len - 1].body);
            if (t.tag == .r_brace) {
                _ = p.advance();
            } else {
                skipped = true;
                p.skipped_statements += 1;
                try p.report(kw.start, "syntax", "this `match` has no closing `}`", "add `}` after its last arm");
            }
            break;
        }
        const before = p.*;
        const first_diag = p.diags.items.items.len;
        var skipped_head = false;
        const head = parseArmHead(p, &skipped_head) catch |err| switch (err) {
            error.Syntax => {
                if (inline_body) |*body| {
                    if (try body.recover(p, before, first_diag)) continue;
                    try body.finish(p, &arms.items[arms.items.len - 1].body);
                    inline_body = null;
                }
                skipped = true;
                p.skipStatement();
                continue;
            },
            else => |e| return e,
        };
        if (inline_body) |body| try body.finish(p, &arms.items[arms.items.len - 1].body);
        inline_body = null;
        skipped = skipped or skipped_head;
        const first = p.peek();
        var body: ast.Block = .{ .stmts = &.{}, .start = head.arrow.end, .end = head.arrow.end };
        if (first.tag == .l_brace) {
            body = try parseArmBlock(p, first);
            try armComma(p);
        } else {
            inline_body = .{ .arrow = head.arrow };
            if (first.tag == .comma) try armComma(p);
            if (!endsStatement(first.tag)) {
                inline_body.?.read(p) catch |err| switch (err) {
                    error.Syntax => {
                        skipped = true;
                        inline_body = null;
                        p.skipStatement();
                        continue;
                    },
                    else => |e| return e,
                };
                try p.endStatement();
            }
        }
        try arms.append(p.arena, .{ .patterns = head.patterns, .guard = head.guard, .body = body });
    }
    return p.newExpr(kw.start, p.tokens[p.pos - 1].end, .{ .match = .{ .subject = subject, .arms = arms.items, .skipped = skipped, .go = go } });
}

const ArmHead = struct {
    patterns: []ast.Pattern,
    guard: ?*Expr,
    arrow: Token,
};

fn parseArmHead(p: *Parser, skipped: *bool) Error!ArmHead {
    const first = p.peek();
    const case = if (p.isWord(first, "case") and (startsValue(p.peekNext().tag) or isRange(p.peekNext().tag))) p.advance() else null;
    var patterns: std.ArrayList(ast.Pattern) = .empty;
    try patterns.append(p.arena, try p.parsePattern(skipped));
    while (p.peek().tag == .comma or p.peek().tag == .pipe) {
        const separator = p.advance();
        if (separator.tag == .pipe) try p.report(separator.start, "arm-pattern", "`|` is not an alternative separator", "separate alternatives with commas before `=>`");
        p.skipNewlines();
        try patterns.append(p.arena, try p.parsePattern(skipped));
    }
    var guard: ?*Expr = null;
    if (p.peek().tag == .kw_if) {
        const kw = p.advance();
        guard = try p.parseExpr();
        try p.report(kw.start, "arm-guard", "an arm has no guard: its pattern alone decides whether it matches", "write the `if` inside the arm's braces");
    }
    const separator = p.peek();
    if (case != null or separator.tag == .colon) {
        var edits: std.ArrayList(diag.Piece) = .empty;
        if (case) |word| try edits.append(p.diags.arena, .{ .start = word.start, .end = patterns.items[0].start, .text = "" });
        if (separator.tag == .colon) try edits.append(p.diags.arena, .{ .start = separator.start, .end = separator.end, .text = " =>" });
        try p.diags.addEdit(p.src, first.start, "match-form", "a match arm starts with its pattern, followed by `=>`", "write `Pattern =>` with no `case` or `:`", edits.items);
    }
    const arrow = if (separator.tag == .colon) p.advance() else try p.expect(.fat_arrow, "`=>` after the arm's patterns");
    return .{ .patterns = patterns.items, .guard = guard, .arrow = arrow };
}

/// A lone `pass` in braces is the same no-op habit as the old inline spelling.
fn parseArmBlock(p: *Parser, open: Token) Error!ast.Block {
    const k = p.tokenAfter(p.pos);
    const word = p.tokens[k];
    if (!p.isWord(word, "pass")) return p.parseBlock(open, "arm", "`{`");
    const after = p.tokenAfter(k);
    if (p.tokens[after].tag != .r_brace) return p.parseBlock(open, "arm", "`{`");
    const edit = try p.diags.arena.dupe(diag.Piece, &.{.{ .start = open.end, .end = p.tokens[after].start, .text = "" }});
    // Keep any comments in the block when removing the word.
    const with_comments = std.mem.indexOf(u8, p.src.text[open.end..p.tokens[after].start], "//") != null;
    if (with_comments) edit[0] = .{ .start = word.start, .end = word.end, .text = "" };
    try p.diags.addEdit(p.src, word.start, "arm-pass", "an empty match arm is a block, not `pass`", "write `=> {}` to do nothing", edit);
    p.pos = after + 1;
    return .{ .stmts = &.{}, .start = open.start, .end = p.tokens[after].start };
}

fn armComma(p: *Parser) Error!void {
    if (p.peek().tag != .comma) return;
    const comma = p.advance();
    const edit = try p.diags.arena.dupe(diag.Piece, &.{.{ .start = comma.start, .end = comma.end, .text = "" }});
    try p.diags.addEdit(p.src, comma.start, "arm-comma", "there is no comma after an arm's body", "remove this comma; commas only separate patterns before `=>`", edit);
}

const InlineArm = struct {
    arrow: Token,
    stmts: std.ArrayList(ast.Stmt) = .empty,
    first: ?Token = null,
    first_end: u32 = 0,
    last_end: u32 = 0,
    pass: bool = false,

    fn read(body: *InlineArm, p: *Parser) Error!void {
        const first = p.peek();
        if (body.first == null and p.isWord(first, "pass") and endsStatement(p.peekNext().tag)) {
            _ = p.advance();
            body.pass = true;
        } else {
            try body.stmts.append(p.arena, try p.parseStmtBody());
        }
        body.last_end = p.tokens[p.pos - 1].end;
        if (body.first == null) {
            body.first = first;
            body.first_end = body.last_end;
        }
        try armComma(p);
    }

    /// A valid next arm always wins. Only after its head fails, try reading the line as
    /// a statement of the old braceless body, so the fix can enclose all of its statements.
    fn recover(body: *InlineArm, p: *Parser, before: Parser, first_diag: usize) Error!bool {
        if (body.pass) return false;
        const failed = p.*;
        const after_head = p.diags.items.items.len;
        p.* = before;
        var trial = body.*;
        const parsed = blk: {
            trial.read(p) catch |err| switch (err) {
                error.Syntax => break :blk false,
                else => |e| return e,
            };
            if (!endsStatement(p.peek().tag) and p.peek().tag != .semicolon) break :blk false;
            // Don't absorb a malformed pattern that is just a value. A legacy `pass`
            // is handled by `read`, and compound expressions are statements here too.
            if (trial.stmts.items.len > body.stmts.items.len and trial.stmts.items[trial.stmts.items.len - 1] == .expr) {
                const e = trial.stmts.items[trial.stmts.items.len - 1].expr.stripParens();
                switch (e.kind) {
                    .call, .method_call, .@"try", .spawn, .@"if", .match => {},
                    .path_call => |call| if (call.value) break :blk false,
                    else => break :blk false,
                }
            }
            break :blk true;
        };
        if (!parsed) {
            p.diags.items.shrinkRetainingCapacity(after_head);
            p.* = failed;
            return false;
        }
        const items = &p.diags.items;
        std.mem.copyForwards(diag.Diagnostic, items.items[first_diag..], items.items[after_head..]);
        items.shrinkRetainingCapacity(items.items.len - (after_head - first_diag));
        body.* = trial;
        try p.endStatement();
        return true;
    }

    fn finish(body: InlineArm, p: *Parser, block: *ast.Block) Error!void {
        const arrow = body.arrow;
        const first = body.first orelse {
            const edit = try p.diags.arena.dupe(diag.Piece, &.{.{ .start = arrow.end, .end = arrow.end, .text = " {}" }});
            try p.diags.addEdit(p.src, arrow.start, "arm-body", "this arm has no body", "write `=> {}` to do nothing", edit);
            return;
        };
        block.* = .{ .stmts = body.stmts.items, .start = first.start, .end = body.last_end };
        const same_line = p.src.lineCol(arrow.end).line == p.src.lineCol(first.start).line;
        if (body.pass) {
            // Replace just the word on an inline arm. For the old multiline spelling,
            // keep intervening comments inside the empty block.
            const edit = try p.diags.arena.dupe(diag.Piece, if (same_line)
                &.{.{ .start = first.start, .end = first.end, .text = "{}" }}
            else
                &.{ .{ .start = arrow.end, .end = arrow.end, .text = " {" }, .{ .start = first.start, .end = first.end, .text = "}" } });
            try p.diags.addEdit(p.src, first.start, "arm-pass", "an empty match arm is a block, not `pass`", "write `=> {}` to do nothing", edit);
        } else if (!same_line or body.stmts.items.len != 1 or !body.stmts.items[0].inlineInArm()) {
            const end = body.last_end;
            const line_end = p.src.lineSpan(end)[1];
            const tail = std.mem.trimStart(u8, p.src.text[end..line_end], " \t");
            const close = if (std.mem.startsWith(u8, tail, "//")) line_end - @as(u32, @intFromBool(p.src.text[line_end - 1] == '\n')) else end;
            const file = p.src.text;
            const arrow_line = p.src.lineSpan(arrow.start)[0];
            const indent = file[arrow_line .. arrow_line + (file[arrow_line..].len - std.mem.trimStart(u8, file[arrow_line..], " ").len)];
            const step = "    ";
            var edits: std.ArrayList(diag.Piece) = .empty;
            if (!same_line and body.stmts.items.len == 1 and body.stmts.items[0].inlineInArm() and
                p.src.lineCol(first.start).line == p.src.lineCol(end).line and
                std.mem.trim(u8, file[arrow.end..first.start], " \r\n\t").len == 0 and
                p.src.lineCol(arrow.end).col + end - first.start <= @import("../format.zig").width)
            {
                try edits.append(p.diags.arena, .{ .start = arrow.end, .end = first.start, .text = " " });
            } else {
                try edits.append(p.diags.arena, .{ .start = arrow.end, .end = if (same_line) first.start else arrow.end, .text = if (same_line) try p.diags.print(" {{\n{s}{s}", .{ indent, step }) else " {" });
                // An inline compound statement moves a level deeper. Its existing
                // continuation lines (including its closing brace) move with it.
                if (same_line) {
                    var line = p.src.lineSpan(first.start)[1];
                    while (line < body.first_end) : (line = p.src.lineSpan(line)[1]) {
                        if (file[line] != '\n') try edits.append(p.diags.arena, .{ .start = line, .end = line, .text = step });
                    }
                }
                try edits.append(p.diags.arena, .{ .start = close, .end = close, .text = try p.diags.print("\n{s}}}", .{indent}) });
            }
            try p.diags.addEdit(p.src, first.start, "arm-body", "only one simple statement on the line of `=>` may omit the arm's braces", "put the body in `{ … }`, with each statement on its own line, or keep a lone simple statement inline", edits.items);
        }
    }
};

/// A pattern: an expression, or a range of two, `a..<b` or `a..=b`. A bare `..` is
/// reported, read as `..<`, and sets `skipped`. A range with a bound left out, as in
/// `5..` or `..=5`, is read for the checker to report, which knows the type matched.
pub fn parsePattern(p: *Parser, skipped: *bool) Error!ast.Pattern {
    const in_pattern = p.in_pattern;
    defer p.in_pattern = in_pattern;
    p.in_pattern = true;
    const first = p.peek();
    if (isRange(first.tag)) {
        _ = p.advance();
        const end = try p.parseDefault();
        return .{ .start = first.start, .end = end.end, .kind = .{ .range = .{ .start = null, .end = end, .inclusive = first.tag == .dot_dot_equal, .bare = first.tag == .dot_dot } } };
    }
    const start = try p.parseDefault();
    const op = p.peek();
    if (!isRange(op.tag)) return .{ .start = start.start, .end = start.end, .kind = .{ .value = start } };
    _ = p.advance();
    const after = p.peek().tag;
    if (after == .fat_arrow or after == .comma or after == .pipe or after == .kw_if) {
        if (op.tag == .dot_dot and p.text(op).len == 3) try p.report(op.start, "bare-range", "`...` is not a range: an open end is written `..`", try p.diags.print("write `{s}..`", .{p.source(start)}));
        return .{ .start = start.start, .end = op.end, .kind = .{ .range = .{ .start = start, .end = null, .inclusive = op.tag == .dot_dot_equal, .bare = op.tag == .dot_dot } } };
    }
    const end = try p.parseDefault();
    if (op.tag == .dot_dot) {
        try p.bareRange(op, start, end);
        skipped.* = true;
    }
    return .{ .start = start.start, .end = end.end, .kind = .{ .range = .{ .start = start, .end = end, .inclusive = op.tag == .dot_dot_equal, .bare = op.tag == .dot_dot } } };
}

/// `if cond { … }`, any number of `else if cond { … }`, and an optional `else { … }`.
/// An `if` reads the same everywhere: inside `( )` too, a newline ends its condition, and
/// `else` must follow the `}` on its line.
pub fn parseIf(p: *Parser) Error!*Expr {
    const paren_depth = p.paren_depth;
    defer p.paren_depth = paren_depth;
    p.paren_depth = 0;
    // The blocks reset this for their contents.
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = true;
    const kw = p.advance();
    if (p.peek().tag == .kw_let) return parseIfLet(p, kw);
    return ifBranches(p, kw, null);
}

/// Go's `if x := v; cond {`, a statement of a block, whose locals, in its header and in
/// each `else if`'s, `body` gets before it, as declared on the lines before the `if`
/// (`ast.Local.Go.header`). Go's `if err := f(); err != nil { return err }` is read whole
/// as `_, err := f()` with its test, the one statement it gives.
fn goIf(p: *Parser, body: *std.ArrayList(ast.Stmt)) Error!ast.Stmt {
    const paren_depth = p.paren_depth;
    defer p.paren_depth = paren_depth;
    p.paren_depth = 0;
    const in_header = p.in_header;
    defer p.in_header = in_header;
    p.in_header = true;
    const kw = p.advance();
    var first: ?*ast.Local = null;
    if (goShortAhead(p)) {
        const l = try p.arena.create(ast.Local);
        l.* = try parseGoShort(p, .{ .at = kw.start, .after = 0, .first = true });
        if (l.go.?.check != null) return .{ .local = l.* };
        try body.append(p.arena, .{ .local = l.* });
        first = l;
    }
    const e = try ifBranches(p, kw, .{ .inits = body, .first = first });
    return .{ .expr = try p.noElse(e, .statement) };
}

/// Whether the `if` at token `from` has Go's `x := v;` in its header or in an `else if`'s.
fn goIfAt(p: *Parser, from: usize) bool {
    if (goShortAt(p, from + 1)) return true;
    var depth: u32 = 0;
    var i = from + 1;
    while (true) : (i += 1) switch (p.tokens[i].tag) {
        .l_brace => depth += 1,
        .r_brace => {
            if (depth == 0) return false;
            depth -= 1;
            if (depth > 0) continue;
            if (p.tokens[i + 1].tag != .kw_else) return false;
            if (p.tokens[i + 2].tag == .kw_if and goShortAt(p, i + 3)) return true;
        },
        .eof => return false,
        else => {},
    };
}

/// The locals Go's `if x := v; cond {` declares in its headers (`goIf`).
const GoInits = struct { inits: *std.ArrayList(ast.Stmt), first: ?*const ast.Local };

/// The branches of an `if`, after its `if`, `kw`.
fn ifBranches(p: *Parser, kw: Token, go: ?GoInits) Error!*Expr {
    var branches: std.ArrayList(ast.If.Branch) = .empty;
    var else_block: ?ast.Block = null;
    // Where the header of the branch being read starts: the `if`, or the `else` of an `else if`.
    var head_start = kw.start;
    while (true) {
        var init: ?*const ast.Local = null;
        if (go) |g| {
            if (branches.items.len == 0) {
                init = g.first;
            } else if (goShortAhead(p)) {
                const l = try p.arena.create(ast.Local);
                l.* = try parseGoShort(p, .{ .at = head_start, .after = 0, .first = false });
                try g.inits.append(p.arena, .{ .local = l.* });
                init = l;
            }
        }
        const cond = try p.parseValue();
        const block = try p.parseBody(kw, "`if`", "`{` after the condition", head_start, "an `if`");
        try branches.append(p.arena, .{ .cond = cond, .block = block, .go = init });
        if (!try takeElse(p)) break;
        head_start = p.tokens[p.pos - 1].start;
        if (p.peek().tag == .kw_if) {
            _ = p.advance();
            continue;
        }
        else_block = try p.parseBody(kw, "`if`", "`{` or `if` after `else`", head_start, "an `else`");
        break;
    }
    const end = p.tokens[p.pos - 1].end;
    return p.newExpr(kw.start, end, .{ .@"if" = .{ .branches = branches.items, .else_block = else_block } });
}

/// Diagnose `if let pattern = value { … } else { … }`, after the `if`.
/// Except for optional bindings, recover as a `match` with `else` as the `_` arm.
fn parseIfLet(p: *Parser, kw: Token) Error!*Expr {
    const first_diag = p.diags.items.items.len;
    _ = p.advance();
    // `if let mut y = x`: the fix binds with `let` alone.
    const mut = p.takeMuts();
    var skipped = false;
    const pattern = try p.parsePattern(&skipped);
    _ = try p.expect(.equal, "`=` and the value to match after the pattern");
    const subject = try p.parseValue();
    const block = try p.parseBlock(kw, "`if`", "`{` after the value");
    var rest: ast.Block = .{ .stmts = &.{}, .start = block.end, .end = block.end };
    const has_else = try takeElse(p);
    if (has_else) {
        if (p.peek().tag == .kw_if) {
            // The rest of an `else if` chain is the body of the `_` arm, a level deeper.
            const inner = if (p.depth == max_depth) try p.tooDeepOperand() else inner: {
                p.depth += 1;
                defer p.depth -= 1;
                break :inner try p.parseIf();
            };
            const stmts = try p.arena.alloc(ast.Stmt, 1);
            stmts[0] = .{ .expr = inner };
            rest = .{ .stmts = stmts, .start = inner.start, .end = inner.end };
        } else {
            rest = try p.parseBlock(kw, "`if`", "`{` or `if` after `else`");
        }
    }
    const end = p.tokens[p.pos - 1].end;
    // Rust's `if let Some(y) = x` and Swift's `if let y = x` unwrap an optional: the
    // fix binds it and tests it. The body is not checked, since `y` has no value.
    if (unwrapped(pattern)) |y| {
        const detail = try p.diags.print("    let {s} = {s}\n    if {s} != null {{\n        …\n    }}{s}\n", .{ y, p.source(subject), y, if (has_else) " else {\n        …\n    }" else "" });
        try p.diags.addDetail(p.src, kw.start, "if-let", "there is no `if let`: a test for null narrows an optional", try p.diags.print("bind it, and test it in an `if`; inside, `{s}` is never null:", .{y}), detail);
        return p.newExpr(kw.start, end, .bad);
    }
    const file = p.src.text;
    const pat = letMatchPatternText(p, pattern);
    const value = p.source(subject);
    const null_test = pattern.kind == .value and pattern.kind.value.stripParens().kind == .null;
    const message = if (null_test)
        "there is no `if let`: an `if` tests for null directly"
    else
        "there is no `if let`: a `match` tests a value against a pattern";
    const match_words = "write a `match` with that arm, and `_` for every other value";
    const words = if (null_test)
        "test for null with `if value == null { … }`"
    else if (pat == null)
        "write a `match`: " ++ variant_arm_advice ++ "; use `_` for the other variants"
    else
        match_words;
    const indent: ?u32 = blk: {
        if (skipped or p.diags.items.items.len != first_diag or block.end >= file.len) break :blk null;
        const line_start = p.src.lineSpan(kw.start)[0];
        const lead = file[line_start..kw.start];
        if (std.mem.trim(u8, lead, " ").len != 0) break :blk null;
        // A comment in one of the replaced gaps can't follow its old token.
        for ([_][]const u8{ file[kw.end..pattern.start], file[pattern.end..subject.start], file[subject.end..block.start], file[block.end + 1 .. if (has_else) rest.start else end] }) |gap| {
            if (std.mem.indexOf(u8, gap, "//") != null) break :blk null;
        }
        break :blk @intCast(lead.len);
    };
    const fixed = blk: {
        const pattern_text = pat orelse break :blk null;
        const lead = indent orelse break :blk null;
        const body = file[block.start .. block.end + 1];
        const otherwise = if (!has_else)
            "{}"
        else if (file[rest.start] == '{')
            file[rest.start..end]
        else
            try p.diags.print("{{ {s} }}", .{file[rest.start..end]});
        const replacement = if (null_test) blk2: {
            const operand = if (subject.kind == .binary and subject.kind.binary.op == .default)
                try p.diags.print("({s})", .{value})
            else
                value;
            const tail = if (has_else) try p.diags.print(" else {s}", .{otherwise}) else "";
            break :blk2 try p.diags.print("if {s} == null {s}{s}", .{ operand, body, tail });
        } else try p.diags.print("match {s} {{\n{s} => {s}\n_ => {s}\n}}", .{ value, pattern_text, body, otherwise });
        break :blk try @import("../format.zig").replacementStmt(p.diags.arena, replacement, lead, p.std_source);
    };
    if (fixed) |text| {
        const edit = try p.diags.arena.dupe(diag.Piece, &.{.{ .start = kw.start, .end = end, .text = text }});
        try p.diags.addEdit(p.src, kw.start, "if-let", message, words, edit);
    } else if (pat != null and !null_test) {
        const detail = try p.diags.print("    match {s} {{\n        {s} => {{\n            …\n        }}\n        _ => {s}\n    }}\n", .{ value, pat.?, if (has_else) "{ … }" else "{}" });
        try p.diags.addDetail(p.src, kw.start, "if-let", message, match_words ++ ":", detail);
    } else {
        try p.report(kw.start, "if-let", message, words);
    }
    const patterns = try p.arena.alloc(ast.Pattern, 1);
    patterns[0] = pattern;
    const wildcard = try p.arena.alloc(ast.Pattern, 1);
    wildcard[0] = .{ .start = kw.start, .end = kw.start, .kind = .{ .value = try p.newExpr(kw.start, kw.start, .{ .name = "_" }) } };
    const arms = try p.arena.alloc(ast.Match.Arm, 2);
    arms[0] = .{ .patterns = patterns, .body = block };
    arms[1] = .{ .patterns = wildcard, .body = rest };
    const if_let = blk: {
        if (pat != null or pattern.kind != .value) break :blk null;
        const value_kind = pattern.kind.value.stripParens().kind;
        if (value_kind != .struct_lit) break :blk null;
        const reported = try p.arena.create(ast.Match.IfLet);
        // A braced `else` can be copied. An `else if` is a synthetic block.
        reported.* = .{ .at = kw.start, .indent = if (mut == null and (!has_else or file[rest.start] == '{')) indent else null };
        try p.found.if_lets.append(p.arena, reported);
        break :blk reported;
    };
    // The wildcard is synthetic, with no source lines to move or rewrite.
    return p.newExpr(kw.start, end, .{ .match = .{ .subject = subject, .arms = arms, .skipped = true, .if_let = if_let } });
}

pub const variant_arm_advice = "use only the qualified variant name in the arm pattern, then read its fields through the matched value";

/// A let-habit repair cannot copy a variant pattern with parentheses or braces into a
/// `match`: the pattern must change, and so must any reads of names that it binds.
pub fn letMatchPatternText(p: *const Parser, pattern: ast.Pattern) ?[]const u8 {
    if (pattern.kind == .value) switch (pattern.kind.value.stripParens().kind) {
        .method_call => return null,
        .struct_lit => |lit| if (lit.variant != null) return null,
        else => {},
    };
    return p.src.text[pattern.start..pattern.end];
}

/// The name an `if let` pattern binds when it unwraps an optional: `y` in `Some(y)` and
/// in `y` alone. Null for any other pattern.
fn unwrapped(pattern: ast.Pattern) ?[]const u8 {
    return if (unwrappedName(pattern)) |n| n.text else null;
}

/// `unwrapped`'s name, where it is written.
pub fn unwrappedName(pattern: ast.Pattern) ?ast.Name {
    if (pattern.kind != .value) return null;
    const e = pattern.kind.value;
    switch (e.kind) {
        .name => |n| if (!std.mem.eql(u8, n, "_") and !std.ascii.isUpper(n[0])) return .{ .text = n, .start = e.start },
        .call => |c| if (std.mem.eql(u8, c.callee.text, "Some") and c.args.len == 1 and c.args[0].kind == .name) return .{ .text = c.args[0].kind.name, .start = c.args[0].start },
        else => {},
    }
    return null;
}

/// Takes the `else` after the `}` of a block of an `if`, if there is one. One on the next
/// line is reported, and taken as if it were on the line of the `}`, so the rest of the
/// `if` is still read.
fn takeElse(p: *Parser) !bool {
    var i = p.pos;
    while (p.tokens[i].tag == .newline) i += 1;
    const t = p.tokens[i];
    if (t.tag != .kw_else) return false;
    if (i != p.pos) {
        try p.report(t.start, "syntax", "`else` must be on the line of the `}` before it: a newline ends the `if`", "put `else` on the line of the `}`, as in `} else {`");
    }
    p.pos = i + 1;
    return true;
}

/// `select x {` and `switch (x) {`, not ordinary calls named `select` or `switch`.
fn matchHabit(p: *Parser, word: Token) bool {
    if (!p.isWord(word, "select") and !p.isWord(word, "switch")) return false;
    const next = p.peekNext();
    if (next.tag == .l_paren) {
        const close = p.closingParen(p.pos + 1) orelse return false;
        return p.tokens[close + 1].tag == .l_brace;
    }
    return next.start > word.end and startsValue(next.tag) and p.lineHasBrace();
}

pub fn isChoice(e: *const Expr) bool {
    return ast.Choice.of(e) != null;
}

/// Null for a non-assignment token; an inner null is plain `=`.
pub fn assignOp(t: Token) ?struct { op: ?ast.BinOp } {
    if (t.tag == .equal) return .{ .op = null };
    return .{ .op = ast.BinOp.fromAssignmentToken(t.tag) orelse return null };
}

pub fn parseStmt(p: *Parser) Error!ast.Stmt {
    p.paren_depth = 0;
    const stmt = try p.parseStmtBody();
    try p.endStatement();
    return stmt;
}

/// Whether the statement after the `defer` at the next token lets go of a lock, as in
/// `defer l.unlock()`: a word that does so before the end of the line or another `defer`,
/// which holds a statement of its own. So a line of nested `defer`s is read once.
fn defersUnlock(p: *Parser) bool {
    var i = p.pos + 1;
    while (true) : (i += 1) {
        const t = p.tokens[i];
        if (t.tag == .newline or t.tag == .eof) return false;
        if (t.tag != .ident) continue;
        const word = p.text(t);
        if (std.mem.eql(u8, word, "defer") or std.mem.eql(u8, word, "errdefer")) return false;
        for ([_][]const u8{ "unlock", "Unlock", "release", "Release" }) |w| if (std.mem.eql(u8, word, w)) return true;
    }
}

/// A statement, without what ends it: the end of its line in a block, or `,` in an arm
/// of a `match`.
pub fn parseStmtBody(p: *Parser) Error!ast.Stmt {
    var t = p.peek();
    while (t.tag == .keyword and std.mem.eql(u8, p.text(t), "pub")) : (t = p.peek()) {
        try p.report(t.start, "misplaced-pub", "`pub` shows what a module declares at the top level of a file to other modules, and a local is seen only in its own block", "remove `pub`");
        _ = p.advance();
    }
    if (p.isWord(t, "type") and p.peekNext().tag == .ident) return p.fail(t.start, "a type alias is declared at the top level of a file, not inside a function or a test", "move it out, to the top level of the file");
    if (p.refusedNext()) return exprStmt(p);
    return switch (t.tag) {
        .kw_let, .kw_var => .{ .local = try p.parseLocal() },
        .kw_for => .{ .@"for" = try p.parseFor() },
        .kw_struct, .kw_enum => p.fail(t.start, try p.diags.print("{s} is declared at the top level of a file, not inside a function or a test", .{if (t.tag == .kw_struct) "a struct" else "an enum"}), "move it out, to the top level of the file"),
        .kw_fn => if (p.peekNext().tag == .ident) p.localFn() else exprStmt(p),
        .kw_break, .kw_continue => blk: {
            _ = p.advance();
            if (t.tag == .kw_break) {
                if (p.loop_has_break) |b| b.* = true;
            }
            const next = p.peek();
            // A `;` after it is reported where the statement ends.
            if (!endsStatement(next.tag) and next.tag != .semicolon) {
                return p.fail(next.start, if (t.tag == .kw_break)
                    "`break` takes no value and no label: it leaves the nearest loop"
                else
                    "`continue` takes no label: it starts the next pass of the nearest loop", try p.diags.print("write `{s}` alone on its line", .{p.text(t)}));
            }
            break :blk if (t.tag == .kw_break) .{ .@"break" = t.start } else .{ .@"continue" = t.start };
        },
        .kw_return => blk: {
            _ = p.advance();
            // `return panic("…")`, `return break` and `return continue` are read as the
            // statement alone, which leaves as the line did.
            const next = p.peek();
            switch (next.tag) {
                .kw_panic, .kw_break, .kw_continue => {
                    try p.report(t.start, "exit-value", try p.diags.print("`{s}` is a statement, not a value: {s}, so there is nothing to return", .{ p.text(next), exitDoes(next.tag) }), try p.diags.print("remove `return`, and write the `{s}` alone", .{p.text(next)}));
                    break :blk try p.parseStmtBody();
                },
                else => {},
            }
            // A `;` after it is reported where the statement ends.
            if (endsStatement(next.tag) or next.tag == .semicolon) break :blk .{ .ret = .{ .start = t.start, .value = null } };
            const outer = p.return_value;
            defer p.return_value = outer;
            const with_mut = p.isKeyword(next, "mut");
            if (with_mut) _ = p.advance();
            p.return_value = p.peek().start;
            const value = try p.parseValue();
            // Go's `return 0, err`: the values after the first, which the checker reports.
            // Inside brackets (`f(o ?? return 0, 1)`), a `,` is the list's; one that ends
            // the line, after an arm of a `match`, is the arm's.
            var more: std.ArrayList(*Expr) = .empty;
            while (!with_mut and p.paren_depth == 0 and p.peek().tag == .comma and !endsStatement(p.peekNext().tag)) {
                _ = p.advance();
                try more.append(p.arena, try p.parseValue());
            }
            if (with_mut) {
                const message = "a writable view is marked `mut` in the result type, not in the `return`";
                const remove = try p.diags.print("write `return {s}`", .{p.source(value)});
                if (p.returns_place) {
                    try p.reportPiece(next.start, "return-mut", message, remove, .{ next.start, value.start }, "");
                } else {
                    try p.report(next.start, "return-mut", message, try p.diags.print("declare the result as `mut T in p`, where `p` is the `mut` parameter the returned place belongs to; if you meant to keep the current result type, {s}", .{remove}));
                }
            }
            break :blk .{ .ret = .{ .start = t.start, .value = value, .go_more = more.items } };
        },
        .kw_panic => .{ .panic = try p.parsePanic() },
        // `try hold X {`, read as the `hold try X {` it should be.
        .kw_try => if (p.isKeyword(p.peekNext(), "hold")) .{ .hold = try p.tryHold() } else exprStmt(p),
        .keyword => if (std.mem.eql(u8, p.text(t), "unsafe"))
            .{ .unsafe = try parseUnsafe(p) }
        else if (std.mem.eql(u8, p.text(t), "taskgroup"))
            .{ .taskgroup = try p.parseTaskGroup(.taskgroup) }
        else if (std.mem.eql(u8, p.text(t), "lock"))
            .{ .lock = try p.parseLock() }
        else if (std.mem.eql(u8, p.text(t), "hold"))
            .{ .hold = try p.parseHold() }
        else if (std.mem.eql(u8, p.text(t), "yield"))
            try parseYield(p)
        else if (std.mem.eql(u8, p.text(t), "debug_print")) blk: {
            const d = try parseDebugPrint(p);
            try p.found.debug_prints.append(p.arena, d.start);
            break :blk .{ .debug_print = d };
        } else if (std.mem.eql(u8, p.text(t), "const")) blk: {
            // Read as the `let` it should be, so the rest is still checked.
            const after = p.peekNext();
            const fix = if (after.tag == .keyword and std.mem.eql(u8, p.text(after), "mut"))
                "write `let` in place of `const mut`, or move the line to the top level of the file and remove `mut`"
            else
                "write `let` in place of `const`, or move the line to the top level of the file";
            try p.report(t.start, "local-const", "a constant is declared at the top level of a file: inside a function or a test, a fixed value is a `let`", fix);
            break :blk .{ .local = try p.parseLocal() };
        } else exprStmt(p),
        // Rust's `while let`, reported with the loop the fix gives; C's `while cond {`,
        // read as the `for` it should be. Go's `x := v`, read as the `let` it means.
        .ident => if (goShortAhead(p))
            .{ .local = try parseGoShort(p, null) }
        else if (p.fnWordAt(t) and p.peekNext().tag == .ident)
            // Go's `func name(…)` in a body, read as the `fn` it means (`localFn`).
            p.localFn()
        else if (std.mem.eql(u8, p.text(t), "while") and p.peekNext().tag == .kw_let)
            try p.parseWhileLet()
        else if (std.mem.eql(u8, p.text(t), "while") and p.zigCaptureAhead())
            .{ .@"for" = try p.parseZigWhile() }
        else if (std.mem.eql(u8, p.text(t), "go") and p.peekNext().tag == .ident and p.peekNext().start > t.end) blk: {
            // Go's `go f(x)`: reported, and the call read as a statement of its own, so
            // it is still checked.
            _ = p.advance();
            const call = try p.parseExpr();
            try p.report(t.start, "spawn-form", "there is no `go`: a task is started by `spawn` inside a `taskgroup` block, whose `}` waits for it", try p.diags.print("write `spawn {s}` inside `taskgroup (io) {{ … }}`; a call that gives a value writes it to a place declared above the block, as `p = spawn {s}`", .{ p.source(call), p.source(call) }));
            break :blk .{ .expr = call };
        } else if (std.mem.eql(u8, p.text(t), "group") and p.peekNext().tag == .ident and p.peekAt(2).tag == .l_paren)
            // Recover from `group name(cap) T!E {` as a `taskgroup`.
            .{ .taskgroup = try p.parseOldGroup() }
        else if ((std.mem.eql(u8, p.text(t), "waitgroup") or std.mem.eql(u8, p.text(t), "concurrently")) and p.startsGroupHeader())
            // Suggest `taskgroup` for `waitgroup using io {`, `waitgroup(io) {`
            // or `concurrently on io {`.
            .{ .taskgroup = try p.parseTaskGroup(.word) }
        else if ((std.mem.eql(u8, p.text(t), "with") and startsValue(p.peekNext().tag) and p.peekNext().start > t.end and (p.lineHasBrace() or p.lineHasKeyword("as"))) or
            (std.mem.eql(u8, p.text(t), "using") and (p.peekNext().tag == .l_paren or p.peekNext().tag == .kw_var) and p.peekNext().start > t.end))
            // Python's `with X as x:`, C#'s `using (var x = X) {`.
            .{ .expr = try p.withBlock() }
        else if (std.mem.eql(u8, p.text(t), "select") and p.peekNext().tag == .l_brace) blk: {
            // Go's `select { case v := <-a: … }`: reported, and its block skipped, whose
            // cases are no statements.
            try p.report(t.start, "select", "there is no `select`: a task waits on one channel at a time", "send from every source into one channel of an enum, a variant for each source, and `match` what `receive(io)` gives; a timer is a task that sleeps on `io` and sends a tick");
            _ = p.advance();
            var depth: u32 = 0;
            while (true) {
                const b = p.advance();
                switch (b.tag) {
                    .l_brace => depth += 1,
                    .r_brace => {
                        depth -= 1;
                        if (depth == 0) break;
                    },
                    .eof => break,
                    else => {},
                }
            }
            break :blk .{ .expr = try p.newExpr(t.start, p.tokens[p.pos - 1].end, .bad) };
        } else if (matchHabit(p, t)) .{ .expr = try p.parseMatch() } else if (std.mem.eql(u8, p.text(t), "while") and startsValue(p.peekNext().tag)) blk: {
            const errors = p.diags.items.items.len;
            try p.report(t.start, "while-loop", "there is no `while`: a loop that runs while a condition holds is a `for` with the condition alone", null);
            var f = try p.parseFor();
            const fix = switch (f.header) {
                .cond => |x| if (x.kind == .bool and x.kind.bool) "write `for {`, a loop that only a `break` or a `return` leaves" else try p.diags.print("write `for {s} {{`", .{p.source(x)}),
                else => "write `for` in its place",
            };
            p.diags.items.items[errors].fix = fix;
            if (f.header == .cond) {
                const x = f.header.cond;
                const code = if (x.kind == .bool and x.kind.bool) "for" else try p.diags.print("for {s}", .{p.source(x)});
                p.diags.items.items[errors].edit = try p.arena.dupe(diag.Piece, &.{.{ .start = t.start, .end = x.end, .text = code }});
            }
            // `while true` is the endless loop, whose `for true` has no error of its own.
            if (f.header == .cond and f.header.cond.kind == .bool and f.header.cond.kind.bool) f.header = .endless;
            break :blk .{ .@"for" = f };
        } else if ((std.mem.eql(u8, p.text(t), "defer") or std.mem.eql(u8, p.text(t), "errdefer")) and (startsValue(p.peekNext().tag) or p.peekNext().tag == .l_brace) and p.peekNext().start > t.end) blk: {
            // Go's and Zig's `defer f.close()`: reported, and the rest read as the
            // statement it holds, so it is still checked.
            // A lock let go at the exit, `defer l.unlock()`: held by a block instead.
            if (defersUnlock(p)) {
                try p.report(t.start, "defer", try p.diags.print("there is no `{s}`: a lock is let go at the `}}` of the block that holds it, on every way out", .{p.text(t)}), try p.diags.print("remove the `{s}` line, and hold the lock by a block around the lines that need it: `hold try fs::Lock.open(path, io) {{ … }}` for a file's, `lock m {{ … }}` for a mutex's data", .{p.text(t)}));
            } else try p.report(t.start, "defer", try p.diags.print("there is no `{s}`: a file, as any resource, closes when its owner goes out of scope, and I/O as the function leaves is written out where it leaves, so its error can be handled", .{p.text(t)}), try p.diags.print("remove the `{s}` and what it runs, and let the value close as its scope ends; write work that needs I/O at the exit, such as a rollback, out before each `return` that needs it", .{p.text(t)}));
            _ = p.advance();
            if (p.peek().tag == .l_brace) {
                _ = try p.parseBlock(t, "`defer` block", "`{` after `defer`");
                break :blk .{ .expr = try p.newExpr(t.start, p.tokens[p.pos - 1].end, .bad) };
            }
            break :blk try p.innerStmt();
        } else if (isLimitWord(p.text(t)) and startsValue(p.peekNext().tag) and p.peekNext().start > t.end and p.lineHasBrace()) blk: {
            // A limit as a block, as Python's `asyncio.timeout` or Kotlin's `withTimeout`:
            // `timeout d {`, `within d using io {`, `until stop {`.
            // Reported, and the block skipped.
            break :blk .{ .expr = try p.limitBlock() };
        } else exprStmt(p),
        // Zig's `@panic("…")`, read as the `panic` it should be.
        .invalid => if (p.zigPanic(t)) blk: {
            try p.noAtPanic(t);
            break :blk .{ .panic = try p.parsePanic() };
        } else exprStmt(p),
        else => exprStmt(p),
    };
}

/// `yield v`, from `yield`. C#'s `yield return x` is reported and read as `yield x`;
/// Python's `yield from w`, read as nothing more, gets the loop that yields each item.
fn parseYield(p: *Parser) Error!ast.Stmt {
    const kw = p.advance();
    const next = p.peek();
    if (next.tag == .kw_return) {
        _ = p.advance();
        const edit = try p.arena.dupe(diag.Piece, &.{.{ .start = kw.start, .end = p.peek().start, .text = "yield " }});
        try p.diags.addEdit(p.src, kw.start, "yield-return", "`yield` gives the loop its next item, and `return` ends the iterator: `yield return` is C#'s, and the item follows `yield` alone", "write `yield` and the value", edit);
    } else if (p.isWord(next, "from") and startsValue(p.peekNext().tag) and p.peekNext().start > next.end) {
        _ = p.advance();
        const w = try p.parseExpr();
        try p.report(kw.start, "yield-from", "there is no `yield from`: an iterator gives the items of another with a loop that yields each, so the line shows the loop", try p.diags.print("write the loop: `for x in {s} {{`, then `yield x` and `}}`, each on a line of its own", .{p.source(w)}));
        // Read as that loop, so the rest is checked as the fix leaves it.
        const x = try p.arena.create(Expr);
        x.* = .{ .start = kw.start, .end = kw.end, .kind = .{ .name = "x" } };
        const body = try p.arena.dupe(ast.Stmt, &.{.{ .yield = .{ .start = kw.start, .value = x } }});
        return .{ .@"for" = .{ .start = kw.start, .header = .{ .each = .{ .item = .{ .text = "x", .start = kw.start }, .items = w } }, .body = .{ .stmts = body, .start = w.end, .end = w.end }, .has_break = false } };
    } else if (endsStatement(next.tag) or next.tag == .semicolon) {
        return p.fail(next.start, "`yield` gives the loop its next item, so it takes a value", "write `yield` and the item, as in `yield x`; to end the iterator, write `return`");
    }
    return .{ .yield = .{ .start = kw.start, .value = try p.parseValue() } };
}

/// Diagnose `unsafe { … }` but parse its contents so they can be checked. The fix
/// removes the wrapper and unindents the statements when the braces occupy their own
/// lines (design/memory.md, Raw pointers).
fn parseUnsafe(p: *Parser) Error!ast.Unsafe {
    const kw = p.advance();
    const body = try p.parseBlock(kw, "`unsafe` block", "`{` after `unsafe`");
    const message = "there is no `unsafe` block: a `c::` or `ptr::` call is the mark of its own line, and a block round it says nothing more";
    const fix = "remove `unsafe {` and its `}`";
    if (try unwrapBlock(p, kw.start, body)) |edit|
        try p.diags.addEdit(p.src, kw.start, "unsafe", message, fix, edit)
    else
        try p.report(kw.start, "unsafe", message, fix);
    return .{ .start = kw.start, .body = body };
}

/// The edit that removes the block `body`, opened by the word at `at`, keeping its
/// statements a level out: null where the word doesn't start its line, or a brace
/// doesn't end its own.
fn unwrapBlock(p: *Parser, at: u32, body: ast.Block) !?[]const diag.Piece {
    const all = p.src.text;
    const line_start = if (std.mem.lastIndexOfScalar(u8, all[0..at], '\n')) |k| k + 1 else 0;
    if (std.mem.trim(u8, all[line_start..at], " ").len != 0) return null;
    const open_end = (std.mem.indexOfScalarPos(u8, all, body.start, '\n') orelse return null) + 1;
    if (std.mem.trim(u8, all[body.start + 1 .. open_end], " \r\n").len != 0) return null;
    const close_start = std.mem.lastIndexOfScalar(u8, all[0..body.end], '\n').? + 1;
    if (close_start < open_end or std.mem.trim(u8, all[close_start..body.end], " ").len != 0) return null;
    const close_end = if (std.mem.indexOfScalarPos(u8, all, body.end, '\n')) |k| k + 1 else all.len;
    if (std.mem.trim(u8, all[body.end + 1 .. close_end], " \r\n").len != 0) return null;
    var pieces: std.ArrayList(diag.Piece) = .empty;
    try pieces.append(p.arena, .{ .start = @intCast(line_start), .end = @intCast(open_end), .text = "" });
    var k = open_end;
    while (k < close_start) {
        if (std.mem.startsWith(u8, all[k..], "    ")) try pieces.append(p.arena, .{ .start = @intCast(k), .end = @intCast(k + 4), .text = "" });
        k = (std.mem.indexOfScalarPos(u8, all, k, '\n') orelse close_start) + 1;
    }
    try pieces.append(p.arena, .{ .start = @intCast(close_start), .end = @intCast(close_end), .text = "" });
    return pieces.items;
}

/// `debug_print(value)`, from the `debug_print`: one value in parentheses, which may be
/// any expression.
fn parseDebugPrint(p: *Parser) Error!ast.DebugPrint {
    const kw = p.advance();
    const example = "as in `debug_print(count)`";
    const next = p.peek();
    if (next.tag != .l_paren) {
        const rest = std.mem.trimEnd(u8, p.src.text[next.start .. std.mem.indexOfScalarPos(u8, p.src.text, next.start, '\n') orelse p.src.text.len], " \t\r");
        const fix = if (endsStatement(next.tag) or rest.len == 0) "write the value in parentheses, " ++ example else try p.diags.print("write `debug_print({s})`", .{rest});
        try p.report(kw.start, "debug-print", "`debug_print` takes the value to write, in parentheses", fix);
        return error.Syntax;
    }
    const args = try p.parseArgs(kw.start);
    const end = p.tokens[p.pos - 1].end;
    if (args.len == 1) return .{ .start = kw.start, .value = args[0], .end = end };
    if (args.len == 0) {
        try p.report(kw.start, "debug-print", "this `debug_print` has no value to write", "write the value in the parentheses, " ++ example);
    } else {
        var lines: std.ArrayList(u8) = .empty;
        for (args, 0..) |a, k| try lines.print(p.arena, "{s}`debug_print({s})`", .{ if (k == 0) "" else if (k + 1 == args.len) " and " else ", ", p.source(a) });
        try p.report(args[1].start, "debug-print", try p.diags.print("a `debug_print` writes one value, and this one has {d}", .{args.len}), try p.diags.print("write a `debug_print` for each, each on a line of its own: {s}", .{lines.items}));
    }
    return error.Syntax;
}

/// `debug_print(…)` at `t`, where a value is expected. The statement is read, then
/// reported, and the whole is an expression with an error.
pub fn debugPrintValue(p: *Parser, t: Token) Error!*Expr {
    _ = try parseDebugPrint(p);
    const end = p.tokens[p.pos - 1].end;
    try p.report(t.start, "debug-print-value", "`debug_print` is a statement, not a value: it writes to standard error, and gives nothing", try p.diags.print("write `{s}` on a line of its own", .{p.src.text[t.start..end]}));
    return p.newExpr(t.start, end, .bad);
}

/// An expression on a line of its own, or an assignment.
fn exprStmt(p: *Parser) Error!ast.Stmt {
    const e = try p.parseExpr();
    if (p.peek().tag == .comma and goAssignAhead(p)) return .{ .assign = try goAssign(p, e) };
    const op_tok = p.peek();
    const op = assignOp(op_tok) orelse return .{ .expr = try p.noElse(e, .statement) };
    _ = p.advance();
    const into = p.into;
    defer p.into = into;
    p.into = .{ .keyword = null, .name = p.source(e), .symbol = p.text(op_tok), .value_start = p.peek().start };
    return .{ .assign = .{ .target = e, .op = op.op, .op_start = op_tok.start, .value = try p.parseValue() } };
}

/// Whether Go's `a, b = b, a` comes next, from the `,` after the first target: an `=`
/// outside any brackets before the end of the line.
fn goAssignAhead(p: *Parser) bool {
    var depth: u32 = 0;
    var i = p.pos;
    while (true) : (i += 1) switch (p.tokens[i].tag) {
        .l_paren, .l_bracket, .l_brace => depth += 1,
        .r_paren, .r_bracket, .r_brace => {
            if (depth == 0) return false;
            depth -= 1;
        },
        .equal => if (depth == 0) return true,
        .newline, .eof => return false,
        else => {},
    };
}

/// Go's `a, b = b, a`, after its first target, `first`, read for the checker to report
/// (`ast.Assign.go_more`).
fn goAssign(p: *Parser, first: *Expr) Error!ast.Assign {
    var targets: std.ArrayList(*Expr) = .empty;
    while (p.peek().tag == .comma) {
        _ = p.advance();
        try targets.append(p.arena, try p.parseExpr());
    }
    const eq = try p.expect(.equal, "`=` after the places assigned");
    const value = try p.parseValue();
    var values: std.ArrayList(*Expr) = .empty;
    while (p.peek().tag == .comma) {
        _ = p.advance();
        try values.append(p.arena, try p.parseValue());
    }
    const more = try p.arena.create(ast.Assign.GoMore);
    more.* = .{ .targets = targets.items, .values = values.items };
    return .{ .target = first, .op = null, .op_start = eq.start, .value = value, .go_more = more };
}

/// Whether `t` is the `@` of Zig's `@panic`.
pub fn zigPanic(p: *Parser, t: Token) bool {
    return t.tag == .invalid and std.mem.eql(u8, p.text(t), "@") and p.peekNext().tag == .kw_panic;
}

/// Reports the `@`, `t`, of Zig's `@panic`, and takes it.
pub fn noAtPanic(p: *Parser, t: Token) !void {
    try p.report(t.start, "panic", "there is no `@panic`: `panic` is a statement of its own", "remove the `@`, as in `panic(\"the heap is empty\")`");
    _ = p.advance();
}

/// `panic("reason")`, from the `panic`. Its parentheses close on its line. A reason that is
/// not one string literal with something in it is reported, as is Rust's `panic!(…)`, and
/// the statement is still read as a `panic`, so the code around it is checked as if it
/// stopped the program.
pub fn parsePanic(p: *Parser) Error!ast.Panic {
    const kw = p.advance();
    const example = "as in `panic(\"the heap is empty\")`";
    if (p.tokens[p.pos].tag == .bang) {
        const bang = p.advance();
        try p.report(bang.start, "panic", "there is no `panic!`: `panic` is a statement, not a macro", "remove the `!`, " ++ example);
    }
    const open = p.tokens[p.pos];
    if (open.tag != .l_paren) return p.fail(kw.start, "`panic` takes the reason the program stops, in parentheses", "write what went wrong in quotes, " ++ example);
    const inside = try p.takeParens("add the `)` after the reason, on the same line: a `panic` is one line");
    const reason_text = p.src.text[open.end..p.tokens[p.pos - 1].start];
    if (inside.len == 0) {
        try p.report(kw.start, "panic-reason", "this `panic` has no reason: the reason is printed when the program stops, to say what went wrong", "write it in quotes, " ++ example);
        return .{ .start = kw.start, .reason = null };
    }
    if (inside.len >= 3 and inside.len % 2 == 1) {
        for (inside, 0..) |t, k| {
            if (t.tag != (if (k % 2 == 0) Tag.string else Tag.comma)) break;
        } else {
            try p.report(inside[0].start, "panic-reason", try p.diags.print("a `panic` takes one reason, and this one has {d}", .{inside.len / 2 + 1}), "join them into one string literal");
            return .{ .start = kw.start, .reason = null };
        }
    }
    if (inside.len == 1 and inside[0].tag == .foreign_string) {
        try p.foreignString(inside[0]);
        return .{ .start = kw.start, .reason = null };
    }
    if (inside.len != 1 or inside[0].tag != .string) {
        try p.report(inside[0].start, "panic-reason", try p.diags.print("the reason of a `panic` is one string literal, and `{s}` is not", .{std.mem.trim(u8, reason_text, " \t")}), "write what went wrong in quotes, " ++ example);
        return .{ .start = kw.start, .reason = null };
    }
    const lit = inside[0];
    switch (try lexer.decodeString(p.arena, p.text(lit))) {
        .bytes => |b| {
            if (b.len == 0) {
                try p.report(lit.start, "panic-reason", "the reason of this `panic` is empty: the reason is printed when the program stops, to say what went wrong", "write what went wrong, " ++ example);
                return .{ .start = kw.start, .reason = null };
            }
            return .{ .start = kw.start, .reason = b };
        },
        .bad_layout => |x| try p.badStringLayout(lit, x),
        .bad_escape => |x| try p.badStringEscape(lit, x.at, x.len),
        .interpolation => if (try p.interpolation(lit)) |pieces| {
            return .{ .start = kw.start, .reason = null, .interp = try p.newExpr(lit.start, lit.end, .{ .interp = pieces }) };
        },
    }
    return .{ .start = kw.start, .reason = null };
}

/// Takes `( … )`, from the `(`, which must close on its line, and returns the tokens
/// inside. `fix` says where to close it.
pub fn takeParens(p: *Parser, fix: []const u8) Error![]const Token {
    const open = p.tokens[p.pos];
    p.pos += 1;
    const first = p.pos;
    var depth: u32 = 0;
    while (true) : (p.pos += 1) {
        const t = p.tokens[p.pos];
        switch (t.tag) {
            .l_paren, .l_brace => depth += 1,
            .r_paren, .r_brace => {
                if (depth == 0) break;
                depth -= 1;
            },
            .unterminated_string => return p.openString(t),
            .unterminated_char => return p.unterminatedChar(t),
            .newline, .eof => return p.fail(open.start, "this `(` is not closed", fix),
            else => {},
        }
    }
    const close = p.tokens[p.pos];
    if (close.tag != .r_paren) return p.fail(close.start, try p.diags.print("expected `)`, found {s}", .{try p.describe(close)}), fix);
    p.pos += 1;
    return p.tokens[first .. p.pos - 1];
}

pub fn parseLocal(p: *Parser) Error!ast.Local {
    const in_loop = p.pos > 0 and p.tokens[p.pos - 1].tag == .kw_for;
    const kw = p.advance();
    // `let mut x = v`, Rust's: read as `var x = v`, and reported once its value is read;
    // `var mut x = v` as `var x = v`. A local `const mut x` has had `local-const`.
    const muts = p.takeMuts();
    const let_mut = kw.tag == .kw_let and muts != null;
    const keyword = if (let_mut) "var" else p.text(kw);
    const mutable = kw.tag == .kw_var or let_mut;
    // `let own x`: read as `let x`.
    const own = p.peek();
    if (own.tag == .keyword and std.mem.eql(u8, p.text(own), "own") and p.peekNext().tag == .ident) {
        _ = p.advance();
        const n = p.text(p.peek());
        try p.report(own.start, "own-place", "`own` is the mode of a parameter whose value the function takes, and a local owns its value already", try p.diags.print("remove it: `{s} {s} = …`", .{ keyword, n }));
    }
    const name = try p.parseDeclName("local", try p.diags.print("`{s}`", .{p.text(kw)}));
    var type_name: ?ast.Name = null;
    var type_node: ?*TypeNode = null;
    var type_end: u32 = 0;
    var place: ?ast.Place = null;
    var mode: ?Token = null;
    // Go's `var x int = 3`, read as `var x: int = 3`.
    const go_typed = p.peek().tag != .colon and p.goTypeAhead();
    if (p.peek().tag == .colon or go_typed) {
        if (!go_typed) _ = p.advance();
        p.type_place = .{ .local = try p.diags.print("{s} {s}", .{ keyword, name.text }) };
        defer p.type_place = .other;
        const lead = p.peek();
        const maybe = lead.tag == .question;
        const mut_tok = if (maybe) p.peekNext() else lead;
        if (mut_tok.tag == .keyword and std.mem.eql(u8, p.text(mut_tok), "mut")) {
            if (maybe) _ = p.advance();
            mode = p.advance();
            place = .{ .start = mut_tok.start, .maybe = maybe };
        }
        const first = p.peek();
        type_node = try p.typeNode("a type after `:`");
        type_end = p.lastEnd();
        const text = try type_node.?.text(p.arena);
        type_name = .{ .text = text, .start = first.start };
        if (mode) |m| {
            const has_value = p.peek().tag == .equal;
            if (mutable and !let_mut or !has_value) {
                try localMutType(p, m, first.start, if (!has_value)
                    "a writable `let` needs `= mut` and its place on the declaration line"
                else
                    "a `var` owns its value; `mut` in a local's type is for a writable `let`", maybe);
                place = null;
            }
            if (maybe) type_name = .{ .text = try p.diags.print("?{s}", .{text}), .start = lead.start };
        }
        // A `var` with no value has `missing-value`'s error, whose fix writes the `:`.
        if (go_typed and (!mutable or p.peek().tag == .equal)) try p.goTypeColon(name, lead.start, "local");
    }
    const eq = p.peek();
    if (eq.tag != .equal) {
        const at_end = eq.tag == .newline or eq.tag == .r_brace or eq.tag == .eof;
        if (!at_end) return p.fail(eq.start, try p.diags.print("expected `=`, found {s}", .{try p.describe(eq)}), try p.diags.print("give `{s}` a value, as in `{s} {s}: u32 = 0`", .{ name.text, keyword, name.text }));
        // `let mut x: T` with no value: `missing-value`'s fix spells it `var` or `let`.
        // A `let` with its type and no value is assigned once on each path after it.
        if (!mutable and type_name != null) return .{ .start = kw.start, .mutable = false, .name = name, .type_name = type_name, .value = null };
        // There are no zero values. The local is still declared, so its uses give no errors.
        const type_text = if (type_name) |tn| tn.text else "u32";
        const start = if (type_node) |n| try n.startValue(p.arena) else "0";
        if (mutable) {
            const message = if (let_mut)
                try p.diags.print("`let mut` is Rust's, and `{s}` has no value: a local that changes is declared with `var`, which starts with one, and nothing has a value by default", .{name.text})
            else
                try p.diags.print("`{s}` has no value: a `var` starts with one, and nothing has a value by default", .{name.text});
            const as_let = try p.diags.print("if it gets one value in each block of an `if` or each arm of a `match` after it, declare it `let {s}: {s}`", .{ name.text, type_text });
            // A `var` can't hold a slice (`view-var`). For a type with no value to name, the
            // `let`, which needs none, comes first.
            const fix = if (type_node != null and type_node.?.holdsSlice())
                as_let
            else if (start) |v|
                try p.diags.print("give it its starting value, as in `var {s}: {s} = {s}`; or, {s}", .{ name.text, type_text, v, as_let })
            else
                try p.diags.print("{s}; or give it a starting value of its type, made in place or returned by a function: `var {s}: {s} = …`", .{ as_let, name.text, type_text });
            try p.report(name.start, "missing-value", message, fix);
        } else {
            try p.report(name.start, "missing-value", try p.diags.print("`{s}` has neither a value nor a type, and nothing has a value by default", .{name.text}), try p.diags.print("give it its value, as in `let {s}: u32 = 0`; or, if its value depends on a branch, give it its type, as in `let {s}: u32`, and assign it once in each block of an `if` or each arm of a `match` after it", .{ name.text, name.text }));
        }
        return .{ .start = kw.start, .mutable = mutable, .name = name, .type_name = type_name, .value = try p.newExpr(eq.start, eq.start, .bad) };
    }
    _ = p.advance();
    const into = p.into;
    defer p.into = into;
    p.into = .{ .keyword = keyword, .name = name.text, .type_text = if (type_name) |tn| tn.text else null, .value_start = p.peek().start };
    const paren_depth = p.paren_depth;
    // `let x = mut place`, a writable view: whether the place is one the function may
    // change is the checker's to say (design/memory.md, Names for places).
    const mut_tok = p.peek();
    const with_mut = mut_tok.tag == .keyword and std.mem.eql(u8, p.text(mut_tok), "mut");
    if (with_mut) _ = p.advance();
    const parsed = p.parseValue() catch |err| switch (err) {
        // A value that can't be read has had its error. As a statement, the local is
        // still declared, of its type if it is written, so its uses give no errors
        // of their own; the rest of the line is skipped.
        error.Syntax => {
            if (in_loop) return err;
            p.paren_depth = paren_depth;
            p.skipRestOfLine();
            return .{ .start = kw.start, .mutable = mutable, .name = name, .type_name = type_name, .value = try p.newExpr(eq.end, eq.end, .bad) };
        },
        else => |e| return e,
    };
    const value = if (with_mut) try p.newExpr(mut_tok.start, parsed.end, .{ .borrow_mut = parsed }) else parsed;
    if (place) |pl| {
        if (pl.maybe and (type_node.?.depth != 0 or type_node.?.kind == .result)) {
            if (type_node.?.depth != 0)
                try p.report(pl.start, "not-built", "a place that may be absent and also holds an optional is not built", "name a place holding an optional, `mut ?T`, or a place of `T` that may be absent, `?mut T`")
            else
                try p.report(pl.start, "not-built", "a place that may be absent beside an error is not built", "handle the error first, then name the place with `?mut T`, or keep the error and the lookup apart");
            return .{ .start = kw.start, .mutable = mutable, .name = name, .value = try p.newExpr(eq.end, eq.end, .bad), .type_name = null };
        }
    }
    if (muts) |at| if (kw.tag == .kw_let or kw.tag == .kw_var) {
        const decl = try p.declText("var", name, type_name, value);
        const fix = if (in_loop) try p.diags.print("write `for {s}; …`", .{decl}) else try p.diags.print("write `{s}`", .{decl});
        // Of a field or an item, Rust's changeable local is a copy, and the writer may
        // have meant the place changed where it lies: two meanings, in words.
        if (let_mut and with_mut) {
            // A bare type doesn't say whether the place itself may be absent. Let the
            // checker infer the whole annotation instead of guessing where `mut` goes.
            const as_let = if (place != null)
                try p.diags.print("let {s}", .{p.src.text[name.start..value.end]})
            else
                try p.declText("let", name, null, value);
            try p.reportPiece(kw.start, "let-mut", "`let mut` is Rust's: a name that changes a place where it lies is `let` with `mut` before its place and in its written type", try p.diags.print("write `{s}`", .{as_let}), .{ kw.start, value.end }, as_let);
            return .{ .start = kw.start, .mutable = false, .name = name, .type_name = if (place != null) type_name else null, .place = place, .type_end = type_end, .value = value };
        } else if (let_mut and !in_loop and isPlacePath(value))
            try p.report(kw.start, "let-mut", "`let mut` is Rust's: a local that changes is declared with `var` alone, and a name that changes a place where it lies is `let` with `mut` before the place", try p.diags.print("to change `{s}` where it lies, write `let {s} = mut {s}`; for a local of its own that changes, `{s}`", .{ p.source(value), name.text, p.source(value), decl }))
        else if (let_mut)
            try p.reportPiece(kw.start, "let-mut", "`let mut` is Rust's: a local that changes is declared with `var` alone", fix, .{ kw.start, value.end }, decl)
        else
            try p.reportPiece(at, "let-mut", "`mut` is Rust's, and a `var` changes already: it is declared with `var` alone", fix, .{ kw.start, value.end }, decl);
    };
    return .{ .start = kw.start, .mutable = mutable, .name = name, .type_name = type_name, .place = place, .type_end = type_end, .value = value };
}

/// Whether Go's short declaration comes next, `x := v` or `a, b := f()`: names, then `:=`.
fn goShortAhead(p: *Parser) bool {
    return goShortAt(p, p.pos);
}

/// Whether Go's short declaration starts at token `from`.
fn goShortAt(p: *Parser, from: usize) bool {
    var i = from;
    while (p.tokens[i].tag == .ident and p.tokens[i + 1].tag == .comma) i += 2;
    if (p.tokens[i].tag != .ident) return false;
    const colon = p.tokens[i + 1];
    return colon.tag == .colon and p.tokens[i + 2].tag == .equal and colon.end == p.tokens[i + 2].start;
}

/// Go's `x := v`, from the name, read as `let x = v`, or as `var x = v` where a later line
/// of its block changes `x`. `a, b := f()` binds the value to the first name, and
/// `x, err := f()` with Go's test after it, `if err != nil { return err }`, is read with
/// the test as `let x = try f()`. The checker reports it (`ast.Local.go`): the fix
/// depends on whether the name is declared already, what the value is, and whether it
/// changes. In the `header` of an `if`, it is read with the `;` after it, and
/// `if err := f(); err != nil { return err }` whole, as `_, err := f()` with its test.
fn parseGoShort(p: *Parser, header: ?ast.Local.Go.Header) Error!ast.Local {
    var names: std.ArrayList(ast.Name) = .empty;
    while (true) {
        const t = p.advance();
        try names.append(p.arena, .{ .text = p.text(t), .start = t.start });
        if (p.peek().tag != .comma) break;
        _ = p.advance();
    }
    const colon = p.advance();
    _ = p.advance();
    const into = p.into;
    defer p.into = into;
    p.into = .{ .keyword = "let", .name = names.items[0].text, .value_start = p.peek().start };
    const value = try p.parseValue();
    var head = header;
    var check: ?ast.Local.Go.Check = null;
    if (head) |*h| {
        _ = try p.expect(.semicolon, "`;` and the condition after Go's `x := v`");
        h.after = p.peek().start;
        // `if err := f(); err != nil {` and `if _, err := f(); …`, whose `_` is at the `if`.
        const discards = names.items.len == 2 and std.mem.eql(u8, names.items[0].text, "_");
        if (h.first and !h.match and (names.items.len == 1 or discards)) {
            check = try goCheck(p, names.items[names.items.len - 1].text, true);
            if (check != null and !discards) try names.insert(p.arena, 0, .{ .text = "_", .start = h.at });
        }
    } else if (names.items.len == 2) check = try goCheck(p, names.items[1].text, false);
    const first = names.items[0];
    const go = try p.arena.create(ast.Local.Go);
    go.* = .{ .at = colon.start, .more = names.items[1..], .check = check, .header = head };
    const start = if (head != null and check != null) head.?.at else first.start;
    return .{ .start = start, .mutable = changedLater(p, first.text), .name = first, .type_name = null, .value = value, .go = go };
}

/// Go's test of the error `err` of `x, err := f()` on the lines after it, `if err != nil {`,
/// `return err` or `return 0, err`, `}`, taken when it is next, with no comment in it. In
/// the `header` of an `if`, from the `err` after the `;`.
fn goCheck(p: *Parser, err: []const u8, header: bool) Error!?ast.Local.Go.Check {
    var i = p.pos;
    while (p.tokens[i].tag == .newline) i += 1;
    const kw = if (header) p.tokens[i - 1] else p.tokens[i];
    if (!header) {
        if (kw.tag != .kw_if) return null;
        i += 1;
    }
    if (!p.isWord(p.tokens[i], err) or p.tokens[i + 1].tag != .bang_equal or !p.isWord(p.tokens[i + 2], "nil") or p.tokens[i + 3].tag != .l_brace) return null;
    i += 4;
    while (p.tokens[i].tag == .newline) i += 1;
    if (p.tokens[i].tag != .kw_return) return null;
    const ret = i;
    // The error, last on the line, after `return` or a `,` outside any brackets.
    var depth: u32 = 0;
    var comma: ?usize = null;
    i += 1;
    while (p.tokens[i].tag != .newline and p.tokens[i].tag != .eof) : (i += 1) {
        switch (p.tokens[i].tag) {
            .l_paren, .l_bracket, .l_brace => depth += 1,
            .r_paren, .r_bracket => depth -|= 1,
            .r_brace => {
                if (depth == 0) break;
                depth -= 1;
            },
            .comma => if (depth == 0) {
                if (comma != null) return null;
                comma = i;
            },
            else => {},
        }
    }
    const last = i - 1;
    if (!p.isWord(p.tokens[last], err) or last != if (comma) |k| k + 1 else ret + 1) return null;
    while (p.tokens[i].tag == .newline) i += 1;
    const close = p.tokens[i];
    if (close.tag != .r_brace) return null;
    switch (p.tokens[i + 1].tag) {
        .newline, .eof, .r_brace => {},
        else => return null,
    }
    if (std.mem.indexOf(u8, p.src.text[p.lastEnd()..close.end], "//") != null) return null;
    var zero: ?*Expr = null;
    if (comma) |k| {
        const after = p.pos;
        p.pos = ret + 1;
        zero = try p.parseValue();
        if (p.pos != k) {
            p.pos = after;
            return null;
        }
    }
    p.pos = i + 1;
    return .{ .start = kw.start, .zero = zero, .end = close.end };
}

/// Whether a later line of the block the parser is in changes `name`: assigns it or a part
/// of it, calls a method on it with `->`, steps it with `++`, borrows it with `mut`, or
/// declares it again with Go's `:=`, read as an assignment.
fn changedLater(p: *Parser, name: []const u8) bool {
    return changedFrom(p, p.pos, name);
}

/// Whether the block the token at `from` is in changes `name` after it (`changedLater`).
pub fn changedFrom(p: *Parser, from: usize, name: []const u8) bool {
    var depth: u32 = 0;
    var i = from;
    while (true) : (i += 1) {
        const t = p.tokens[i];
        switch (t.tag) {
            .l_brace => depth += 1,
            .r_brace => {
                if (depth == 0) return false;
                depth -= 1;
            },
            .eof => return false,
            .ident => if (p.isWord(t, name) and p.tokens[i - 1].tag != .dot and p.tokens[i - 1].tag != .arrow) {
                if (p.isKeyword(p.tokens[i - 1], "mut")) return true;
                // Past its fields and items, `x.f[k]`.
                var k = i + 1;
                while (true) {
                    if (p.tokens[k].tag == .dot and p.tokens[k + 1].tag == .ident) {
                        k += 2;
                    } else if (p.tokens[k].tag == .l_bracket) {
                        var open: u32 = 0;
                        while (p.tokens[k].tag != .eof) : (k += 1) {
                            if (p.tokens[k].tag == .l_bracket) open += 1;
                            if (p.tokens[k].tag == .r_bracket) {
                                open -= 1;
                                if (open == 0) break;
                            }
                        }
                        if (p.tokens[k].tag == .eof) return false;
                        k += 1;
                    } else break;
                }
                const after = p.tokens[k];
                if (assignOp(after) != null or after.tag == .arrow or after.tag == .plus_plus or after.tag == .minus_minus) return true;
                if (after.tag == .colon and p.tokens[k + 1].tag == .equal and after.end == p.tokens[k + 1].start) return true;
            },
            else => {},
        }
    }
}

fn localMutType(p: *Parser, mode: Token, type_body: u32, message: []const u8, maybe: bool) !void {
    try p.reportPiece(mode.start, "mut-type", message, if (maybe) "remove `mut` and keep the `?`" else "remove `mut` from the type", .{ mode.start, type_body }, "");
}

/// Takes Rust's `mut` after `let`, `var` or `const`, as in `let mut x`,
/// and any more after it, as in `let mut mut x`. The offset of the first, or null.
pub fn takeMuts(p: *Parser) ?u32 {
    var first: ?u32 = null;
    while (true) {
        const t = p.peek();
        if (t.tag != .keyword or !std.mem.eql(u8, p.text(t), "mut")) break;
        const next = p.peekNext().tag;
        if (next != .ident and next != .l_paren and !(next == .keyword and std.mem.eql(u8, p.text(p.peekNext()), "mut"))) break;
        if (first == null) first = t.start;
        _ = p.advance();
    }
    return first;
}

/// The writer's declaration, `keyword name: T = value`, as a fix writes it.
pub fn declText(p: *Parser, keyword: []const u8, name: ast.Name, type_name: ?ast.Name, value: *const Expr) ![]const u8 {
    const type_text = if (type_name) |tn| try p.diags.print(": {s}", .{tn.text}) else "";
    // A value over several lines would break the fix's line: `…` stands for it.
    const value_text = if (value.kind == .bad or std.mem.indexOfScalar(u8, p.source(value), '\n') != null) "…" else p.source(value);
    return p.diags.print("{s} {s}{s} = {s}", .{ keyword, name.text, type_text, value_text });
}
