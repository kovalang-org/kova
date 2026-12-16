//! Machine-local, disposable cache for compiler artifacts. Callers supply a domain, schema
//! and canonical inputs; the store knows neither compiler targets nor payload formats.
//! All builds share the quota, including old compiler versions. Readers take a shard's lock
//! shared, writers exclusively.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const quota = @import("cache_quota.zig");
const Blake3 = std.crypto.hash.Blake3;

pub const Key = [32]u8;

pub const KeyBuilder = Builder(Blake3);

// The two one-shot functions in Zig's standard library (MIT) mix the same
// bytes independently. Collect a record's small fields before hashing. Long
// records continue with a tagged digest prefix, independent of update splits.
pub const BodyHash = struct {
    bytes: [240]u8 = undefined,
    used: usize = 1,

    pub fn init(_: struct {}) BodyHash {
        var h: BodyHash = .{};
        h.bytes[0] = 0;
        return h;
    }

    pub inline fn update(h: *BodyHash, input: []const u8) void {
        if (input.len > h.bytes.len - h.used) return h.more(input);
        @memcpy(h.bytes[h.used..][0..input.len], input);
        h.used += input.len;
    }

    fn more(h: *BodyHash, input: []const u8) void {
        var rest = input;
        while (rest.len > h.bytes.len - h.used) {
            const n = h.bytes.len - h.used;
            @memcpy(h.bytes[h.used..], rest[0..n]);
            h.used = h.bytes.len;
            const prefix = h.digest();
            h.bytes[0] = 1;
            h.bytes[1..17].* = prefix;
            h.used = 17;
            rest = rest[n..];
        }
        @memcpy(h.bytes[h.used..][0..rest.len], rest);
        h.used += rest.len;
    }

    pub fn digest(h: *const BodyHash) [16]u8 {
        const input = h.bytes[0..h.used];
        return @bitCast([2]u64{ std.hash.XxHash3.hash(0, input), std.hash.Wyhash.hash(0, input) });
    }

    pub fn finalResult(h: *const BodyHash) Key {
        // kstash has a fixed key width.
        return h.digest() ++ @as([16]u8, @splat(0));
    }
};

pub const BodyKeyBuilder = Builder(BodyHash);

/// A digest of one run of bytes: BodyHash's for a short one; for a longer
/// one, a single pass of Wyhash under each of two seeds, where BodyHash's
/// chain would spend both of its functions on every 223 bytes (four times the
/// instructions on a source file's bodies). Its own length class keeps it
/// apart from a short run's digest. As BodyHash, it guards against accidental
/// collisions only: a word equal to one of Wyhash's constants makes both
/// seeds' hashes alike, which only chosen bytes do.
pub fn bytesDigest(input: []const u8) [16]u8 {
    if (input.len < @sizeOf(@FieldType(BodyHash, "bytes"))) {
        var h: BodyHash = .init(.{});
        h.update(input);
        return h.digest();
    }
    return @bitCast([2]u64{ std.hash.Wyhash.hash(0x243f6a8885a308d3, input), std.hash.Wyhash.hash(0x13198a2e03707344, input) });
}

fn Builder(comptime Hash: type) type {
    return struct {
        const Self = @This();
        hash: Hash = .init(.{}),

        pub fn init(build: Key, domain: []const u8, schema: []const u8) Self {
            var b: Self = .{};
            b.add("kova store/v1");
            b.add(&build);
            b.add(domain);
            b.add(schema);
            return b;
        }

        pub fn add(b: *Self, bytes: []const u8) void {
            var n: [8]u8 = undefined;
            std.mem.writeInt(u64, &n, bytes.len, .little);
            b.hash.update(&n);
            b.hash.update(bytes);
        }

        pub fn finish(b: *const Self) Key {
            if (Hash != Blake3) return b.hash.finalResult();
            var key: Key = undefined;
            b.hash.final(&key);
            return key;
        }
    };
}

const tag = "KOVABLOB\x01";
const overhead = tag.len + 32;
pub const max_payload = 4 * 1024 * 1024;
const max_entries_per_shard = 1024;
const day = quota.day;
const week = quota.week;
const temporary = ".writing";

pub const Store = struct {
    dir: Io.Dir,
    io: Io,
    // 256 independent writer locks/quotas: at most 256 Ki published entries.
    // The quotas count logical bytes (including envelopes), not filesystem overhead.
    shard_bytes: u64 = quota.default_share / 256,
    shard_entries: usize = max_entries_per_shard,
    /// Bulk publishers can afford to lose a hit but not to wait on a stalled build.
    bounded_wait: bool = false,

    fn acquire(s: Store, dir: Io.Dir, mode: Io.File.Lock) !Io.File {
        const lock = if (s.bounded_wait) .none else mode;
        const file = if (mode == .shared)
            try dir.openFile(s.io, ".lock", .{ .lock = lock })
        else
            try create(s.io, dir, ".lock", .{ .truncate = false, .lock = lock });
        errdefer file.close(s.io);
        if (s.bounded_wait and !try file.tryLock(s.io, mode)) {
            const start = Io.Clock.awake.now(s.io);
            while (Io.Clock.awake.now(s.io).nanoseconds - start.nanoseconds < 50 * std.time.ns_per_ms) {
                try Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(1), .clock = .awake }, s.io);
                if (try file.tryLock(s.io, mode)) return file;
            }
            return error.WouldBlock;
        }
        return file;
    }

    pub fn open(io: Io, env: *const std.process.Environ.Map) ?Store {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = if (env.get("XDG_CACHE_HOME")) |base| p: {
            if (base.len == 0) break :p homePath(env, &buf) orelse return null;
            break :p std.fmt.bufPrint(&buf, "{s}/kova/store-v1", .{base}) catch return null;
        } else homePath(env, &buf) orelse return null;
        const dir = Io.Dir.cwd().createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true } }) catch return null;
        const s: Store = .{ .dir = dir, .io = io, .shard_bytes = quota.bytes(env, .store) / 256 };
        s.sweepDaily();
        return s;
    }

    pub fn close(s: Store) void {
        s.dir.close(s.io);
    }

    /// Caller owns the returned bytes. A smaller limit lets each consumer bound reads.
    /// An inaccessible, oversized, truncated or damaged entry is a miss.
    pub fn get(s: Store, allocator: Allocator, key: Key, limit: usize) ?[]const u8 {
        const path = location(key);
        const dir = s.dir.openDir(s.io, path[0..2], .{ .follow_symlinks = false }) catch return null;
        defer dir.close(s.io);
        const lock = s.acquire(dir, .shared) catch return null;
        defer lock.close(s.io);
        const file = dir.openFile(s.io, path[3..], .{ .follow_symlinks = false }) catch return null;
        defer file.close(s.io);
        const data = s.read(file, allocator, key, limit) orelse return null;
        // Preserve read order even on noatime and relatime mounts.
        file.setTimestamps(s.io, .{ .access_timestamp = .now }) catch {};
        return data;
    }

    fn read(s: Store, file: Io.File, allocator: Allocator, key: Key, limit: usize) ?[]u8 {
        const stat = file.stat(s.io) catch return null;
        if (stat.kind != .file or stat.size < overhead or stat.size - overhead > @min(limit, max_payload)) return null;
        var header: [overhead]u8 = undefined;
        if ((file.readPositionalAll(s.io, &header, 0) catch return null) != overhead or !std.mem.eql(u8, header[0..tag.len], tag)) return null;
        const data = allocator.alloc(u8, @intCast(stat.size - overhead)) catch return null;
        var hit = false;
        defer if (!hit) allocator.free(data);
        if ((file.readPositionalAll(s.io, data, overhead) catch return null) != data.len) return null;
        const valid = checksum(key, data);
        if (!std.mem.eql(u8, &valid, header[tag.len..])) return null;
        hit = true;
        return data;
    }

    /// Replace `key`'s entry with what `merge(context, stored)` returns, `stored` being the
    /// entry as `get` would read it (empty where that is a miss), all under the shard's lock,
    /// so two writers at once each merge into what the other wrote; null leaves it.
    /// Failure to cache is not a build failure; true when the merged entry was written.
    pub fn update(s: Store, allocator: Allocator, key: Key, limit: usize, context: anytype, comptime merge: fn (@TypeOf(context), []const u8) ?[]const u8) bool {
        const path = location(key);
        const dir = s.dir.createDirPathOpen(s.io, path[0..2], .{ .open_options = .{ .iterate = true } }) catch return false;
        defer dir.close(s.io);
        const lock = s.acquire(dir, .exclusive) catch return false;
        defer lock.close(s.io);
        const stored: []const u8 = if (dir.openFile(s.io, path[3..], .{ .follow_symlinks = false })) |file| stored: {
            defer file.close(s.io);
            break :stored s.read(file, allocator, key, limit) orelse "";
        } else |_| "";
        const data = merge(context, stored) orelse return false;
        if (!s.fits(data)) return false;
        s.write(dir, key, data) catch return false;
        return true;
    }

    /// Publish by writing a sibling then renaming. Same-key publishers may replace one
    /// another (and can repair a corrupt value); a reader sees either complete inode.
    /// Failure to cache is not a build failure. No fsync: crash recovery is a miss.
    pub fn put(s: Store, key: Key, data: []const u8) void {
        s.publish(key, data) catch {};
    }

    fn publish(s: Store, key: Key, data: []const u8) !void {
        if (!s.fits(data)) return;
        const path = location(key);
        const dir = try s.dir.createDirPathOpen(s.io, path[0..2], .{ .open_options = .{ .iterate = true } });
        defer dir.close(s.io);
        const lock = try s.acquire(dir, .exclusive);
        defer lock.close(s.io);
        try s.write(dir, key, data);
    }

    fn fits(s: Store, data: []const u8) bool {
        return data.len <= max_payload and data.len + overhead <= s.shard_bytes and s.shard_entries != 0;
    }

    /// With `key`'s shard, `dir`, locked.
    fn write(s: Store, dir: Io.Dir, key: Key, data: []const u8) !void {
        const path = location(key);
        try s.trim(dir, path[3..], data.len + overhead);
        {
            const file = try dir.createFile(s.io, temporary, .{ .exclusive = true });
            errdefer dir.deleteFile(s.io, temporary) catch {};
            defer file.close(s.io);
            const digest = checksum(key, data);
            try file.writeStreamingAll(s.io, tag ++ digest);
            try file.writeStreamingAll(s.io, data);
        }
        defer dir.deleteFile(s.io, temporary) catch {};
        try dir.rename(temporary, dir, path[3..], s.io);
    }

    fn sweepDaily(s: Store) void {
        const gate = create(s.io, s.dir, ".sweep", .{ .truncate = false, .read = true, .lock = .exclusive, .lock_nonblocking = true }) catch return;
        defer gate.close(s.io);
        const st = gate.stat(s.io) catch return;
        var previous: [8]u8 = undefined;
        if (st.size == previous.len and !older(st.mtime, Io.Clock.real.now(s.io), day) and
            (gate.readPositionalAll(s.io, &previous, 0) catch 0) == previous.len and
            std.mem.readInt(u64, &previous, .little) == s.shard_bytes) return;
        var complete = true;
        var it = s.dir.iterate();
        while (it.next(s.io) catch return) |e| {
            if (e.kind != .directory or e.name.len != 2 or !hex(e.name)) continue;
            const dir = s.dir.openDir(s.io, e.name, .{ .iterate = true, .follow_symlinks = false }) catch {
                complete = false;
                continue;
            };
            defer dir.close(s.io);
            const lock = create(s.io, dir, ".lock", .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch {
                complete = false;
                continue;
            };
            defer lock.close(s.io);
            s.trim(dir, null, 0) catch {
                complete = false;
            };
        }
        if (!complete) return;
        var current: [8]u8 = undefined;
        std.mem.writeInt(u64, &current, s.shard_bytes, .little);
        gate.writePositionalAll(s.io, &current, 0) catch {};
    }

    const Candidate = struct {
        name: [62]u8,
        used: Io.Timestamp,
        size: u64,

        fn less(_: void, x: Candidate, y: Candidate) bool {
            return x.used.nanoseconds < y.used.nanoseconds;
        }
    };

    // With the shard locked: reclaim interrupted writes, expire old entries, then make
    // space oldest-first. When replacing a key, count it only once.
    fn trim(s: Store, dir: Io.Dir, replacing: ?[]const u8, incoming: usize) !void {
        dir.deleteFile(s.io, temporary) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        const now = Io.Clock.real.now(s.io);
        var entries: std.ArrayList(Candidate) = .empty;
        const allocator = std.heap.page_allocator;
        defer entries.deinit(allocator);
        var size: u64 = incoming;
        var it = dir.iterate();
        while (try it.next(s.io)) |e| {
            if (e.kind != .file or e.name.len != 62 or !hex(e.name)) continue;
            if (replacing) |name| if (std.mem.eql(u8, name, e.name)) continue;
            const st = try dir.statFile(s.io, e.name, .{ .follow_symlinks = false });
            const used = quota.used(st);
            if (older(used, now, week)) {
                try dir.deleteFile(s.io, e.name);
                continue;
            }
            try entries.append(allocator, .{ .name = e.name[0..62].*, .used = used, .size = st.size });
            size +|= st.size;
        }
        const extra: usize = @intFromBool(replacing != null);
        if (size <= s.shard_bytes and entries.items.len + extra <= s.shard_entries) return;
        std.mem.sort(Candidate, entries.items, {}, Candidate.less);
        for (entries.items, 0..) |e, i| {
            try dir.deleteFile(s.io, &e.name);
            size -= e.size;
            if (size <= s.shard_bytes and entries.items.len + extra - i - 1 <= s.shard_entries) break;
        }
    }
};

/// Opens `name` in `dir`, creating it if missing. On macOS, of opens that create the same new
/// name at once, all but one can fail with FileNotFound although that one created the file.
/// One more try opens it, as the store never deletes a `.lock` or `.sweep`; a FileNotFound
/// then means `dir` itself is gone.
fn create(io: Io, dir: Io.Dir, name: []const u8, options: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
    return dir.createFile(io, name, options) catch |err| switch (err) {
        error.FileNotFound => dir.createFile(io, name, options),
        else => err,
    };
}

fn homePath(env: *const std.process.Environ.Map, buf: []u8) ?[]const u8 {
    const home = env.get("HOME") orelse return null;
    if (home.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}/.cache/kova/store-v1", .{home}) catch null;
}

fn location(key: Key) [65]u8 {
    const text = std.fmt.bytesToHex(key, .lower);
    return text[0..2].* ++ "/".* ++ text[2..].*;
}

fn hex(name: []const u8) bool {
    for (name) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn older(t: Io.Timestamp, now: Io.Timestamp, age: i96) bool {
    return now.nanoseconds - t.nanoseconds > age;
}

fn checksum(key: Key, bytes: []const u8) Key {
    var hash = Blake3.init(.{});
    hash.update(&key);
    hash.update(bytes);
    var out: Key = undefined;
    hash.final(&out);
    return out;
}

const testing = std.testing;

test "body hash covers the entire record regardless of field boundaries" {
    var bytes: [1024]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i);
    var whole: BodyHash = .init(.{});
    whole.update(&bytes);
    var split: BodyHash = .init(.{});
    for (&bytes) |b| split.update(&.{b});
    try std.testing.expectEqual(whole.digest(), split.digest());
    for ([_]usize{ 0, 238, 239, 461, 462, 1023 }) |i| {
        bytes[i] ^= 1;
        var changed: BodyHash = .init(.{});
        changed.update(&bytes);
        try std.testing.expect(!std.mem.eql(u8, &whole.digest(), &changed.digest()));
        bytes[i] ^= 1;
    }
    // The key's zero padding and the zero-filled block tail must not equate lengths,
    // also across chained blocks.
    const zeros: [700]u8 = @splat(0);
    var seen: std.AutoHashMapUnmanaged([16]u8, void) = .empty;
    defer seen.deinit(testing.allocator);
    for (0..zeros.len) |n| {
        var h: BodyHash = .init(.{});
        h.update(zeros[0..n]);
        try testing.expect(!(try seen.getOrPut(testing.allocator, h.digest())).found_existing);
    }
}

test "key fields, builds and domains do not alias" {
    const inputs = struct {
        fn key(comptime B: type, build: Key, domain: []const u8, schema: []const u8, x: []const u8, y: []const u8) Key {
            var b = B.init(build, domain, schema);
            b.add(x);
            b.add(y);
            return b.finish();
        }
    };
    inline for (.{ KeyBuilder, BodyKeyBuilder }) |B| {
        const a = inputs.key(B, @splat(0), "function", "1", "ab", "c");
        const different = [_]Key{
            inputs.key(B, @splat(0), "function", "1", "a", "bc"),
            inputs.key(B, @splat(1), "function", "1", "ab", "c"),
            inputs.key(B, @splat(0), "manifest", "1", "ab", "c"),
            inputs.key(B, @splat(0), "function", "2", "ab", "c"),
        };
        for (different) |k| try testing.expect(!std.mem.eql(u8, &a, &k));
    }
}

fn expectEntry(s: Store, key: Key, expected: []const u8) !void {
    const bytes = s.get(testing.allocator, key, max_payload) orelse return error.TestExpectedEntry;
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(expected, bytes);
}

test "miss on truncation, wrong key, checksum or read limit; put repairs" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Store = .{ .dir = tmp.dir, .io = testing.io };
    const key: Key = @splat(7);
    const path = location(key);
    s.put(key, "contents");
    try expectEntry(s, key, "contents");
    try testing.expect(s.get(testing.allocator, key, 3) == null);
    for ([_]Key{ @splat(8), key }) |k| {
        const digest = checksum(k, "contents");
        try tmp.dir.writeFile(s.io, .{ .sub_path = &path, .data = tag ++ digest ++ "content" });
        try testing.expect(s.get(testing.allocator, key, max_payload) == null);
    }
    const other = checksum(@splat(8), "contents");
    try tmp.dir.writeFile(s.io, .{ .sub_path = &path, .data = tag ++ other ++ "contents" });
    try testing.expect(s.get(testing.allocator, key, max_payload) == null);
    s.put(key, "contents");
    try expectEntry(s, key, "contents");
}

test "bounded shards expire and reclaim abandoned writes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Store = .{ .dir = tmp.dir, .io = testing.io, .shard_bytes = 2 * overhead + 8, .shard_entries = 2 };
    const a: Key = .{7} ++ @as([31]u8, @splat(1));
    const b: Key = .{7} ++ @as([31]u8, @splat(2));
    const c: Key = .{7} ++ @as([31]u8, @splat(3));
    s.put(a, "aaaa");
    s.put(b, "bbbb");
    try expectEntry(s, a, "aaaa");
    const now = Io.Clock.real.now(s.io).nanoseconds;
    const yesterday: Io.File.SetTimestamp = .{ .new = .{ .nanoseconds = now - day } };
    try tmp.dir.setTimestamps(s.io, &location(a), .{ .access_timestamp = yesterday, .modify_timestamp = yesterday });
    s.put(c, "cccc");
    try testing.expect(s.get(testing.allocator, a, max_payload) == null);
    try expectEntry(s, b, "bbbb");
    try expectEntry(s, c, "cccc");
    const big: [60]u8 = @splat('a');
    s.put(a, &big);
    try testing.expect(s.get(testing.allocator, a, max_payload) == null);
    const expired: Io.File.SetTimestamp = .{ .new = .{ .nanoseconds = now - 2 * week } };
    try tmp.dir.setTimestamps(s.io, &location(b), .{ .access_timestamp = expired, .modify_timestamp = expired });
    try tmp.dir.writeFile(s.io, .{ .sub_path = "07/" ++ temporary, .data = "abandoned" });
    s.sweepDaily();
    try testing.expectError(error.FileNotFound, tmp.dir.access(s.io, "07/" ++ temporary, .{}));
    try testing.expect(s.get(testing.allocator, b, max_payload) == null);
    try expectEntry(s, c, "cccc");
}

fn writeMany(s: Store, key: Key, value: u8) void {
    const payload: [8192]u8 = @splat(value);
    for (0..16) |_| s.put(key, &payload);
}

test "concurrent same-key publishers and readers" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Store = .{ .dir = tmp.dir, .io = testing.io };
    const key: Key = @splat(17);
    const first: [8192]u8 = @splat(1);
    s.put(key, &first);
    var group: Io.Group = .init;
    defer group.cancel(s.io);
    try group.concurrent(s.io, writeMany, .{ s, key, 1 });
    try group.concurrent(s.io, writeMany, .{ s, key, 2 });
    for (0..128) |_| {
        const bytes = s.get(testing.allocator, key, max_payload) orelse return error.TestExpectedEntry;
        defer testing.allocator.free(bytes);
        try testing.expect(bytes.len == first.len and (bytes[0] == 1 or bytes[0] == 2));
        try testing.expect(std.mem.allEqual(u8, bytes, bytes[0]));
    }
    try group.await(s.io);
}

fn addMany(s: Store, key: Key, first: u8) void {
    const Add = struct {
        arena: Allocator,
        item: u8,

        fn merged(add: @This(), stored: []const u8) ?[]const u8 {
            const out = add.arena.alloc(u8, stored.len + 1) catch return null;
            @memcpy(out[0..stored.len], stored);
            out[stored.len] = add.item;
            return out;
        }
    };
    for (first..first + 64) |item| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        _ = s.update(arena.allocator(), key, max_payload, Add{ .arena = arena.allocator(), .item = @intCast(item) }, Add.merged);
    }
}

test "concurrent updates of a key keep every writer's merge" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Store = .{ .dir = tmp.dir, .io = testing.io };
    const key: Key = @splat(23);
    var group: Io.Group = .init;
    defer group.cancel(s.io);
    try group.concurrent(s.io, addMany, .{ s, key, 0 });
    try group.concurrent(s.io, addMany, .{ s, key, 64 });
    try group.await(s.io);
    const bytes = s.get(testing.allocator, key, max_payload) orelse return error.TestExpectedEntry;
    defer testing.allocator.free(bytes);
    var seen: [128]bool = @splat(false);
    for (bytes) |b| {
        try testing.expect(!seen[b]);
        seen[b] = true;
    }
    try testing.expectEqual(128, bytes.len);
}

test "a bounded publisher abandons a contended shard" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Store = .{ .dir = tmp.dir, .io = testing.io, .bounded_wait = true };
    const key: Key = @splat(5);
    s.put(key, "first");
    const path = location(key);
    const dir = try s.dir.openDir(s.io, path[0..2], .{});
    defer dir.close(s.io);
    {
        const lock = try s.acquire(dir, .exclusive);
        defer lock.close(s.io);
        s.put(key, "lost");
    }
    const bytes = s.get(testing.allocator, key, max_payload) orelse return error.TestExpectedEntry;
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("first", bytes);
}

/// The machine's cache `name` (`deps`, `obj`, `std-c`), made if it isn't there; null when the
/// environment names no place for it (a variable set to nothing names none).
pub fn cacheDir(arena: Allocator, io: Io, env: *const std.process.Environ.Map, name: []const u8) !?[]const u8 {
    const path = try cachePath(arena, env, name) orelse return null;
    Io.Dir.cwd().createDirPath(io, path) catch |err| switch (err) {
        // A link to a directory, as the case runner gives each case to share `std-c` (`cases.zig`).
        error.NotDir => if ((try Io.Dir.cwd().statFile(io, path, .{})).kind != .directory) return err,
        else => |e| return e,
    };
    return path;
}

/// Where the machine's cache `name` is, made or not (`cacheDir`); null as there.
pub fn cachePath(arena: Allocator, env: *const std.process.Environ.Map, name: []const u8) !?[]const u8 {
    if (nonEmpty(env, "XDG_CACHE_HOME")) |b| return try std.fmt.allocPrint(arena, "{s}/kova/{s}", .{ b, name });
    if (nonEmpty(env, "HOME")) |h| return try std.fmt.allocPrint(arena, "{s}/.cache/kova/{s}", .{ h, name });
    return null;
}

fn nonEmpty(env: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const v = env.get(name) orelse return null;
    return if (v.len > 0) v else null;
}
