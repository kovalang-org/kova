//! Select formation fixtures inspect the graph; a correct result alone
//! cannot distinguish branchless code from a diamond left unchanged.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Verify = @import("../verify.zig");
const Select = @import("select.zig");

const cond: G.Value = @fromBackingInt(0);
const x: G.Value = @fromBackingInt(1);
const y: G.Value = @fromBackingInt(2);

fn index(g: *const G.Graph) !Ix.Index {
    return Verify.indexed(.init("select", "fixture"), g, &.{}, &.{}, 0, 0, 0, 0);
}

fn form(g: *const G.Graph, expected: u32) !?G.Graph {
    var count: u32 = 0;
    const out = try Select.run(g.a, &(try index(g)), true, true, &count);
    try std.testing.expectEqual(expected, count);
    if (out) |*formed| _ = try index(formed);
    return out;
}

test "scalar join: hoist both arms of a diamond, or one arm of a triangle" {
    for ([_]bool{ false, true }) |triangle| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .bool_, G.word, G.word }, .result = G.word });
        const yes = try g.block();
        const no = try g.block();
        const join = try g.blockWith(&.{G.word});
        g.end(.{ .branch = .{ .cond = cond, .yes = yes, .no = no } });
        g.begin(yes);
        const sum = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ x, y } } });
        try g.jumpWith(join, &.{sum});
        g.begin(no);
        const other = if (triangle) y else try g.emit(G.word, .{ .arithmetic = .{ .op = .sub, .operands = .{ x, y } } });
        try g.jumpWith(join, &.{other});
        g.begin(join);
        g.end(.{ .ret = g.param(join, 0) });

        const out = (try form(&g, 1)).?;
        try std.testing.expectEqual(2, out.blocks.items.len);
        const jump = out.basic(.entry).term.?.jump;
        const picked = out.insts.getLast();
        try std.testing.expectEqual(picked.result.?, jump.args[0]);
        try std.testing.expectEqual(cond, picked.op.select.cond);
        try std.testing.expectEqual(out.insts.items[0].result.?, picked.op.select.yes);
        try std.testing.expectEqual(if (triangle) y else out.insts.items[1].result.?, picked.op.select.no);
    }
}

test "a short-circuit return keeps control flow but a comparator still selects" {
    for ([_]bool{ true, false }) |short_circuit| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .bool_, G.word, G.word }, .result = .bool_ });
        const yes = try g.block();
        const no = try g.block();
        g.end(.{ .branch = .{ .cond = cond, .yes = yes, .no = no } });
        g.begin(yes);
        g.end(.{ .ret = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ x, y } } }) });
        g.begin(no);
        g.end(.{ .ret = if (short_circuit) cond else try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ y, x } } }) });
        _ = try form(&g, if (short_circuit) 0 else 1);
    }
}

test "private return arms select float bits, including in a nested triangle" {
    for ([_]G.Ty{ .f32, .f64 }) |ty| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .bool_, ty, ty, .bool_ }, .result = ty });
        const inner_cond: G.Value = @fromBackingInt(3);
        const inner = try g.block();
        const outer_no = try g.block();
        const yes = try g.block();
        const no = try g.block();
        g.end(.{ .branch = .{ .cond = cond, .yes = inner, .no = outer_no } });
        g.begin(inner);
        g.end(.{ .branch = .{ .cond = inner_cond, .yes = yes, .no = no } });
        g.begin(yes);
        g.end(.{ .ret = x });
        g.begin(no);
        g.end(.{ .ret = y });
        g.begin(outer_no);
        g.end(.{ .ret = y });
        const out = (try form(&g, 2)).?;
        try std.testing.expectEqual(1, out.blocks.items.len);
        try std.testing.expectEqualDeep(ty, out.ty(out.insts.items[0].result.?));
        try std.testing.expectEqual(inner_cond, out.insts.items[0].op.select.cond);
        try std.testing.expectEqual(cond, out.insts.items[1].op.select.cond);
    }
}

test "loads, division, float remainder, and checked arms stay conditional" {
    const Scenario = enum { load, store, div, float_div, float_rem, float_compare, check, checked_op, budget };
    for (std.enums.values(Scenario)) |scenario| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const ty: G.Ty = if (scenario == .float_div or scenario == .float_rem) .f64 else G.word;
        const params: []const G.Ty = switch (scenario) {
            .load, .store => &.{ .bool_, .ptr, ty },
            .float_compare => &.{ .bool_, .f64, .f64 },
            else => &.{ .bool_, ty, ty },
        };
        var g = try G.Graph.init(arena.allocator(), .{ .params = params, .result = ty });
        const site: G.Site = .{ .file = "fixture", .line = 1, .col = 1 };
        const pair: G.Pair = .{ x, y };
        const guarded = if (scenario == .checked_op or scenario == .div) g.current else null;
        if (scenario == .checked_op) _ = try g.guard(.{ .fits = .{ .op = .add, .operands = pair } }, site);
        if (scenario == .div) _ = try g.guard(.{ .nonzero = y }, site);
        const yes = try g.block();
        const no = try g.block();
        g.end(.{ .branch = .{ .cond = cond, .yes = yes, .no = no } });
        g.begin(yes);
        const v = switch (scenario) {
            .load => try g.emit(ty, .{ .load = .{ .pointer = x } }),
            .store => blk: {
                try g.effect(.{ .store = .{ .pointer = x, .value = y } });
                break :blk y;
            },
            .float_compare => blk: {
                const cmp = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = pair } });
                break :blk try g.emit(ty, .{ .convert = cmp });
            },
            .div, .float_div => try g.emit(ty, .{ .arithmetic = .{ .op = .div, .operands = pair, .checked_at = guarded } }),
            .float_rem => try g.emit(ty, .{ .runtime_call = .{ .callee = .rem_f64, .args = &pair } }),
            .check => blk: {
                _ = try g.guard(.{ .nonzero = y }, site);
                break :blk x;
            },
            .checked_op => try g.emit(ty, .{ .arithmetic = .{ .op = .add, .operands = pair, .checked_at = guarded } }),
            .budget => blk: {
                var last = x;
                for (0..9) |_| last = try g.emit(ty, .{ .arithmetic = .{ .op = .add, .operands = .{ last, y } } });
                break :blk last;
            },
        };
        g.end(.{ .ret = v });
        g.begin(no);
        g.end(.{ .ret = if (scenario == .float_compare) try g.emit(ty, .{ .iconst = 1 }) else y });
        try std.testing.expect((try form(&g, 0)) == null);
    }
}
