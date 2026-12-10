//! Applies the diagnostic edits selected by `kova check --apply=code,...` (`driver/fixes.zig`).
//! The edits can rewrite source files even with `--release`.
//!
//! A pass checks, takes the edits of the codes named in the order their diagnostics are
//! printed, each one whose pieces overlap none taken before it in any file it changes (the
//! rest wait for the next pass), writes the files, all or none, and checks again. An edit may change
//! several files, as one that declares a function anew and writes its calls in a test file.
//! It stops at a pass that takes nothing, or once `cap` passes have each taken some, so
//! fixes that make each other's errors can't loop. A diagnostic of the same code and message
//! at the place an edit of the pass before started from is still there after its edit, a fix
//! that doesn't fix: it isn't applied again, and is named.
//!
//! Prints a line per file with the count of edits that changed it, `applied 3 main.kova`,
//! then one per diagnostic of a code named that is left, `left main.kova:7:5 [loop-order]
//! <why>: <message>`, `<why>` one of `no edit`, `still there after its edit`, `still there
//! after 50 passes`, `not a file the edits may change` (its own, or one its edit changes),
//! then `unparsed main.kova` for a file the parser found an error in (a declaration it drops
//! may hold more), or `broken main.kova` where the first check found none there (an edit
//! broke it: a bug of that fix), then `passes 2, applied 3, left 1`, the count of edits
//! applied, ending in `, 2 other errors` where the last check found errors of other codes:
//! a file with any error left still fails its check (`Outcome.failed`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const diag = @import("diag.zig");

/// The most passes that apply edits.
pub const cap = 50;

/// What a check gives the passes.
pub const Checked = struct {
    /// Sorted, as printed; `warning` where it doesn't fail the check, as `kova check` judges
    /// one in its mode.
    diags: []const diag.Diagnostic,
    /// The files the edits may change, as checked.
    files: []const *const diag.Source,
    /// Those the parser found an error in, which drops the declaration it is in, with any
    /// diagnostic there.
    unparsed: []const []const u8 = &.{},
};

pub const Outcome = struct {
    passes: usize,
    applied: usize,
    left: usize,
    /// The files that parsed before the edits and don't after.
    broken: usize = 0,
    /// The errors the last check found, of codes named or not; `other`: of codes not named.
    errors: usize = 0,
    other: usize = 0,

    /// Whether the files fail their check after the edits. A diagnostic of a code named that
    /// is left fails it only where it is an error.
    pub fn failed(o: Outcome) bool {
        return o.errors > 0 or o.broken > 0;
    }
};

/// A diagnostic with an edit: its code, message and place (an offset in its file), and the edit.
const Done = struct {
    file: []const u8,
    name: []const u8,
    message: []const u8,
    offset: u32,
    edit: []const diag.Piece,
    /// The code of `file` the edit keeps (`diag.Diagnostic.kept`).
    kept: ?[2]u32 = null,
    /// Another diagnostic of its code whose edit overlaps its own waited: one of the two may
    /// be there after the edit, which can't tell which.
    contested: bool = false,
};

/// A file of `Checked.files` with the text a pass gives it.
pub const Written = struct { file: []const u8, text: []const u8 };

/// Runs the passes over what `checker` checks: `checker.check(arena) !?Checked`, null where
/// nothing was checked (it says why), and `checker.write(arena, []const Written) !void`,
/// which writes a pass's files all or none, as an edit may change several. Each pass has
/// memory of its own, from `gpa`. Null where a check gave null.
pub fn run(gpa: Allocator, out: *Writer, codes: []const []const u8, checker: anytype) !?Outcome {
    var keep_state: std.heap.ArenaAllocator = .init(gpa);
    defer keep_state.deinit();
    const keep = keep_state.allocator();
    // Edits applied per file, in the order of the first.
    var counts: std.StringArrayHashMapUnmanaged(usize) = .empty;
    // The pass before's: the edits it applied, and the diagnostics it found still there after
    // theirs, each placed in the text it checked.
    var applied: []const Done = &.{};
    var stuck: []const Done = &.{};
    // The files the first check found a parse error in: one only a later check finds, an
    // edit made.
    var unparsed_first: []const []const u8 = &.{};
    var total: usize = 0;
    var pass: usize = 0;
    while (true) : (pass += 1) {
        var state: std.heap.ArenaAllocator = .init(gpa);
        defer state.deinit();
        const a = state.allocator();
        const checked = (try checker.check(a)) orelse return null;
        if (pass == 0) {
            const names = try keep.alloc([]const u8, checked.unparsed.len);
            for (checked.unparsed, names) |f, *n| n.* = try keep.dupe(u8, f);
            unparsed_first = names;
        }
        // What this pass applies, and its diagnostics still there after their edits.
        var taken: std.ArrayList(Done) = .empty;
        var still: std.ArrayList(Done) = .empty;
        // A diagnostic of a code named, with an edit, which waits for a later pass.
        var waiting: std.ArrayList(diag.Diagnostic) = .empty;
        for (checked.diags) |d| {
            if (!named(codes, d.name) or d.edit.len == 0 or !editable(checked.files, d)) continue;
            const src = fileOf(checked.files, d.file).?;
            const offset = src.line_starts[d.line - 1] + d.col - 1;
            const done: Done = .{ .file = d.file, .name = d.name, .message = d.message, .offset = offset, .edit = d.edit, .kept = d.kept };
            if (stillThere(a, done, applied, stuck)) {
                try still.append(a, done);
                continue;
            }
            if (pass == cap) {
                try waiting.append(a, d);
                continue;
            }
            var overlaps = false;
            for (taken.items) |*t| if (overlap(t.*, done)) {
                overlaps = true;
                if (std.mem.eql(u8, t.name, d.name)) t.contested = true;
            };
            if (!overlaps) try taken.append(a, done);
        }
        if (taken.items.len == 0) {
            const left = try report(out, codes, checked, counts, still.items, waiting.items);
            var broken: usize = 0;
            for (checked.unparsed) |f| {
                const was = for (unparsed_first) |u| {
                    if (std.mem.eql(u8, u, f)) break true;
                } else false;
                try out.print("{s} {s}\n", .{ if (was) "unparsed" else "broken", f });
                if (!was) broken += 1;
            }
            var errors: usize = 0;
            var other: usize = 0;
            for (checked.diags) |d| if (!d.warning) {
                errors += 1;
                if (!named(codes, d.name)) other += 1;
            };
            try out.print("passes {d}, applied {d}, left {d}", .{ pass + 1, total, left });
            if (other > 0) try out.print(", {d} other error{s}", .{ other, if (other == 1) "" else "s" });
            try out.writeAll("\n");
            return .{ .passes = pass + 1, .applied = total, .left = left, .broken = broken, .errors = errors, .other = other };
        }
        var written: std.ArrayList(Written) = .empty;
        for (checked.files) |src| {
            var pieces: std.ArrayList(diag.Piece) = .empty;
            var n: usize = 0;
            for (taken.items) |t| {
                const own = try diag.piecesIn(a, t.edit, t.file, src.name);
                try pieces.appendSlice(a, own);
                if (own.len > 0) n += 1;
            }
            if (n == 0) continue;
            try written.append(a, .{ .file = src.name, .text = try diag.applyEdit(a, src.text, pieces.items) });
            const count = try counts.getOrPut(keep, src.name);
            if (!count.found_existing) {
                count.key_ptr.* = try keep.dupe(u8, src.name);
                count.value_ptr.* = 0;
            }
            count.value_ptr.* += n;
        }
        try checker.write(a, written.items);
        total += taken.items.len;
        applied = try copy(keep, taken.items);
        stuck = try copy(keep, still.items);
    }
}

fn named(codes: []const []const u8, name: []const u8) bool {
    for (codes) |c| if (std.mem.eql(u8, c, name)) return true;
    return false;
}

fn fileOf(files: []const *const diag.Source, name: []const u8) ?*const diag.Source {
    for (files) |f| if (std.mem.eql(u8, f.name, name)) return f;
    return null;
}

/// Whether `d` and each file a piece of its edit names are files the edits may change.
fn editable(files: []const *const diag.Source, d: diag.Diagnostic) bool {
    if (fileOf(files, d.file) == null) return false;
    for (d.edit) |p| if (fileOf(files, p.file orelse continue) == null) return false;
    return true;
}

/// Whether two edits change some byte of one file both, or insert at one place:
/// `applyEdit` can't order two pieces that start at one place. Or one changes code the
/// other keeps: the edit inside was made for the code around it as it was.
fn overlap(x: Done, y: Done) bool {
    for (x.edit) |p| for (y.edit) |q| {
        if (!std.mem.eql(u8, p.file orelse x.file, q.file orelse y.file)) continue;
        if (p.start == q.start or (p.start < q.end and q.start < p.end)) return true;
    };
    return keeps(x, y) or keeps(y, x);
}

/// Whether a piece of `y` changes or inserts into the code `x` keeps.
fn keeps(x: Done, y: Done) bool {
    const k = x.kept orelse return false;
    for (y.edit) |q| {
        if (!std.mem.eql(u8, x.file, q.file orelse y.file)) continue;
        if (q.start < k[1] and @max(q.end, q.start + 1) > k[0]) return true;
    }
    return false;
}

/// Whether `d` is a diagnostic the pass before applied an edit for, or found still there
/// after it: of the same code (and message, for one applied, not `contested`) at the place
/// it was, once placed in the text before the edits of its file (`diag.editedFrom`), where a
/// place in a piece's new text is the piece's start. A message that names a line may miss
/// one: the cap stops it.
fn stillThere(a: Allocator, d: Done, applied: []const Done, stuck: []const Done) bool {
    var edits: std.ArrayList(diag.Piece) = .empty;
    for (applied) |x| edits.appendSlice(a, diag.piecesIn(a, x.edit, x.file, d.file) catch return false) catch return false;
    const was = diag.editedFrom(a, d.offset, edits.items) catch return false;
    for (stuck) |x| if (same(x, d) and x.offset == was) return true;
    for (applied) |x| if (same(x, d) and !x.contested and std.mem.eql(u8, x.message, d.message)) {
        if (x.offset == was) return true;
        for (x.edit) |p| if (std.mem.eql(u8, p.file orelse x.file, x.file) and p.start == was and p.start <= x.offset and x.offset <= p.end) return true;
    };
    return false;
}

fn same(x: Done, y: Done) bool {
    return std.mem.eql(u8, x.file, y.file) and std.mem.eql(u8, x.name, y.name);
}

fn copy(keep: Allocator, done: []const Done) ![]const Done {
    const out = try keep.alloc(Done, done.len);
    for (done, out) |d, *o| {
        const edit = try keep.alloc(diag.Piece, d.edit.len);
        for (d.edit, edit) |p, *e| e.* = .{ .start = p.start, .end = p.end, .text = try keep.dupe(u8, p.text), .file = if (p.file) |f| try keep.dupe(u8, f) else null };
        o.* = .{ .file = try keep.dupe(u8, d.file), .name = try keep.dupe(u8, d.name), .message = try keep.dupe(u8, d.message), .offset = d.offset, .edit = edit, .kept = d.kept, .contested = d.contested };
    }
    return out;
}

/// Writes the count applied per file, then each diagnostic of a code named the last check
/// found, and why it is left; gives how many are.
fn report(out: *Writer, codes: []const []const u8, checked: Checked, counts: std.StringArrayHashMapUnmanaged(usize), still: []const Done, waiting: []const diag.Diagnostic) !usize {
    var it = counts.iterator();
    while (it.next()) |e| try out.print("applied {d} {s}\n", .{ e.value_ptr.*, e.key_ptr.* });
    var left: usize = 0;
    for (checked.diags) |d| {
        if (!named(codes, d.name)) continue;
        const why = if (fileOf(checked.files, d.file) == null) "not a file the edits may change" else if (d.edit.len == 0) "no edit" else if (!editable(checked.files, d)) "not a file the edits may change" else why: {
            const offset = fileOf(checked.files, d.file).?.line_starts[d.line - 1] + d.col - 1;
            for (still) |x| if (std.mem.eql(u8, x.file, d.file) and std.mem.eql(u8, x.name, d.name) and x.offset == offset) break :why "still there after its edit";
            for (waiting) |x| if (std.mem.eql(u8, x.file, d.file) and std.mem.eql(u8, x.name, d.name) and x.line == d.line and x.col == d.col) break :why std.fmt.comptimePrint("still there after {d} passes", .{cap});
            unreachable;
        };
        try out.print("left {s}:{d}:{d} [{s}] {s}: {s}\n", .{ d.file, d.line, d.col, d.name, why, d.message });
        left += 1;
    }
    return left;
}

/// A check of files held in memory, whose diagnostics are each `word` of `rule` at each place
/// the text holds it: the edit puts `with` in its place, none where `with` is empty, and in
/// place of each `also.word` in the file `also.file`. A file that holds `@` is one the parser
/// found an error in.
const Fake = struct {
    arena: Allocator,
    texts: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    rules: []const Rule,
    checks: usize = 0,

    const Rule = struct { name: []const u8, word: []const u8, with: []const u8, message: []const u8 = "m", also: ?struct { file: []const u8, word: []const u8 } = null };

    fn check(f: *Fake, a: Allocator) !?Checked {
        f.checks += 1;
        var diags: diag.List = .{ .arena = a };
        var files: std.ArrayList(*const diag.Source) = .empty;
        var unparsed: std.ArrayList([]const u8) = .empty;
        var it = f.texts.iterator();
        while (it.next()) |e| {
            const src = try a.create(diag.Source);
            src.* = try .init(a, e.key_ptr.*, try a.dupe(u8, e.value_ptr.*));
            try files.append(a, src);
            if (std.mem.indexOfScalar(u8, src.text, '@') != null) try unparsed.append(a, src.name);
            for (f.rules) |r| {
                var at: usize = 0;
                while (std.mem.indexOfPos(u8, src.text, at, r.word)) |k| : (at = k + 1) {
                    const start: u32 = @intCast(k);
                    var pieces: std.ArrayList(diag.Piece) = .empty;
                    try pieces.append(a, .{ .start = start, .end = start + @as(u32, @intCast(r.word.len)), .text = r.with });
                    if (r.also) |also| if (f.texts.get(also.file)) |text| {
                        var from: usize = 0;
                        while (std.mem.indexOfPos(u8, text, from, also.word)) |j| : (from = j + 1) {
                            try pieces.append(a, .{ .start = @intCast(j), .end = @intCast(j + also.word.len), .text = r.with, .file = also.file });
                        }
                    } else try pieces.append(a, .{ .start = 0, .end = 0, .text = r.with, .file = also.file });
                    try diags.addEdit(src, start, r.name, r.message, "fix", if (r.with.len == 0) &.{} else pieces.items);
                }
            }
        }
        diag.sort(diags.items.items);
        return .{ .diags = diags.items.items, .files = files.items, .unparsed = unparsed.items };
    }

    fn write(f: *Fake, _: Allocator, files: []const Written) !void {
        for (files) |w| try f.texts.put(f.arena, w.file, try f.arena.dupe(u8, w.text));
    }
};

/// Runs the passes over `fake`'s `files`, and expects what they print and give.
fn testRun(state: *std.heap.ArenaAllocator, rules: []const Fake.Rule, files: []const [2][]const u8, codes: []const []const u8, want_out: []const u8, want: Outcome) !Fake {
    const arena = std.testing.allocator;
    var fake: Fake = .{ .arena = state.allocator(), .rules = rules };
    for (files) |f| try fake.texts.put(fake.arena, f[0], f[1]);
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const got = (try run(arena, &out.writer, codes, &fake)).?;
    try std.testing.expectEqualStrings(want_out, out.written());
    try std.testing.expectEqual(want, got);
    return fake;
}

test "two edits that overlap land over two passes" {
    // `aa` → `a`: in `aaa` at 0 and 1, which overlap; the one at 0 lands first, with `aa`'s in
    // the other file, then the one left, at 0 again.
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const fake = try testRun(&state, &.{.{ .name = "pair", .word = "aa", .with = "a" }}, &.{ .{ "x.kova", "aaa aa" }, .{ "y.kova", "aa b" } }, &.{"pair"},
        \\applied 3 x.kova
        \\applied 1 y.kova
        \\passes 3, applied 4, left 0
        \\
    , .{ .passes = 3, .applied = 4, .left = 0 });
    try std.testing.expectEqualStrings("a a", fake.texts.get("x.kova").?);
    try std.testing.expectEqualStrings("a b", fake.texts.get("y.kova").?);
}

test "only the codes named are applied, one with no edit is named, and others are counted" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const fake = try testRun(&state, &.{ .{ .name = "one", .word = "x", .with = "y" }, .{ .name = "two", .word = "z", .with = "w" }, .{ .name = "bare", .word = "z", .with = "" } }, &.{.{ "f.kova", "xz" }}, &.{ "one", "bare" },
        \\applied 1 f.kova
        \\left f.kova:1:2 [bare] no edit: m
        \\passes 2, applied 1, left 1, 1 other error
        \\
    , .{ .passes = 2, .applied = 1, .left = 1, .errors = 2, .other = 1 });
    try std.testing.expectEqualStrings("yz", fake.texts.get("f.kova").?);
}

test "a fix that leaves its error is applied once and named" {
    // `q` → `q`: the edit changes nothing, and the error is still there.
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const fake = try testRun(&state, &.{.{ .name = "same", .word = "q", .with = "q" }}, &.{.{ "f.kova", "q r" }}, &.{"same"},
        \\applied 1 f.kova
        \\left f.kova:1:1 [same] still there after its edit: m
        \\passes 2, applied 1, left 1
        \\
    , .{ .passes = 2, .applied = 1, .left = 1, .errors = 1 });
    try std.testing.expectEqual(2, fake.checks);
    try std.testing.expectEqualStrings("q r", fake.texts.get("f.kova").?);
}

test "fixes that make each other's errors stop at the cap and are named" {
    // `a` → `b` and `b` → `a`: each edit leaves the other's error.
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    _ = try testRun(&state, &.{ .{ .name = "to_b", .word = "a", .with = "b" }, .{ .name = "to_a", .word = "b", .with = "a" } }, &.{.{ "f.kova", "a" }}, &.{ "to_a", "to_b" },
        \\applied 50 f.kova
        \\left f.kova:1:1 [to_b] still there after 50 passes: m
        \\passes 51, applied 50, left 1
        \\
    , .{ .passes = cap + 1, .applied = cap, .left = 1, .errors = 1 });
}

test "an edit that changes two files is applied in both, and one that changes a file it may not is left" {
    // `a` → `b` in x.kova, with each `c` of y.kova; `d` → `e`, with a piece of z.kova, which
    // isn't among the files.
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const fake = try testRun(&state, &.{ .{ .name = "both", .word = "a", .with = "b", .also = .{ .file = "y.kova", .word = "c" } }, .{ .name = "both", .word = "d", .with = "e", .also = .{ .file = "z.kova", .word = "c" } } }, &.{ .{ "x.kova", "a d" }, .{ "y.kova", "c c" } }, &.{"both"},
        \\applied 1 x.kova
        \\applied 1 y.kova
        \\left x.kova:1:3 [both] not a file the edits may change: m
        \\passes 2, applied 1, left 1
        \\
    , .{ .passes = 2, .applied = 1, .left = 1, .errors = 1 });
    try std.testing.expectEqualStrings("b d", fake.texts.get("x.kova").?);
    try std.testing.expectEqualStrings("b b", fake.texts.get("y.kova").?);
}

test "two edits that meet in a third file land over two passes" {
    // `a` → `b` in x.kova and `d` → `e` in z.kova, each with the `c` of y.kova: the second
    // waits, then finds no `c` there.
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const fake = try testRun(&state, &.{ .{ .name = "one", .word = "a", .with = "b", .also = .{ .file = "y.kova", .word = "c" } }, .{ .name = "two", .word = "d", .with = "e", .also = .{ .file = "y.kova", .word = "c" } } }, &.{ .{ "x.kova", "a" }, .{ "y.kova", "c" }, .{ "z.kova", "d" } }, &.{ "one", "two" },
        \\applied 1 x.kova
        \\applied 1 y.kova
        \\applied 1 z.kova
        \\passes 3, applied 2, left 0
        \\
    , .{ .passes = 3, .applied = 2, .left = 0 });
    try std.testing.expectEqualStrings("b", fake.texts.get("y.kova").?);
    try std.testing.expectEqualStrings("e", fake.texts.get("z.kova").?);
}

test "a file an edit leaves with a parse error is named broken, one that had one unparsed" {
    // `x` → `@`: the edit gives `f.kova` the parse error `g.kova` had from the start.
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    _ = try testRun(&state, &.{.{ .name = "bad", .word = "x", .with = "@" }}, &.{ .{ "f.kova", "x" }, .{ "g.kova", "@" } }, &.{"bad"},
        \\applied 1 f.kova
        \\broken f.kova
        \\unparsed g.kova
        \\passes 2, applied 1, left 0
        \\
    , .{ .passes = 2, .applied = 1, .left = 0, .broken = 1 });
}

test "an edit inside code another keeps waits for its pass" {
    // `atoi(atoi(s))`: the outer edit keeps `atoi(s)`, 5..12, and writes around it; the
    // inner one changes it.
    const outer: Done = .{ .file = "f.kova", .name = "n", .message = "m", .offset = 0, .edit = &.{ .{ .start = 0, .end = 5, .text = "i64.parse(" }, .{ .start = 12, .end = 13, .text = ")" } }, .kept = .{ 5, 12 } };
    const inner: Done = .{ .file = "f.kova", .name = "n", .message = "m", .offset = 5, .edit = &.{ .{ .start = 5, .end = 10, .text = "i64.parse(" }, .{ .start = 11, .end = 12, .text = ")" } }, .kept = .{ 10, 11 } };
    try std.testing.expect(overlap(outer, inner) and overlap(inner, outer));
    // One that inserts at the start of the code kept, or changes it in another file.
    try std.testing.expect(overlap(outer, .{ .file = "f.kova", .name = "n", .message = "m", .offset = 5, .edit = &.{.{ .start = 5, .end = 5, .text = "x" }} }));
    try std.testing.expect(!overlap(outer, .{ .file = "g.kova", .name = "n", .message = "m", .offset = 5, .edit = &.{.{ .start = 6, .end = 7, .text = "x" }} }));
    // Without the code kept, the pieces don't meet.
    var bare = outer;
    bare.kept = null;
    var bare_inner = inner;
    bare_inner.kept = null;
    try std.testing.expect(!overlap(bare, bare_inner));
}
