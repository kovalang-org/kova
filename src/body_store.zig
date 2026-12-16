//! Machine-wide store for immutable per-body results. The caller keys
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

pub fn enabledByEnv(env: *const std.process.Environ.Map) bool {
    return !std.mem.eql(u8, env.get("KOVA_CACHE") orelse "", "0");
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
    pending: ?*Batch = null,
    /// Records committed to the batch, ever: with kstash's counters, whether
    /// any was lost (`lost`).
    staged: u64 = 0,
    /// A writer that encodes straight into the batch across calls (a package
    /// world's block): sealed before anything else uses the batch, which would
    /// overwrite or flush its bytes.
    holder: ?Holder = null,
    /// Stop trying to stage writes after an allocation failure. Reads still work.
    backing: ?std.mem.Allocator = @import("arena_backing.zig").allocator,

    // Updating the store's index for each source file and each kind of
    // result costs more than writing the records. Share one bounded batch
    // across phases. Leave room to encode one more maximum-sized value.
    const Batch = struct {
        keys: [4096]Key,
        lens: [4096]u32,
        bytes: [4 * max_value]u8,
        n: usize,
        used: usize,
    };

    /// `fresh` is the command's --no-cache. Explicit opt-out wins over verification.
    pub fn forBuild(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, fresh: bool) Store {
        if (!linked or fresh or !enabledByEnv(env)) return .{};
        const budget = quota.bytes(env, .bodies);
        if (budget < min_budget) return .{};
        // The case runner links each case's directory to the shared one. Give
        // kstash the directory itself, not a path through a link.
        const path = (@import("store.zig").cacheDir(arena, io, env, "bodies") catch null) orelse return .{};
        const root = std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch return .{};
        var store = open(root, budget);
        store.verify = std.mem.eql(u8, env.get("KOVA_CACHE_VERIFY") orelse "", "1");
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
        s.flush();
        if (s.pending) |batch| s.backing.?.destroy(batch);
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

    /// Raw, checksummed values. A bulk reader verifies individual results
    /// on use, not the container (which can include unrelated bodies).
    pub fn read(s: *Store, keys: []const Key, out: []u8, lens: []u32) usize {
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

    /// A caller may encode straight into this space. Until commit, a failed
    /// encode or a verification hit can simply abandon the reservation.
    pub fn reserve(s: *Store) ?[]u8 {
        s.release();
        if (s.pending == null) {
            const allocator = s.backing orelse return null;
            const batch = allocator.create(Batch) catch {
                s.backing = null;
                return null;
            };
            batch.n = 0;
            batch.used = 0;
            s.pending = batch;
        }
        const b = s.pending.?;
        return b.bytes[b.used..][0..max_value];
    }

    pub const Holder = struct {
        context: *anyopaque,
        seal: *const fn (*anyopaque) void,
    };

    /// Space at the batch's end, kept until the holder's next commit: its
    /// `seal` must commit or abandon it when called.
    pub fn hold(s: *Store, holder: Holder) ?[]u8 {
        const space = s.reserve() orelse return null;
        s.holder = holder;
        return space;
    }

    fn release(s: *Store) void {
        const h = s.holder orelse return;
        s.holder = null;
        h.seal(h.context);
    }

    pub fn commit(s: *Store, key: Key, len: usize) void {
        s.holder = null;
        const b = s.pending.?;
        std.debug.assert(len <= max_value);
        b.keys[b.n] = key;
        b.lens[b.n] = @intCast(len);
        b.n += 1;
        b.used += len;
        s.staged += 1;
        if (b.n == b.keys.len or b.bytes.len - b.used < max_value) s.flush();
    }

    pub fn stage(s: *Store, key: Key, value: []const u8) void {
        if (value.len > max_value) return;
        const dest = s.reserve() orelse return;
        @memcpy(dest[0..value.len], value);
        s.commit(key, value.len);
    }

    pub fn flush(s: *Store) void {
        s.release();
        const b = s.pending orelse return;
        if (b.n == 0) return;
        s.putMany(b.keys[0..b.n], b.bytes[0..b.used], b.lens[0..b.n]);
        b.n = 0;
        b.used = 0;
    }

    /// One length per key and the values concatenated in order. Publication
    /// is best effort: contention or an oversized entry must not fail a build.
    fn putMany(s: *Store, keys: []const Key, values: []const u8, lens: []const u32) void {
        if (linked) if (s.handle) |h| {
            const bytes = std.mem.sliceAsBytes(keys);
            _ = c.kstash_put_many(h, bytes.ptr, bytes.len, values.ptr, values.len, lens.ptr, lens.len);
        };
    }

    /// A stats boundary separates the file and body write counts.
    pub fn stats(s: *Store) Stats {
        s.flush();
        return s.totals();
    }

    /// Records staged and not stored, of those flushed: lost to a full
    /// index, a size limit, contention or an I/O error, or a key repeated
    /// in one batch. Unchanged over a span: nothing staged in it was lost.
    pub fn lost(s: *Store) u64 {
        const t = s.totals();
        return s.staged -| (t.written + t.present) -| (if (s.pending) |b| b.n else 0);
    }

    fn totals(s: *Store) Stats {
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

test "a failed staging allocation drops writes without retrying for each body" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var db: Store = .{ .backing = failing.allocator() };
    defer db.close();
    db.stage(@splat(1), "abc");
    try std.testing.expect(failing.has_induced_failure);
    failing.fail_index = 1;
    try std.testing.expect(db.reserve() == null);
    try std.testing.expectEqual(Stats{}, db.stats());
}

test "staging bounds empty values and leaves room for a full record" {
    var db: Store = .{};
    defer db.close();
    const key: Key = @splat(1);
    db.stage(key, "");
    const b = db.pending.?;
    for (1..b.keys.len) |_| db.stage(key, "");
    try std.testing.expectEqual(0, b.n);
    for (0..4) |_| {
        const value = db.reserve().?;
        @memset(value, 1);
        db.commit(key, value.len);
    }
    try std.testing.expectEqual(0, b.used);
    (db.reserve().?)[0] = 1; // Abandon a partial encoding.
    db.stage(key, "abc");
    try std.testing.expectEqualStrings("abc", b.bytes[0..b.used]);
    try std.testing.expectEqual(1, b.n);
}

test "body store: default on, opt-outs, sharing, packed hits and verification" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var state = std.heap.ArenaAllocator.init(t.allocator);
    defer state.deinit();
    const a = state.allocator();
    var env = std.process.Environ.Map.init(a);
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try env.put("XDG_CACHE_HOME", root);
    try env.put("KOVA_CACHE_VERIFY", "1");
    try t.expect(Store.forBuild(a, t.io, &env, true).handle == null);
    try env.put("KOVA_CACHE", "0");
    try t.expect(Store.forBuild(a, t.io, &env, false).handle == null);
    _ = env.swapRemove("KOVA_CACHE");
    _ = env.swapRemove("KOVA_CACHE_VERIFY");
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
    var writer = Store.forBuild(a, t.io, &env, false);
    defer writer.close();
    try t.expectEqual(linked, writer.handle != null);
    if (!linked) return;
    writer.stage(keys[0], "");
    writer.stage(keys[2], "abc");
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
    try env.put("KOVA_CACHE", "yes");
    {
        var reuse = Store.forBuild(a, t.io, &env, false);
        defer reuse.close();
        try t.expectEqual(3, try reuse.getMany(&keys, out, &lens, &check));
        try t.expectEqualSlices(u32, &.{ 0, miss, 3 }, &lens);
        try t.expectEqual(0, check.calls);
    }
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
