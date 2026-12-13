//! Graph fixtures for splice policy and invariants that program output alone
//! cannot distinguish from leaving the call in place.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Values = @import("../values.zig");
const Verify = @import("../verify.zig");
const Inline = @import("inline.zig");
const Promote = @import("promote.zig");
const V = @import("variant.zig");
const A = std.mem.Allocator;

const Resolver = struct {
    variant: *const V.Variant,
    requests: usize = 0,

    pub fn resolve(r: *Resolver, target: Inline.Target) A.Error!?*const V.Variant {
        r.requests += 1;
        return switch (target) {
            .entry => |e| if (@backingInt(e) == 0) r.variant else null,
            .closure => r.variant,
            .outline => null,
        };
    }
};

const inherited: G.Site = .{ .file = "std.kova", .line = 90, .col = 1, .inherited = true };
const here: G.Site = .{ .file = "caller.kova", .line = 7, .col = 3 };

fn index(g: *const G.Graph, shapes: []const G.Shape) !Ix.Index {
    return Verify.indexed(.{ .scope = "inline", .spelling = "fixture" }, g, shapes, &.{}, 0, 0, 1, 0);
}

fn jump(g: *G.Graph) !void {
    const next = try g.block();
    g.end(.{ .jump = .{ .to = next } });
    g.begin(next);
}

test "splicing a known indirect call closes its result home; checks refer to the split block's tail" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var store: V.Store = .{};
    defer store.deinit();

    const shape: G.Shape = .{ .params = &.{.ptr}, .result = G.word };
    var callee = try G.Graph.init(a, shape);
    const seven = try callee.emit(G.word, .{ .iconst = 7 });
    try callee.effect(.{ .store = .{ .pointer = @fromBackingInt(0), .value = seven } });
    callee.end(.{ .ret = seven });
    var r: Resolver = .{ .variant = (try store.keep(&(try index(&callee, &.{})))).? };

    var caller = try G.Graph.init(a, .{ .params = &.{}, .result = G.word });
    const home = try caller.emit(.ptr, .{ .slot_addr = try caller.slot(8, 8) });
    const code = try caller.emit(.ptr, .{ .closure_addr = @fromBackingInt(0) });
    const result = try caller.emit(G.word, .{ .call_indirect = .{ .code = code, .shape = shape, .args = &.{home}, .site = here } });
    const read = try caller.emit(G.word, .{ .load = .{ .pointer = home } });
    const pair: G.Pair = .{ result, read };
    const checked = caller.current.?;
    _ = try caller.guard(.{ .fits = .{ .op = .add, .operands = pair } }, here);
    caller.end(.{ .ret = try caller.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = pair, .checked_at = checked } }) });

    var counts: Inline.Counts = .{};
    const out = (try Inline.run(a, a, &caller, &(try index(&caller, &.{})), &r, false, &counts)).?;
    try std.testing.expectEqual(1, counts.spliced);
    var ix = try index(&out, &.{});
    var promotion: Promote.Counts = .{};
    const promoted = (try Promote.run(a, &out, &ix, &promotion)).?;
    _ = try index(&promoted, &.{});
    try std.testing.expectEqual(0, promoted.slots.items.len);
}

test "nested inherited sites compose where they are used, copied effects stay in order, and the variant is independent of scratch" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var leave: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer leave.deinit();
    const tmp = leave.allocator();
    var store: V.Store = .{};
    defer store.deinit();
    const shape: G.Shape = .{ .params = &.{.bool_}, .result = .bool_ };
    const external: G.Shape = .{ .params = &.{.ptr}, .result = null };
    const shapes = [_]G.Shape{ shape, external };
    const cond: G.Value = @fromBackingInt(0);
    const site_arg: G.Value = @fromBackingInt(1);
    var leaf = try G.Graph.init(tmp, shape);
    const yes = try leaf.block();
    const no = try leaf.block();
    leaf.end(.{ .branch = .{ .cond = cond, .yes = yes, .no = no } });
    leaf.begin(yes);
    const slot = try leaf.slot(8, 8);
    const addr = try leaf.emit(.ptr, .{ .slot_addr = slot });
    try leaf.effect(.{ .store = .{ .pointer = addr, .value = site_arg } });
    try leaf.effect(.{ .call = .{ .callee = @fromBackingInt(1), .args = try tmp.dupe(G.Value, &.{site_arg}), .site = null } });
    leaf.end(.{ .ret = cond });
    leaf.begin(no);
    var at = inherited;
    at.file = try tmp.dupe(u8, at.file);
    leaf.end(.{ .panic = .{ .site = at, .reason = .{ .message = try tmp.dupe(u8, "leaf") } } });
    var r: Resolver = .{ .variant = (try store.keep(&(try index(&leaf, &shapes)))).? };
    _ = leave.reset(.free_all);

    var wrapper = try G.Graph.init(a, shape);
    wrapper.end(.{ .ret = try wrapper.emit(.bool_, .{ .call = .{ .callee = @fromBackingInt(0), .args = &.{cond}, .site = inherited } }) });
    var counts: Inline.Counts = .{};
    const mid = (try Inline.run(a, a, &wrapper, &(try index(&wrapper, &shapes)), &r, false, &counts)).?;
    r.variant = (try store.keep(&(try index(&mid, &shapes)))).?;
    var caller = try G.Graph.init(a, shape);
    caller.end(.{ .ret = try caller.emit(.bool_, .{ .call = .{ .callee = @fromBackingInt(0), .args = &.{cond}, .site = here } }) });
    const out = (try Inline.run(a, a, &caller, &(try index(&caller, &shapes)), &r, false, &counts)).?;
    const ix = try index(&out, &shapes);
    var panics: u32 = 0;
    for (out.blocks.items) |b| if (b.term.? == .panic) {
        try std.testing.expectEqual(here.line, b.term.?.panic.site.line);
        try std.testing.expectEqualStrings("leaf", b.term.?.panic.reason.message);
        panics += 1;
    };
    try std.testing.expectEqual(1, panics);
    for (out.insts.items, 0..) |inst, i| {
        if (inst.op != .call) continue;
        const call = inst.op.call;
        try std.testing.expectEqual(@as(G.Entry, @fromBackingInt(1)), call.callee);
        try std.testing.expectEqual(here.line, call.site.?.line);
        try std.testing.expectEqualStrings("caller.kova:7:3", ix.op(call.args[0]).?.data_addr);
        try std.testing.expectEqual(.store, std.meta.activeTag(out.insts.items[i - 1].op));
        // Made in the arm that passes it, not before the leaf's branch.
        try std.testing.expectEqual(ix.def(out.insts.items[i - 1].op.store.pointer).?.block, ix.def(call.args[0]).?.block);
        return;
    }
    return error.MissingCall;
}

fn callAt(g: *G.Graph, line: u32) !void {
    var site = here;
    site.line = line;
    try g.effect(.{ .call = .{ .callee = @fromBackingInt(0), .args = &.{}, .site = site } });
}

fn remaining(g: *const G.Graph, a: A) ![]const u32 {
    var left: std.ArrayList(u32) = .empty;
    for (g.insts.items) |inst| if (inst.op == .call) try left.append(a, inst.op.call.site.?.line);
    return left.items;
}

test "the variant budget can exceed a 32-bit count" {
    const store = V.Store.init(3_000_000);
    try std.testing.expectEqual(6_144_000_000, store.limit);
}

test "81 instructions need large placement; the variant cap counts graph rows and literal bytes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var leaf = try G.Graph.init(a, .{ .params = &.{}, .result = null });
    for (0..80) |_| _ = try leaf.emit(G.word, .{ .iconst = 0 });
    try std.testing.expect(V.small(&leaf));
    const literal = "payload";
    _ = try leaf.emit(.ptr, .{ .data_addr = literal });
    try std.testing.expect(!V.small(&leaf));
    leaf.end(.{ .ret = null });
    const ix = try index(&leaf, &.{});

    var store = V.Store.init(6000);
    defer store.deinit();
    try std.testing.expectEqual(6000 * 2 * 1024, store.limit);
    // One body, 81 instructions, one block, 82 value types (including the
    // inherited site), one RPO entry, and the bytes of the literal.
    const cost = 384 + 81 * 128 + 96 + 82 * 4 + 4 + literal.len;
    store.limit = 2 * cost - 1;
    try std.testing.expect((try store.keep(&ix)) != null);
    try std.testing.expect((try store.keep(&ix)) == null);
    try std.testing.expectEqual(cost, store.units);
    try std.testing.expectEqual(1, store.kept);
    try std.testing.expectEqual(1, store.capped);
    store.limit += 1;
    try std.testing.expect((try store.keep(&ix)) != null);
    try std.testing.expectEqual(2 * cost, store.units);
}

test "large callees splice in loops or a small wrapper's entry, but not its growth arm" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unit: G.Shape = .{ .params = &.{}, .result = null };
    var leaf = try G.Graph.init(a, unit);
    for (0..29) |_| try jump(&leaf);
    leaf.end(.{ .ret = null });
    try std.testing.expect(!V.small(&leaf));
    var store: V.Store = .{};
    defer store.deinit();
    var r: Resolver = .{ .variant = (try store.keep(&(try index(&leaf, &.{unit})))).? };
    const Case = enum { loop, entry, arm };
    for (std.enums.values(Case)) |where| {
        var g = try G.Graph.init(a, .{ .params = &.{.bool_}, .result = null });
        if (where != .arm) try callAt(&g, 1);
        if (where == .loop) {
            for (0..30) |_| try jump(&g);
            try callAt(&g, 2);
            const again = g.current.?;
            const exit = try g.block();
            g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = again, .no = exit } });
            g.begin(exit);
            try callAt(&g, 3);
        } else if (where == .arm) {
            try jump(&g);
            try callAt(&g, 3);
        }
        g.end(.{ .ret = null });
        var counts: Inline.Counts = .{};
        const out = try Inline.run(a, a, &g, &(try index(&g, &.{unit})), &r, false, &counts);
        switch (where) {
            .loop => try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, try remaining(&out.?, a)),
            .entry => try std.testing.expectEqualSlices(u32, &.{}, try remaining(&out.?, a)),
            .arm => try std.testing.expect(out == null),
        }
        if (out) |edited| _ = try index(&edited, &.{unit});
    }
}

test "callee admission caps padded slot bytes at 4 KiB" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var store: V.Store = .{};
    defer store.deinit();
    var leaf = try G.Graph.init(arena.allocator(), .{ .params = &.{}, .result = null });
    _ = try leaf.slot(4089, 8); // with worst-case padding, exactly 4096
    leaf.end(.{ .ret = null });
    try std.testing.expect((try store.keep(&(try index(&leaf, &.{})))) != null);
    leaf.slots.items[0].size += 1;
    try std.testing.expect((try store.keep(&(try index(&leaf, &.{})))) == null);
}

test "growth charges copied storage and visits hot blocks first, then each block's deferred suffix" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unit: G.Shape = .{ .params = &.{}, .result = null };
    var leaf = try G.Graph.init(a, unit);
    _ = try leaf.slot(1024, 1);
    leaf.end(.{ .ret = null });
    var store: V.Store = .{};
    defer store.deinit();
    var r: Resolver = .{ .variant = (try store.keep(&(try index(&leaf, &.{unit})))).? };
    var caller = try G.Graph.init(a, .{ .params = &.{.bool_}, .result = null });
    try callAt(&caller, 1);
    try callAt(&caller, 2); // deferred until after block 1
    try jump(&caller);
    try callAt(&caller, 3);
    try callAt(&caller, 4);
    try jump(&caller);
    const head = caller.current.?;
    try callAt(&caller, 5);
    try callAt(&caller, 6);
    const exit = try caller.block();
    caller.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = head, .no = exit } });
    caller.begin(exit);
    caller.end(.{ .ret = null });
    var counts: Inline.Counts = .{};
    const out = (try Inline.run(a, a, &caller, &(try index(&caller, &.{unit})), &r, false, &counts)).?;
    _ = try index(&out, &.{unit});
    try std.testing.expectEqual(6, r.requests);
    try std.testing.expectEqual(4, counts.spliced);
    try std.testing.expectEqual(2, counts.growth);
    try std.testing.expectEqualSlices(u32, &.{ 2, 4 }, try remaining(&out, a));
}

test "an incoming array's receipt splices only onto a slot whose stored layout is that array" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var store: V.Store = .{};
    defer store.deinit();
    const shape: G.Shape = .{ .params = &.{ .ptr, G.word }, .result = G.status };
    var leaf = try G.Graph.init(a, shape);
    const base: G.Value = @fromBackingInt(0);
    const item: G.Value = @fromBackingInt(1);
    const four = try leaf.emit(G.word, .{ .iconst = 4 });
    const guard = try leaf.guard(.{ .index = .{ item, four } }, inherited);
    const one = try leaf.emit(G.word, .{ .iconst = 1 });
    const offset = try leaf.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ item, one } } });
    const ptr = try leaf.emit(.ptr, .{ .ptr_add = .{ base, offset } });
    try leaf.item_bounds.append(a, .{ .pointer = ptr, .guard = guard, .stride = 1, .backing = .{ .array = 4 } });
    leaf.end(.{ .ret = try leaf.emit(G.status, .{ .load = .{ .pointer = ptr } }) });
    var r: Resolver = .{ .variant = (try store.keep(&(try index(&leaf, &.{shape})))).? };
    const Field = @import("../../checked.zig").TypeDecl.Field;
    const items = @constCast(&[_]Field{.{ .name = "items", .type = .u8 }});
    const types: Values.Types = .init(&.{
        .{ .name = "four_bytes", .fields = items, .variants = null, .array = 4 },
        .{ .name = "five_bytes", .fields = items, .variants = null, .array = 5 },
    });
    // `[4]u8`, `[5]u8`, and four bytes with no stored layout.
    for ([_]?u32{ 0, 1, null }) |named| {
        var caller = try G.Graph.init(a, .{ .params = &.{G.word}, .result = G.status });
        caller.layout_types = types;
        const slot = if (named) |i| slot: {
            const ty: @FieldType(G.Storage, "stored") = .{ .source = .ofNamed(i) };
            break :slot try Values.reserveTyped(&caller, Values.layout(types, ty).?, ty);
        } else try Values.reserve(&caller, Values.layout(types, .{ .source = .ofNamed(0) }).?);
        const args: []const G.Value = &.{ slot, @fromBackingInt(0) };
        caller.end(.{ .ret = try caller.emit(G.status, .{ .call = .{ .callee = @fromBackingInt(0), .args = args, .site = here } }) });
        var counts: Inline.Counts = .{};
        const out = try Inline.run(a, a, &caller, &(try index(&caller, &.{shape})), &r, false, &counts);
        if (named == 0) {
            try std.testing.expectEqual(1, out.?.item_bounds.items.len);
            _ = try index(&out.?, &.{shape});
        } else try std.testing.expect(out == null);
    }
}

test "no returning edge or a two-entry cycle makes a body unspliceable" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var store: V.Store = .{};
    defer store.deinit();
    var g = try G.Graph.init(a, .{ .params = &.{.bool_}, .result = null });
    const left = try g.block();
    const right = try g.block();
    const exit = try g.block();
    const cond: G.Value = @fromBackingInt(0);
    g.end(.{ .branch = .{ .cond = cond, .yes = left, .no = right } });
    g.begin(left);
    g.end(.{ .jump = .{ .to = right } });
    g.begin(right);
    g.end(.{ .branch = .{ .cond = cond, .yes = left, .no = exit } });
    g.begin(exit);
    g.end(.{ .ret = null });
    try std.testing.expect(try store.keep(&(try index(&g, &.{}))) == null);
    var never = try G.Graph.init(a, .{ .params = &.{}, .result = null });
    never.end(.{ .panic = .{ .site = here, .reason = .{ .message = "no return" } } });
    try std.testing.expect(try store.keep(&(try index(&never, &.{}))) == null);
}

test "a splice bounds runtime scratch without bounding a published address" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var store: V.Store = .{};
    defer store.deinit();
    const shape: G.Shape = .{ .params = &.{.ptr}, .result = null };
    const out: G.Value = @fromBackingInt(0);
    var callee = try G.Graph.init(a, shape);
    const private = try callee.slot(24, 8);
    const published = try callee.slot(24, 8);
    callee.bounding = true;
    const local = try callee.slot(32, 8);
    callee.bounding = false;
    const word = try callee.emit(G.word, .{ .iconst = 0 });
    for ([_]G.Slot{ private, published }) |slot| {
        const address = try callee.emit(.ptr, .{ .slot_addr = slot });
        try callee.effect(.{ .runtime_call = .{ .callee = .text_u64, .args = try a.dupe(G.Value, &.{ address, word }) } });
        if (slot == published) try callee.effect(.{ .store = .{ .pointer = out, .value = address } });
    }
    callee.end(.{ .ret = null }); // no explicit end for local on this edge

    var r: Resolver = .{ .variant = (try store.keep(&(try index(&callee, &.{})))).? };
    var caller = try G.Graph.init(a, shape);
    try caller.effect(.{ .call = .{ .callee = @fromBackingInt(0), .args = &.{out}, .site = null } });
    caller.end(.{ .ret = null });
    var counts: Inline.Counts = .{};
    const spliced = (try Inline.run(a, a, &caller, &(try index(&caller, &.{shape})), &r, false, &counts)).?;
    _ = try index(&spliced, &.{shape});
    try std.testing.expect(spliced.slots.items[@backingInt(private)].bounded);
    try std.testing.expect(!spliced.slots.items[@backingInt(published)].bounded);
    const entry = spliced.basic(.entry);
    try std.testing.expectEqual(G.Op{ .lifetime = .{ .slot = private, .live = true } }, spliced.insts.items[entry.start].op);
    const suffix = spliced.basic(spliced.basic(entry.term.?.jump.to).term.?.jump.to);
    try std.testing.expectEqual(2, suffix.count);
    try std.testing.expectEqual(G.Op{ .lifetime = .{ .slot = private, .live = false } }, spliced.insts.items[suffix.start].op);
    try std.testing.expectEqual(G.Op{ .lifetime = .{ .slot = local, .live = false } }, spliced.insts.items[suffix.start + 1].op);
}
