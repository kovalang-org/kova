//! Structural checks for copy admission, recursive routing and late splices.
const std = @import("std");
const G = @import("../core/graph.zig");
const Ix = @import("../core/index.zig");
const Inline = @import("../core/opt/inline.zig");
const S = @import("../core/opt/specialise.zig");
const V = @import("../core/opt/variant.zig");
const A = std.mem.Allocator;

const entry: G.Entry = @fromBackingInt(0);
const code: G.Value = @fromBackingInt(0);
const context: G.Value = @fromBackingInt(1);
const identity: G.Code = .{ .closure = @fromBackingInt(0) };
const callback: G.Shape = .{ .params = &.{.ptr}, .result = G.word };
const wrapper: G.Shape = .{ .params = &.{ .ptr, .ptr }, .result = G.word };

fn index(g: *const G.Graph, entries: []const G.Shape) !Ix.Index {
    return @import("../core/verify.zig").indexed(.init("opt", "specialise fixture"), g, entries, &.{}, 0, 0, 2, 0);
}

const Resolver = struct {
    copies: S.Copies = .{},
    known: ?S.Key = null,
    approve: []const G.Value = &.{},

    pub fn prepare(r: *const Resolver, _: A, _: *Ix.Index) A.Error!?S.Key {
        return r.known;
    }

    pub fn codeParams(_: *const Resolver, callee: G.Entry) []const G.Value {
        return if (callee == entry) &.{code} else &.{};
    }

    pub fn specialise(r: *Resolver, key: S.Key) A.Error!?G.Entry {
        if (std.mem.indexOfScalar(G.Value, r.approve, key.lane) == null) return null;
        return @fromBackingInt(@as(u32, @intCast(1 + (r.copies.claim(key) orelse return null))));
    }
};

test "specialisation bounds new entries but can reuse a copy at either cap" {
    var copies: S.Copies = .{};
    var key: S.Key = .{ .callee = entry, .lane = code, .code = identity };
    for (0..S.Copies.image_cap / S.Copies.callee_cap) |callee| {
        key.callee = @fromBackingInt(@intCast(callee));
        for (0..S.Copies.callee_cap) |target| {
            key.code = .{ .closure = @fromBackingInt(@intCast(target)) };
            try std.testing.expectEqual(callee * S.Copies.callee_cap + target, copies.claim(key).?);
        }
        const last = key;
        key.code = .{ .closure = @fromBackingInt(S.Copies.callee_cap) };
        try std.testing.expectEqual(null, copies.claim(key));
        try std.testing.expectEqual(copies.len - 1, copies.claim(last).?);
    }
    key.callee = @fromBackingInt(S.Copies.image_cap);
    try std.testing.expectEqual(null, copies.claim(key));
    try std.testing.expectEqual(0, copies.claim(.{ .callee = entry, .lane = code, .code = identity }).?);
}

test "recursive forwarding targets one copy; the callback uses the actual context lane" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try G.Graph.init(a, wrapper);
    const n = try g.emit(G.word, .{ .call_indirect = .{ .code = code, .shape = callback, .args = &.{context}, .site = null } });
    const cond = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ n, try g.emit(G.word, .{ .iconst = 0 }) } } });
    const stop = try g.block();
    const recurse = try g.block();
    g.end(.{ .branch = .{ .cond = cond, .yes = stop, .no = recurse } });
    g.begin(stop);
    g.end(.{ .ret = n });
    g.begin(recurse);
    g.end(.{ .ret = try g.emit(G.word, .{ .call = .{ .callee = entry, .args = &.{ code, context }, .site = null } }) });
    var ix = try index(&g, &.{wrapper});
    var r: Resolver = .{};
    r.approve = try S.eligible(a, a, &ix, &.{ code, context }, &r);
    try std.testing.expectEqualSlices(G.Value, &.{code}, r.approve);
    r.known = .{ .callee = entry, .lane = code, .code = identity };
    const copy = (try r.specialise(r.known.?)).?;
    var counts: S.Counts = .{};
    const out = (try S.run(a, &ix, &r, &counts)).?;
    const after = try index(&out, &.{ wrapper, wrapper });
    try std.testing.expectEqual(1, r.copies.len);
    try std.testing.expectEqual(1, counts.redirected);
    for (out.insts.items) |inst| switch (inst.op) {
        .call_indirect => |c| {
            try std.testing.expectEqual(identity, S.at(&after, c.code).?);
            try std.testing.expectEqualSlices(G.Value, &.{context}, c.args);
        },
        .call => |c| {
            try std.testing.expectEqual(copy, c.callee);
            try std.testing.expectEqual(identity, S.at(&after, c.args[0]).?);
            try std.testing.expectEqual(context, c.args[1]);
        },
        else => {},
    };

    const selected = try @import("../mir/mir.zig").select(&out, .{ .rules = &@import("../mir/x86_64_env.zig").rules, .direct_code = true });
    var callback_calls: usize = 0;
    for (selected.insts.items) |inst| switch (inst.op) {
        .call_indirect => return error.IndirectKnownCallback,
        .call => |target| if (std.meta.eql(target, identity)) {
            callback_calls += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(1, callback_calls);

    var escaping = try G.Graph.init(a, wrapper);
    // One use as code and one as context is not a code-only formal.
    escaping.end(.{ .ret = try escaping.emit(G.word, .{ .call_indirect = .{ .code = code, .shape = callback, .args = &.{code}, .site = null } }) });
    ix = try index(&escaping, &.{});
    try std.testing.expectEqual(0, (try S.eligible(a, a, &ix, &.{code}, &r)).len);
}

const Late = struct {
    body: *const V.Variant,
    leaf: *const V.Variant,
    ledger: Inline.Repeats,
    requests: usize = 0,

    pub fn repeats(l: *Late) *Inline.Repeats {
        return &l.ledger;
    }

    pub fn specialising(_: *const Late) bool {
        return true;
    }

    pub fn codeParams(_: *const Late, _: G.Entry) []const G.Value {
        return &.{};
    }

    pub fn specialise(_: *Late, _: S.Key) A.Error!?G.Entry {
        unreachable;
    }

    pub fn resolve(l: *Late, target: Inline.Target) A.Error!?*const V.Variant {
        l.requests += 1;
        return switch (target) {
            .entry => l.body,
            .closure => |id| if (id == identity.closure) l.leaf else return error.OutOfMemory,
            .outline => null,
        };
    }
};

test "a splice visits only newly known code and maps the split check to its tail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var variants: V.Store = .{};
    defer variants.deinit();
    const here: G.Site = .{ .file = "caller.kova", .line = 1, .col = 1 };
    var leaf = try G.Graph.init(a, callback);
    const ops = 128;
    for (0..ops - 1) |_| _ = try leaf.emit(G.word, .{ .iconst = 0 });
    leaf.end(.{ .ret = try leaf.emit(G.word, .{ .iconst = 17 }) });
    var body = try G.Graph.init(a, wrapper);
    const known = try body.emit(.ptr, .{ .closure_addr = @fromBackingInt(1) });
    const x = try body.emit(G.word, .{ .call_indirect = .{ .code = known, .shape = callback, .args = &.{context}, .site = null } });
    const y = try body.emit(G.word, .{ .call_indirect = .{ .code = code, .shape = callback, .args = &.{context}, .site = null } });
    const guard = body.current.?;
    _ = try body.guard(.{ .fits = .{ .op = .add, .operands = .{ x, y } } }, here);
    body.end(.{ .ret = try body.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ x, y }, .checked_at = guard } }) });
    var r: Late = .{
        .body = (try variants.keep(&(try index(&body, &.{})))).?,
        .leaf = (try variants.keep(&(try index(&leaf, &.{})))).?,
        .ledger = .{ .a = a },
    };
    var caller = try G.Graph.init(a, callback);
    const addr = try caller.emit(.ptr, identity.address());
    caller.end(.{ .ret = try caller.emit(G.word, .{ .call = .{ .callee = entry, .args = &.{ addr, code }, .site = here } }) });
    var counts: Inline.Counts = .{};
    const out = (try Inline.run(a, a, &caller, &(try index(&caller, &.{wrapper})), &r, .{}, &counts)).?;
    _ = try index(&out, &.{wrapper});
    try std.testing.expectEqual(2, r.requests);
    try std.testing.expectEqual(2, counts.spliced);
    try std.testing.expectEqual(ops, r.ledger.used.get(r.leaf).?);
    try std.testing.expect(!r.ledger.used.contains(r.body)); // small wrapper

    // The exhausted account leaves the callback in place but still lets
    // the small wrapper splice, with the check and its operands intact.
    r.ledger.used.getPtr(r.leaf).?.* = V.splice_insts;
    counts = .{};
    const refused = (try Inline.run(a, a, &caller, &(try index(&caller, &.{wrapper})), &r, .{}, &counts)).?;
    const ix = try index(&refused, &.{wrapper});
    try std.testing.expectEqual(1, counts.spliced);
    try std.testing.expectEqual(1, counts.growth);
    try std.testing.expectEqual(V.splice_insts, r.ledger.used.get(r.leaf).?);
    var known_calls: usize = 0;
    for (refused.insts.items) |inst| {
        if (inst.op != .call_indirect) continue;
        const c = inst.op.call_indirect;
        const target = S.at(&ix, c.code) orelse continue;
        if (std.meta.eql(target, identity)) known_calls += 1;
    }
    try std.testing.expectEqual(1, known_calls);
}
