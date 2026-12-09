//! Scalar control-plane bindings for std channels. The written std methods
//! own the typed queue storage and its payload transfers, not these calls.
const std = @import("std");
const G = @import("graph.zig");
const image = @import("../native/image.zig");
const runtime = @import("../native/symbols.zig").runtime;

pub const Primitive = enum {
    chan_new,
    chan_send,
    chan_sent,
    chan_receive,
    chan_received,
    chan_clone,
    chan_drop,
    chan_queued,
    chan_slot,
    chan_free,

    pub fn symbol(p: Primitive) image.Name {
        return switch (p) {
            inline else => |tag| runtime("kova_os_" ++ @tagName(tag)),
        };
    }

    pub fn foreign(p: Primitive) G.Shape {
        const params: []const G.Ty, const result: ?G.Ty = switch (p) {
            .chan_new => .{ &.{ G.word, .ptr }, .ptr },
            .chan_send, .chan_receive => .{ &.{ .ptr, .ptr, .ptr, .ptr }, G.word },
            .chan_sent => .{ &.{ .ptr, .ptr, .ptr, .ptr }, .bool_ },
            .chan_received, .chan_clone => .{ &.{ .ptr, .bool_, .ptr }, null },
            .chan_drop => .{ &.{ .ptr, .bool_, .ptr }, .bool_ },
            .chan_queued => .{ &.{ .ptr, .ptr }, G.word },
            .chan_slot => .{ &.{ .ptr, G.word, .ptr }, G.word },
            .chan_free => .{ &.{ .ptr, .ptr }, null },
        };
        return .{ .params = params, .result = result, .foreign = true };
    }

    pub fn private(p: Primitive) G.Shape {
        const s = p.foreign();
        return .{ .params = s.params[0 .. s.params.len - 1], .result = s.result };
    }
};

pub fn binding(rt: G.Runtime) ?Primitive {
    return switch (rt) {
        .chan_new, .chan_send, .chan_sent, .chan_receive, .chan_received, .chan_clone, .chan_drop, .chan_queued, .chan_slot, .chan_free => @fromBackingInt(@intCast(@backingInt(rt) - @backingInt(G.Runtime.chan_new))),
        else => null,
    };
}

pub fn lookup(name: []const u8) ?G.Runtime {
    const p = std.meta.stringToEnum(Primitive, name) orelse return null;
    return runtimeTag(p);
}

fn runtimeTag(p: Primitive) G.Runtime {
    return @fromBackingInt(@intCast(@backingInt(G.Runtime.chan_new) + @backingInt(p)));
}

comptime {
    for (std.enums.values(Primitive)) |p| {
        const rt = runtimeTag(p);
        if (!std.mem.eql(u8, @tagName(rt), @tagName(p)) or binding(rt) != p)
            @compileError("channel primitive does not match its core runtime tag: " ++ @tagName(p));
    }
}

/// Both shapes have the same lanes: the inherited private site becomes the
/// C binding's explicit trailing site argument.
pub fn body(a: std.mem.Allocator, recipe: G.Runtime, primitive: Primitive) !G.Graph {
    const shape = primitive.private();
    var g = try G.Graph.init(a, shape);
    const args = try a.alloc(G.Value, shape.inputs());
    for (args, 0..) |*arg, i| arg.* = @fromBackingInt(@intCast(i));
    const op: G.Op = .{ .runtime_call = .{ .callee = recipe, .args = args } };
    if (shape.result) |result| g.end(.{ .ret = try g.emit(result, op) }) else {
        try g.effect(op);
        g.end(.{ .ret = null });
    }
    return g;
}
