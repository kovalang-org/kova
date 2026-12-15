//! The map benchmark in Zig: N random u64 keys put into a hash map (std's default hash,
//! Wyhash), 2N lookups of which half miss, half of the keys removed, then every key looked up
//! again.
//!
//! The map is `std.AutoHashMapUnmanaged`, std's general-purpose hash map. The other one,
//! `std.array_hash_map.Auto`, which keeps its entries in insertion order, took twice the CPU
//! time here.

const std = @import("std");

const key_count = 2_000_000;

/// xorshift32, the generator every program of the benchmark shares.
const Xorshift = struct {
    state: u32 = 2463534242,

    fn next(self: *Xorshift) u32 {
        self.state ^= self.state << 13;
        self.state ^= self.state >> 17;
        self.state ^= self.state << 5;
        return self.state;
    }

    /// A u64 from two draws, the high half first.
    fn nextU64(self: *Xorshift) u64 {
        const high: u64 = self.next();
        return high << 32 | self.next();
    }
};

/// What the lookups found: how many hit, and the sum of their values.
const Tally = struct {
    hits: u64 = 0,
    found: u64 = 0,

    fn add(self: *Tally, value: ?u64) void {
        if (value) |v| {
            self.hits += 1;
            self.found += v;
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    var random: Xorshift = .{};
    const keys = try gpa.alloc(u64, key_count);
    defer gpa.free(keys);
    // Each key's value is its top 24 bits, so the sum of the values found stays exact in JS.
    // The map starts empty and grows, as in the other languages.
    var map: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    defer map.deinit(gpa);
    for (keys) |*key| {
        key.* = random.nextU64();
        try map.put(gpa, key.*, key.* >> 40);
    }

    // Every key, each followed by a fresh random one, which is almost surely not in the map.
    var tally: Tally = .{};
    for (keys) |key| {
        tally.add(map.get(key));
        tally.add(map.get(random.nextU64()));
    }

    // The keys at even positions go, and every key is looked for again.
    var i: usize = 0;
    while (i < keys.len) : (i += 2) {
        _ = map.remove(keys[i]);
    }
    for (keys) |key| {
        tally.add(map.get(key));
    }

    var stdout_buffer: [64]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("{d}\n", .{tally.hits + tally.found + map.count()});
    try stdout.flush();
}
