//! A line diff by longest common subsequence. The texts are source files, which are small.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Line = struct {
    kind: enum { same, removed, added },
    text: []const u8,
    /// 1-based line number in the old text. An added line has none.
    number: ?u32,
};

/// The lines of a text. A newline ends a line, so a final one adds no empty line.
pub fn lines(arena: Allocator, text: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try list.append(arena, line);
    if (list.items.len > 0 and list.items[list.items.len - 1].len == 0) list.items.len -= 1;
    return list.items;
}

/// Every line of `a` and `b` in order, each marked as in both, only in `a` or only in `b`.
pub fn diff(arena: Allocator, a_text: []const u8, b_text: []const u8) ![]Line {
    const a = try lines(arena, a_text);
    const b = try lines(arena, b_text);
    const w = b.len + 1;
    // lcs[i * w + j] is the weight of the longest common subsequence of a[i..] and b[j..].
    // A blank line weighs less than all the blank lines together, so the diff lines up the
    // code and shows blank lines as added or removed.
    const blank_weight = 1;
    const line_weight: u64 = a.len + b.len + 1;
    const lcs = try arena.alloc(u64, (a.len + 1) * w);
    @memset(lcs, 0);
    var i = a.len;
    while (i > 0) {
        i -= 1;
        var j = b.len;
        while (j > 0) {
            j -= 1;
            lcs[i * w + j] = if (std.mem.eql(u8, a[i], b[j]))
                lcs[(i + 1) * w + j + 1] + @as(u64, if (std.mem.trim(u8, a[i], " \t\r").len == 0) blank_weight else line_weight)
            else
                @max(lcs[(i + 1) * w + j], lcs[i * w + j + 1]);
        }
    }
    var out: std.ArrayList(Line) = .empty;
    i = 0;
    var j: usize = 0;
    while (i < a.len or j < b.len) {
        if (i < a.len and j < b.len and std.mem.eql(u8, a[i], b[j])) {
            try out.append(arena, .{ .kind = .same, .text = a[i], .number = @intCast(i + 1) });
            i += 1;
            j += 1;
        } else if (i < a.len and (j == b.len or lcs[(i + 1) * w + j] >= lcs[i * w + j + 1])) {
            try out.append(arena, .{ .kind = .removed, .text = a[i], .number = @intCast(i + 1) });
            i += 1;
        } else {
            try out.append(arena, .{ .kind = .added, .text = b[j], .number = null });
            j += 1;
        }
    }
    return out.items;
}

/// Writes the changed lines with `context` unchanged lines around each run of changes, one
/// line each: `<indent><old line number> <-|+| > | <text>`. An added line has no number. A
/// `...` line separates two runs.
pub fn writeHunks(w: *Writer, all: []const Line, context: usize, indent: []const u8) !void {
    var max: u32 = 1;
    for (all) |l| max = @max(max, l.number orelse 0);
    const digits = std.fmt.count("{d}", .{max});
    var last_shown: ?usize = null;
    for (all, 0..) |l, i| {
        const lo = i -| context;
        const hi = @min(all.len, i + context + 1);
        var near = false;
        for (all[lo..hi]) |n| {
            if (n.kind != .same) near = true;
        }
        if (!near) continue;
        if (last_shown) |s| {
            if (s + 1 != i) try w.print("{s}...\n", .{indent});
        }
        last_shown = i;
        try writeLine(w, l, digits, indent);
    }
}

/// Writes the first change alone, as `writeHunks` writes lines: the first line its first run
/// of changes removes and the first it adds, then `and N more changed lines` for the rest. A
/// run of changes counts its longer side, so a line rewritten in place is one changed line.
/// A change a terminal doesn't show, a `\r` or spaces at the line's end, is named.
pub fn writeFirstChange(w: *Writer, all: []const Line, indent: []const u8) !void {
    var removed: ?Line = null;
    var added: ?Line = null;
    var changed: usize = 0;
    var run: [2]usize = .{ 0, 0 };
    for (all) |l| switch (l.kind) {
        .same => {
            changed += @max(run[0], run[1]);
            run = .{ 0, 0 };
        },
        .removed => {
            run[0] += 1;
            if (changed == 0) removed = removed orelse l;
        },
        .added => {
            run[1] += 1;
            if (changed == 0) added = added orelse l;
        },
    };
    changed += @max(run[0], run[1]);
    if (changed == 0) return;
    const digits = std.fmt.count("{d}", .{if (removed) |r| r.number.? else 1});
    if (removed) |r| try writeLine(w, r, digits, indent);
    if (added) |a| try writeLine(w, a, digits, indent);
    if (removed != null and added != null) {
        const old = removed.?.text;
        const new = added.?.text;
        if (old.len > new.len and std.mem.eql(u8, std.mem.trimEnd(u8, old, " \t\r"), new)) {
            const what = if (std.mem.eql(u8, old[new.len..], "\r")) "`\\r\\n` becomes `\\n`" else "trailing spaces are dropped";
            try w.print("{s}(only the line's end differs: {s})\n", .{ indent, what });
        }
    }
    if (changed > 1) try w.print("{s}and {d} more changed line{s}\n", .{ indent, changed - 1, if (changed == 2) "" else "s" });
}

/// One line as `writeHunks` writes it, its number right-aligned in `digits` columns.
fn writeLine(w: *Writer, l: Line, digits: usize, indent: []const u8) !void {
    const mark: u8 = switch (l.kind) {
        .same => ' ',
        .removed => '-',
        .added => '+',
    };
    try w.writeAll(indent);
    if (l.number) |n| {
        try w.print("{d: >[1]}", .{ n, digits });
    } else {
        try w.splatByteAll(' ', digits);
    }
    try w.print(" {c} |", .{mark});
    if (l.text.len > 0) try w.print(" {s}", .{l.text});
    try w.writeAll("\n");
}

test writeFirstChange {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    const before = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\n";
    const after = "a\nb\nc\nd\ne\nf\ng\nh\ni\nJ\nJ2\nk\nl\n";
    try writeFirstChange(&out.writer, try diff(arena, before, after), "  ");
    try std.testing.expectEqualStrings("  10 - | j\n     + | J\n  and 2 more changed lines\n", out.written());
    out.clearRetainingCapacity();
    try writeFirstChange(&out.writer, try diff(arena, "a\nb\nc\nd\n", "A\nB\nc\nD\n"), "  ");
    try std.testing.expectEqualStrings("  1 - | a\n    + | A\n  and 2 more changed lines\n", out.written());
    out.clearRetainingCapacity();
    try writeFirstChange(&out.writer, try diff(arena, "a\r\nb\r\n", "a\nb\n"), "  ");
    try std.testing.expectEqualStrings("  1 - | a\r\n    + | a\n  (only the line's end differs: `\\r\\n` becomes `\\n`)\n  and 1 more changed line\n", out.written());
    out.clearRetainingCapacity();
    try writeFirstChange(&out.writer, try diff(arena, "a \t\n", "a\n"), "  ");
    try std.testing.expectEqualStrings("  1 - | a \t\n    + | a\n  (only the line's end differs: trailing spaces are dropped)\n", out.written());
    out.clearRetainingCapacity();
    try writeFirstChange(&out.writer, try diff(arena, "a\n", "a\nb\n"), "  ");
    try std.testing.expectEqualStrings("    + | b\n", out.written());
    out.clearRetainingCapacity();
    try writeFirstChange(&out.writer, try diff(arena, "a\n", "a\n"), "  ");
    try std.testing.expectEqualStrings("", out.written());
}
