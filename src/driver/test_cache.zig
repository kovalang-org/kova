//! A pass cache, not a build cache. The driver always checks and emits the selected image.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const image = @import("../native/image.zig");
const wire = @import("../native/wire.zig");
const build = @import("../precompiled.zig");
const store = @import("../store.zig");
const Test = @import("../checked.zig").Test;
const Blake3 = std.crypto.hash.Blake3;

pub const Cache = struct {
    store: store.Store,
    base: store.KeyBuilder,
    blocked: []const bool,
    runtime_path: []const u8,
    runtime_file: Io.File,
    runtime_stat: Io.File.Stat,

    pub fn open(a: Allocator, io: Io, env: *const std.process.Environ.Map, tests: []const Test, fragments: []const image.Fragment, backend: build.IoBackend) !?Cache {
        if (std.mem.eql(u8, env.get("KOVA_TEST_FRESH") orelse "", "1")) return null;
        // A loader/allocator override can change what the hosted image executes.
        var vars = env.iterator();
        while (vars.next()) |entry| {
            const name = entry.key_ptr.*;
            if (std.mem.startsWith(u8, name, "LD_") or std.mem.startsWith(u8, name, "DYLD_") or std.mem.startsWith(u8, name, "MIMALLOC_") or
                std.mem.startsWith(u8, name, "MALLOC_") or std.mem.eql(u8, name, "GLIBC_TUNABLES")) return null;
        }
        for (tests) |t| {
            if (t.io != .real) break;
        } else return null;
        const blocked = (try blockedFragments(a, fragments)) orelse return null;
        for (tests, 0..) |t, i| {
            if (t.io != .real and !blocked[i]) break;
        } else return null;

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
        var base = store.KeyBuilder.init(@import("cache_options").compiler, "test pass", "1");
        // The helper inherits these limits. For example, finite recursion can pass
        // on a large stack and panic on a small one without any change to the image.
        for (try @import("../host/process.zig").inheritedLimits()) |limit| {
            var bytes_limit: [8]u8 = undefined;
            std.mem.writeInt(u64, &bytes_limit, limit, .little);
            base.add(&bytes_limit);
        }
        base.add(@tagName(backend));
        base.add(&digest(&bytes.hasher));
        // All compiled fragments, including data and bindings, as the child receives them.
        // A fixed dummy entry lets us hash once; the actual entry is in the per-test key.
        bytes.hasher = .init(.{});
        try wire.writeImage(&bytes.writer, .{ .fragments = fragments, .entry = .{ .fragment = 0, .symbol = 0 } });
        try bytes.writer.flush();
        base.add(&digest(&bytes.hasher));
        opened = true;
        return .{ .store = cache, .base = base, .blocked = blocked, .runtime_path = path, .runtime_file = file, .runtime_stat = stat };
    }

    pub fn close(c: Cache) void {
        c.runtime_file.close(c.store.io);
        c.store.close();
    }

    fn current(c: Cache) bool {
        const stat = Io.Dir.cwd().statFile(c.store.io, c.runtime_path, .{}) catch return false;
        return sameFile(c.runtime_stat, stat);
    }

    pub fn key(c: Cache, test_case: Test, ordinal: usize, seed: u64, cap: *wire.TestIo) ?store.Key {
        if (c.blocked[ordinal] or cap.* == .real or !c.current()) return null;
        const identity = test_case.identity orelse return null;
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
        b.add(identity);
        b.add(test_case.file);
        b.add(test_case.name);
        b.add(@tagName(test_case.io));
        var numbers: [16]u8 = undefined;
        std.mem.writeInt(u64, numbers[0..8], ordinal, .little);
        std.mem.writeInt(u64, numbers[8..16], seed, .little);
        b.add(&numbers);
        b.add(if (test_case.panics != null) "expected panic" else "normal return");
        if (test_case.panics) |p| b.add(p.text);
        return b.finish();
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

/// Propagate effects back through the same named references the loader resolves, including
/// relocations in data (function values, task recipes). A whole fragment is an upper bound
/// on reach. Foreign DSOs disqualify the whole image: the loader can run their constructors
/// before entering even a test that doesn't call them.
fn blockedFragments(a: Allocator, fragments: []const image.Fragment) !?[]const bool {
    var names: image.NameMap(usize) = .empty;
    for (fragments, 0..) |f, i| for (f.symbols) |symbol| {
        const name = switch (symbol.linkage) {
            .global, .exported => |d| d.name,
            .local, .imported => continue,
        };
        const gop = try names.getOrPut(a, name);
        if (gop.found_existing) return null;
        gop.value_ptr.* = i;
    };
    const callers = try a.alloc(std.ArrayList(usize), fragments.len);
    @memset(callers, .empty);
    const blocked = try a.alloc(bool, fragments.len);
    @memset(blocked, false);
    var pending: std.ArrayList(usize) = .empty;
    for (fragments, 0..) |f, i| for (f.fixups) |fixup| {
        const name = switch (f.symbols[fixup.symbol].linkage) {
            .imported => |n| n,
            else => continue,
        };
        if (names.get(name)) |callee| {
            if (callee != i) try callers[callee].append(a, i);
        } else if (std.mem.eql(u8, name.scope, "runtime")) {
            if (!blocked[i] and hostDependent(name.spelling)) {
                try pending.append(a, i);
                blocked[i] = true;
            }
        } else if (!std.mem.eql(u8, name.scope, "platform")) return null;
    };
    while (pending.pop()) |callee| for (callers[callee].items) |i| {
        if (blocked[i]) continue;
        try pending.append(a, i);
        blocked[i] = true;
    };
    return blocked;
}

fn hostDependent(name: []const u8) bool {
    for ([_][]const u8{
        "kova_native_debug_ref",
        "kova_os_hash_seed", // `x.hash()` can observe the per-process seed.
        "kova_native_fmt_pointer", // Formatting can observe a process address.
    }) |effect| {
        if (std.mem.eql(u8, name, effect)) return true;
    }
    return false;
}
