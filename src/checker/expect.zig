//! `testing::expect` of a comparison, `expect(a == b)`: a failure shows each side's value
//! (design/tooling.md, Tests).

const std = @import("std");
const ast = @import("../ast.zig");
const C = @import("../checked.zig");
const diag = @import("../diag.zig");
const Checker = @import("../checker.zig").Checker;
const formatter = @import("../format.zig");
const stripParens = @import("helpers.zig").stripParens;
const isNull = @import("operators.zig").isNull;

pub const CheckerState = struct {
    /// `r.error` of `testing::expect(r.error == e)` while it is checked: a result that only
    /// this reads is dropped only where it holds an error, as the check fails on a value
    /// where `e` can't be null.
    error_tested: ?*const ast.Expr = null,
    /// The call `error_tested` reads, whose drop its read let pass, written and checked:
    /// `check` refuses it after all where the other side may be null.
    passed: ?struct { object: *const ast.Expr, value: *C.Expr } = null,
    /// `r.error` of `testing::expect(r.error == null)` or `!= null` in a test file while it
    /// is checked (see `probe`).
    probe: ?*const ast.Expr = null,

    pub const walk_state = .{
        .error_tested = .unchanged, // `check` restores it
        .passed = .unchanged, // `check` restores it
        .probe = .unchanged, // its setter restores it
    };
};

/// Of `args`, given to function `i`, in a test file: when `i` is `std::testing::expect` and
/// its one argument is `r.error == null` or `r.error != null`, either way round, that
/// `r.error`; else null. A value held only for its drop, as an `fs::Lock`, that `r` makes
/// is dropped there at once, which the check lets pass: a test learns whether a lock is
/// free, and an assertion's place holds nothing the lines after it count on.
pub fn probe(c: *const Checker, i: u32, args: []const *ast.Expr) ?*const ast.Expr {
    if (!c.file.is_test_file or !isExpect(c, i) or args.len != 1) return null;
    const x = stripParens(args[0]);
    if (x.kind != .binary) return null;
    const b = x.kind.binary;
    if ((b.op != .eq and b.op != .ne) or b.@"catch") return null;
    if (isNull(b.rhs)) return errorRead(b.lhs);
    if (isNull(b.lhs)) return errorRead(b.rhs);
    return null;
}

fn isExpect(c: *const Checker, i: u32) bool {
    const sig = c.table.sigAt(i).*;
    return sig.src.in_std and std.mem.eql(u8, sig.src.module, "std::testing") and std.mem.eql(u8, sig.short, "expect");
}

/// The comparison `args`, given to function `i`, is when `i` is `std::testing::expect` and its
/// one argument is `a op b` with `op` one of `==`, `!=`, `<`, `<=`, `>` and `>=`, neither side
/// `null`; else null.
pub fn comparison(c: *const Checker, i: u32, args: []const *ast.Expr) ?*const ast.Expr {
    if (!isExpect(c, i) or args.len != 1) return null;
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
    const b = x.kind.binary;
    const saved = c.expect;
    defer c.expect = saved;
    // The side that reads an error, `r.error` of `r.error == e`.
    const tested: ?usize = if (b.op != .eq) null else if (errorRead(b.lhs) != null) 0 else if (errorRead(b.rhs) != null) 1 else null;
    c.expect = .{ .error_tested = if (tested) |i| errorRead(if (i == 0) b.lhs else b.rhs) else null };
    const cond = try c.expr(x, .bool);
    if (cond.type == .err) return null;
    // Where the other side may be null, as `r.error == none` of a `?E`, the check passes on a
    // value too, and drops it.
    if (c.expect.passed) |p| if (!otherSideAnError(cond, tested.?)) {
        if (try c.readUsedUp(p.object, p.value.type, "error") or try c.dropsMarked(p.object, p.value.kind.call, "error")) return null;
    };
    // A vector's comparison gives a mask, one `bool` per lane.
    if (cond.type != .bool) {
        const what = diag.an(try c.tn(cond.type));
        try c.report(x.start, "type-mismatch", try c.print("`testing::expect` takes a `bool`, but this is {f}", .{what}), if (cond.type.isMask()) try c.print("test its lanes: `({s}).all()` holds where every lane does", .{try formatter.oneLine(c.arena, try c.text(x))}) else "pass a `bool`");
        return null;
    }
    const loc = try c.loc(e.start).save(c.arena);
    const plain: C.Call = .{ .func = expect, .args = try c.arena.dupe(*C.Expr, &.{cond}), .loc = loc };
    const sides = operands(cond) orelse return plain;
    if (sides[0].type != sides[1].type) return plain;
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
    const texts = try labels(c, .{ b.lhs, b.rhs }, sides);
    const joined = try c.print("{s}\x00{s}\x00{s}", .{ try formatter.oneLine(c.arena, try c.text(x)), texts[0], texts[1] });
    const args = try c.arena.dupe(*C.Expr, &.{ sides[0], sides[1], how, try c.new(.string, .{ .string = joined }) });
    const type_args = try c.arena.dupe(C.Type, &.{sides[0].type});
    try c.calls.append(c.arena, helper);
    try c.genericUse(helper, type_args, false);
    return .{ .func = helper, .args = args, .type_args = type_args, .loc = loc };
}

/// The callee of `e`, a call of function `func`, as written, where `check` made it a call of
/// a helper of `std::testing`: `testing::expect`, which a diagnostic names; else null.
pub fn writtenCallee(c: *const Checker, func: u32, e: *const ast.Expr) ?[]const u8 {
    const sig = c.table.sigAt(func).*;
    if (!sig.src.in_std or !std.mem.eql(u8, sig.src.module, "std::testing")) return null;
    if (!std.mem.eql(u8, sig.short, "expect_equality") and !std.mem.eql(u8, sig.short, "expect_order")) return null;
    const x = stripParens(e);
    const name: ast.Name = switch (x.kind) {
        .path_call => |pc| pc.name,
        .call => |call| call.callee,
        else => return null,
    };
    return c.src.text[x.start .. name.start + name.text.len];
}

/// Whether the side of `cond`, a checked `r.error == e`, that isn't side `tested` holds an
/// error on every path: a value of `E` made a `?E` to be compared, never a `?E` of its own.
fn otherSideAnError(cond: *C.Expr, tested: usize) bool {
    const sides = operands(cond) orelse return false;
    return sides[1 - tested].kind == .wrap;
}

/// `e` when it reads the `error` of something, as `r.error`; else null.
fn errorRead(e: *const ast.Expr) ?*const ast.Expr {
    const x = stripParens(e);
    return if (x.kind == .field and std.mem.eql(u8, x.kind.field.name.text, "error")) x else null;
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

/// The text before each side's value in the report, `written` as written and `sides` as
/// worked out: `a: ` and `b: `, each padded to the value's column, on one line; empty for a
/// literal or a variant with no fields, as `E.Missing`, whose value the condition shows.
fn labels(c: *Checker, written: [2]*const ast.Expr, sides: [2]*C.Expr) ![2][]const u8 {
    var texts: [2][]const u8 = undefined;
    var width: usize = 0;
    for (written, sides, &texts) |side, value, *t| {
        t.* = if (literal(side) or bareVariant(value)) "" else try formatter.oneLine(c.arena, try c.text(side));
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

/// Whether `v` is a variant with no fields, or an optional holding one.
fn bareVariant(v: *const C.Expr) bool {
    const x = if (v.kind == .wrap) v.kind.wrap else v;
    return x.kind == .variant and x.kind.variant.fields.len == 0;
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
