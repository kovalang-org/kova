//! Disk budgets for disposable build caches, in logical bytes (not filesystem overhead).
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const day = 24 * 60 * 60 * std.time.ns_per_s;
pub const week = 7 * day;
const mib = 1024 * 1024;

const Cache = enum { objects, std_objects, store, deps, bodies };
const default_mib = 5120;
const shares = @typeInfo(Cache).@"enum".field_names.len;
pub const default_share = default_mib * mib / shares;

pub fn bytes(env: *const std.process.Environ.Map, _: Cache) u64 {
    const text = env.get("KOVA_CACHE_MIB") orelse return default_share;
    const total = std.fmt.parseInt(u32, text, 10) catch return default_share;
    return @as(u64, total) * mib / shares;
}

pub fn used(stat: Io.File.Stat) Io.Timestamp {
    const atime = stat.atime orelse stat.mtime;
    return if (atime.nanoseconds > stat.mtime.nanoseconds) atime else stat.mtime;
}

pub const Entry = struct {
    name: []const u8,
    size: u64,
    last: Io.Timestamp,

    pub fn less(_: void, x: Entry, y: Entry) bool {
        if (x.last.nanoseconds != y.last.nanoseconds) return x.last.nanoseconds < y.last.nanoseconds;
        return std.mem.lessThan(u8, x.name, y.name);
    }
};

/// Keep names only until the current sweep finishes.
pub const Entries = struct {
    items: std.ArrayList(Entry) = .empty,
    size: u64 = 0,

    pub fn add(e: *Entries, a: Allocator, name: []const u8, size: u64, last: Io.Timestamp) !void {
        try e.items.append(a, .{ .name = try a.dupe(u8, name), .size = size, .last = last });
        e.size +|= size;
    }

    /// Remove expired entries, then just enough of the least recently read to fit.
    /// A remover returns false if it cannot evict an entry (e.g. one in use).
    pub fn trim(e: Entries, io: Io, dir: Io.Dir, cap: u64, remove: *const fn (Io, Io.Dir, []const u8) bool) void {
        const now = Io.Timestamp.now(io, .real).nanoseconds;
        std.mem.sort(Entry, e.items.items, {}, Entry.less);
        var size = e.size;
        for (e.items.items) |item| {
            if (now - item.last.nanoseconds <= week and size <= cap) break;
            if (remove(io, dir, item.name)) size -= item.size;
        }
    }
};

test bytes {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(1024 * mib, bytes(&env, .deps));
    try std.testing.expectEqual(1024 * mib, bytes(&env, .store));
    try std.testing.expectEqual(1024 * mib, bytes(&env, .bodies));
    try env.put("KOVA_CACHE_MIB", "5");
    try std.testing.expectEqual(mib, bytes(&env, .std_objects));
    try std.testing.expectEqual(mib, bytes(&env, .store));
    try env.put("KOVA_CACHE_MIB", "-5");
    try std.testing.expectEqual(1024 * mib, bytes(&env, .objects));
}
