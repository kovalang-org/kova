//! Entries around a `#c(blocks)` body in an image that may run on epoll
//! workers. The wrapper offers the body to a pool thread and waits there;
//! without an active epoll group it calls the body in place. No checked syntax.
const std = @import("std");
const G = @import("graph.zig");
const V = @import("values.zig");
const plan = @import("plan.zig");

/// `run(record, site)`: the record holds the wrapper's input lanes, then its result.
pub const run_shape: G.Shape = .{ .params = &.{.ptr}, .result = null };

// Every core lane fits in one word.
const lane = 8;

fn record(shape: G.Shape) V.Extent {
    return .{ .size = @intCast(lane * (shape.params.len + 1)), .alignment = lane };
}

fn field(g: *G.Graph, base: G.Value, index: usize) !G.Value {
    return V.itemAddress(g, base, lane * index);
}

pub fn body(a: std.mem.Allocator, p: *const plan.Plan, entry: plan.Entry) !?G.Graph {
    return switch (entry.handoff orelse return null) {
        .wrapper => |h| try wrapper(a, p, entry.shape.?, h.body, h.run),
        .run => |target| try run(a, p, p.entries.items[@backingInt(target)].shape.?, target),
        .body => null,
    };
}

fn wrapper(a: std.mem.Allocator, p: *const plan.Plan, shape: G.Shape, target: G.Entry, runner: G.Entry) !G.Graph {
    var g = try G.Graph.init(a, shape);
    g.sanitize = p.sanitizer;
    g.checks = p.checks;
    const inputs = try a.alloc(G.Value, shape.params.len);
    for (inputs, 0..) |*input, i| input.* = @fromBackingInt(@intCast(i));
    const site: G.Value = @fromBackingInt(@intCast(shape.params.len));
    // The caller stays parked until the pool thread returns, so the record
    // and every address among the inputs outlive the body.
    const saved = try V.slot(&g, record(shape));
    for (inputs, 0..) |input, i| try V.write(&g, try field(&g, saved, i), input);
    const code = try g.emit(.ptr, .{ .entry_addr = runner });
    const moved = try g.emit(.bool_, .{ .runtime_call = .{ .callee = .blocking_call, .args = try a.dupe(G.Value, &.{ code, saved, site }) } });
    const there = try g.block();
    const here = try g.block();
    g.end(.{ .branch = .{ .cond = moved, .yes = there, .no = here } });
    g.begin(there);
    g.end(.{ .ret = if (shape.result) |ty| try V.read(&g, ty, try field(&g, saved, inputs.len)) else null });
    g.begin(here);
    const call: G.Op = .{ .call = .{ .callee = target, .args = inputs, .site = null } };
    g.end(.{ .ret = if (shape.result) |ty| try g.emit(ty, call) else ret: {
        try g.effect(call);
        break :ret null;
    } });
    return g;
}

fn run(a: std.mem.Allocator, p: *const plan.Plan, shape: G.Shape, target: G.Entry) !G.Graph {
    var g = try G.Graph.init(a, run_shape);
    g.sanitize = p.sanitizer;
    g.checks = p.checks;
    const saved: G.Value = @fromBackingInt(0);
    const inputs = try a.alloc(G.Value, shape.params.len);
    for (inputs, shape.params, 0..) |*input, ty, i| input.* = try V.read(&g, ty, try field(&g, saved, i));
    // The runtime passes the caller's site as this entry's own.
    const call: G.Op = .{ .call = .{ .callee = target, .args = inputs, .site = null } };
    if (shape.result) |ty| {
        try V.write(&g, try field(&g, saved, inputs.len), try g.emit(ty, call));
    } else try g.effect(call);
    g.end(.{ .ret = null });
    return g;
}
