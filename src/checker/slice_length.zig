//! Length facts about checked slice expressions, shared by the checker and lowering.

const std = @import("std");
const C = @import("../checked.zig");

/// Length after a slice's bounds check succeeds, including the difference of
/// the same local or field plus constant offsets. `whole` is only needed for
/// an omitted end. Comparing arbitrary expressions would confuse two calls,
/// or two reads with a change between them, for the same value.
pub fn range(start: ?*const C.Expr, end: ?*const C.Expr, inclusive: bool, whole: ?u64) ?u64 {
    const a = if (start) |x| offset(x) orelse return null else Offset{ .delta = 0 };
    const b = if (end) |x| offset(x) orelse return null else Offset{ .delta = whole orelse return null };
    if (!sameBase(a.base, b.base)) return null;
    return std.math.cast(u64, b.delta - a.delta + @intFromBool(inclusive and end != null));
}

const Offset = struct { base: ?*const C.Expr = null, delta: i128 };

fn sameBase(a: ?*const C.Expr, b: ?*const C.Expr) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return switch (x.kind) {
        .local => |i| y.kind == .local and i == y.kind.local,
        .field => |f| y.kind == .field and f.index == y.kind.field.index and sameBase(f.object, y.kind.field.object),
        else => false,
    };
}

fn offset(v: *const C.Expr) ?Offset {
    switch (v.kind) {
        .int => |n| return .{ .delta = n },
        .local, .field => return .{ .base = v, .delta = 0 },
        .binary => |b| {
            if (b.op != .add and b.op != .sub) return null;
            const a = offset(b.lhs) orelse return null;
            const z = offset(b.rhs) orelse return null;
            if (z.base != null and (a.base != null or b.op == .sub)) return null;
            return .{ .base = a.base orelse z.base, .delta = if (b.op == .add) a.delta + z.delta else a.delta - z.delta };
        },
        else => return null,
    }
}
