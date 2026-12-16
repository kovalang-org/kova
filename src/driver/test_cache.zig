//! A pass cache, not a build cache. The driver always checks and emits the selected image.
//! A test's key is what its helper is sent and runs: the fragments it reaches as sent, its
//! entry and launch options, the runtime's file and the limits the helper inherits. A
//! package's passes are one store entry, its pass set (`Passes`).
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const wire = @import("../native/wire.zig");
const build = @import("../precompiled.zig");
const store = @import("../store.zig");
const Test = @import("../checked.zig").Test;
const Blake3 = std.crypto.hash.Blake3;
const reach = @import("test_reach.zig");

pub const Cache = struct {
    store: store.Store,
    passes: Passes,
    base: store.KeyBuilder,
    graph: reach.Graph,
    /// Per fragment of the selection: whether it names a host-dependent function of the
    /// runtime or a function of `std`'s C, so a test sent it always runs.
    uncacheable: []const bool,
    /// Per fragment of the selection: the hash of its bytes as sent (`wire.writeFragment`),
    /// restored with that fragment or computed when first needed.
    digests: []?store.Key,
    ordered: []store.Key,
    runtime_path: []const u8,
    runtime_file: Io.File,
    runtime_stat: Io.File.Stat,

    /// `package`: the name of the package the tests are of, null for a standalone file.
    /// `graph`: the references between the selection's fragments, null where they can't be
    /// trusted, and every test is sent the whole selection and runs.
    pub fn open(a: Allocator, io: Io, env: *const std.process.Environ.Map, package: ?[]const u8, tests: []const Test, graph: ?reach.Graph, backend: build.IoBackend) !?Cache {
        if (std.mem.eql(u8, env.get("KOVA_TEST_FRESH") orelse "", "1")) return null;
        // A loader/allocator override can change what the hosted image executes, and so can
        // the runtime's internal fault injection: any internal variable but a report's.
        // mimalloc reads its environment options case-insensitively.
        var vars = env.iterator();
        while (vars.next()) |entry| {
            const name = entry.key_ptr.*;
            if (std.mem.startsWith(u8, name, "LD_") or std.mem.startsWith(u8, name, "DYLD_") or std.ascii.startsWithIgnoreCase(name, "MIMALLOC_") or
                std.mem.startsWith(u8, name, "MALLOC_") or std.mem.eql(u8, name, "GLIBC_TUNABLES") or
                (std.mem.startsWith(u8, name, "KOVA_INTERNAL_") and !reportOnly(name))) return null;
        }
        for (tests) |t| {
            if (t.io != .real) break;
        } else return null;
        const g = graph orelse return null;
        // A function of `std`'s C runs a library whose file the key doesn't hash, as it hashes
        // the runtime's: a test sent a fragment that names one always runs.
        const uncacheable = try a.dupe(bool, g.std_c);
        for (uncacheable, 0..) |*u, i| {
            for (g.runtimeOf(i)) |name| u.* = u.* or hostDependent(name);
        }
        const digests = try a.alloc(?store.Key, g.fragments.len);
        @memset(digests, null);

        const cache = store.Store.open(io, env) orelse return null;
        var opened = false;
        defer if (!opened) cache.close();
        if (cache.shard_bytes == 0) return null;

        const exe = try std.process.executablePathAlloc(io, a);
        const path = try build.Runtime.dev.path(a, std.fs.path.dirname(exe) orelse return null, backend, @import("../host/target.zig").target.os, false);
        const file = try Io.Dir.cwd().openFile(io, path, .{});
        defer if (!opened) file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file) return null;
        var buf: [8192]u8 = undefined;
        var bytes: Io.Writer.Hashing(Blake3) = .init(&buf);
        var reader = file.readerStreaming(io, &.{});
        const len = try reader.interface.streamRemaining(&bytes.writer);
        try bytes.writer.flush();
        if (len != stat.size or !sameFile(stat, try file.stat(io))) return null;
        // The path still names the file hashed: the tests are sent it, or open it, after this.
        if (!sameFile(stat, Io.Dir.cwd().statFile(io, path, .{}) catch return null)) return null;
        var base = store.KeyBuilder.init(@import("cache_options").compiler, "test pass", "3");
        // The helper inherits these limits. For example, finite recursion can pass
        // on a large stack and panic on a small one without any change to the image.
        for (try @import("../host/process.zig").inheritedLimits()) |limit| {
            var bytes_limit: [8]u8 = undefined;
            std.mem.writeInt(u64, &bytes_limit, limit, .little);
            base.add(&bytes_limit);
        }
        base.add(@tagName(backend));
        base.add(&digest(&bytes.hasher));
        const ordered = try a.alloc(store.Key, g.fragments.len);
        opened = true;
        return .{ .store = cache, .passes = .open(a, cache, package), .base = base, .graph = g, .uncacheable = uncacheable, .digests = digests, .ordered = ordered, .runtime_path = path, .runtime_file = file, .runtime_stat = stat };
    }

    /// Writes this run's passes, the new ones and those reused, to the package's set.
    pub fn close(c: *Cache) void {
        defer c.store.close();
        defer c.runtime_file.close(c.store.io);
        if (!c.passes.write) return;
        // On Linux the children used this open file, even if an install replaced its path;
        // on macOS they opened the path, so the path must still name it. An in-place edit,
        // unlike replacement, may have changed what they read.
        const after = c.runtime_file.stat(c.store.io) catch return;
        if (!sameFile(c.runtime_stat, after) or !c.current()) return;
        _ = c.store.update(c.passes.arena, c.passes.set, Passes.cap * Passes.record, &c.passes, Passes.merged);
    }

    fn current(c: Cache) bool {
        const stat = Io.Dir.cwd().statFile(c.store.io, c.runtime_path, .{}) catch return false;
        return sameFile(c.runtime_stat, stat);
    }

    /// The key of `test_case`'s run, sent `part` with `seed` and `cap`; null where it must run.
    pub fn key(c: Cache, test_case: Test, part: reach.Part, seed: u64, cap: *wire.TestIo) ?store.Key {
        if (cap.* == .real) return null;
        for (part.selection) |i| if (c.uncacheable[i]) return null;
        switch (cap.*) {
            .real => return null,
            .none => {},
            .simulated => |*sim| {
                // Don't hash fixtures then let the child reread mutable paths. Cache only
                // a verified absence (not an empty directory, dangling link or stat error).
                if (Io.Dir.cwd().statFile(c.store.io, sim.testdata, .{ .follow_symlinks = false })) |_| return null else |err| {
                    if (err != error.FileNotFound) return null;
                }
                // Pin that absence for this run. The fixture loader's empty path is ENOENT.
                sim.testdata = "";
            },
        }
        var b = c.base;
        // The launch options (`wire.Test`): the capability, whose fixtures' path is pinned
        // empty above, the seed, and whether a panic note is asked for, whose path the child
        // only writes to. The backend is in `base`; the runtime is the development one, with
        // no checking heap, or the run has no cache. Then what decides the verdict: the start
        // of the panic message expected.
        b.add(@tagName(cap.*));
        var seed_bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &seed_bytes, seed, .little);
        b.add(&seed_bytes);
        b.add(if (test_case.panics != null) "expected panic" else "normal return");
        if (test_case.panics) |p| b.add(p.text);
        // The image as sent (`wire.writeImage`): its head, then its fragments in order, each
        // by the hash of its bytes, so a fragment shared by many tests is hashed once.
        var head_bytes: [64]u8 = undefined;
        var head: Io.Writer = .fixed(&head_bytes);
        wire.writeImageHead(&head, part.image) catch return null;
        b.add(head.buffered());
        // Fixed-width digests make one unambiguous field, even when many
        // tests share thousands of fragments.
        const ordered = c.ordered[0..part.selection.len];
        for (part.selection, ordered) |i, *d| d.* = c.digestOf(i) orelse return null;
        b.add(std.mem.sliceAsBytes(ordered));
        return b.finish();
    }

    fn digestOf(c: Cache, fragment: usize) ?store.Key {
        if (c.digests[fragment]) |d| return d;
        var buf: [8192]u8 = undefined;
        var bytes: Io.Writer.Hashing(Blake3) = .init(&buf);
        wire.writeFragment(&bytes.writer, c.graph.fragments[fragment]) catch return null;
        bytes.writer.flush() catch return null;
        c.digests[fragment] = digest(&bytes.hasher);
        return c.digests[fragment];
    }

    /// Whether the package's set holds a pass of `k`: the run reuses it.
    pub fn has(c: *Cache, k: store.Key) bool {
        return c.passes.reuse(k);
    }

    /// `k`'s test passed: `close` stores it.
    pub fn remember(c: *Cache, k: store.Key) void {
        c.passes.add(k);
    }
};

/// A package's passes: one store entry per package name (every standalone file shares one),
/// never per directory, as a test's key doesn't name the checkout, so a fresh checkout of a
/// package finds the passes of the checkouts before it. A run reads the set once, before any
/// test starts, and writes it at most once, at its end, under the store's lock for the
/// entry, merging its passes into what the entry holds then, so runs writing at once lose
/// none of each other's. Each pass is kept with when a run last used it, took it or reused
/// it; past `cap` passes the least recently used go first, and a pass unused for a week
/// goes. A run writes when it took a pass, or reused one last used `refresh` ago or more, so
/// a rerun of an unchanged tree writes about once a minute at most, and a pass that runs
/// keep reusing is never the least recently used for long.
const Passes = struct {
    arena: Allocator,
    /// The set's store key.
    set: store.Key,
    /// The set as the run began, sorted by key; empty where the store had none, or none
    /// this compiler can read.
    stored: []const Pass,
    /// The run's passes, taken or reused, which the set gets as used `now`.
    mine: std.ArrayList(store.Key) = .empty,
    now: u32,
    /// Whether `close` writes the set.
    write: bool = false,
    /// The most passes the set keeps here: `cap`, or fewer where a quarter of the store's
    /// shard is smaller.
    most: usize,

    const Pass = struct {
        key: store.Key,
        /// When a run last used it, in seconds since 1970.
        used: u32,
    };

    /// A pass as stored: its key, then `used` as 4 bytes, little-endian; the passes in
    /// ascending order of key, each once.
    const record = @sizeOf(store.Key) + 4;
    /// 32,768 passes (1.1 MiB, read by every run of the package and written by those that
    /// change it): many checkouts' current passes and their recent edits' for a package of
    /// a few thousand tests.
    const cap = 1 << 15;
    const refresh = 60;
    const week = 7 * 24 * 60 * 60;

    fn open(arena: Allocator, s: store.Store, package: ?[]const u8) Passes {
        var k = store.KeyBuilder.init(@import("cache_options").compiler, "test passes", "1");
        k.add(if (package != null) "package" else "standalone");
        if (package) |name| k.add(name);
        const set = k.finish();
        const now = std.math.lossyCast(u32, Io.Clock.real.now(s.io).toSeconds());
        const stored = decode(arena, s.get(arena, set, cap * record) orelse "") catch &.{};
        return .{ .arena = arena, .set = set, .stored = stored, .now = now, .most = @min(cap, s.shard_bytes / 4 / record) };
    }

    fn reuse(p: *Passes, k: store.Key) bool {
        const i = std.sort.binarySearch(Pass, p.stored, k, order) orelse return false;
        p.mine.append(p.arena, k) catch return true;
        if (p.now -| p.stored[i].used >= refresh) p.write = true;
        return true;
    }

    fn add(p: *Passes, k: store.Key) void {
        p.mine.append(p.arena, k) catch return;
        p.write = true;
    }

    /// What `close` stores, given what the set's entry holds now.
    fn merged(p: *Passes, bytes: []const u8) ?[]const u8 {
        const stored = decode(p.arena, bytes) catch return null;
        const set = merge(p.arena, stored, p.mine.items, p.now, p.most) catch return null;
        return encode(p.arena, set) catch null;
    }

    /// The passes `bytes` holds; none where it isn't a set (a damaged entry is a miss, never
    /// a pass of a key it doesn't hold).
    fn decode(arena: Allocator, bytes: []const u8) ![]const Pass {
        if (bytes.len % record != 0) return &.{};
        const passes = try arena.alloc(Pass, bytes.len / record);
        for (passes, 0..) |*pass, i| {
            const r = bytes[i * record ..][0..record];
            pass.* = .{ .key = r[0..@sizeOf(store.Key)].*, .used = std.mem.readInt(u32, r[@sizeOf(store.Key)..], .little) };
            if (i > 0 and !less({}, passes[i - 1].key, pass.key)) return &.{};
        }
        return passes;
    }

    fn encode(arena: Allocator, passes: []const Pass) ![]const u8 {
        const bytes = try arena.alloc(u8, passes.len * record);
        for (passes, 0..) |pass, i| {
            const r = bytes[i * record ..][0..record];
            r[0..@sizeOf(store.Key)].* = pass.key;
            std.mem.writeInt(u32, r[@sizeOf(store.Key)..], pass.used, .little);
        }
        return bytes;
    }

    /// `stored`, sorted by key, with `mine`, sorted here, as used `now`, less the passes
    /// unused for a week; past `most`, the least recently used go, ties by key. A pass
    /// stamped after `now`, by a clock ahead or one since set back, counts as used `now`, so
    /// it ages from here and never outlasts the passes runs use after it.
    fn merge(arena: Allocator, stored: []const Pass, mine: []store.Key, now: u32, most: usize) ![]Pass {
        std.mem.sort(store.Key, mine, {}, less);
        var out: std.ArrayList(Pass) = try .initCapacity(arena, stored.len + mine.len);
        var i: usize = 0;
        for (mine, 0..) |k, j| {
            if (j > 0 and std.mem.eql(u8, &mine[j - 1], &k)) continue;
            while (i < stored.len and less({}, stored[i].key, k)) : (i += 1) keep(&out, stored[i], now);
            if (i < stored.len and std.mem.eql(u8, &stored[i].key, &k)) i += 1;
            out.appendAssumeCapacity(.{ .key = k, .used = now });
        }
        for (stored[i..]) |pass| keep(&out, pass, now);
        if (out.items.len <= most) return out.items;
        std.mem.sort(Pass, out.items, {}, recent);
        const kept = out.items[0..most];
        std.mem.sort(Pass, kept, {}, byKey);
        return kept;
    }

    fn keep(out: *std.ArrayList(Pass), pass: Pass, now: u32) void {
        if (now -| pass.used < week) out.appendAssumeCapacity(.{ .key = pass.key, .used = @min(pass.used, now) });
    }

    fn order(k: store.Key, pass: Pass) std.math.Order {
        return std.mem.order(u8, &k, &pass.key);
    }

    fn less(_: void, x: store.Key, y: store.Key) bool {
        return std.mem.order(u8, &x, &y) == .lt;
    }

    fn byKey(_: void, x: Pass, y: Pass) bool {
        return less({}, x.key, y.key);
    }

    /// The most recently used first, ties by key.
    fn recent(_: void, x: Pass, y: Pass) bool {
        return if (x.used != y.used) x.used > y.used else less({}, x.key, y.key);
    }
};

/// A matching panic is a pass for this run, but resource exhaustion is not
/// reproducible: available stack space and operating-system resources can
/// change even with the same inherited limits.
pub fn reusablePanic(panicked: ?[]const u8) bool {
    const message = panicked orelse return true;
    for ([_][]const u8{ "stack overflow", "out of memory", "the system can't" }) |prefix| {
        if (std.mem.startsWith(u8, message, prefix)) return false;
    }
    return true;
}

fn digest(hash: *const Blake3) store.Key {
    var out: store.Key = undefined;
    hash.final(&out);
    return out;
}

fn sameFile(x: Io.File.Stat, y: Io.File.Stat) bool {
    return x.inode == y.inode and x.size == y.size and
        x.ctime.nanoseconds == y.ctime.nanoseconds and x.mtime.nanoseconds == y.mtime.nanoseconds;
}

// Every field of a test's launch request is in its key, fixed by the cache's eligibility, or
// per-launch plumbing that doesn't change what runs (the lifeline's `parent` and `guard`, the
// panic note's path): a new field must be placed among them (`Cache.key`). The image is keyed
// through `wire`'s own writers, its head and each fragment, so a byte added to what they send
// is in the key; a field of `Image` they don't send must be placed too.
comptime {
    const fields = struct {
        fn are(T: type, names: []const []const u8) bool {
            const got = std.meta.fieldNames(T);
            if (got.len != names.len) return false;
            for (got, names) |x, y| if (!std.mem.eql(u8, x, y)) return false;
            return true;
        }
    };
    std.debug.assert(fields.are(wire.Request, &.{ "image", "mode", "checked_heap", "entry" }));
    std.debug.assert(fields.are(@import("../native/image.zig").Image, &.{ "fragments", "entry" }));
    std.debug.assert(fields.are(@FieldType(@FieldType(wire.Request, "entry"), "test_case"), &.{ "parent", "guard", "launch" }));
    std.debug.assert(fields.are(wire.Test, &.{ "note", "seed", "capability", "backend" }));
    std.debug.assert(fields.are(wire.TestIo, &.{ "none", "real", "simulated" }));
    std.debug.assert(fields.are(@FieldType(wire.TestIo, "simulated"), &.{"testdata"}));
}

/// Internal variables that only have the compiler write a report of what it checked or built:
/// the tests it sends are the same bytes, and their keys hash those. (A run that writes the
/// backend report still runs every test, for the report's rows: `runWithCore`'s `receipt`.)
fn reportOnly(name: []const u8) bool {
    const hashes = @import("../result_hashes.zig");
    for ([_][]const u8{
        hashes.env_name,
        hashes.all_env,
        hashes.only_env, // When selected with a dump, it stops before running tests.
        hashes.prefix_diff_env,
        hashes.pack_diff_env,
        @import("../host/hosted.zig").placement_env,
        @import("../checker/body_receipt.zig").env_name,
        @import("../core/graph_receipt.zig").env_name,
        "KOVA_INTERNAL_CACHE_STATS",
        "KOVA_INTERNAL_SPAN_STATS",
        "KOVA_INTERNAL_STD_PACK_STATS",
        "KOVA_INTERNAL_FACTS_CENSUS",
        "KOVA_INTERNAL_INSTANCE_CENSUS",
        "KOVA_INTERNAL_BACKEND_REPORT",
        "KOVA_INTERNAL_OPT_REPORT",
    }) |report| {
        if (std.mem.eql(u8, name, report)) return true;
    }
    return false;
}

/// A runtime function whose result depends on the host: a test sent a fragment that names
/// one always runs.
fn hostDependent(name: []const u8) bool {
    for ([_][]const u8{
        "kova_native_debug_ref",
        "kova_native_fmt_pointer", // Formatting can observe a process address.
    }) |effect| {
        if (std.mem.eql(u8, name, effect)) return true;
    }
    return false;
}

test "a pass set past its cap keeps the most recently used passes, and none unused for a week" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const now = 10 * Passes.week;
    const k: [7]store.Key = .{ @splat(1), @splat(2), @splat(3), @splat(4), @splat(5), @splat(6), @splat(7) };
    const stored = [_]Passes.Pass{
        .{ .key = k[0], .used = now - 100 },
        .{ .key = k[1], .used = now - 900 },
        .{ .key = k[2], .used = now - 30 },
        .{ .key = k[3], .used = now - 200 },
        .{ .key = k[4], .used = now - 1000 },
        .{ .key = k[6], .used = now - Passes.week },
    };
    // This run reused 2 and took 6; 7 is a week old and goes whatever the room.
    var mine = [_]store.Key{ k[5], k[1], k[5] };
    const all = try Passes.merge(a, &stored, &mine, now, 8);
    try std.testing.expectEqualSlices(Passes.Pass, &.{
        .{ .key = k[0], .used = now - 100 },
        .{ .key = k[1], .used = now },
        .{ .key = k[2], .used = now - 30 },
        .{ .key = k[3], .used = now - 200 },
        .{ .key = k[4], .used = now - 1000 },
        .{ .key = k[5], .used = now },
    }, all);
    // At 4, the least recently used go: 5, then 4; 2, stored as used before them, stays, as this run used it.
    const capped = try Passes.merge(a, &stored, &mine, now, 4);
    try std.testing.expectEqualSlices(Passes.Pass, &.{
        .{ .key = k[0], .used = now - 100 },
        .{ .key = k[1], .used = now },
        .{ .key = k[2], .used = now - 30 },
        .{ .key = k[5], .used = now },
    }, capped);
    try std.testing.expectEqualSlices(Passes.Pass, capped, try Passes.decode(a, try Passes.encode(a, capped)));
    // A pass stamped a year ahead counts as used now, then ages: a later run's pass outlasts it.
    const ahead = [_]Passes.Pass{ .{ .key = k[0], .used = now + 52 * Passes.week }, .{ .key = k[1], .used = now - 5 } };
    var none: [0]store.Key = .{};
    const aged = try Passes.merge(a, &ahead, &none, now, 8);
    try std.testing.expectEqualSlices(Passes.Pass, &.{ .{ .key = k[0], .used = now }, .{ .key = k[1], .used = now - 5 } }, aged);
    var later = [_]store.Key{k[1]};
    try std.testing.expectEqualSlices(Passes.Pass, &.{.{ .key = k[1], .used = now + 10 }}, try Passes.merge(a, aged, &later, now + 10, 1));
}

test "a damaged pass set holds no pass" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const passes = [_]Passes.Pass{ .{ .key = @splat(1), .used = 5 }, .{ .key = @splat(2), .used = 6 } };
    const bytes = try Passes.encode(a, &passes);
    try std.testing.expectEqual(2, (try Passes.decode(a, bytes)).len);
    // Cut short, or out of order (as no writer leaves it): empty.
    try std.testing.expectEqual(0, (try Passes.decode(a, bytes[0 .. bytes.len - 1])).len);
    try std.testing.expectEqual(0, (try Passes.decode(a, try Passes.encode(a, &.{ passes[1], passes[0] }))).len);
    try std.testing.expectEqual(0, (try Passes.decode(a, try Passes.encode(a, &.{ passes[0], passes[0] }))).len);
}

test "a run writes the set when it took a pass, or reused one not used for a minute" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const stored = [_]Passes.Pass{ .{ .key = @splat(1), .used = 1000 - Passes.refresh + 1 }, .{ .key = @splat(2), .used = 1000 - Passes.refresh } };
    var p: Passes = .{ .arena = state.allocator(), .set = undefined, .stored = &stored, .now = 1000, .most = Passes.cap };
    try std.testing.expect(!p.reuse(@splat(3)));
    try std.testing.expect(p.reuse(@splat(1)) and !p.write);
    try std.testing.expect(p.reuse(@splat(2)) and p.write);
    p.write = false;
    p.add(@splat(3));
    try std.testing.expect(p.write);
    try std.testing.expectEqualSlices(store.Key, &.{ @splat(1), @splat(2), @splat(3) }, p.mine.items);
}
