//! Reserve fragment-local read-only words and fill their code deltas after layout.
const std = @import("std");
const G = @import("../core/graph.zig");

const Table = struct { offset: usize, anchor: usize, targets: []const G.Block };
list: std.ArrayList(Table) = .empty,

const Tables = @This();

pub fn reserve(a: std.mem.Allocator, data: *std.ArrayList(u8), alignment: *u32, count: usize) !usize {
    alignment.* = @max(alignment.*, 4);
    const offset = std.mem.alignForward(usize, data.items.len, 4);
    try data.appendNTimes(a, 0, offset + count * 4 - data.items.len);
    return offset;
}

pub fn add(t: *Tables, a: std.mem.Allocator, offset: usize, anchor: usize, targets: []const G.Block) !void {
    try t.list.append(a, .{ .offset = offset, .anchor = anchor, .targets = targets });
}

pub fn patch(t: Tables, data: []u8, blocks: []const ?u32, addresses: []const usize) !void {
    for (t.list.items) |table| for (table.targets, 0..) |target, k| {
        const to = addresses[blocks[@backingInt(target)].?];
        const delta = @as(i64, @intCast(to)) - @as(i64, @intCast(table.anchor));
        const word = std.math.cast(i32, delta) orelse return error.Unsupported;
        std.mem.writeInt(i32, data[table.offset + k * 4 ..][0..4], word, .little);
    };
}
