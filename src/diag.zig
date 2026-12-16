//! Diagnostics are data: a stable short name, a place, a message and an optional fix.
//! They are rendered to text in one place, `render`. An error stops the build; a warning
//! marks code that compiles and is probably unfinished, and is an error in a release build.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
/// Index into this command's package rows. Zero is the package being built;
/// dependency rows are numbered from one.
pub const PackageId = enum(u32) { root, _ };

pub const Loc = struct {
    file: []const u8,
    line: u32,
    col: u32,
    /// In `std`'s source: a panic there names the line of the call from outside `std`
    /// instead, which is where the mistake is. False in a module
    /// of `std` that `--internals=` names (`Source.own_lines`).
    in_std: bool = false,

    pub fn save(loc: Loc, a: std.mem.Allocator) std.mem.Allocator.Error!*const Loc {
        const stored = try a.create(Loc);
        stored.* = loc;
        return stored;
    }
};

/// One source file of a module.
pub const Source = struct {
    /// The file name, relative to the module directory.
    name: []const u8,
    /// For dependencies, the path without the diagnostic display prefix.
    package_path: ?[]const u8 = null,
    text: []const u8,
    /// Byte offset of the start of each line.
    line_starts: []const u32,
    /// A file of `std`'s own source, which `kova` carries and checks with every module.
    in_std: bool = false,
    /// The path of the module it is in, as an import writes it: `std` for `std/list.kova`,
    /// `std::testing` for `std/testing/testing.kova`, `wordfreq::text` for `src/text/words.kova` in
    /// the package `wordfreq`. Empty in a directory with no `kova.toml`.
    module: []const u8 = "",
    /// It is in the root module of the package being built, or in the one module of a
    /// directory with no `kova.toml`: what that module declares is named bare, as
    /// `Point`, where another module's is named after the module, as `text::Word`.
    root: bool = true,
    /// Some of this module's files were skipped, so a rename cannot account for all uses.
    partial_module: bool = false,
    /// Some files of its package were skipped, a module or a module's tests: a fix that
    /// edits each call of a `pub` function cannot account for all of them.
    partial_package: bool = false,
    /// The conversion in an isolated cast edit trial, not an input rule.
    cast_probe: ?*CastProbe = null,
    /// The package it is in, the one being built or a dependency; null in `std` and in a
    /// directory with no `kova.toml`.
    package: ?PackageId = null,
    /// The modules of `std` whose names without `pub` this file sees, as the modules' own
    /// files do: a test file of the build's own under `kova test --internals=std::tls`, as
    /// a case of `std`'s own code is. Empty for every other file.
    internals: []const []const u8 = &.{},
    /// A file of `std`'s module that `--internals=` names: its panics name its own lines, and
    /// a development build's trace its functions, as the program's do, for `std`'s developers
    /// (src/design/build.md, Implementation).
    own_lines: bool = false,

    pub fn inDependency(s: *const Source) bool {
        return s.package != null and s.package != .root;
    }

    /// What the names this file declares are known by, before `::` and the name: empty for
    /// the root module, else the module's path (see `root`).
    pub fn prefix(s: Source) []const u8 {
        return if (s.root) "" else s.module;
    }

    /// `cmd/<name>` is a module path that cannot appear in an import.
    pub fn isProgram(s: Source) bool {
        return std.mem.startsWith(u8, s.module, "cmd/");
    }

    pub fn init(arena: Allocator, name: []const u8, text: []const u8) !Source {
        var starts: std.ArrayList(u32) = .empty;
        try starts.append(arena, 0);
        for (text, 0..) |c, i| {
            if (c == '\n') try starts.append(arena, @intCast(i + 1));
        }
        return .{ .name = name, .text = text, .line_starts = starts.items };
    }

    pub const LineCol = struct { line: u32, col: u32 };

    /// 1-based line and byte column of a byte offset.
    pub fn lineCol(s: Source, offset: u32) LineCol {
        var lo: usize = 0;
        var hi: usize = s.line_starts.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (s.line_starts[mid] <= offset) lo = mid else hi = mid;
        }
        return .{ .line = @intCast(lo + 1), .col = offset - s.line_starts[lo] + 1 };
    }

    /// The bytes of the line offset `at` is on, its newline included: what a fix that
    /// removes the line takes out.
    pub fn lineSpan(s: Source, at: u32) [2]u32 {
        const line = s.line_starts[s.lineCol(at).line - 1];
        const end: u32 = if (std.mem.indexOfScalarPos(u8, s.text, at, '\n')) |n| @intCast(n + 1) else @intCast(s.text.len);
        return .{ line, end };
    }

    /// The text of a 1-based line, without its line ending.
    pub fn lineText(s: Source, line: u32) []const u8 {
        const start = s.line_starts[line - 1];
        // The next line starts after this one's newline; the last ends with the text.
        var end = if (line < s.line_starts.len) s.line_starts[line] - 1 else s.text.len;
        if (end > start and s.text[end - 1] == '\r') end -= 1;
        return s.text[start..end];
    }

    /// The piece of a fix's edit that adds the imports `line`, as `import std::fs`, one a line,
    /// where the formatter has them: on the line after the file's last import, else atop the
    /// file, below its header (comment lines and a blank line) if any, with a blank line after
    /// them.
    pub fn importPiece(s: Source, arena: Allocator, last_import: ?u32, line: []const u8) !Piece {
        const file = s.text;
        const last = last_import orelse {
            var at: u32 = 0;
            var k: usize = 0;
            while (std.mem.startsWith(u8, file[k..], "//")) {
                k = (std.mem.indexOfScalarPos(u8, file, k, '\n') orelse break) + 1;
                if (std.mem.startsWith(u8, file[k..], "\n")) {
                    at = @intCast(k + 1);
                    break;
                }
            }
            return .{ .start = at, .end = at, .text = try std.fmt.allocPrint(arena, "{s}\n\n", .{line}) };
        };
        const at: u32 = if (std.mem.indexOfScalarPos(u8, file, last, '\n')) |k| @intCast(k + 1) else {
            const end: u32 = @intCast(file.len);
            return .{ .start = end, .end = end, .text = try std.fmt.allocPrint(arena, "\n{s}", .{line}) };
        };
        return .{ .start = at, .end = at, .text = try std.fmt.allocPrint(arena, "{s}\n", .{line}) };
    }
};

/// One change a fix makes to a file: `text` in place of the bytes `start..end`.
pub const Piece = struct {
    start: u32,
    end: u32,
    text: []const u8,
    /// The file it changes, by name, where that isn't the diagnostic's own: a fix that
    /// changes a function's header writes its calls in other files too.
    file: ?[]const u8 = null,
};

/// The pieces of `edit`, a fix of a diagnostic in the file `own`, that change `file`, as
/// pieces of that file alone (`file` null), for `applyEdit` and `editedFrom`.
pub fn piecesIn(arena: Allocator, edit: []const Piece, own: []const u8, file: []const u8) ![]const Piece {
    var out: std.ArrayList(Piece) = .empty;
    for (edit) |p| if (std.mem.eql(u8, p.file orelse own, file)) {
        var q = p;
        q.file = null;
        try out.append(arena, q);
    };
    return out.items;
}

/// `text` with each piece of `edit` applied, pieces of that one file (see `piecesIn`) that
/// don't overlap, in any order.
pub fn applyEdit(arena: Allocator, text: []const u8, edit: []const Piece) ![]const u8 {
    for (edit) |p| std.debug.assert(p.file == null);
    const sorted = try arena.dupe(Piece, edit);
    std.mem.sort(Piece, sorted, {}, before);
    var out: std.ArrayList(u8) = .empty;
    var at: u32 = 0;
    for (sorted) |p| {
        try out.appendSlice(arena, text[at..p.start]);
        try out.appendSlice(arena, p.text);
        at = p.end;
    }
    try out.appendSlice(arena, text[at..]);
    return out.items;
}

fn before(_: void, a: Piece, b: Piece) bool {
    return a.start < b.start;
}

/// Where `offset`, of the text `applyEdit` gave, was before `edit`: an offset in a piece's
/// text is the start of what it replaced.
pub fn editedFrom(arena: Allocator, offset: u32, edit: []const Piece) !u32 {
    for (edit) |p| std.debug.assert(p.file == null);
    const sorted = try arena.dupe(Piece, edit);
    std.mem.sort(Piece, sorted, {}, before);
    // How far the text after the pieces so far has moved.
    var shift: i64 = 0;
    for (sorted) |p| {
        const new_start: i64 = p.start + shift;
        if (offset < new_start) break;
        if (offset < new_start + @as(i64, @intCast(p.text.len))) return p.start;
        shift += @as(i64, @intCast(p.text.len)) - (p.end - p.start);
    }
    return @intCast(@as(i64, offset) - shift);
}

test applyEdit {
    const arena = std.testing.allocator;
    var state: std.heap.ArenaAllocator = .init(arena);
    defer state.deinit();
    const a = state.allocator();
    const edit = [_]Piece{ .{ .start = 8, .end = 9, .text = "yy" }, .{ .start = 0, .end = 0, .text = "import m\n" } };
    const text = "let x = 1\nf(x)\n";
    const out = try applyEdit(a, text, &edit);
    try std.testing.expectEqualStrings("import m\nlet x = yy\nf(x)\n", out);
    // `f` of the new text, and the `yy` in place of `1`.
    try std.testing.expectEqual(@as(u32, 10), try editedFrom(a, 20, &edit));
    try std.testing.expectEqual(@as(u32, 8), try editedFrom(a, 18, &edit));
    try std.testing.expectEqual(@as(u32, 0), try editedFrom(a, 0, &edit));
    try std.testing.expectEqual(@as(u32, 4), try editedFrom(a, 13, &edit));
}

test "a long line is shown around its place" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    // The place at byte 400; the cut would start at byte 200, inside the `é`, so it starts
    // before it; 400 bytes on, it ends in the `y`s. The caret's blank: a space for the `…`
    // and one for each character shown before the place, the `é` included.
    const xs: [199]u8 = @splat('x');
    const ys: [699]u8 = @splat('y');
    const line = try std.mem.concat(a, u8, &.{ &xs, "é", xs[0..99], &ys });
    var out: std.Io.Writer.Allocating = .init(a);
    try renderOne(&out.writer, .{ .name = "n", .file = "f.kova", .line = 1, .col = 401, .line_text = line, .message = "m", .fix = null });
    const shown = line[199..599];
    const spaces: [201]u8 = @splat(' ');
    const caret = try std.mem.concat(a, u8, &.{ &spaces, "^" });
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "f.kova:1:401: error[n]: m\n    …", shown, "…\n    ", caret, "\n" }), out.written());
    // Near the end of the line, its last `max_quote` bytes.
    out.clearRetainingCapacity();
    try renderOne(&out.writer, .{ .name = "n", .file = "f.kova", .line = 1, .col = 999, .line_text = line, .message = "m", .fix = null });
    const end_spaces: [400]u8 = @splat(' ');
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "f.kova:1:999: error[n]: m\n    …", line[599..], "\n    ", &end_spaces, "^\n" }), out.written());
    // A line of `max_quote` bytes is shown whole.
    out.clearRetainingCapacity();
    try renderOne(&out.writer, .{ .name = "n", .file = "f.kova", .line = 1, .col = 1, .line_text = line[0..max_quote], .message = "m", .fix = null });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "…") == null);
    // A tab is copied, a wide character takes two spaces, any other one.
    out.clearRetainingCapacity();
    try renderOne(&out.writer, .{ .name = "n", .file = "f.kova", .line = 1, .col = 8, .line_text = "\t日é x", .message = "m", .fix = null });
    try std.testing.expectEqualStrings("f.kova:1:8: error[n]: m\n    \t日é x\n    \t    ^\n", out.written());
}

test "long code in words and lines of detail is shown cut" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    // An `é` across each cut: the start ends before it, the end starts after it.
    const xs: [197]u8 = @splat('x');
    const ys: [600]u8 = @splat('y');
    const zs: [197]u8 = @splat('z');
    const code = try std.mem.concat(a, u8, &.{ &xs, "é", &ys, "é", &zs });
    const cut = try std.mem.concat(a, u8, &.{ &xs, "…", &zs });
    var out: std.Io.Writer.Allocating = .init(a);
    try renderOne(&out.writer, .{
        .name = "n",
        .file = "f.kova",
        .line = 1,
        .col = 1,
        .line_text = "",
        .message = try std.mem.concat(a, u8, &.{ "`", code, "` is `short`" }),
        .fix = try std.mem.concat(a, u8, &.{ "write `", code, " ?? 1`, as in `x`` and a ` left open, `\"`\" ++ ", code, "`" }),
        .detail = try std.mem.concat(a, u8, &.{ "    let y = ", code, "\n    `", code, "`\n" }),
    });
    const lines = [_][]const u8{
        try std.mem.concat(a, u8, &.{ "f.kova:1:1: error[n]: `", cut, "` is `short`\n\n    ^\n" }),
        // A backtick in a string of the code: the runs no longer pair, and each is cut.
        try std.mem.concat(a, u8, &.{ "  fix: write `", &xs, "…", zs[4..], " ?? 1`, as in `x`` and a ` left open, `\"`\" ++ ", xs[0..193], "…", &zs, "`\n" }),
        try std.mem.concat(a, u8, &.{ "    let y = ", xs[0..186], "…", &zs, "\n" }),
        try std.mem.concat(a, u8, &.{ "    `", xs[0..193], "…", &zs, "`\n" }),
    };
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &lines), out.written());
    // Code a fix cut as it is built is shown as it would be shown whole.
    var list: List = .{ .arena = a };
    for ([_][]const u8{ code, code[0..398], code[0..400], code[0..401], code[0..402], code[0..799] }) |c| {
        var whole: std.Io.Writer.Allocating = .init(a);
        try writeCode(&whole.writer, c);
        var built: std.Io.Writer.Allocating = .init(a);
        try writeCode(&built.writer, try list.quote(c));
        try std.testing.expectEqualStrings(whole.written(), built.written());
        try std.testing.expect(whole.written().len <= max_quote);
        // Built from parts, split anywhere, it is cut alike.
        for ([_]usize{ 0, 1, c.len / 3, c.len / 2 }) |i| for ([_]usize{ c.len / 2, c.len - @min(c.len, 2), c.len }) |j| if (i <= j) {
            try std.testing.expectEqualStrings(try list.quote(c), try list.quoteParts(&.{ c[0..i], c[i..j], c[j..] }));
        };
    }
}

pub const module_dot_type = "a type from an imported module uses `::` after the module's name in this file, not `.`";

pub const CastProbe = struct { at: u32, checked: bool = false };

pub const Diagnostic = struct {
    /// Short stable name, such as `untyped-literal`.
    name: []const u8,
    warning: bool = false,
    /// The producer has already accounted for the fix's binding types.
    typed_fix: bool = false,
    file: []const u8,
    line: u32,
    col: u32,
    line_text: []const u8,
    message: []const u8,
    fix: ?[]const u8,
    /// The fix as a change to the file's text, when it is one: what `fix` says to write,
    /// with the import and the `io` it names; a piece that names a file changes that one.
    /// `kova check --fixes` applies each and checks again (see `driver/fixes.zig`). Empty for
    /// a fix that is prose alone, as one that offers two ways.
    edit: []const Piece = &.{},
    /// Code of its own file that `edit` keeps as it stands between two of its pieces, as
    /// `x` in `i64.parse(x)` for `atoi(x)`. An edit inside it was made in a context this one
    /// changes, so `kova check --apply` takes it in a later pass, as one that overlaps.
    kept: ?[2]u32 = null,
    /// The offset in its file of the code that makes this error, where that is another
    /// place, as the move a `moved` error follows. `kova check --fixes` counts the error as
    /// left by an edit that rewrites that code, as one there before it was.
    cause: ?u32 = null,
    /// This edit needs an isolated recheck before it can be offered.
    verify_edit: enum { none, compile, numeric_cast } = .none,
    /// Lines shown after the fix, already indented, such as the change the formatter would make.
    detail: ?[]const u8 = null,
    /// An error in the body of a function no test reaches, named here. A development build
    /// makes it a warning, and says why.
    unreached: ?[]const u8 = null,
    /// What follows it in its file is read wrong, as the lines after a string left open,
    /// most likely more of its text: no diagnostic after it in the file is shown
    /// (`dropHidden`).
    hides_rest: bool = false,
};

pub const List = struct {
    arena: Allocator,
    items: std.ArrayList(Diagnostic) = .empty,
    /// The list of a trial check of the `let`s a fix writes, which is dropped
    /// (`checker/typed_locals.zig`, `typeFixes`): its fixes get no types.
    trial: bool = false,

    pub fn add(l: *List, src: *const Source, offset: u32, name: []const u8, message: []const u8, fix: ?[]const u8) !void {
        try l.addDetail(src, offset, name, message, fix, null);
    }

    pub fn warn(l: *List, src: *const Source, offset: u32, name: []const u8, message: []const u8, fix: ?[]const u8) !void {
        try l.addDetail(src, offset, name, message, fix, null);
        l.items.items[l.items.items.len - 1].warning = true;
    }

    pub fn addDetail(l: *List, src: *const Source, offset: u32, name: []const u8, message: []const u8, fix: ?[]const u8, detail: ?[]const u8) !void {
        const lc = src.lineCol(offset);
        try l.items.append(l.arena, .{
            .name = name,
            .file = src.name,
            .line = lc.line,
            .col = lc.col,
            .line_text = src.lineText(lc.line),
            .message = message,
            .fix = fix,
            .detail = detail,
        });
    }

    /// Adds an error whose fix is `edit`, which `fix` says in words.
    pub fn addEdit(l: *List, src: *const Source, offset: u32, name: []const u8, message: []const u8, fix: []const u8, edit: []const Piece) !void {
        try l.addDetail(src, offset, name, message, fix, null);
        l.items.items[l.items.items.len - 1].edit = edit;
    }

    pub fn print(l: *List, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(l.arena, fmt, args);
    }

    /// `code` cut as `renderOne` shows it (see `writeCode`), for a fix that would copy long
    /// code once per error, as the fixes of nested values do: so that building the fix
    /// costs no more than showing it. Never for an edit's text, which is exact.
    pub fn quote(l: *List, code: []const u8) ![]const u8 {
        if (code.len <= max_quote) return code;
        const start, const end = ends(code);
        return l.print("{s}…{s}", .{ start, end });
    }

    /// `quote` of the code `parts` make one after another, copying no more of it than is
    /// shown: for a fix whose code keeps long code of the file (`Checker.Edit.keep`).
    pub fn quoteParts(l: *List, parts: []const []const u8) ![]const u8 {
        var len: usize = 0;
        for (parts) |p| len += p.len;
        if (len <= max_quote) return std.mem.concat(l.arena, u8, parts);
        // `ends` reads no further than `max_quote` bytes from either end.
        var both: [2 * max_quote]u8 = undefined;
        var head: usize = 0;
        for (parts) |p| {
            const n = @min(p.len, max_quote - head);
            @memcpy(both[head..][0..n], p[0..n]);
            head += n;
        }
        var tail: usize = 2 * max_quote;
        var k = parts.len;
        while (k > 0 and tail > max_quote) {
            k -= 1;
            const p = parts[k];
            const n = @min(p.len, tail - max_quote);
            tail -= n;
            @memcpy(both[tail..][0..n], p[p.len - n ..]);
        }
        const start, const end = ends(&both);
        return l.print("{s}…{s}", .{ start, end });
    }
};

/// The most bytes of source a diagnostic shows: of a longer line (generated code, a file
/// on one line), the part around its place; of a longer run of its message or fix between
/// backticks (the code it quotes), or a line of its detail, the start and the end. Each cut is marked `…`.
/// `renderOne` cuts, so no diagnostic is shown uncut, and what a diagnostic holds, its
/// edit above all, stays whole (`List.quote` cuts alike where building costs more). So an
/// error's text is short however long its line, and errors along one long line, as in
/// deeply nested code, cost what they cost on short lines.
pub const max_quote = 400;

/// Writes `text`, words with code between backticks, each run between two backticks (or
/// an end) cut as `writeCode` cuts: the code, and words too, though none run that long.
/// Cutting every run, not the code alone, holds the bound when the backticks don't pair,
/// as when the code quoted holds a backtick of its own, in a string, or none is closed.
fn writeWords(w: *Writer, text: []const u8) !void {
    var runs = std.mem.splitScalar(u8, text, '`');
    try writeCode(w, runs.first());
    while (runs.next()) |run| {
        try w.writeByte('`');
        try writeCode(w, run);
    }
}

/// Writes `code` whole, or when it is longer than `max_quote` bytes, its start and its end
/// with `…` between, at most `max_quote` bytes in all: what opens it and what closes it, as
/// `((((… else 1) else 1) ?? 1`.
fn writeCode(w: *Writer, code: []const u8) !void {
    if (code.len <= max_quote) return w.writeAll(code);
    const start, const end = ends(code);
    try w.print("{s}…{s}", .{ start, end });
}

/// The start and the end that `writeCode` shows of `code`, longer than `max_quote` bytes:
/// whole characters, each at most half of what the `…` leaves.
fn ends(code: []const u8) [2][]const u8 {
    const half = (max_quote - "…".len) / 2;
    var end = code.len - half;
    while (end < code.len and code[end] & 0xc0 == 0x80) end += 1;
    return .{ code[0..charStart(code, half)], code[end..] };
}

/// Writes the blank that `text` takes on a terminal, so a caret after it lines up: a tab
/// copied, however tabs are shown; a space for each character, two for a wide one (CJK,
/// Hangul, emoji). A byte that isn't UTF-8 takes a space, as a terminal shows it.
fn pad(w: *Writer, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const whole = len <= text.len - i and std.unicode.utf8ValidateSlice(text[i..][0..len]);
        const n: usize = if (whole) len else 1;
        const c: u21 = if (whole) std.unicode.utf8Decode(text[i..][0..n]) catch unreachable else text[i];
        if (c == '\t') try w.writeByte('\t') else try w.splatByteAll(' ', if (wide(c)) 2 else 1);
        i += n;
    }
}

/// Whether a terminal shows `c` two columns wide: the East Asian wide blocks and emoji.
fn wide(c: u21) bool {
    return (c >= 0x1100 and c <= 0x115f) or (c >= 0x2e80 and c <= 0xa4cf and c != 0x303f) or
        (c >= 0xac00 and c <= 0xd7a3) or (c >= 0xf900 and c <= 0xfaff) or (c >= 0xfe30 and c <= 0xfe4f) or
        (c >= 0xff00 and c <= 0xff60) or (c >= 0xffe0 and c <= 0xffe6) or (c >= 0x1f300 and c <= 0x1f64f) or
        (c >= 0x1f900 and c <= 0x1f9ff) or (c >= 0x20000 and c <= 0x3fffd);
}

/// `i`, or the start of the character of `text` that byte `i` is inside.
fn charStart(text: []const u8, i: usize) usize {
    var at = i;
    while (at > 0 and at < text.len and text[at] & 0xc0 == 0x80) at -= 1;
    return at;
}

/// The article before `name` in a message, from how the name is said:
/// - a name said by its letters takes the article of its first letter's name, "an" before
///   "eff", "ess", "ex" and the like: "an `E`", "a `T`", "a `u8`", "an `f64`", "an `HTTPClient`".
///   That is a letter alone or before a non-letter (`S!E`, `T<K>`), a letter before a digit,
///   or two capitals.
/// - a "u" before a consonant and a vowel is said "you" and takes "a": "a `UsageError`",
///   "a `usize`", "a `Union`"; but "un" is the prefix, said "un", except as "uni" before
///   anything but "m" or "n": "an `Unknown`", "an `Unused`", "an `Unimplemented`".
/// - otherwise "an" before a vowel letter, "an `Op`", and "a" before anything else.
/// A qualified name is said from its module: one with no vowel, `y` counted (`sys`, `mysql` are
/// said as words), is said by its letters, "an `http::Body`", "an `fs::File`", "an `x509::Certificate`", "a
/// `tls::Roots`", but `std`, said as C++'s, "a `std::IoError`".
pub fn article(name: []const u8) []const u8 {
    if (name.len == 0 or !std.ascii.isAlphabetic(name[0])) return "a";
    if (std.mem.indexOf(u8, name, "::")) |end| {
        const module = name[0..end];
        if (!std.mem.eql(u8, module, "std") and std.mem.indexOfAny(u8, module, "aeiouyAEIOUY") == null)
            return if (isIn(std.ascii.toLower(name[0]), "aefhilmnorsx")) "an" else "a";
    }
    // The first letters, lowercase, with 0 past the end.
    var l: [4]u8 = @splat(0);
    for (name[0..@min(name.len, l.len)], 0..) |c, i| l[i] = std.ascii.toLower(c);
    const said_by_letters = !std.ascii.isAlphabetic(l[1]) or (std.ascii.isUpper(name[0]) and std.ascii.isUpper(name[1]));
    if (said_by_letters) return if (isIn(l[0], "aefhilmnorsx")) "an" else "a";
    if (l[0] != 'u') return if (isIn(l[0], "aeio")) "an" else "a";
    if (l[1] == 'n') return if (l[2] == 'i' and !isIn(l[3], "mn")) "a" else "an";
    return if (!isIn(l[1], "aeiou") and isIn(l[2], "aeiouy")) "a" else "an";
}

fn isIn(c: u8, set: []const u8) bool {
    return std.mem.indexOfScalar(u8, set, c) != null;
}

/// `name` in backticks after its article (see `article`), written with `{f}`: `an("Op")`
/// writes "an `Op`", and `an("u8")` "a `u8`".
pub fn an(name: []const u8) Article {
    return .{ .name = name };
}

pub const Article = struct {
    name: []const u8,

    pub fn format(a: Article, w: *Writer) Writer.Error!void {
        try w.print("{s} `{s}`", .{ article(a.name), a.name });
    }
};

test "article" {
    try std.testing.expectEqualStrings("an", article("Op"));
    try std.testing.expectEqualStrings("an", article("http::Body"));
    try std.testing.expectEqualStrings("an", article("fs::FileReader"));
    try std.testing.expectEqualStrings("a", article("tls::Roots"));
    try std.testing.expectEqualStrings("a", article("std::IoError"));
    try std.testing.expectEqualStrings("an", article("x509::Certificate"));
    try std.testing.expectEqualStrings("an", article("xml::Node"));
    try std.testing.expectEqualStrings("a", article("sys::Handle"));
    try std.testing.expectEqualStrings("a", article("mysql::Row"));
    try std.testing.expectEqualStrings("a", article("crypto::Key"));
    try std.testing.expectEqualStrings("an", article("os::Socket"));
    try std.testing.expectEqualStrings("an", article("i32"));
    try std.testing.expectEqualStrings("an", article("enum"));
    try std.testing.expectEqualStrings("a", article("u8"));
    try std.testing.expectEqualStrings("a", article("usize"));
    try std.testing.expectEqualStrings("an", article("f64"));
    try std.testing.expectEqualStrings("a", article("first"));
    try std.testing.expectEqualStrings("a", article("u8!IoError"));
    try std.testing.expectEqualStrings("a", article("?Op"));
    try std.testing.expectEqualStrings("a", article("Point"));
    try std.testing.expectEqualStrings("a", article("U"));
    try std.testing.expectEqualStrings("a", article("T"));
    try std.testing.expectEqualStrings("an", article("E"));
    try std.testing.expectEqualStrings("a", article("K"));
    try std.testing.expectEqualStrings("an", article("S!E"));
    try std.testing.expectEqualStrings("an", article("F"));
    try std.testing.expectEqualStrings("an", article("x"));
    try std.testing.expectEqualStrings("a", article("T<K>"));
    try std.testing.expectEqualStrings("an", article("HTTPClient"));
    try std.testing.expectEqualStrings("a", article("UTF8"));
    try std.testing.expectEqualStrings("an", article("IoError"));
    try std.testing.expectEqualStrings("a", article("UsageError"));
    try std.testing.expectEqualStrings("a", article("User"));
    try std.testing.expectEqualStrings("a", article("Unicode"));
    try std.testing.expectEqualStrings("a", article("Union"));
    try std.testing.expectEqualStrings("a", article("Unit"));
    try std.testing.expectEqualStrings("a", article("usage"));
    try std.testing.expectEqualStrings("an", article("Unknown"));
    try std.testing.expectEqualStrings("an", article("Unsigned"));
    try std.testing.expectEqualStrings("an", article("Unused"));
    try std.testing.expectEqualStrings("an", article("Unexpected"));
    try std.testing.expectEqualStrings("an", article("Unimplemented"));
    try std.testing.expectEqualStrings("an", article("Uninitialized"));
    try std.testing.expectEqualStrings("an", article("Under"));
    try std.testing.expectEqualStrings("an", article("Up"));
    try std.testing.expectEqualStrings("an", article("Ugly"));
    try std.testing.expectEqualStrings("a", article("std::Error"));
    try std.testing.expectEqualStrings("a", article(""));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("an `IoError`", try std.fmt.bufPrint(&buf, "{f}", .{an("IoError")}));
}

fn lessThan(_: void, a: Diagnostic, b: Diagnostic) bool {
    switch (std.mem.order(u8, a.file, b.file)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (a.line != b.line) return a.line < b.line;
    return a.col < b.col;
}

/// Sorts the diagnostics by file then position.
pub fn sort(diags: []Diagnostic) void {
    std.mem.sort(Diagnostic, diags, {}, lessThan);
}

/// `diags`, sorted, without those after one that `hides_rest` in its file.
pub fn dropHidden(diags: []Diagnostic) []Diagnostic {
    var kept: usize = 0;
    var hidden: ?[]const u8 = null;
    for (diags) |d| {
        if (hidden) |file| if (std.mem.eql(u8, file, d.file)) continue;
        if (d.hides_rest) hidden = d.file;
        diags[kept] = d;
        kept += 1;
    }
    return diags[0..kept];
}

/// Sorts the diagnostics by file then position, and writes them followed by a count.
pub fn render(w: *Writer, diags: []Diagnostic) !void {
    sort(diags);
    for (diags) |d| {
        try renderOne(w, d);
        try w.writeAll("\n");
    }
    try count(w, diags);
}

/// Writes the count of errors and of warnings in `diags`.
pub fn count(w: *Writer, diags: []const Diagnostic) !void {
    var warnings: usize = 0;
    for (diags) |d| {
        if (d.warning) warnings += 1;
    }
    const errors = diags.len - warnings;
    if (errors > 0) try w.print("{d} error{s}{s}", .{ errors, if (errors == 1) "" else "s", if (warnings > 0) ", " else "\n" });
    if (warnings > 0) try w.print("{d} warning{s}\n", .{ warnings, if (warnings == 1) "" else "s" });
}

/// Writes `d`: its place, kind, name and message, its line (at most `max_quote` bytes of
/// it, around the place) with a caret under the place, its fix and its detail, each piece
/// of code in them cut (see `max_quote`).
pub fn renderOne(w: *Writer, d: Diagnostic) !void {
    try w.print("{s}:{d}:{d}: {s}[{s}]: ", .{ d.file, d.line, d.col, if (d.warning) "warning" else "error", d.name });
    try writeWords(w, d.message);
    try w.writeByte('\n');
    const line = d.line_text;
    const at = @min(d.col - 1, line.len);
    var start: usize = 0;
    var end = line.len;
    if (line.len > max_quote) {
        // Half before the place, or less when the line ends sooner, so the whole bound shows.
        start = charStart(line, @min(at -| max_quote / 2, line.len - max_quote));
        end = charStart(line, @min(line.len, start + max_quote));
    }
    if (line.len > 0) try w.print("    {s}{s}{s}", .{ if (start > 0) "…" else "", line[start..end], if (end < line.len) "…" else "" });
    try w.writeAll("\n    ");
    if (start > 0) try w.writeByte(' ');
    try pad(w, line[start..at]);
    try w.writeAll("^\n");
    if (d.fix) |fix| {
        try w.writeAll("  fix: ");
        try writeWords(w, fix);
        try w.writeByte('\n');
    }
    if (d.detail) |detail| {
        var lines = std.mem.splitScalar(u8, detail, '\n');
        while (lines.next()) |code| {
            try writeCode(w, code);
            if (lines.index != null) try w.writeByte('\n');
        }
    }
    if (d.warning) if (d.unreached) |f| try w.print("  note: no test reaches `{s}`, so this error is a warning until `--release`\n", .{f});
}
