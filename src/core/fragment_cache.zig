//! Development fragments use the loader's wire format. A hit also interns the
//! read-only objects its imports name, just as instruction selection would.
const std = @import("std");
const A = std.mem.Allocator;
const image = @import("../native/image.zig");
const wire = @import("../native/wire.zig");
const hashes = @import("../result_hashes.zig");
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
    restored: std.ArrayList(struct { at: usize, digest: *const store.Key }) = .empty,
    verify_probe: store.Key = undefined,

    pub fn open(a: A, p: *const Plan) !?Cache {
        const state = hashes.active orelse return null;
        const db = state.store_handle orelse return null;
        if (p.release or p.sanitizer != .none or @import("../native/x86_64/spill_report.zig").active != null) return null;
        return .{ .a = a, .state = state, .db = db, .plan = p, .buffer = try a.alloc(u8, store.max_value) };
    }

    fn read(c: *Cache, key: store.Key, name: image.Name, fresh: ?*std.Io.Writer, wire_len: usize) ?[]const u8 {
        const Verify = struct {
            fresh: ?*std.Io.Writer,
            wire_len: usize,
            len: *const u32,

            pub fn recompute(v: @This(), _: usize) ![]const u8 {
                const w = v.fresh orelse return &.{};
                // A run or a test that didn't need a pass can have published
                // the same fragment without the optional digest trailer.
                if (v.len.* == w.end + @sizeOf(store.Key)) {
                    var d: store.Key = undefined;
                    std.crypto.hash.Blake3.hash(w.buffered()[0..v.wire_len], &d, .{});
                    try w.writeAll(&d);
                }
                return w.buffered();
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
            if (c.db.verify) _ = c.read(c.verify_probe, name, null, 0);
        }
        const key = hashes.fragmentKey(c.state, c.plan, name) orelse return null;
        if (!c.db.verify) if (c.read(key, name, null, 0)) |bytes| {
            // The loader borrows all names and section bytes from its input.
            const hit = decode(c.a, try c.a.dupe(u8, bytes), pool) catch |err| switch (err) {
                error.NativeWire => return null,
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (hit.digest) |d| if (c.plan.hostedTests()) {
                try c.restored.append(c.a, .{ .at = at, .digest = d });
            };
            return hit.fragment;
        };
        if (c.db.verify) c.verify_probe = key;
        try c.pending.append(c.a, at);
        return null;
    }

    /// Finish the image's batch, including any spans and check summaries.
    pub fn publish(c: *Cache, fragments: []const image.Fragment, pool: *const Pool, digests: ?[]const ?store.Key) !void {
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
};

fn constant(sym: image.Symbol) ?image.Name {
    if (sym.linkage != .imported) return null;
    const name = sym.linkage.imported;
    return if (std.mem.eql(u8, name.scope, Pool.scope)) name else null;
}

fn encode(w: *std.Io.Writer, f: image.Fragment, pool: *const Pool) !usize {
    // The loader omits compiler-only comparison metadata. Don't cache a
    // fragment carrying it if a future dev pass starts emitting it.
    std.debug.assert(f.inlined_digests.len == 0);
    try wire.writeFragment(w, f);
    const wire_len = w.end;
    for (f.symbols) |sym| {
        std.debug.assert(sym.local_code == null);
        const name = constant(sym) orelse continue;
        const id = std.fmt.parseInt(u64, name.spelling, 16) catch unreachable;
        const s = pool.objects.keys()[pool.spelled.get(id).?];
        try wire.putBytes(w, s.bytes);
        try wire.putCount(w, s.alignment);
        try wire.putCount(w, s.texts.len);
        for (s.texts) |t| {
            try wire.putCount(w, t.offset);
            try wire.putBytes(w, t.bytes);
        }
    }
    return wire_len;
}

const Hit = struct { fragment: image.Fragment, digest: ?*const store.Key };

fn decode(a: A, bytes: []const u8, pool: *Pool) !Hit {
    var r: wire.Reader = .{ .rest = bytes };
    const f = try r.fragment(a);
    for (f.symbols) |sym| {
        const name = constant(sym) orelse continue;
        const data = try r.bytes();
        const alignment = try r.int(u32);
        const texts = try r.records(a, Static.Text, try r.int(u32), 8);
        for (texts) |*t| t.* = .{ .offset = try r.int(u32), .bytes = try r.bytes() };
        const actual = try pool.name(.{ .bytes = data, .alignment = alignment, .texts = texts });
        // A digest collision can give the object another name in this image.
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
