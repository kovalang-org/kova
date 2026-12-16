//! The checked std heap recipes reject NaN before acquiring an item or run.
const std = @import("std");
const D = @import("descriptor.zig");
const F = @import("../checked.zig").facts;
const G = @import("graph.zig");
const V = @import("values.zig");
const Kind = @import("../instances.zig").HeapCheck;
const Types = @typeInfo(@TypeOf(F.layout)).@"fn".param_types[0].?;

pub const Recipe = union(enum) {
    item: G.Ty,
    items: D.Layout,

    pub fn from(types: Types, kind: Kind, ty: F.ValueTypeId) ?Recipe {
        return switch (kind) {
            .item => if (V.entryLane(types, ty)) |lane|
                if (lane.isFloat()) .{ .item = lane } else null
            else
                null,
            .items => if (D.layout(types, ty)) |run|
                if (F.layout(types, ty) == .slice and run.stride != null and run.item.source.isFloat()) .{ .items = run } else null
            else
                null,
        };
    }

    pub fn body(r: Recipe, a: std.mem.Allocator, shape: G.Shape, sanitize: G.Sanitizer) !G.Graph {
        var g = try G.Graph.init(a, shape);
        g.sanitize = sanitize;
        const input: G.Value = @fromBackingInt(0);
        switch (r) {
            .item => try check(&g, input),
            .items => |layout| {
                const run = try layout.project(&g, input);
                const one = try g.emit(G.word, .{ .iconst = 1 });
                const head = try g.blockWith(&.{G.word});
                const work = try g.block();
                const done = try g.block();
                try g.jumpWith(head, &.{try g.emit(G.word, .{ .iconst = 0 })});
                g.begin(head);
                const i = g.param(head, 0);
                const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, run.count } } });
                g.end(.{ .branch = .{ .cond = more, .yes = work, .no = done } });
                g.begin(work);
                try check(&g, try V.read(&g, V.scalar(layout.item.source).?, try run.item(&g, i)));
                const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, one } } });
                try g.jumpWith(head, &.{next});
                g.begin(done);
            },
        }
        g.end(.{ .ret = null });
        return g;
    }
};

fn check(g: *G.Graph, value: G.Value) !void {
    const valid = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ value, value } } });
    const pass = try g.block();
    const fail = try g.block();
    g.end(.{ .branch = .{ .cond = valid, .yes = pass, .no = fail } });
    g.begin(fail);
    g.end(.{ .panic = .{ .site = .{ .file = "", .line = 0, .col = 0, .inherited = true }, .reason = .{ .message = "a heap cannot hold NaN" } } });
    g.begin(pass);
}
