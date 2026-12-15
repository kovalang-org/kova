//! LRU cache benchmark: a hash map from key to a node's index, the nodes a doubly linked list
//! in an array list, most recently used at the head.
//!
//! The map is `std.array_hash_map.Auto`, not `std.AutoHashMapUnmanaged`, std's other hash map:
//! that one leaves a tombstone in each slot it removes a key from, and only a rehash, which
//! growing does, clears them. Every eviction here removes a key while the size stays at the
//! capacity, so the map never grows, tombstones take over its free slots, and a lookup that
//! misses probes ever longer runs of them; that form took about seven times the CPU time.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// A cache of at most `capacity` entries that evicts the least recently used.
const Lru = struct {
    nodes: std.ArrayList(Node),
    index: std.array_hash_map.Auto(u64, usize),
    head: ?usize = null, // most recently used
    tail: ?usize = null, // least recently used
    capacity: usize,

    const Node = struct {
        key: u64,
        value: u64,
        prev: ?usize = null,
        next: ?usize = null,
    };

    fn init(gpa: Allocator, capacity: usize) !Lru {
        var nodes: std.ArrayList(Node) = try .initCapacity(gpa, capacity);
        errdefer nodes.deinit(gpa);
        var index: std.array_hash_map.Auto(u64, usize) = .empty;
        try index.ensureTotalCapacity(gpa, capacity);
        return .{ .nodes = nodes, .index = index, .capacity = capacity };
    }

    fn deinit(self: *Lru, gpa: Allocator) void {
        self.nodes.deinit(gpa);
        self.index.deinit(gpa);
    }

    fn len(self: Lru) usize {
        return self.nodes.items.len;
    }

    /// The value of `key`, which becomes the most recently used.
    fn get(self: *Lru, key: u64) ?u64 {
        const i = self.index.get(key) orelse return null;
        self.moveToFront(i);
        return self.nodes.items[i].value;
    }

    /// Sets the value of `key`; when the cache is full, a new key takes the slot of the least
    /// recently used.
    fn put(self: *Lru, gpa: Allocator, key: u64, value: u64) !void {
        if (self.index.get(key)) |i| {
            self.nodes.items[i].value = value;
            self.moveToFront(i);
            return;
        }
        const i = if (self.nodes.items.len < self.capacity) blk: {
            try self.nodes.append(gpa, .{ .key = key, .value = value });
            break :blk self.nodes.items.len - 1;
        } else blk: {
            const last = self.tail.?;
            self.unlink(last);
            _ = self.index.swapRemove(self.nodes.items[last].key);
            self.nodes.items[last] = .{ .key = key, .value = value };
            break :blk last;
        };
        try self.index.put(gpa, key, i);
        self.pushFront(i);
    }

    fn moveToFront(self: *Lru, i: usize) void {
        if (self.head != i) {
            self.unlink(i);
            self.pushFront(i);
        }
    }

    fn unlink(self: *Lru, i: usize) void {
        const node = self.nodes.items[i];
        if (node.prev) |p| self.nodes.items[p].next = node.next else self.head = node.next;
        if (node.next) |n| self.nodes.items[n].prev = node.prev else self.tail = node.prev;
    }

    fn pushFront(self: *Lru, i: usize) void {
        self.nodes.items[i].prev = null;
        self.nodes.items[i].next = self.head;
        if (self.head) |h| self.nodes.items[h].prev = i else self.tail = i;
        self.head = i;
    }
};

/// The suite's generator.
const Xorshift32 = struct {
    state: u32,

    fn next(self: *Xorshift32) u32 {
        self.state ^= self.state << 13;
        self.state ^= self.state >> 17;
        self.state ^= self.state << 5;
        return self.state;
    }
};

/// 10 million operations on a cache of 100,000: 70% gets, 30% puts, keys uniform below
/// 200,000. Each operation draws its key, then its kind; a put stores the operation's number.
/// Checksum: hits + sum of the values found + entries left.
pub fn main(init: std.process.Init) !void {
    const capacity = 100_000;
    const keys = 200_000;
    const ops = 10_000_000;
    const gpa = std.heap.smp_allocator;
    var prng: Xorshift32 = .{ .state = 2463534242 };
    var cache: Lru = try .init(gpa, capacity);
    defer cache.deinit(gpa);
    var hits: u64 = 0;
    var found: u64 = 0;
    for (0..ops) |i| {
        const key: u64 = prng.next() % keys;
        if (prng.next() % 10 < 7) {
            if (cache.get(key)) |v| {
                hits += 1;
                found += v;
            }
        } else {
            try cache.put(gpa, key, i);
        }
    }

    var stdout_buffer: [64]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("{d}\n", .{hits + found + cache.len()});
    try stdout.flush();
}
