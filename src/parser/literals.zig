//! Classify literal expressions and infer type spellings for diagnostic edits.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const Type = @import("../checked.zig").Type;

/// The type a fix gives a constant whose value is `e`, as its literals show it: `usize` for
/// `10`, `i64` for `-1`, `f64`, `bool`, `String`, `u8` for a character, `std::Duration` for a
/// span, `u32` for `u32(5)`, C's for a number of `c.h`, and for an array literal `[_]` and its
/// items', as `[_][2]f64`. Null where they don't show it, as for a constant's name.
pub fn literalType(arena: Allocator, e: *const ast.Expr) !?[]const u8 {
    var x = stripParens(e);
    if (x.kind != .array_lit) return literalItem(x);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "[_]");
    while (x.kind == .array_lit and x.kind.array_lit.len > 0) {
        x = stripParens(x.kind.array_lit[0]);
        if (x.kind == .array_lit) try out.print(arena, "[{d}]", .{x.kind.array_lit.len});
    }
    try out.appendSlice(arena, literalItem(x) orelse return null);
    return out.items;
}

fn literalItem(e: *const ast.Expr) ?[]const u8 {
    if (needsContext(e)) if (fromC(e)) |k| return k.type;
    return switch (e.kind) {
        .int => |lit| if (lit.negative) "i64" else "usize",
        .float => "f64",
        .bool => "bool",
        .string => "String",
        .char => "u8",
        .span => "std::Duration",
        .paren => |inner| literalItem(inner),
        .unary => |u| switch (u.op) {
            .not => "bool",
            .neg => if (literalItem(u.operand)) |t| (if (std.mem.eql(u8, t, "usize")) "i64" else t) else null,
            .bit_not => literalItem(u.operand),
            .deref, .deref_after => null,
        },
        .binary => |b| if (b.op.isComparison() or b.op == .@"and" or b.op == .@"or") "bool" else spans: {
            // A span by a count is a span, and a span divided by a span a count.
            const l = literalItem(b.lhs) orelse break :spans null;
            const r = literalItem(b.rhs) orelse break :spans null;
            const span = [2]bool{ std.mem.eql(u8, l, "std::Duration"), std.mem.eql(u8, r, "std::Duration") };
            if (span[0] and span[1] and b.op == .div) break :spans "i64";
            if (span[0] or span[1]) break :spans if (span[1]) r else l;
            // A bare integer's `usize`, then a negative one's `i64`, give way to the other
            // side's type: `2 * 1.5` is an `f64`, `2 * -1` an `i64`, `1 + u32(5)` a `u32`.
            break :spans if (literalRank(r) > literalRank(l)) r else l;
        },
        .call => |call| if (Type.fromName(call.callee.text) != null) call.callee.text else null,
        else => null,
    };
}

fn literalRank(t: []const u8) u2 {
    return if (std.mem.eql(u8, t, "usize")) 0 else if (std.mem.eql(u8, t, "i64")) 1 else 2;
}

/// The first number of `c.h`, written `c::NAME`, in `e`, a literal expression (see
/// `needsContext`).
pub fn fromC(e: *const ast.Expr) ?*const ast.FromC {
    return switch (e.kind) {
        .int => |lit| lit.c,
        .float => |lit| lit.c,
        .paren => |inner| fromC(inner),
        .unary => |u| fromC(u.operand),
        .binary => |b| fromC(b.lhs) orelse fromC(b.rhs),
        else => null,
    };
}

/// Whether an expression is made of number literals only, so that it needs its type from
/// its context: a literal, or parentheses, unary minus or arithmetic around such, or a
/// `match` whose every value is such.
pub fn needsContext(e: *const ast.Expr) bool {
    return switch (e.kind) {
        .int, .float => true,
        .paren => |inner| needsContext(inner),
        .unary => |u| u.op != .not and needsContext(u.operand),
        // A loop down the left side, as of a long `a + b + c`.
        .binary => {
            var x = e;
            while (x.kind == .binary) : (x = x.kind.binary.lhs) {
                if (!x.kind.binary.op.isArithmetic() or !needsContext(x.kind.binary.rhs)) return false;
            }
            return needsContext(x);
        },
        .match => {
            const choice = ast.Choice.of(e).?;
            var any = false;
            for (0..choice.len()) |k| {
                const stmts = choice.block(k).stmts;
                if (stmts.len == 0 or stmts[stmts.len - 1] != .expr) continue;
                if (!needsContext(stmts[stmts.len - 1].expr)) return false;
                any = true;
            }
            return any;
        },
        else => false,
    };
}

/// The expression inside any parentheses around `e`, and past an `own` before it: the
/// place `own x` takes is `x`. The checker must still judge the `own` it skips.
pub fn stripParens(e: *const ast.Expr) *const ast.Expr {
    var x = e;
    while (true) switch (x.kind) {
        .paren, .give => |inner| x = inner,
        else => return x,
    };
}
