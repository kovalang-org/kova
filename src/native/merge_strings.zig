//! Liveness and offset translation for a read-only sequence of terminated
//! strings. Offsets stay input-relative until all incoming edges are known.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Pieces = @This();

const Piece = struct { end: usize, output: ?usize = null };
items: []Piece,

pub fn split(a: Allocator, bytes: []const u8, unit: usize) !?Pieces {
    if (bytes.len == 0 or unit == 0 or bytes.len % unit != 0) return null;
    var items: std.ArrayList(Piece) = .empty;
    var cursor: usize = 0;
    while (cursor < bytes.len) {
        cursor += unit;
        if (std.mem.allEqual(u8, bytes[cursor - unit .. cursor], 0)) try items.append(a, .{ .end = cursor });
    }
    if (items.items.len == 0 or items.items[items.items.len - 1].end != bytes.len) return null;
    return .{ .items = items.items };
}

fn containing(p: Pieces, offset: usize) usize {
    var lo: usize = 0;
    var hi = p.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (offset < p.items[mid].end) hi = mid else lo = mid + 1;
    }
    return lo;
}

fn start(p: Pieces, i: usize) usize {
    return if (i == 0) 0 else p.items[i - 1].end;
}

pub fn retain(p: Pieces, first: usize, last: usize) void {
    for (p.items[p.containing(first) .. p.containing(last) + 1]) |*piece| piece.output = 0;
}

pub fn pack(p: Pieces, alignment: usize) usize {
    var size: usize = 0;
    for (p.items, 0..) |*piece, i| {
        if (piece.output == null) continue;
        const begin = p.start(i);
        // Preserve the original alignment residue of each byte. This never
        // grows the section and leaves adjacent live pieces contiguous.
        size += (begin -% size) & (alignment - 1);
        piece.output = size;
        size += piece.end - begin;
    }
    return size;
}

pub fn translate(p: Pieces, offset: usize) usize {
    const i = p.containing(offset);
    return p.items[i].output.? + offset - p.start(i);
}

/// A retained symbol must describe a contiguous range of live pieces.
pub fn symbolOffset(p: Pieces, offset: usize, size: usize) ?usize {
    const first = p.containing(offset);
    if (first == p.items.len or p.items[first].output == null) return null;
    if (size != 0) {
        const last = p.containing(offset + size - 1);
        for (p.items[first .. last + 1]) |piece| if (piece.output == null) return null;
    }
    return p.translate(offset);
}

pub fn copy(p: Pieces, out: []u8, bytes: []const u8) void {
    for (p.items, 0..) |piece, i| if (piece.output) |offset| {
        const string = bytes[p.start(i)..piece.end];
        @memcpy(out[offset..][0..string.len], string);
    };
}

test "wide strings split only on aligned zero code units and retain original alignment" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = "d\x00e\x00a\x00d\x00\x00\x00\x00\x00a\x00b\x00\x00\x00c\x00\x00\x00";
    const pieces = (try split(a, bytes, 2)).?;
    try t.expectEqual(4, pieces.items.len);
    pieces.retain(14, 15);
    try t.expectEqual(6, pieces.pack(4));
    try t.expectEqual(2, pieces.translate(14));
    var out: [6]u8 = @splat(0);
    pieces.copy(&out, bytes[0..]);
    try t.expectEqualSlices(u8, "a\x00b\x00\x00\x00", &out);
    try t.expectEqual(null, try split(a, "x\x00y\x00", 2));
}
