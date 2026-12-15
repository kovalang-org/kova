//! Sort records by score, then id, with `std.mem.sortUnstable` and a comparison function.

const std = @import("std");

const count = 10_000_000;
const scores = 1_000_000;

/// A record to sort: its place in the input, and a score with many ties.
const Record = struct {
    id: u32,
    score: u32,

    fn lessThan(_: void, a: Record, b: Record) bool {
        if (a.score != b.score) return a.score < b.score;
        return a.id < b.id;
    }
};

/// Marsaglia's xorshift32: the same numbers, from the same seed, in every language.
const Xorshift32 = struct {
    state: u32,

    fn next(self: *Xorshift32) u32 {
        self.state ^= self.state << 13;
        self.state ^= self.state >> 17;
        self.state ^= self.state << 5;
        return self.state;
    }
};

/// A polynomial hash of the ids in slice order, modulo a prime: below 2^53.
fn checksum(records: []const Record) u64 {
    var hash: u64 = 0;
    for (records) |r| {
        hash = (hash * 31 + r.id) % 1_000_000_007;
    }
    return hash;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    var random: Xorshift32 = .{ .state = 2463534242 };
    const records = try gpa.alloc(Record, count);
    defer gpa.free(records);
    for (records, 0..) |*r, id| {
        r.* = .{ .id = @intCast(id), .score = random.next() % scores };
    }
    // A total order, so an unstable sort gives the same order as a stable one.
    std.mem.sortUnstable(Record, records, {}, Record.lessThan);

    var stdout_buffer: [64]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("{d}\n", .{checksum(records)});
    try stdout.flush();
}
