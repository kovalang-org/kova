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
    producer: bool = false,

    pub fn ownProducer(r: *const Resolver) bool {
        return r.producer;
    }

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
    return Verify.indexed(.init("inline", "fixture"), g, shapes, &.{}, 0, 0, 1, 0);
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
    const out = (try Inline.run(a, a, &caller, &(try index(&caller, &.{})), &r, .{}, &counts)).?;
    try std.testing.expectEqual(1, counts.spliced);
    var ix = try index(&out, &.{});
    var promotion: Promote.Counts = .{};
    const promoted = (try Promote.run(a, &out, &ix, false, &promotion)).?;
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
    const mid = (try Inline.run(a, a, &wrapper, &(try index(&wrapper, &shapes)), &r, .{}, &counts)).?;
    r.variant = (try store.keep(&(try index(&mid, &shapes)))).?;
    var caller = try G.Graph.init(a, shape);
    caller.end(.{ .ret = try caller.emit(.bool_, .{ .call = .{ .callee = @fromBackingInt(0), .args = &.{cond}, .site = here } }) });
    const out = (try Inline.run(a, a, &caller, &(try index(&caller, &shapes)), &r, .{}, &counts)).?;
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
        const out = try Inline.run(a, a, &g, &(try index(&g, &.{unit})), &r, .{}, &counts);
        switch (where) {
            .loop => try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, try remaining(&out.?, a)),
            .entry => try std.testing.expectEqualSlices(u32, &.{}, try remaining(&out.?, a)),
            .arm => try std.testing.expect(out == null),
        }
        if (out) |edited| _ = try index(&edited, &.{unit});
    }
}

test "a large callee's image budget spans callers and reserves room for hot sites" {
    const R = struct {
        delegate: Resolver,
        ledger: Inline.Repeats,

        pub fn resolve(r: *@This(), target: Inline.Target) A.Error!?*const V.Variant {
            return r.delegate.resolve(target);
        }

        pub fn repeats(r: *@This()) *Inline.Repeats {
            return &r.ledger;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unit: G.Shape = .{ .params = &.{}, .result = null };
    var leaf = try G.Graph.init(a, unit);
    const ops = 128;
    for (0..ops) |_| _ = try leaf.emit(G.word, .{ .iconst = 0 });
    leaf.end(.{ .ret = null });
    var store: V.Store = .{};
    defer store.deinit();
    const v = (try store.keep(&(try index(&leaf, &.{unit})))).?;
    var r: R = .{ .delegate = .{ .variant = v }, .ledger = .{ .a = a } };

    var cold = try G.Graph.init(a, unit);
    try callAt(&cold, 1);
    cold.end(.{ .ret = null });
    const cold_ix = try index(&cold, &.{unit});
    for (0..V.splice_insts / ops) |_| {
        var counts: Inline.Counts = .{};
        try std.testing.expect((try Inline.run(a, a, &cold, &cold_ix, &r, .{}, &counts)) != null);
    }
    var refused: Inline.Counts = .{};
    try std.testing.expect((try Inline.run(a, a, &cold, &cold_ix, &r, .{}, &refused)) == null);
    try std.testing.expectEqual(1, refused.growth);
    try std.testing.expectEqual(V.splice_insts, r.ledger.used.get(v).?);

    const Case = enum { hot, hot_full, nested };
    const cond: G.Value = @fromBackingInt(0);
    for (std.enums.values(Case)) |where| {
        const spent: u16 = if (where == .hot) V.splice_insts else 2 * V.splice_insts;
        r.ledger.used.getPtr(v).?.* = spent;
        var hot = try G.Graph.init(a, .{ .params = &.{.bool_}, .result = null });
        try jump(&hot);
        const outer = hot.current.?;
        if (where == .nested) try jump(&hot);
        try callAt(&hot, 2);
        const again = hot.current.?;
        const exit = try hot.block();
        hot.end(.{ .branch = .{ .cond = cond, .yes = again, .no = exit } });
        hot.begin(exit);
        if (where == .nested) {
            const done = try hot.block();
            hot.end(.{ .branch = .{ .cond = cond, .yes = outer, .no = done } });
            hot.begin(done);
        }
        hot.end(.{ .ret = null });
        var counts: Inline.Counts = .{};
        const out = try Inline.run(a, a, &hot, &(try index(&hot, &.{unit})), &r, .{}, &counts);
        if (where == .hot_full) {
            try std.testing.expect(out == null);
            try std.testing.expectEqual(1, counts.growth);
            try std.testing.expectEqual(spent, r.ledger.used.get(v).?);
        } else {
            _ = try index(&out.?, &.{unit});
            try std.testing.expectEqual(1, counts.spliced);
            try std.testing.expectEqual(spent + ops, r.ledger.used.get(v).?);
        }
    }
}

test "a large callee splices on a loop's rare side only into a caller it keeps within the large size, or one past it or small" {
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
    var r: Resolver = .{ .variant = (try store.keep(&(try index(&leaf, &.{unit})))).?, .producer = true };
    // A producer past the small size: head: one side calls 2 (and, with
    // `both`, the other 1, which makes neither side rare); the sides join
    // at the latch, which calls 3 (not `within`) and goes back to head.
    // Spliced at 3, the caller is past the large size, so 2 stays a call,
    // unless the caller was past it already (`past`) or is small (`small`);
    // without 3, it splices 2 and stays within it.
    const Case = enum { rare, within, both, past, small };
    for (std.enums.values(Case)) |case| {
        const both = case == .both;
        var g = try G.Graph.init(a, .{ .params = &.{.bool_}, .result = null });
        if (case != .small) for (0..81) |_| {
            _ = try g.emit(G.word, .{ .iconst = 0 });
        };
        if (case == .past) for (0..40) |_| try jump(&g);
        const head = try g.block();
        const plain = try g.block();
        const side = try g.block();
        const latch = try g.block();
        const exit = try g.block();
        g.end(.{ .jump = .{ .to = head } });
        g.begin(head);
        g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = plain, .no = side } });
        g.begin(plain);
        if (both) try callAt(&g, 1);
        g.end(.{ .jump = .{ .to = latch } });
        g.begin(side);
        try callAt(&g, 2);
        g.end(.{ .jump = .{ .to = latch } });
        g.begin(latch);
        if (case != .within) try callAt(&g, 3);
        g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = head, .no = exit } });
        g.begin(exit);
        g.end(.{ .ret = null });
        var counts: Inline.Counts = .{};
        const out = (try Inline.run(a, a, &g, &(try index(&g, &.{unit})), &r, .{}, &counts)).?;
        try std.testing.expectEqualSlices(u32, if (case == .rare) &.{2} else &.{}, try remaining(&out, a));
        _ = try index(&out, &.{unit});
    }
}

test "a callee past the small size splices where its reads go with an argument home the call closes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shape: G.Shape = .{ .params = &.{.ptr}, .result = G.word };
    // 85 reads through the formal: past the small size as rows.
    var leaf = try G.Graph.init(a, shape);
    var last: G.Value = undefined;
    for (0..85) |_| last = try leaf.emit(G.word, .{ .load = .{ .pointer = @fromBackingInt(0) } });
    leaf.end(.{ .ret = last });
    try std.testing.expect(!V.small(&leaf));
    var store: V.Store = .{};
    defer store.deinit();
    var r: Resolver = .{ .variant = (try store.keep(&(try index(&leaf, &.{shape})))).? };
    try std.testing.expectEqualSlices(u32, &.{85}, r.variant.homes);
    for ([_]bool{ true, false }) |home| {
        // Not in the entry block, so the wrapper rule doesn't apply.
        var g = try G.Graph.init(a, .{ .params = &.{.ptr}, .result = G.word });
        try jump(&g);
        const arg = if (home) arg: {
            const p = try g.emit(.ptr, .{ .slot_addr = try g.slot(8, 8) });
            try g.effect(.{ .store = .{ .pointer = p, .value = try g.emit(G.word, .{ .iconst = 7 }) } });
            break :arg p;
        } else @as(G.Value, @fromBackingInt(0));
        const got = try g.emit(G.word, .{ .call = .{ .callee = @fromBackingInt(0), .args = try a.dupe(G.Value, &.{arg}), .site = here } });
        g.end(.{ .ret = got });
        var counts: Inline.Counts = .{};
        const out = try Inline.run(a, a, &g, &(try index(&g, &.{shape})), &r, .{}, &counts);
        try std.testing.expectEqual(home, out != null);
        try std.testing.expectEqual(@intFromBool(!home), counts.placement);
        if (out) |edited| _ = try index(&edited, &.{shape});
    }
}

test "a call that shrinks its caller draws on the caps before larger splices in loops spend them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unit: G.Shape = .{ .params = &.{}, .result = null };
    // Entry 0: 31 blocks, within the large size; 16 of its splices
    // would spend the 512 blocks. Entry 1: one empty block.
    var large = try G.Graph.init(a, unit);
    for (0..10) |_| _ = try large.emit(G.word, .{ .iconst = 0 });
    for (0..30) |_| try jump(&large);
    large.end(.{ .ret = null });
    var tiny = try G.Graph.init(a, unit);
    tiny.end(.{ .ret = null });
    var store: V.Store = .{};
    defer store.deinit();
    const Two = struct {
        variants: [2]*const V.Variant,
        pub fn resolve(t: *@This(), target: Inline.Target) A.Error!?*const V.Variant {
            return if (target == .entry and @backingInt(target.entry) < 2) t.variants[@backingInt(target.entry)] else null;
        }
    };
    var r: Two = .{ .variants = .{ (try store.keep(&(try index(&large, &.{ unit, unit })))).?, (try store.keep(&(try index(&tiny, &.{ unit, unit })))).? } };
    var g = try G.Graph.init(a, .{ .params = &.{.bool_}, .result = null });
    try jump(&g);
    const head = g.current.?;
    for (0..16) |i| try callAt(&g, @intCast(i));
    const exit = try g.block();
    g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = head, .no = exit } });
    g.begin(exit);
    try g.effect(.{ .call = .{ .callee = @fromBackingInt(1), .args = &.{}, .site = here } });
    g.end(.{ .ret = null });
    var counts: Inline.Counts = .{};
    const out = (try Inline.run(a, a, &g, &(try index(&g, &.{ unit, unit })), &r, .{}, &counts)).?;
    _ = try index(&out, &.{ unit, unit });
    // The tiny callee spliced; the last large call in block order didn't.
    try std.testing.expectEqualSlices(u32, &.{15}, try remaining(&out, a));
    try std.testing.expectEqual(1, counts.growth);
}

test "a body past the large size called from one site splices in a loop of a caller nothing else splices" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unit: G.Shape = .{ .params = &.{}, .result = null };
    var leaf = try G.Graph.init(a, unit);
    for (0..300) |_| _ = try leaf.emit(G.word, .{ .iconst = 0 });
    leaf.end(.{ .ret = null });
    try std.testing.expect(!V.fits(&leaf));
    var store: V.Store = .{};
    defer store.deinit();
    const Once = struct {
        variant: *const V.Variant,
        ledger: Inline.Repeats,

        pub fn repeats(o: *@This()) *Inline.Repeats {
            return &o.ledger;
        }

        pub fn resolve(o: *@This(), target: Inline.Target) A.Error!?*const V.Variant {
            return if (target == .entry and @backingInt(target.entry) == 0) o.variant else null;
        }
        pub fn calledOnce(_: *const @This(), e: G.Entry) bool {
            return @backingInt(e) == 0;
        }
    };
    var r: Once = .{ .variant = (try store.keepForCall(&(try index(&leaf, &.{unit})), true)).?, .ledger = .{ .a = a } };
    // Only a variant a call splices because it alone calls the body.
    try std.testing.expect((try store.keepForCall(&(try index(&leaf, &.{unit})), false)) == null);
    for ([_]bool{ true, false }) |large_caller| {
        var g = try G.Graph.init(a, .{ .params = &.{.bool_}, .result = null });
        if (large_caller) for (0..300) |_| {
            _ = try g.emit(G.word, .{ .iconst = 1 });
        };
        try jump(&g);
        const head = g.current.?;
        try callAt(&g, 1);
        const exit = try g.block();
        g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = head, .no = exit } });
        g.begin(exit);
        g.end(.{ .ret = null });
        var counts: Inline.Counts = .{};
        const out = try Inline.run(a, a, &g, &(try index(&g, &.{unit})), &r, .{ .once = true }, &counts);
        // A small caller stays small for its own callers.
        try std.testing.expectEqual(large_caller, out != null);
        if (out) |edited| _ = try index(&edited, &.{unit});
    }
    try std.testing.expectEqual(0, r.ledger.used.count());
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

test "growth charges copied storage and admits hot calls first, then the rest in block order" {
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
    try callAt(&caller, 2);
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
    const out = (try Inline.run(a, a, &caller, &(try index(&caller, &.{unit})), &r, .{}, &counts)).?;
    _ = try index(&out, &.{unit});
    try std.testing.expectEqual(6, r.requests);
    try std.testing.expectEqual(4, counts.spliced);
    try std.testing.expectEqual(2, counts.growth);
    try std.testing.expectEqualSlices(u32, &.{ 3, 4 }, try remaining(&out, a));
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
        const out = try Inline.run(a, a, &caller, &(try index(&caller, &.{shape})), &r, .{}, &counts);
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
    const spliced = (try Inline.run(a, a, &caller, &(try index(&caller, &.{shape})), &r, .{}, &counts)).?;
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
