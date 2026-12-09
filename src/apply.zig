//! Applies the diagnostic edits selected by `kova check --apply=code,...` (`driver/fixes.zig`).
//! The edits can rewrite source files even with `--release`.
//!
//! A pass checks, takes in each file the edits of the codes named in the order their
//! diagnostics are printed, each one whose pieces overlap none taken before it (the rest wait
//! for the next pass), writes the files, and checks again. It stops at a pass that takes
//! nothing, or once `cap` passes have each taken some, so fixes that make each other's errors
//! can't loop. A diagnostic of the same code and message at the place an edit of the pass
//! before started from is still there after its edit, a fix that doesn't fix: it isn't
//! applied again, and is named.
//!
//! Prints a line per file with an edit applied, `applied 3 main.kova`, then one per
//! diagnostic of a code named that is left, `left main.kova:7:5 [loop-order] <why>:
//! <message>`, `<why>` one of `no edit`, `still there after its edit`, `still there after
//! 50 passes`, `not a file the edits may change`, then `unparsed main.kova` for a file the
//! parser found an error in (a declaration it drops may hold more), or `broken main.kova` where
//! the first check found none there (an edit broke it: a bug of that fix), then `passes 2,
//! applied 3, left 1`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const diag = @import("diag.zig");

/// The most passes that apply edits.
pub const cap = 50;

/// What a check gives the passes.
pub const Checked = struct {
    /// Sorted, as printed.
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
};

/// A diagnostic with an edit: its code, message and place (an offset in its file), and the edit.
const Done = struct {
    file: []const u8,
    name: []const u8,
    message: []const u8,
    offset: u32,
    edit: []const diag.Piece,
    /// Another diagnostic of its code whose edit overlaps its own waited: one of the two may
    /// be there after the edit, which can't tell which.
    contested: bool = false,
};

/// Runs the passes over what `checker` checks: `checker.check(arena) !?Checked`, null where
/// nothing was checked (it says why), and `checker.write(arena, file, text) !void`, which
/// writes a file of `Checked.files`. Each pass has memory of its own, from `gpa`. Null where
/// a check gave null.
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
            if (!named(codes, d.name) or d.edit.len == 0) continue;
            const src = fileOf(checked.files, d.file) orelse continue;
            const offset = src.line_starts[d.line - 1] + d.col - 1;
            const done: Done = .{ .file = d.file, .name = d.name, .message = d.message, .offset = offset, .edit = d.edit };
            if (stillThere(a, done, applied, stuck)) {
                try still.append(a, done);
                continue;
            }
            if (pass == cap) {
                try waiting.append(a, d);
                continue;
            }
            var overlaps = false;
            for (taken.items) |*t| if (std.mem.eql(u8, t.file, d.file) and overlap(t.edit, d.edit)) {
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
            try out.print("passes {d}, applied {d}, left {d}\n", .{ pass + 1, total, left });
            return .{ .passes = pass + 1, .applied = total, .left = left, .broken = broken };
        }
        for (checked.files) |src| {
            var pieces: std.ArrayList(diag.Piece) = .empty;
            var n: usize = 0;
            for (taken.items) |t| if (std.mem.eql(u8, t.file, src.name)) {
                try pieces.appendSlice(a, t.edit);
                n += 1;
            };
            if (n == 0) continue;
            try checker.write(a, src.name, try diag.applyEdit(a, src.text, pieces.items));
            const count = try counts.getOrPut(keep, src.name);
            if (!count.found_existing) {
                count.key_ptr.* = try keep.dupe(u8, src.name);
                count.value_ptr.* = 0;
            }
            count.value_ptr.* += n;
            total += n;
        }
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

/// Whether two edits change some byte both, or insert at one place: `applyEdit` can't order
/// two pieces that start at one place.
fn overlap(x: []const diag.Piece, y: []const diag.Piece) bool {
    for (x) |p| for (y) |q| {
        if (p.start == q.start or (p.start < q.end and q.start < p.end)) return true;
    };
    return false;
}

/// Whether `d` is a diagnostic the pass before applied an edit for, or found still there
/// after it: of the same code (and message, for one applied, not `contested`) at the place
/// it was, once placed in the text before the edits of its file (`diag.editedFrom`), where a
/// place in a piece's new text is the piece's start. A message that names a line may miss
/// one: the cap stops it.
fn stillThere(a: Allocator, d: Done, applied: []const Done, stuck: []const Done) bool {
    var edits: std.ArrayList(diag.Piece) = .empty;
    for (applied) |x| if (std.mem.eql(u8, x.file, d.file)) edits.appendSlice(a, x.edit) catch return false;
    const was = diag.editedFrom(a, d.offset, edits.items) catch return false;
    for (stuck) |x| if (same(x, d) and x.offset == was) return true;
    for (applied) |x| if (same(x, d) and !x.contested and std.mem.eql(u8, x.message, d.message)) {
        if (x.offset == was) return true;
        for (x.edit) |p| if (p.start == was and p.start <= x.offset and x.offset <= p.end) return true;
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
        for (d.edit, edit) |p, *e| e.* = .{ .start = p.start, .end = p.end, .text = try keep.dupe(u8, p.text) };
        o.* = .{ .file = try keep.dupe(u8, d.file), .name = try keep.dupe(u8, d.name), .message = try keep.dupe(u8, d.message), .offset = d.offset, .edit = edit, .contested = d.contested };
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
        const src = fileOf(checked.files, d.file);
        const why = if (src == null) "not a file the edits may change" else if (d.edit.len == 0) "no edit" else why: {
            const offset = src.?.line_starts[d.line - 1] + d.col - 1;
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
/// the text holds it: the edit puts `with` in its place, none where `with` is empty. A file
/// that holds `@` is one the parser found an error in.
const Fake = struct {
    arena: Allocator,
    texts: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    rules: []const Rule,
    checks: usize = 0,

    const Rule = struct { name: []const u8, word: []const u8, with: []const u8, message: []const u8 = "m" };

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
                    const pieces = try a.dupe(diag.Piece, &.{.{ .start = start, .end = start + @as(u32, @intCast(r.word.len)), .text = r.with }});
                    try diags.addEdit(src, start, r.name, r.message, "fix", if (r.with.len == 0) &.{} else pieces);
                }
            }
        }
        diag.sort(diags.items.items);
        return .{ .diags = diags.items.items, .files = files.items, .unparsed = unparsed.items };
    }

    fn write(f: *Fake, _: Allocator, file: []const u8, text: []const u8) !void {
        try f.texts.put(f.arena, file, try f.arena.dupe(u8, text));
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

test "only the codes named are applied, and one with no edit is named" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const fake = try testRun(&state, &.{ .{ .name = "one", .word = "x", .with = "y" }, .{ .name = "two", .word = "z", .with = "w" }, .{ .name = "bare", .word = "z", .with = "" } }, &.{.{ "f.kova", "xz" }}, &.{ "one", "bare" },
        \\applied 1 f.kova
        \\left f.kova:1:2 [bare] no edit: m
        \\passes 2, applied 1, left 1
        \\
    , .{ .passes = 2, .applied = 1, .left = 1 });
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
    , .{ .passes = 2, .applied = 1, .left = 1 });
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
    , .{ .passes = cap + 1, .applied = cap, .left = 1 });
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
