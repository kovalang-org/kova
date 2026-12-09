//! A document pretty printer in the style of Wadler and Prettier. A document is text with
//! groups, indents and places where a line may break. A group is printed flat, on one line,
//! if all of it and what follows it up to the next line break fits in the width. Otherwise
//! its breaks become newlines, and each group inside it is decided the same way.

const std = @import("std");
const lexer = @import("lexer.zig");
const Allocator = std.mem.Allocator;

pub const indent_width = 4;

/// Child runs borrow their storage. Build each run before attaching it to a document,
/// then keep it unchanged and alive until the printer returns.
pub const Doc = union(enum) {
    text: []const u8,
    /// Rebase only the common prefix of a fenced string, never its content.
    fenced: *const Fenced,
    list: []const Doc,
    /// Printed flat if it fits, otherwise broken.
    group: []const Doc,
    /// A group that holds a block, printed flat if what it prints up to its first block
    /// fits: a call whose last argument is an anonymous function, its header on the call's
    /// line and its block below.
    head: []const Doc,
    /// Lines that break inside it start one indent deeper.
    indent: []const Doc,
    /// Lines that break inside it start at the indentation of the line it starts on, not
    /// at the enclosing indent, so a block's `}` lines up with the line of its `{`. It is
    /// always broken, so each group inside it is decided on its own, also in a flat `head`.
    from_line: []const Doc,
    /// A space when flat, a newline when broken.
    line,
    /// Nothing when flat, a newline when broken.
    softline,
    /// Always a newline. A group that holds one can't be flat.
    hardline,
    /// An empty line. Only between statements, where nothing is flat.
    blank,
    /// Text printed only when the enclosing group is broken, such as the parentheses a
    /// `let` value gets when it doesn't fit.
    if_break: []const u8,
    /// A `//` comment. It follows code on its line after two spaces, or starts a line, and
    /// a newline always follows it. It doesn't count toward the width, and a group that
    /// holds one can't be flat.
    comment: []const u8,

    pub const empty: Doc = .{ .list = &.{} };

    // Keep the uncommon fenced-string metadata out of every document node.
    pub const Fenced = struct { text: []const u8, first_break: usize, prefix: []const u8 };
};

const Mode = enum { flat, broken };

/// A nonempty run of documents left to print, in order, at `indent` in `mode`.
/// Consuming it advances this slice without changing the documents.
const Cmd = struct {
    indent: u32,
    mode: Mode,
    docs: []const Doc,
};

const Next = struct { indent: u32, mode: Mode, doc: *const Doc };

/// Prints `root` in `width` columns. Outside strings no line has trailing spaces,
/// and the text ends after the last newline the document asks for.
pub fn print(arena: Allocator, root: Doc, width: u32) ![]const u8 {
    var p: Printer = .{ .arena = arena, .width = width };
    try p.write(root);
    return p.out.items;
}

pub const Printer = struct {
    arena: Allocator,
    width: u32,
    out: std.ArrayList(u8) = .empty,
    cmds: std.ArrayList(Cmd) = .empty,
    /// Scratch space for `fits`.
    scratch: std.ArrayList(Cmd) = .empty,
    /// Nothing is printed on the current line yet. Its indentation is written with the
    /// first text on it, so an empty line has none.
    at_line_start: bool = true,
    /// The indentation of the current line.
    line_indent: u32 = 0,
    col: u32 = 0,

    /// Appends a document to the output. Parts of a larger document can be written
    /// separately after an unconditional top-level break: `fits` can't look past it.
    /// The printer keeps its line state, but does not retain the document, even on error.
    /// An error may leave partial output.
    pub fn write(p: *Printer, root: Doc) !void {
        errdefer p.cmds.clearRetainingCapacity();
        try p.push(&p.cmds, .{ .indent = 0, .mode = .broken, .docs = (&root)[0..1] });
        while (next(&p.cmds)) |n| try p.step(n.indent, n.mode, n.doc);
    }

    fn push(p: *Printer, stack: *std.ArrayList(Cmd), c: Cmd) !void {
        if (c.docs.len != 0) try stack.append(p.arena, c);
    }

    /// Takes the next document off `stack`, with its run's indent and mode.
    fn next(stack: *std.ArrayList(Cmd)) ?Next {
        const top = if (stack.items.len == 0) return null else &stack.items[stack.items.len - 1];
        const n: Next = .{ .indent = top.indent, .mode = top.mode, .doc = &top.docs[0] };
        top.docs = top.docs[1..];
        if (top.docs.len == 0) stack.items.len -= 1;
        return n;
    }

    fn step(p: *Printer, indent: u32, mode: Mode, doc: *const Doc) !void {
        switch (doc.*) {
            .text => |s| try p.text(s),
            .fenced => |s| {
                const in = p.line_indent + indent_width;
                try p.text(s.text[0..s.first_break]);
                var lines = std.mem.splitScalar(u8, s.text[s.first_break + 1 ..], '\n');
                while (lines.next()) |line| {
                    try p.out.append(p.arena, '\n');
                    const content = if (lines.index != null and std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
                    const skip = lexer.stringLinePrefix(content, s.prefix).?;
                    if (skip < content.len) try p.out.appendNTimes(p.arena, ' ', in);
                    try p.out.appendSlice(p.arena, line[skip..]);
                    p.col = in + @as(u32, @intCast(content.len - skip));
                }
                p.line_indent = in;
            },
            .list => |l| try p.push(&p.cmds, .{ .indent = indent, .mode = mode, .docs = l }),
            .indent => |d| try p.push(&p.cmds, .{ .indent = indent + indent_width, .mode = mode, .docs = d }),
            .from_line => |d| try p.push(&p.cmds, .{ .indent = p.line_indent, .mode = .broken, .docs = d }),
            .group, .head => |d| {
                const inner: Mode = if (mode == .flat or try p.fits(d, doc.* == .head)) .flat else .broken;
                try p.push(&p.cmds, .{ .indent = indent, .mode = inner, .docs = d });
            },
            .line => if (mode == .flat) try p.text(" ") else try p.newline(indent),
            .softline => if (mode == .broken) try p.newline(indent),
            .hardline => try p.newline(indent),
            .blank => {
                try p.newline(p.line_indent);
                try p.out.append(p.arena, '\n');
            },
            .if_break => |s| if (mode == .broken) try p.text(s),
            .comment => |s| {
                if (!p.at_line_start) {
                    // Two spaces, also after a space, such as after a keyword that a comment follows.
                    while (p.col > p.line_indent and p.out.items[p.out.items.len - 1] == ' ') {
                        p.out.items.len -= 1;
                        p.col -= 1;
                    }
                    try p.text("  ");
                }
                try p.text(s);
                try p.newline(indent);
            },
        }
    }

    fn text(p: *Printer, s: []const u8) !void {
        if (p.at_line_start) {
            try p.out.appendNTimes(p.arena, ' ', p.line_indent);
            p.col = p.line_indent;
            p.at_line_start = false;
        }
        try p.out.appendSlice(p.arena, s);
        p.col += @intCast(s.len);
    }

    /// Ends the current line, unless nothing is on it yet. Either way the next text is
    /// indented by `indent`.
    fn newline(p: *Printer, indent: u32) !void {
        if (!p.at_line_start) {
            // A space before a break, such as after an operator that a comment follows.
            while (p.out.items.len > 0 and p.out.items[p.out.items.len - 1] == ' ') p.out.items.len -= 1;
            try p.out.append(p.arena, '\n');
        }
        p.at_line_start = true;
        p.line_indent = indent;
    }

    /// Whether `doc`, printed flat, and what follows it up to the next line break fit in
    /// the rest of the current line; for a `head`, up to its first block, so a comment in
    /// its header breaks it.
    fn fits(p: *Printer, docs: []const Doc, head: bool) !bool {
        const col = if (p.at_line_start) p.line_indent else p.col;
        var room: i64 = @as(i64, p.width) - col;
        var rest = p.cmds.items.len;
        defer p.scratch.clearRetainingCapacity();
        try p.push(&p.scratch, .{ .indent = 0, .mode = .flat, .docs = docs });
        while (true) {
            const c = next(&p.scratch) orelse {
                if (rest == 0) return true;
                rest -= 1;
                try p.push(&p.scratch, p.cmds.items[rest]);
                continue;
            };
            switch (c.doc.*) {
                .text => |s| room -= @intCast(s.len),
                .fenced => |s| return room >= s.first_break,
                // A `head` fits up to its block, which starts with `{`.
                .from_line => |d| if (head) return room >= 1 else try p.push(&p.scratch, .{ .indent = 0, .mode = c.mode, .docs = d }),
                .list, .group, .head, .indent => |d| try p.push(&p.scratch, .{ .indent = 0, .mode = c.mode, .docs = d }),
                .line => if (c.mode == .broken) return true else {
                    room -= 1;
                },
                .softline, .blank => if (c.mode == .broken) return true,
                // A hard break ends the line when broken, and can't be flat.
                .hardline => return c.mode == .broken,
                .comment => return c.mode == .broken,
                .if_break => |s| if (c.mode == .broken) {
                    room -= @intCast(s.len);
                },
            }
            if (room < 0) return false;
        }
    }
};

test "a group breaks only when it doesn't fit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc: Doc = .{ .group = &.{ .{ .text = "f(" }, .{ .indent = &.{ .softline, .{ .text = "a," }, .line, .{ .text = "b" } } }, .softline, .{ .text = ")" } } };
    try std.testing.expectEqualStrings("f(a, b)", try print(a, doc, 7));
    try std.testing.expectEqualStrings("f(\n    a,\n    b\n)", try print(a, doc, 6));
    const with_comment: Doc = .{ .list = &.{ .{ .group = &.{ .{ .text = "x" }, .line, .{ .comment = "// c" }, .{ .text = "y" } } }, .hardline } };
    try std.testing.expectEqualStrings("x\n// c\ny\n", try print(a, with_comment, 100));
    const after_space: Doc = .{ .list = &.{ .{ .text = "x:" }, .{ .text = " " }, .{ .comment = "// c" }, .{ .text = "y" } } };
    try std.testing.expectEqualStrings("x:  // c\ny", try print(a, after_space, 100));
}

test "a group sees pending runs without consuming them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args: Doc = .{ .indent = &.{ .softline, .{ .text = "x()" }, Doc.empty, .{ .if_break = "," } } };
    const call: Doc = .{ .group = &.{ .{ .text = "f(" }, args, .softline, .{ .text = ")" } } };
    const root: Doc = .{ .list = &.{
        .{ .list = &.{ call, Doc.empty, .{ .text = "+tail" } } },
        .{ .comment = "// ends the line" },
        call,
        .hardline,
    } };
    try std.testing.expectEqualStrings("f(x())+tail  // ends the line\nf(x())\n", try print(a, root, 11));
    try std.testing.expectEqualStrings("f(\n    x(),\n)+tail  // ends the line\nf(x())\n", try print(a, root, 10));
}

test "a failed write leaves no pending documents" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Allow the command stack to allocate, but fail the first attempt to write text.
    var failing: std.testing.FailingAllocator = .init(arena.allocator(), .{ .fail_index = 1 });
    var p: Printer = .{ .arena = failing.allocator(), .width = 80 };
    var docs = [_]Doc{ .{ .text = "first" }, .{ .text = "second" } };
    try std.testing.expectError(error.OutOfMemory, p.write(.{ .list = &docs }));

    docs[1] = .{ .text = "recycled" };
    failing.fail_index = std.math.maxInt(usize);
    try p.write(.{ .text = "retry" });
    try std.testing.expectEqualStrings("retry", p.out.items);
}

test "allocation failure during fitting discards both stacks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var failing: std.testing.FailingAllocator = .init(arena.allocator(), .{});
    var p: Printer = .{ .arena = failing.allocator(), .width = 80 };
    try p.cmds.ensureTotalCapacityPrecise(p.arena, 1);
    try p.scratch.ensureTotalCapacityPrecise(p.arena, 1);
    // Fitting must grow the scratch stack while both stacks still have pending work.
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    const nested: Doc = .{ .list = &.{.{ .text = "nested" }} };
    const docs = [_]Doc{ .{ .group = &.{ nested, .line } }, .{ .text = "suffix" } };
    try std.testing.expectError(error.OutOfMemory, p.write(.{ .list = &docs }));
    try std.testing.expectEqual(0, p.cmds.items.len);
    try std.testing.expectEqual(0, p.scratch.items.len);
}
