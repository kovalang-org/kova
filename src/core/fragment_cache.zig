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

pub const Cache = struct {
    a: A,
    state: *hashes.State,
    db: *store.Store,
    plan: *const Plan,
    buffer: []u8,
    pending: std.ArrayList(usize) = .empty,
    verify_probe: store.Key = undefined,

    pub fn open(a: A, p: *const Plan) !?Cache {
        const state = hashes.active orelse return null;
        const db = state.store_handle orelse return null;
        if (p.release or p.sanitizer != .none or @import("../native/x86_64/spill_report.zig").active != null) return null;
        return .{ .a = a, .state = state, .db = db, .plan = p, .buffer = try a.alloc(u8, store.max_value) };
    }

    fn read(c: *Cache, key: store.Key, name: image.Name, fresh: []const u8) ?[]const u8 {
        const Verify = struct {
            bytes: []const u8,
            pub fn recompute(v: @This(), _: usize) ![]const u8 {
                return v.bytes;
            }
        };
        var lens: [1]u32 = undefined;
        _ = c.db.getMany(&.{key}, c.buffer, &lens, Verify{ .bytes = fresh }) catch {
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
            if (c.db.verify) _ = c.read(c.verify_probe, name, &.{});
        }
        const key = hashes.fragmentKey(c.state, c.plan, name) orelse return null;
        if (!c.db.verify) if (c.read(key, name, &.{})) |bytes| {
            // The loader borrows all names and section bytes from its input.
            return decode(c.a, try c.a.dupe(u8, bytes), pool) catch |err| switch (err) {
                error.NativeWire => null,
                error.OutOfMemory => error.OutOfMemory,
            };
        };
        if (c.db.verify) c.verify_probe = key;
        try c.pending.append(c.a, at);
        return null;
    }

    /// Finish the image's batch, including any spans and check summaries.
    pub fn publish(c: *Cache, fragments: []const image.Fragment, pool: *const Pool) !void {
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
            encode(&w, f, pool) catch continue; // A value larger than the store limit.
            if (c.db.verify and c.read(key, name, w.buffered()) != null) continue;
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

fn encode(w: *std.Io.Writer, f: image.Fragment, pool: *const Pool) !void {
    // The loader omits compiler-only comparison metadata. Don't cache a
    // fragment carrying it if a future dev pass starts emitting it.
    std.debug.assert(f.inlined_digests.len == 0);
    try wire.writeFragment(w, f);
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
}

fn decode(a: A, bytes: []const u8, pool: *Pool) !image.Fragment {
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
    if (r.rest.len != 0) return error.NativeWire;
    return f;
}
