//! Private prototypes for code addresses and scoped code/context pairs.
const declAt = @import("../checked.zig").declAt;
const std = @import("std");
const C = @import("../checked.zig");
const F = @import("../checked.zig").facts;
const G = @import("graph.zig");
const V = @import("values.zig");

pub const Prototype = struct {
    formals: []const F.ValueTypeId,
    result: F.ValueTypeId,
    result_home: bool,
    bare: G.Shape,
    scoped: G.Shape,

    pub fn contextAt(p: Prototype) usize {
        return @intFromBool(p.result_home);
    }

    pub fn init(a: std.mem.Allocator, types: V.Types, source: C.Type) !?Prototype {
        const f = declAt(types, source.namedIndex() orelse return null).func orelse return null;
        const result: F.ValueTypeId = .{ .source = f.ret orelse .void };
        const layout = V.layout(types, result) orelse return null;
        const home = layout.isHome();
        const shift: usize = @intFromBool(home);
        const formals = try a.alloc(F.ValueTypeId, f.params.len);
        var lanes: std.ArrayList(G.Ty) = .empty;
        if (home) try lanes.append(a, .ptr);
        for (f.params, formals) |param, *formal| {
            const d = if (param.type.namedIndex()) |i| declAt(types, i) else null;
            const slice = d != null and d.?.slice != null;
            formal.* = .{ .source = param.type, .mode = switch (param.mode) {
                .own => if (slice) .item_run else .value,
                .mut => if (slice) .write_view else .write_place,
                .borrow => if (d != null and d.?.func != null) .callback else if (primitiveArray(types, param.type)) .copy else .read_view,
            } };
            const l = V.layout(types, formal.*) orelse return null;
            if (l == .callback) try lanes.appendSlice(a, &.{ .ptr, .ptr }) else try lanes.append(a, l.laneFor() orelse return null);
        }
        const args = lanes.items;
        const scoped = try a.alloc(G.Ty, args.len + 1);
        @memcpy(scoped[0..shift], args[0..shift]);
        scoped[shift] = .ptr;
        @memcpy(scoped[shift + 1 ..], args[shift..]);
        const ret = if (home) null else layout.laneFor();
        return .{ .formals = formals, .result = result, .result_home = home, .bare = .{ .params = args, .result = ret }, .scoped = .{ .params = scoped, .result = ret } };
    }
};

// Like a primitive scalar, a run of primitive array elements is copied at
// operand evaluation. A record element instead follows the view convention.
fn primitiveArray(types: V.Types, source: C.Type) bool {
    var t = source;
    while (t.isOptional()) t = t.item();
    const root = t.namedIndex() orelse return false;
    if (declAt(types, root).array == null) return false;
    while (t.namedIndex()) |i| {
        const d = declAt(types, i).*;
        if (d.array == null) return d.func != null;
        t = d.fields[0].type;
        while (t.isOptional()) t = t.item();
    }
    return t != .string and !t.isUnion();
}
