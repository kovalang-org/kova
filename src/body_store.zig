//! Optional, machine-wide store for immutable per-body results. The caller keys
//! every input, including the compiler identity. One handle per thread and build.
const std = @import("std");
const quota = @import("cache_quota.zig");
const linked = @import("cache_options").body_store;
const c = if (linked) @import("kstash_c") else struct {};

pub const Key = @import("store.zig").Key;
pub const KeyBuilder = @import("store.zig").BodyKeyBuilder;
pub const miss: u32 = std.math.maxInt(u32);
pub const max_value = (1 << 20) - 1;
const min_budget = 1 << 20;
const max_budget = 64 << 30;

comptime {
    if (linked) {
        std.debug.assert(miss == c.KSTASH_MISS);
        std.debug.assert(max_value == c.KSTASH_MAX_VALUE);
    }
}

pub const Stats = struct {
    gets: u64 = 0,
    hits: u64 = 0,
    misses: u64 = 0,
    verify_failures: u64 = 0,
    written: u64 = 0,
    present: u64 = 0,
    too_large: u64 = 0,
    dropped: u64 = 0,
    lock_wait_ns: u64 = 0,
    bytes_written: u64 = 0,
};

/// Don't copy an open store. After fork, open a new one in the child; never
/// use or close the inherited handle. A disabled store answers only misses.
pub const Store = struct {
    handle: if (linked) ?*c.Kstash else ?*anyopaque = null,
    verify: bool = false,
    /// File lookups are separate from the per-body hit counts.
    spans: Stats = .{},

    /// `fresh` is the command's --no-cache. Explicit opt-out wins over verification.
    pub fn forBuild(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, fresh: bool) Store {
        if (!linked or fresh) return .{};
        const flag = env.get("KOVA_CACHE") orelse "";
        const verify = std.mem.eql(u8, env.get("KOVA_CACHE_VERIFY") orelse "", "1");
        if (std.mem.eql(u8, flag, "0") or (!verify and !std.mem.eql(u8, flag, "1"))) return .{};
        const budget = quota.bytes(env, .bodies);
        if (budget < min_budget) return .{};
        // The case runner links each case's directory to the shared one. Give
        // kstash the directory itself, not a path through a link.
        const path = (@import("deps.zig").cacheDir(arena, io, env, "bodies") catch null) orelse return .{};
        const root = std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch return .{};
        var store = open(root, budget);
        store.verify = verify;
        return store;
    }

    pub fn open(path: []const u8, budget: u64) Store {
        // Zero at the C boundary would select the library's default budget.
        if (!linked or budget < min_budget) return .{};
        var status: i32 = undefined;
        return .{ .handle = c.kstash_open(path.ptr, path.len, .{
            .budget = @min(budget, max_budget),
            .lock_timeout_ms = 50,
            .flags = 0,
        }, &status) };
    }

    pub fn close(s: *Store) void {
        if (linked) c.kstash_close(s.handle);
        s.* = .{};
    }

    /// Answers a prefix of keys, misses included. For that prefix lens[i] is
    /// `miss` or the length (possibly zero) in out, packed in key order. Consume
    /// it before asking for the suffix. Use separate buffers, at least one
    /// lens slot per key and max_value bytes of output to guarantee progress.
    /// With less space, zero answers means retry with a larger buffer. In verify
    /// mode recompute(i) must produce fresh bytes for keys[i] without using out.
    pub fn getMany(s: *Store, keys: []const Key, out: []u8, lens: []u32, verifier: anytype) !usize {
        const count = s.read(keys, out, lens);
        if (!s.verify) return count;
        var offset: usize = 0;
        for (lens[0..count], 0..) |len, i| {
            if (len == miss) continue;
            const fresh = try verifier.recompute(i);
            if (!std.mem.eql(u8, fresh, out[offset..][0..len])) return error.BodyCacheMismatch;
            offset += len;
        }
        return count;
    }

    fn read(s: *Store, keys: []const Key, out: []u8, lens: []u32) usize {
        if (linked) if (s.handle) |h| {
            const bytes = std.mem.sliceAsBytes(keys);
            const n = c.kstash_get_many(h, bytes.ptr, bytes.len, out.ptr, out.len, lens.ptr, lens.len);
            if (n >= 0) return @intCast(n);
        };
        // A disabled store or a rejected batch must not claim more answers
        // than we can mark, even if the length buffer itself was too short.
        const count = @min(keys.len, lens.len);
        @memset(lens[0..count], miss);
        return count;
    }

    /// One length per key and the values concatenated in order. Publication
    /// is best effort: contention or an oversized entry must not fail a build.
    pub fn putMany(s: *Store, keys: []const Key, values: []const u8, lens: []const u32) void {
        if (linked) if (s.handle) |h| {
            const bytes = std.mem.sliceAsBytes(keys);
            _ = c.kstash_put_many(h, bytes.ptr, bytes.len, values.ptr, values.len, lens.ptr, lens.len);
        };
    }

    pub fn stats(s: *const Store) Stats {
        if (linked) if (s.handle) |h| {
            var counters: c.KstashStats = undefined;
            c.kstash_stats(h, &counters);
            var result: Stats = undefined;
            inline for (@typeInfo(Stats).@"struct".field_names) |name| @field(result, name) = @field(counters, name);
            return result;
        };
        return .{};
    }
};

test "body store: opt-in, sharing, packed hits and verification" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var state = std.heap.ArenaAllocator.init(t.allocator);
    defer state.deinit();
    const a = state.allocator();
    var env = std.process.Environ.Map.init(a);
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try env.put("XDG_CACHE_HOME", root);
    try t.expect(Store.forBuild(a, t.io, &env, false).handle == null);
    try env.put("KOVA_CACHE_VERIFY", "1");
    try t.expect(Store.forBuild(a, t.io, &env, true).handle == null);
    try env.put("KOVA_CACHE", "0");
    try t.expect(Store.forBuild(a, t.io, &env, false).handle == null);
    try env.put("KOVA_CACHE", "1");
    try env.put("KOVA_CACHE_MIB", "0");
    try t.expect(Store.forBuild(a, t.io, &env, false).handle == null);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "kova", .{}));

    const keys = [_]Key{ @splat(1), @splat(2), @splat(3) };
    const out = try a.alloc(u8, max_value);
    var lens: [3]u32 = undefined;
    var check = struct {
        calls: usize = 0,
        expected: []const u8 = "abc",

        pub fn recompute(self: *@This(), i: usize) ![]const u8 {
            self.calls += 1;
            return switch (i) {
                0 => "",
                2 => self.expected,
                else => error.RecomputedMiss,
            };
        }
    }{};
    var disabled = Store.open("", min_budget);
    defer disabled.close();
    disabled.putMany(&keys, "abc", &.{ 0, 0, 3 });
    try t.expectEqual(3, try disabled.getMany(&keys, out, &lens, &check));
    try t.expectEqualSlices(u32, &.{ miss, miss, miss }, &lens);
    try t.expectEqual(1, try disabled.getMany(keys[2..], out, &lens, &check));
    try t.expectEqual(2, try disabled.getMany(&keys, out, lens[0..2], &check));
    try t.expectEqual(Stats{}, disabled.stats());

    try env.put("KOVA_CACHE_MIB", "1280");
    try env.put("KOVA_CACHE_VERIFY", "0");
    var writer = Store.forBuild(a, t.io, &env, false);
    defer writer.close();
    try t.expectEqual(linked, writer.handle != null);
    if (!linked) return;
    writer.putMany(&.{ keys[0], keys[2] }, "abc", &.{ 0, 3 });
    try t.expectEqual(2, writer.stats().written);
    try t.expectEqual(3, try writer.getMany(&keys, out, &lens, &check));
    try t.expectEqual(0, check.calls);

    // A short buffer can answer nothing. Retry the same key, reusing a
    // length buffer sized for the whole batch rather than the suffix.
    try t.expectEqual(0, try writer.getMany(keys[2..], out[0..2], lens[2..], &check));
    try t.expectEqual(1, try writer.getMany(keys[2..], out[0..3], &lens, &check));
    try t.expectEqualStrings("abc", out[0..lens[0]]);
    try t.expectEqual(2, try writer.getMany(&keys, out[0..0], &lens, &check));
    try t.expectEqualSlices(u32, &.{ 0, miss }, lens[0..2]);

    // Bad batch lengths drop a publish and answer only misses that fit.
    writer.putMany(keys[1..], "bad", &.{3});
    try t.expectEqual(2, try writer.getMany(&keys, out, lens[0..2], &check));
    try t.expectEqualSlices(u32, &.{ miss, miss }, lens[0..2]);

    // Only the answered prefix is valid when the next hit won't fit.
    const more = [_]Key{ @splat(4), @splat(5), keys[2] };
    const values = try a.alloc(u8, 2 * max_value + 1);
    @memset(values, 'x');
    writer.putMany(more[0..2], values, &.{ max_value + 1, max_value });
    try t.expectEqual(1, writer.stats().too_large);
    try t.expectEqual(2, try writer.getMany(&more, out, &lens, &check));
    try t.expectEqualSlices(u32, &.{ miss, max_value }, lens[0..2]);
    try t.expectEqual(1, try writer.getMany(more[2..], out, lens[2..], &check));
    try t.expectEqualStrings("abc", out[0..lens[2]]);

    // A second build, through a link like the case runner's.
    try tmp.dir.createDirPath(t.io, "case/kova");
    try tmp.dir.symLink(t.io, "../../kova/bodies", "case/kova/bodies", .{ .is_directory = true });
    try env.put("XDG_CACHE_HOME", try std.fs.path.join(a, &.{ root, "case" }));
    _ = env.swapRemove("KOVA_CACHE");
    try env.put("KOVA_CACHE_VERIFY", "1");
    var reader = Store.forBuild(a, t.io, &env, false);
    defer reader.close();
    try t.expectEqual(3, try reader.getMany(&keys, out, &lens, &check));
    try t.expectEqualSlices(u32, &.{ 0, miss, 3 }, &lens);
    try t.expectEqualStrings("abc", out[0..3]);
    try t.expectEqual(2, check.calls);
    try t.expectEqual(2, reader.stats().hits);
    check.expected = "abd";
    try t.expectError(error.BodyCacheMismatch, reader.getMany(&keys, out, &lens, &check));
    reader.close();
    try t.expectEqual(3, try reader.getMany(&keys, out, &lens, &check));
    try t.expectEqualSlices(u32, &.{ miss, miss, miss }, &lens);
    try t.expectEqual(Stats{}, reader.stats());
}
