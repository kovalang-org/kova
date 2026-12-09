//! Diagnostics are data: a stable short name, a place, a message and an optional fix.
//! They are rendered to text in one place, `render`. An error stops the build; a warning
//! marks code that compiles and is probably unfinished, and is an error in a release build.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Package = @import("package.zig").Package;

/// One source file of a module.
pub const Source = struct {
    /// The file name, relative to the module directory.
    name: []const u8,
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
    package: ?*const Package = null,
    /// The modules of `std` whose names without `pub` this file sees, as the modules' own
    /// files do: a test file of the build's own under `kova test --internals=std::tls`, as
    /// a case of `std`'s own code is. Empty for every other file.
    internals: []const []const u8 = &.{},
    /// A file of `std`'s module that `--internals=` names: its panics name its own lines, and
    /// a development build's trace its functions, as the program's do, for `std`'s developers
    /// (src/design/build.md, Implementation).
    own_lines: bool = false,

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
        var end = start;
        while (end < s.text.len and s.text[end] != '\n') end += 1;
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
};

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

/// Writes `d`: its place, kind, name and message, its line with a caret under the place,
/// and its fix.
pub fn renderOne(w: *Writer, d: Diagnostic) !void {
    try w.print("{s}:{d}:{d}: {s}[{s}]: {s}\n", .{ d.file, d.line, d.col, if (d.warning) "warning" else "error", d.name, d.message });
    if (d.line_text.len > 0) try w.print("    {s}", .{d.line_text});
    try w.writeAll("\n    ");
    // Copy tabs so the caret lines up however tabs are shown.
    for (d.line_text[0..@min(d.col - 1, d.line_text.len)]) |c| try w.writeByte(if (c == '\t') '\t' else ' ');
    try w.writeAll("^\n");
    if (d.fix) |fix| try w.print("  fix: {s}\n", .{fix});
    if (d.detail) |detail| try w.writeAll(detail);
    if (d.warning) if (d.unreached) |f| try w.print("  note: no test reaches `{s}`, so this error is a warning until `--release`\n", .{f});
}
