//! `testing::expect` of a comparison, `expect(a == b)`: a failure shows each side's value
//! (design/tooling.md, Tests).

const std = @import("std");
const ast = @import("../ast.zig");
const C = @import("../checked.zig");
const Checker = @import("../checker.zig").Checker;
const formatter = @import("../format.zig");
const stripParens = @import("helpers.zig").stripParens;
const isNull = @import("operators.zig").isNull;

/// The comparison `args`, given to function `i`, is when `i` is `std::testing::expect` and its
/// one argument is `a op b` with `op` one of `==`, `!=`, `<`, `<=`, `>` and `>=`, neither side
/// `null`; else null.
pub fn comparison(c: *const Checker, i: u32, args: []const *ast.Expr) ?*const ast.Expr {
    const sig = c.table.sigs[i];
    if (!sig.src.in_std or !std.mem.eql(u8, sig.src.module, "std::testing") or !std.mem.eql(u8, sig.short, "expect") or args.len != 1) return null;
    const x = stripParens(args[0]);
    if (x.kind != .binary) return null;
    const b = x.kind.binary;
    if (!b.op.isComparison() or b.@"catch" or isNull(b.lhs) or isNull(b.rhs)) return null;
    return x;
}

/// Checks `expect(x)`, `e`, a call of function `expect`, where `x` is a comparison (see
/// `comparison`), as the comparison alone: its sides are then given, as they were worked
/// out, to `expect_equality` or `expect_order` of `std::testing`, which compare them again,
/// and on a failure show each with its text. The comparison is compared again rather than
/// its value reused, so a side is evaluated once, by the call, and read as the comparison
/// reads it. A comparison checked to another form, or whose sides have two types, stays a
/// plain `expect`. Null after an error.
pub fn check(c: *Checker, expect: u32, e: *const ast.Expr, x: *const ast.Expr) !?C.Call {
    c.call.want = null;
    const cond = try c.expr(x, .bool);
    if (cond.type == .err) return null;
    const loc = try c.loc(e.start).save(c.arena);
    const plain: C.Call = .{ .func = expect, .args = try c.arena.dupe(*C.Expr, &.{cond}), .loc = loc };
    const sides = operands(cond) orelse return plain;
    if (sides[0].type != sides[1].type) return plain;
    const b = x.kind.binary;
    const ordered = b.op != .eq and b.op != .ne;
    const helper = c.stdFn("std::testing", if (ordered) "expect_order" else "expect_equality") orelse return plain;
    const how = if (ordered)
        try c.new(.u8, .{ .int = switch (b.op) {
            .lt => 0,
            .le => 1,
            .gt => 2,
            else => 3,
        } })
    else
        try c.new(.bool, .{ .bool = b.op == .eq });
    // The texts go as one string, a NUL between each two: in a development build each
    // argument costs every call, which nearly always passes.
    const texts = try labels(c, b.lhs, b.rhs);
    const joined = try c.print("{s}\x00{s}\x00{s}", .{ try formatter.oneLine(c.arena, try c.text(x)), texts[0], texts[1] });
    const args = try c.arena.dupe(*C.Expr, &.{ sides[0], sides[1], how, try c.new(.string, .{ .string = joined }) });
    const type_args = try c.arena.dupe(C.Type, &.{sides[0].type});
    try c.calls.append(c.arena, helper);
    try c.genericUse(helper, type_args, false);
    return .{ .func = helper, .args = args, .type_args = type_args, .loc = loc };
}

/// The two sides of `cond`, a checked comparison, as worked out for it: a built-in one's, or
/// the operands of a declared operator's call, which keep their written order.
fn operands(cond: *C.Expr) ?[2]*C.Expr {
    const x = if (cond.kind == .not) cond.kind.not else cond;
    return switch (x.kind) {
        .binary => |b| if (cond == x and b.op.isComparison()) .{ b.lhs, b.rhs } else null,
        .call => |call| if (call.through == null and call.args.len == 2) .{ call.args[0], call.args[1] } else null,
        else => null,
    };
}

/// The text before each side's value in the report: `a: ` and `b: `, each padded to the
/// value's column, on one line; empty for a literal, whose value the condition shows.
fn labels(c: *Checker, l: *const ast.Expr, r: *const ast.Expr) ![2][]const u8 {
    var texts: [2][]const u8 = undefined;
    var width: usize = 0;
    for ([_]*const ast.Expr{ l, r }, &texts) |side, *t| {
        t.* = if (literal(side)) "" else try formatter.oneLine(c.arena, try c.text(side));
        width = @max(width, count(t.*));
    }
    for (&texts) |*t| {
        if (t.len == 0) continue;
        const pad = try c.arena.alloc(u8, width - count(t.*));
        @memset(pad, ' ');
        t.* = try c.print("{s}: {s}", .{ t.*, pad });
    }
    return texts;
}

fn count(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

/// Whether `e` is a literal, or an array literal of literals, which its value writes as it is
/// written, give or take a type.
fn literal(e: *const ast.Expr) bool {
    return switch (stripParens(e).kind) {
        .int, .float, .span, .bool, .string, .char => true,
        .array_lit => |items| for (items) |item| {
            if (!literal(item)) break false;
        } else true,
        else => false,
    };
}
