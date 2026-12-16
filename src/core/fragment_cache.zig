//! Development fragments use the loader's wire format. A hit also interns the
//! read-only objects its imports name, just as instruction selection would.
const std = @import("std");
const A = std.mem.Allocator;
const image = @import("../native/image.zig");
const wire = @import("../native/wire.zig");
const hashes = @import("../driver/fragment_hashes.zig");
const World = @import("../result_hashes.zig").World;
const store = @import("../body_store.zig");
const Plan = @import("plan.zig").Plan;
const Pool = @import("constant.zig").Pool;
const Static = @import("graph.zig").Static;

/// A hosted test image publishes after pass lookup, before launching any tests.
/// This way only fragments actually hashed for a pass pay for a digest.
pub const TestBatch = struct {
    cache: Cache,
    pool: Pool,

    pub fn restore(b: *const TestBatch, digests: []?store.Key) void {
        for (b.cache.restored.items) |r| digests[r.at] = r.digest.*;
    }

    pub fn publish(b: *TestBatch, fragments: []const image.Fragment, digests: ?[]const ?store.Key) !void {
        try b.cache.publish(fragments, &b.pool, digests);
    }
};

pub const Cache = struct {
    a: A,
    state: *hashes.State,
    db: *store.Store,
    plan: *const Plan,
    buffer: []u8,
    pending: std.ArrayList(usize) = .empty,
    /// Results carried from another world, written again under this world's keys.
    carried: std.ArrayList(struct { name: image.Name, record: World.Record }) = .empty,
    restored: std.ArrayList(struct { at: usize, digest: *const store.Key }) = .empty,
    /// The last miss's key, for the second probe. Null: it had none.
    verify_probe: ?store.Key = null,

    pub fn open(a: A, p: *const Plan) !?Cache {
        const check = @import("../result_hashes.zig").active orelse return null;
        const db = check.store_handle orelse return null;
        if (p.release or p.sanitizer != .none or @import("../mir/spill_report.zig").active != null) return null;
        // Verification encodes a world's fresh fragments here to compare them.
        return .{ .a = a, .state = hashes.active.?, .db = db, .plan = p, .buffer = if (check.world != null and !db.verify) &.{} else try a.alloc(u8, store.max_value) };
    }

    /// In verify mode the fresh bytes `stored` must equal. A run or a test
    /// that didn't need a pass can have published the same fragment without
    /// the optional digest trailer.
    fn expected(fresh: ?*std.Io.Writer, wire_len: usize, stored: usize) ![]const u8 {
        const w = fresh orelse return &.{};
        if (stored == w.end + @sizeOf(store.Key)) {
            var d: store.Key = undefined;
            std.crypto.hash.Blake3.hash(w.buffered()[0..wire_len], &d, .{});
            try w.writeAll(&d);
        }
        return w.buffered();
    }

    fn read(c: *Cache, key: store.Key, name: image.Name, fresh: ?*std.Io.Writer, wire_len: usize) ?[]const u8 {
        if (c.state.check.world) |w| {
            const stored = w.get(.fragment, key) orelse return null;
            if (c.db.verify) {
                const want = expected(fresh, wire_len, stored.len) catch &.{};
                if (!std.mem.eql(u8, want, stored)) std.debug.panic("package world fragment mismatch for {s}|{s}", .{ name.scope, name.spelling });
            }
            return stored;
        }
        const Verify = struct {
            fresh: ?*std.Io.Writer,
            wire_len: usize,
            len: *const u32,

            pub fn recompute(v: @This(), _: usize) ![]const u8 {
                return expected(v.fresh, v.wire_len, v.len.*);
            }
        };
        var lens: [1]u32 = undefined;
        _ = c.db.getMany(&.{key}, c.buffer, &lens, Verify{ .fresh = fresh, .wire_len = wire_len, .len = &lens[0] }) catch {
            std.debug.panic("fragment mismatch for {s}|{s} ({x})", .{ name.scope, name.spelling, &key });
        };
        return if (lens[0] == store.miss) null else c.buffer[0..lens[0]];
    }

    /// Called just before the next fragment is made. Keep its position, not a
    /// pointer: the list grows, and later containment scopes can veto a write.
    pub fn lookup(c: *Cache, name: image.Name, pool: *Pool, at: usize) !?image.Fragment {
        // A second probe after translation replaces the early miss. Only
        // the key including the operator dependencies can publish or hit.
        if (c.pending.getLastOrNull() == at) {
            _ = c.pending.pop();
            // Verification must also catch an erroneous early hit. No valid
            // fragment encodes to zero bytes.
            if (c.db.verify) if (c.verify_probe) |key| {
                _ = c.read(key, name, null, 0);
            };
        }
        c.verify_probe = null;
        const world = c.state.check.world;
        // A new world with no previous one has nothing to probe.
        if (world) |w| if (!w.probes()) {
            try c.pending.append(c.a, at);
            return null;
        };
        const carry = if (world) |w| !w.exact else false;
        const key = (if (carry) hashes.carriedFragmentKey(c.state, c.plan, name) else if (world != null) try hashes.localFragmentKey(c.state, c.plan, name) else hashes.fragmentKey(c.state, c.plan, name)) orelse {
            // Not carried, but still eligible for this world.
            if (carry) try c.pending.append(c.a, at);
            return null;
        };
        const found: ?World.Record = if (c.db.verify) null else if (world) |w| w.record(.fragment, key) else if (c.read(key, name, null, 0)) |bytes| .{ .bytes = bytes, .key = key } else null;
        if (found) |record| {
            // The loader borrows all names and section bytes from its input.
            // A package world's blocks live as long as the build.
            const hit = decode(c.a, if (world != null) record.bytes else try c.a.dupe(u8, record.bytes), pool) catch |err| switch (err) {
                error.NativeWire => return null,
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (carry) try c.carried.append(c.a, .{ .name = name, .record = record });
            if (hit.digest) |d| if (c.plan.hostedTests()) {
                try c.restored.append(c.a, .{ .at = at, .digest = d });
            };
            return hit.fragment;
        }
        if (c.db.verify) c.verify_probe = key;
        try c.pending.append(c.a, at);
        return null;
    }

    /// Finish the image's batch, including any spans and check summaries.
    pub fn publish(c: *Cache, fragments: []const image.Fragment, pool: *const Pool, digests: ?[]const ?store.Key) !void {
        if (c.state.check.world) |w| return c.publishWorld(w, fragments, pool, digests);
        for (c.pending.items) |i| {
            const f = fragments[i];
            const name = switch (f.symbols[0].linkage) {
                .global, .exported => |d| d.name,
                else => unreachable,
            };
            const key = hashes.fragmentKey(c.state, c.plan, name) orelse continue;
            const space = c.db.reserve() orelse {
                // Publishing is optional, but verification needs the fresh bytes.
                if (c.db.verify) return error.OutOfMemory;
                break;
            };
            var w: std.Io.Writer = .fixed(space);
            const wire_len = encode(&w, f, pool) catch continue; // A value larger than the store limit.
            if (c.db.verify and c.read(key, name, &w, wire_len) != null) continue;
            if (digests) |list| if (list[i]) |d| {
                if (space.len - w.end >= d.len) try w.writeAll(&d);
            };
            c.db.commit(key, w.end);
        }
        c.db.flush();
    }

    fn publishWorld(c: *Cache, w: *World, fragments: []const image.Fragment, pool: *const Pool, digests: ?[]const ?store.Key) !void {
        for (c.carried.items) |r| {
            try w.carryFragment(try hashes.localFragmentKey(c.state, c.plan, r.name) orelse continue, r.record);
        }
        for (c.pending.items) |i| {
            const f = fragments[i];
            const name = switch (f.symbols[0].linkage) {
                .global, .exported => |d| d.name,
                else => unreachable,
            };
            const key = try hashes.localFragmentKey(c.state, c.plan, name) orelse continue;
            // An exact world keeps what it has; a new one writes the verified carry.
            if (c.db.verify and c.verified(w, f, pool, name) and w.exact) continue;
            const len = encodeWorld(w, f, pool, if (digests) |list| list[i] else null) orelse continue;
            w.commit(key, len);
        }
    }

    /// Whether the fragment an ordinary lookup would take matches a fresh encoding.
    fn verified(c: *Cache, w: *World, f: image.Fragment, pool: *const Pool, name: image.Name) bool {
        if (!w.probes()) return false;
        const key = (if (w.exact) hashes.localFragmentKey(c.state, c.plan, name) catch null else hashes.carriedFragmentKey(c.state, c.plan, name)) orelse return false;
        var fresh: std.Io.Writer = .fixed(c.buffer);
        const wire_len = encode(&fresh, f, pool) catch return false;
        return c.read(key, name, &fresh, wire_len) != null;
    }
};

/// Larger than a record, or than what the block had left: retry once with
/// a whole record's space.
fn encodeWorld(w: *World, f: image.Fragment, pool: *const Pool, digest: ?store.Key) ?usize {
    for ([_]usize{ 0, @import("../package_store.zig").max_record }) |minimum| {
        const space = w.reserve(.fragment, minimum) orelse return null;
        var out: std.Io.Writer = .fixed(space);
        _ = encode(&out, f, pool) catch continue;
        if (digest) |d| if (space.len - out.end >= d.len) out.writeAll(&d) catch unreachable;
        return out.end;
    }
    return null;
}

fn constant(sym: image.Symbol) ?image.Name {
    if (sym.linkage != .imported) return null;
    const name = sym.linkage.imported;
    return if (std.mem.eql(u8, name.scope, Pool.scope)) name else null;
}

pub fn encode(w: *std.Io.Writer, f: image.Fragment, pool: *const Pool) !usize {
    // The loader omits compiler-only comparison metadata. Don't cache a
    // fragment carrying it if a future dev pass starts emitting it.
    std.debug.assert(f.inlined_digests.len == 0);
    try wire.writeFragment(w, f);
    const wire_len = w.end;
    for (f.symbols) |sym| {
        std.debug.assert(sym.local_code == null);
        const name = constant(sym) orelse continue;
        const s = pool.objects.keys()[pool.spelled.get(name.spelling).?];
        try wire.putBytes(w, s.bytes);
        try wire.putCountPair(w, s.alignment, s.texts.len);
        for (s.texts) |t| {
            try wire.putCountPair(w, t.offset, t.bytes.len);
            try w.writeAll(t.bytes);
        }
    }
    return wire_len;
}

const Hit = struct { fragment: image.Fragment, digest: ?*const store.Key };

pub fn decode(a: A, bytes: []const u8, pool: *Pool) !Hit {
    var r: wire.Reader = .{ .rest = bytes };
    const f = try r.fragment(a);
    for (f.symbols) |sym| {
        const name = constant(sym) orelse continue;
        const data = try r.bytes();
        const alignment = try r.int(u32);
        const texts = try r.records(a, Static.Text, try r.int(u32), 8);
        for (texts) |*t| t.* = .{ .offset = try r.int(u32), .bytes = try r.bytes() };
        const actual = try pool.name(.{ .bytes = data, .alignment = alignment, .texts = texts });
        if (!std.mem.eql(u8, actual.spelling, name.spelling)) return error.NativeWire;
    }
    // Only this exact, unmodified fragment can reuse the digest. Pooled
    // objects have their own fragments in the test's reach.
    return .{ .fragment = f, .digest = switch (r.rest.len) {
        0 => null,
        @sizeOf(store.Key) => r.rest[0..@sizeOf(store.Key)],
        else => return error.NativeWire,
    } };
}

test "package blocks: loader borrows the exact fragment, pool and optional test digest" {
    const t = std.testing;
    const Key = store.Key;
    const root_a: Key = @splat(1);
    const first: Key = @splat(3);
    const second: Key = @splat(4);
    var f = try @import("../package_store.zig").TestFixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var pool: Pool = .{ .a = a, .pointer = @fromBackingInt(7) };
    const object = try pool.name(.{ .bytes = "0000000000000000data", .alignment = 8, .texts = &.{.{ .offset = 0, .bytes = "text" }} });
    const fragment: image.Fragment = .{
        .sections = &.{.{ .permissions = .read_only, .bytes = "payload", .alignment = .@"8" }},
        .symbols = &.{.{ .linkage = .{ .imported = object } }},
        .fixups = &.{.{ .section = 0, .offset = 0, .symbol = 0, .kind = pool.pointer, .addend = -3 }},
    };
    var buf: [512]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&buf);
    const wire_len = try encode(&expected, fragment, &pool);
    var digest: Key = undefined;
    std.crypto.hash.Blake3.hash(expected.buffered()[0..wire_len], &digest, .{});
    const pkg = f.package(.check);
    var w = pkg.begin(root_a, "m").?;
    var direct: std.Io.Writer = .fixed(w.reserve(.fragment, 0).?);
    _ = try encode(&direct, fragment, &pool);
    try direct.writeAll(&digest);
    w.commit(first, direct.end);
    w.add(.fragment, second, expected.buffered());
    try t.expect(w.finish(a));
    const index = pkg.open(a, root_a).?.load(a, .fragment);
    for ([_]Key{ first, second }, 0..) |key, i| {
        var restored: Pool = .{ .a = a, .pointer = pool.pointer };
        const bytes = index.get(key).?;
        const hit = try decode(a, bytes, &restored);
        const data = hit.fragment.sections[0].bytes;
        const at = std.mem.indexOf(u8, bytes, "payload").?;
        try t.expect(data.ptr == bytes[at..].ptr);
        try t.expectEqual(i == 0, hit.digest != null);
        if (hit.digest) |d| try t.expectEqualSlices(u8, &digest, d);
        var out: [512]u8 = undefined;
        var encoded: std.Io.Writer = .fixed(&out);
        try t.expectEqual(wire_len, try encode(&encoded, hit.fragment, &restored));
        try t.expectEqualSlices(u8, expected.buffered(), encoded.buffered());
    }
}
