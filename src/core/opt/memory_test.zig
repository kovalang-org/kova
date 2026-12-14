//! Graph fixtures for the memory pass's table: what a write takes out of
//! it, which a program shows only when a stale entry happens to be read.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const V = @import("../values.zig");
const Verify = @import("../verify.zig");
const Memory = @import("memory.zig");
const A = std.mem.Allocator;

/// The body after the pass, or the input when the pass changed nothing.
fn run(a: A, g: *G.Graph, result: G.Value) !G.Graph {
    g.end(.{ .ret = result });
    var fault: Ix.Fault = .{};
    var ix = try Ix.build(a, g, &fault);
    var counts: Memory.Counts = .{};
    const out = (try Memory.run(a, &ix, {}, false, &counts)) orelse return g.*;
    try Verify.body(&out, &.{}, &.{}, 0, 0, 0);
    return out;
}

/// The returned value is not a constant: the load it was stayed a load.
fn returnsLoad(g: *const G.Graph) !void {
    for (g.blocks.items) |b| if (b.term) |t| switch (t) {
        .ret => |v| {
            const value = v orelse continue;
            for (g.insts.items) |row| if (row.result == value) {
                try std.testing.expect(row.op == .load);
            };
        },
        else => {},
    };
}

const Fixture = struct {
    g: G.Graph,

    fn init(a: A, params: []const G.Ty) !Fixture {
        return .{ .g = try G.Graph.init(a, .{ .params = params, .result = G.word }) };
    }

    fn slot(f: *Fixture, bytes: u32) !G.Value {
        return f.g.emit(.ptr, .{ .slot_addr = try f.g.slot(bytes, 8) });
    }

    fn at(f: *Fixture, base: G.Value, offset: u64) !G.Value {
        return if (offset == 0) base else V.itemAddress(&f.g, base, offset);
    }

    fn fill(f: *Fixture, dest: G.Value, bytes: u32, byte: G.Value) !void {
        try f.g.effect(.{ .mem_fill = .{ .dest = dest, .bytes = bytes, .byte = byte } });
    }

    /// A copy as one instruction: lowering would copy a few words lane by
    /// lane.
    fn copy(f: *Fixture, dest: G.Value, src: G.Value, bytes: u32) !void {
        try f.g.effect(.{ .mem_copy = .{ .dest = dest, .src = src, .bytes = bytes } });
    }

    fn zero(f: *Fixture) !G.Value {
        return f.g.emit(G.status, .{ .iconst = 0 });
    }
};

test "a write that leaves no entry of its own takes out the part of a fill it overlaps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Parameters: the byte of a fill the pass can't read, and storage a
    // copy keeps the slot in memory by.
    var f = try Fixture.init(a, &.{ G.status, .ptr });
    const byte: G.Value = @fromBackingInt(0);
    const out: G.Value = @fromBackingInt(1);
    const s = try f.slot(16);
    try f.fill(s, 16, try f.zero());
    // Its own entry would cover it; a byte unknown here leaves none.
    try f.fill(try f.at(s, 8), 8, byte);
    const read = try V.read(&f.g, G.word, try f.at(s, 8));
    try f.copy(out, s, 16);
    try returnsLoad(&(try run(a, &f.g, read)));
}

test "a copy its source's write takes out also takes out the fill it shadowed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try Fixture.init(a, &.{ .ptr, .ptr });
    const source: G.Value = @fromBackingInt(0);
    const out: G.Value = @fromBackingInt(1);
    const s = try f.slot(16);
    try f.fill(s, 16, try f.zero());
    try f.copy(s, source, 8);
    // The source changes: the copy no longer tells the slot's bytes, and
    // the fill under it never did.
    try V.write(&f.g, source, try f.g.emit(G.word, .{ .iconst = 5 }));
    const read = try V.read(&f.g, G.word, s);
    try f.copy(out, s, 16);
    try returnsLoad(&(try run(a, &f.g, read)));
}

test "an entry forgotten past the scope is taken out, so a join can't take it back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try Fixture.init(a, &.{ .bool_, .ptr, G.word });
    const cond: G.Value = @fromBackingInt(0);
    const out: G.Value = @fromBackingInt(1);
    const x: G.Value = @fromBackingInt(2);
    const s = try f.slot(8);
    const t = try f.slot(64 * 8);
    try f.fill(s, 8, try f.zero());
    // Fill the scope: the next entry forgets the fill.
    for (0..63) |i| try V.write(&f.g, try f.at(t, i * 8), x);
    const left = try f.g.block();
    const right = try f.g.block();
    const join = try f.g.block();
    f.g.end(.{ .branch = .{ .cond = cond, .yes = left, .no = right } });
    f.g.begin(left);
    try V.write(&f.g, try f.at(t, 63 * 8), x);
    // The fill is out of scope here, so this write logs no kill of it.
    try V.write(&f.g, s, x);
    f.g.end(.{ .jump = .{ .to = join } });
    f.g.begin(right);
    f.g.end(.{ .jump = .{ .to = join } });
    f.g.begin(join);
    const read = try V.read(&f.g, G.word, s);
    try f.copy(out, s, 8);
    try f.copy(try f.at(out, 8), t, 64 * 8);
    try returnsLoad(&(try run(a, &f.g, read)));
}

test "a store a read can't take at its width shadows the fill under it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fixture = .{ .g = try G.Graph.init(a, .{ .params = &.{ .bool_, .ptr }, .result = G.status }) };
    const flag: G.Value = @fromBackingInt(0);
    const out: G.Value = @fromBackingInt(1);
    const s = try f.slot(8);
    try f.fill(s, 8, try f.zero());
    // A bool's byte, read back as a byte: no part of the bool to take,
    // and the fill under it no longer tells that byte.
    try V.write(&f.g, s, flag);
    const read = try f.g.emit(G.status, .{ .load = .{ .pointer = s } });
    try f.copy(out, s, 8);
    try returnsLoad(&(try run(a, &f.g, read)));
}

test "a load's record past a join leaves the copy under it read from its source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try Fixture.init(a, &.{ .bool_, G.status });
    const cond: G.Value = @fromBackingInt(0);
    const byte: G.Value = @fromBackingInt(1);
    const t = try f.slot(8);
    const s = try f.slot(8);
    // Bytes the pass doesn't know, so the copy stays a copy.
    try f.fill(t, 8, byte);
    try f.copy(s, t, 8);
    const before = try V.read(&f.g, G.word, s);
    const left = try f.g.block();
    const right = try f.g.block();
    const join = try f.g.block();
    f.g.end(.{ .branch = .{ .cond = cond, .yes = left, .no = right } });
    f.g.begin(left);
    f.g.end(.{ .jump = .{ .to = join } });
    f.g.begin(right);
    f.g.end(.{ .jump = .{ .to = join } });
    f.g.begin(join);
    // The record of `before` is a value past the join, which no load
    // takes; the copy under it still says what `s` holds.
    const after = try V.read(&f.g, G.word, s);
    const sum = try f.g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ before, after } } });
    const out = try run(a, &f.g, sum);
    for (out.insts.items) |row| try std.testing.expect(row.op != .mem_copy);
}

test "a write in an irreducible region is taken out at the joins it reaches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try Fixture.init(a, &.{ .bool_, .ptr, G.word });
    const cond: G.Value = @fromBackingInt(0);
    const out: G.Value = @fromBackingInt(1);
    const x: G.Value = @fromBackingInt(2);
    const s = try f.slot(8);
    try f.fill(s, 8, try f.zero());
    // Two blocks, each entered from the entry and from the other: the one
    // walked first starts with an empty table and writes `s` unseen.
    const left = try f.g.block();
    const right = try f.g.block();
    const exit = try f.g.block();
    f.g.end(.{ .branch = .{ .cond = cond, .yes = left, .no = right } });
    for ([_]G.Block{ left, right }, [_]G.Block{ right, left }, [_]u64{ 8, 16 }) |b, other, at| {
        f.g.begin(b);
        try V.write(&f.g, try f.at(out, at), try V.read(&f.g, G.word, s));
        try V.write(&f.g, s, x);
        f.g.end(.{ .branch = .{ .cond = cond, .yes = other, .no = exit } });
    }
    f.g.begin(exit);
    try f.copy(out, s, 8);
    const g = try run(a, &f.g, x);
    // Each block's read of `s` stays a read: the other block may have
    // written it.
    var reads: u32 = 0;
    for (g.insts.items) |row| if (row.op == .load) {
        reads += 1;
    };
    try std.testing.expectEqual(2, reads);
}

test "an absent optional's fill in a slot promotion left without a copy narrows to its tag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A spliced `?{ x, y }` with its tag word at 16: the present arm
    // writes its lanes, the absent one zero-fills the whole home. Threading
    // has split the tag test, so the absent path reads only the tag. No
    // copy is left: the slot stays in memory as promotion's join budget
    // left it.
    var f = try Fixture.init(a, &.{ .bool_, G.word });
    const cond: G.Value = @fromBackingInt(0);
    const x: G.Value = @fromBackingInt(1);
    const s = try f.slot(24);
    const present = try f.g.block();
    const absent = try f.g.block();
    f.g.end(.{ .branch = .{ .cond = cond, .yes = present, .no = absent } });
    f.g.begin(present);
    try V.write(&f.g, s, x);
    try V.write(&f.g, try f.at(s, 8), x);
    try V.write(&f.g, try f.at(s, 16), try f.g.emit(G.word, .{ .iconst = 1 }));
    const lane = try V.read(&f.g, G.word, try f.at(s, 8));
    f.g.end(.{ .ret = lane });
    f.g.begin(absent);
    try f.fill(s, 24, try f.zero());
    const tag = try V.read(&f.g, G.word, try f.at(s, 16));
    f.g.end(.{ .ret = tag });
    try std.testing.expect(Memory.hasFill(&f.g));
    var fault: Ix.Fault = .{};
    var ix = try Ix.build(a, &f.g, &fault);
    var counts: Memory.Counts = .{};
    const out = (try Memory.deadWrites(a, &ix, &counts)).?;
    try Verify.body(&out, &.{}, &.{}, 0, 0, 0);
    try std.testing.expectEqual(1, counts.narrowed);
    for (out.insts.items) |row| if (row.op == .mem_fill) {
        try std.testing.expectEqual(8, row.op.mem_fill.bytes);
    };
}

test "a fill read through a projection deeper than its offset is followed keeps the bytes read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The read at 16 goes through more zero offsets than `slotOffset`
    // follows, so its offset is unknown: taking it as 0 would narrow the
    // fill to bytes 0..8 and leave 16..24 unwritten.
    var f = try Fixture.init(a, &.{});
    const s = try f.slot(24);
    try f.fill(s, 24, try f.zero());
    var deep = try f.at(s, 16);
    for (0..20) |_| deep = try f.g.emit(.ptr, .{ .ptr_add = .{ deep, try f.g.emit(G.word, .{ .iconst = 0 }) } });
    const lane = try V.read(&f.g, G.word, deep);
    f.g.end(.{ .ret = lane });
    try std.testing.expect(Memory.hasFill(&f.g));
    var fault: Ix.Fault = .{};
    var ix = try Ix.build(a, &f.g, &fault);
    var counts: Memory.Counts = .{};
    const out = (try Memory.deadWrites(a, &ix, &counts)) orelse return;
    try Verify.body(&out, &.{}, &.{}, 0, 0, 0);
    for (out.insts.items) |row| if (row.op == .mem_fill) {
        try std.testing.expectEqual(24, row.op.mem_fill.bytes);
    };
}
