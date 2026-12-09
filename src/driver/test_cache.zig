//! A pass cache, not a build cache. The driver always checks and emits the selected image.
//! A test's key is what its helper is sent and runs: the fragments it reaches as sent, its
//! entry and launch options, the runtime's file and the limits the helper inherits.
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
    base: store.KeyBuilder,
    graph: reach.Graph,
    /// Per fragment of the selection: whether it names a host-dependent function of the
    /// runtime or a function of `std`'s C, so a test sent it always runs.
    uncacheable: []const bool,
    /// Per fragment of the selection: the hash of its bytes as sent (`wire.writeFragment`),
    /// once a test sent it is keyed.
    digests: []?store.Key,
    runtime_path: []const u8,
    runtime_file: Io.File,
    runtime_stat: Io.File.Stat,

    /// `graph`: the references between the selection's fragments, null where they can't be
    /// trusted, and every test is sent the whole selection and runs.
    pub fn open(a: Allocator, io: Io, env: *const std.process.Environ.Map, tests: []const Test, graph: ?reach.Graph, backend: build.IoBackend) !?Cache {
        if (std.mem.eql(u8, env.get("KOVA_TEST_FRESH") orelse "", "1")) return null;
        // A loader/allocator override can change what the hosted image executes, and so can
        // the runtime's internal fault injection.
        var vars = env.iterator();
        while (vars.next()) |entry| {
            const name = entry.key_ptr.*;
            if (std.mem.startsWith(u8, name, "LD_") or std.mem.startsWith(u8, name, "DYLD_") or std.mem.startsWith(u8, name, "MIMALLOC_") or
                std.mem.startsWith(u8, name, "MALLOC_") or std.mem.eql(u8, name, "GLIBC_TUNABLES") or std.mem.startsWith(u8, name, "KOVA_INTERNAL_")) return null;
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
        const path = try build.Runtime.dev.path(a, std.fs.path.dirname(exe) orelse return null, backend, @import("../host/target.zig").target.os);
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
        var base = store.KeyBuilder.init(@import("cache_options").compiler, "test pass", "2");
        // The helper inherits these limits. For example, finite recursion can pass
        // on a large stack and panic on a small one without any change to the image.
        for (try @import("../host/process.zig").inheritedLimits()) |limit| {
            var bytes_limit: [8]u8 = undefined;
            std.mem.writeInt(u64, &bytes_limit, limit, .little);
            base.add(&bytes_limit);
        }
        base.add(@tagName(backend));
        base.add(&digest(&bytes.hasher));
        opened = true;
        return .{ .store = cache, .base = base, .graph = g, .uncacheable = uncacheable, .digests = digests, .runtime_path = path, .runtime_file = file, .runtime_stat = stat };
    }

    pub fn close(c: Cache) void {
        c.runtime_file.close(c.store.io);
        c.store.close();
    }

    fn current(c: Cache) bool {
        const stat = Io.Dir.cwd().statFile(c.store.io, c.runtime_path, .{}) catch return false;
        return sameFile(c.runtime_stat, stat);
    }

    /// The key of `test_case`'s run, sent `part` with `seed` and `cap`; null where it must run.
    pub fn key(c: Cache, test_case: Test, part: reach.Part, seed: u64, cap: *wire.TestIo) ?store.Key {
        if (cap.* == .real or !c.current()) return null;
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
        for (part.selection) |i| b.add(&(c.digestOf(i) orelse return null));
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

    pub fn has(c: Cache, k: store.Key) bool {
        var buf: [marker.len]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buf);
        const value = c.store.get(fixed.allocator(), k, marker.len) orelse return false;
        return std.mem.eql(u8, value, marker) and c.current();
    }

    pub fn remember(c: Cache, k: store.Key) void {
        // On Linux the child used this open file, even if an install replaced its path;
        // on macOS it opened the path, so the path must still name it. An in-place edit,
        // unlike replacement, may have changed what it read.
        const after = c.runtime_file.stat(c.store.io) catch return;
        if (sameFile(c.runtime_stat, after) and c.current()) c.store.put(k, marker);
    }
};

const marker = "pass";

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
