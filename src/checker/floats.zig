//! The float rules (design/expressions.md, Literals, operators and expressions). The NaN test has one spelling,
//! `math::is_nan(x)`: a float compared with itself by `==`, `!=`, `<=` or `>=`, `==` or `!=`
//! with a NaN constant (`T.NAN` too), and `testing::expect_equal` given one don't compile, of
//! a type parameter under `std::Float` as of `f32` and `f64` (`nanTest`,
//! `nanExpected`). A value that isn't finite has one spelling, its name: an operation on
//! constants whose result isn't finite doesn't compile, nor does a conversion of constants
//! that fails its check (`scan`). Such an operation is worked out only to check it: what
//! runs is never replaced by its value.

const std = @import("std");
const ast = @import("../ast.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const Signature = @import("tables.zig").Signature;
const stripParens = @import("helpers.zig").stripParens;
const exprs = @import("exprs.zig");
const numeric = @import("numeric.zig");

/// What `Checker` holds about the float rules: `c.floats`.
pub const CheckerState = struct {
    /// The outermost operation `scan` looks into (`isOperation`) of the expression being
    /// checked, which is in it: only the outermost of a nest is scanned, by `exprAny`, and
    /// where it is checked again for its context, as a number for a `?f64`, the inner check.
    outermost: ?*const ast.Expr = null,

    /// Whether a walk of a loop changes each field (see `Checker.walk_state`).
    pub const walk_state = .{
        .outermost = .unchanged, // `exprAny` restores it
    };
};

/// A number a constant stands for: an integer of any type, or a float, rounded to an `f32`
/// where it is one.
const Value = union(enum) { int: i128, float: f64 };

/// Whether `e` is an operation `scan` looks into: an arithmetic operator, `-x`, a number
/// conversion, or one of them in parentheses.
pub fn isOperation(c: *Checker, e: *const ast.Expr) bool {
    return switch (e.kind) {
        .paren => true,
        .binary => |b| b.op.isArithmetic(),
        .unary => |u| u.op == .neg,
        .call => |call| call.args.len == 1 and (Type.fromName(call.callee.text) != null or
            (ast.isTypeName(call.callee.text) and isFloatParam(c, numeric.paramNamed(c, call.callee.text) orelse return false))),
        else => false,
    };
}

/// Reports, in `e`, checked as `v`, each outermost operation on constants whose result
/// isn't finite, with an edit if its name preserves the value for every width, and
/// each conversion of constants that fails its check. Negating a named infinity or
/// converting a named infinity or NaN to a float is allowed. Returns whether it reported one.
pub fn scan(c: *Checker, e: *const ast.Expr, v: *const C.Expr) error{OutOfMemory}!bool {
    return scanIn(c, e, v, false);
}

/// `scan` of `e`, where with `bare` a `-` written in place of it needs no parentheses: an
/// operand of an arithmetic operator, or a conversion's; the outermost's place is unknown.
fn scanIn(c: *Checker, e: *const ast.Expr, v: *const C.Expr, bare: bool) error{OutOfMemory}!bool {
    // A loop down the left sides of arithmetic operators, as of a long `a + b + c`; each
    // right side is scanned after its left, from the bottom up.
    const a = std.heap.smp_allocator;
    var rights: std.ArrayList(struct { *const ast.Expr, *const C.Expr }) = .empty;
    defer rights.deinit(a);
    var side = e;
    var checked = v;
    var side_bare = bare;
    var found = while (true) {
        const x = stripParens(side);
        if (x.kind != .binary) break try scanOperand(c, side, checked, side_bare);
        const b = x.kind.binary;
        if (!b.op.isArithmetic() or checked.kind != .binary) break false;
        const check: Check = .{ .source = x, .checked = checked, .kind = .binary, .at = b.op_start };
        if (try check.report(c, side, checked.type, side_bare)) break true;
        try rights.append(a, .{ b.rhs, checked.kind.binary.rhs });
        side = b.lhs;
        checked = checked.kind.binary.lhs;
        side_bare = true;
    };
    while (rights.pop()) |right| {
        if (try scanIn(c, right[0], right[1], true)) found = true;
    }
    return found;
}

/// `scanIn` of `e`, no binary operator.
fn scanOperand(c: *Checker, e: *const ast.Expr, v: *const C.Expr, bare: bool) error{OutOfMemory}!bool {
    const x = stripParens(e);
    switch (x.kind) {
        .unary => |u| {
            if (u.op != .neg or v.kind != .neg) return false;
            const operand = v.kind.neg.operand;
            const check: Check = .{ .source = u.operand, .checked = operand, .kind = .neg, .at = u.op_start };
            if (try check.report(c, e, v.type, bare)) return true;
            return scanIn(c, u.operand, operand, false);
        },
        .call => |call| {
            if (!isOperation(c, x)) return false;
            // Literals inside take the conversion's type: their operation is the value, and
            // one that isn't finite is the conversion's, whose name replaces the whole.
            if (v.kind != .convert) {
                const inner = stripParens(call.args[0]);
                const at = switch (inner.kind) {
                    .binary => |b| b.op_start,
                    .unary => |u| u.op_start,
                    else => call.callee.start,
                };
                const check: Check = .{ .source = call.args[0], .checked = v, .kind = .typed_literal, .at = at };
                if (try check.report(c, e, v.type, bare)) return true;
                return scanIn(c, call.args[0], v, true);
            }
            const operand = v.kind.convert.operand;
            const check: Check = .{ .source = call.args[0], .checked = operand, .kind = .convert, .at = call.callee.start };
            if (try check.report(c, e, v.type, bare)) return true;
            return scanIn(c, call.args[0], operand, true);
        },
        else => return false,
    }
}

/// Check the result of a binary operator, or the operand of a negation or conversion.
const Check = struct {
    source: *const ast.Expr,
    checked: *const C.Expr,
    kind: enum { binary, neg, typed_literal, convert },
    at: u32,

    const Failure = union(enum) { non_finite: f64, range: f64 };

    fn failure(check: Check, c: *Checker, target: Type, widths: *Widths) ?Failure {
        const to = widths.resolve(c, target);
        const o = value(c, check.source, check.checked, widths) orelse return null;
        if (o != .float) return null;
        const f = o.float;
        if (std.math.isFinite(f)) {
            if (check.kind == .convert and to == .f32 and std.math.isInf(@as(f32, @floatCast(f)))) return .{ .range = f };
            return null;
        }
        // A conversion of a name, or the negation of an infinity's name, spells it.
        if (check.kind != .binary and named(c, check.source, f) and
            (check.kind != .neg or !std.math.isNan(f))) return null;
        return .{ .non_finite = if (check.kind == .neg) -f else f };
    }

    fn report(check: Check, c: *Checker, e: *const ast.Expr, t: Type, bare: bool) !bool {
        if (!isFloat(c, t)) return false;
        var widths: Widths = .{};
        const narrow = check.failure(c, t, &widths);
        const wide = if (widths.params[0] == null) narrow else check.atWidths(c, t, &widths, 3);
        const mixed_a = if (widths.params[1] != null and !widths.more) check.atWidths(c, t, &widths, 1) else null;
        const mixed_b = if (widths.params[1] != null and !widths.more) check.atWidths(c, t, &widths, 2) else null;
        const failed = narrow orelse wide orelse (if (widths.more) null else mixed_a orelse mixed_b) orelse return false;
        widths.bits = if (narrow != null) 0 else if (wide != null) 3 else if (mixed_a != null) 1 else 2;
        switch (failed) {
            .range => |f| {
                if (widths.params[0] == null) {
                    try exprs.f32Range(c, check.at, f);
                } else {
                    const message = try c.print("{s}, converting `{e}` to `{s}` doesn't fit in `f32`", .{ try widths.description(c), f, try c.tn(t) });
                    try c.report(check.at, "constant-range", message, "correct the value so it fits in `f32` in that instance");
                }
            },
            .non_finite => |f| {
                if (!widths.more and agrees(narrow, f) and agrees(wide, f) and
                    (widths.params[1] == null or (agrees(mixed_a, f) and agrees(mixed_b, f))))
                {
                    try notFinite(c, e, check.at, f, t, bare);
                } else {
                    // The usual edit might change the result of another instance.
                    const message = try c.print("{s}, {s}", .{ try widths.description(c), try exprs.nonFiniteMessage(c, f, t) });
                    const fix = try c.print("correct the expression, or write `{s}` if that is the value you want in every instance", .{try exprs.nonFiniteName(c, f, t)});
                    try c.report(check.at, "not-finite", message, fix);
                }
            },
        }
        return true;
    }

    fn atWidths(check: Check, c: *Checker, t: Type, widths: *Widths, bits: u2) ?Failure {
        widths.bits = bits;
        return check.failure(c, t, widths);
    }

    fn agrees(candidate: ?Failure, f: f64) bool {
        const found = candidate orelse return false;
        return found == .non_finite and (found.non_finite == f or (std.math.isNan(found.non_finite) and std.math.isNan(f)));
    }
};

/// Only type parameters the expression uses affect its width. Try independent widths
/// for two; for more, try the two uniform assignments only, with no automatic edit.
const Widths = struct {
    params: [2]?Type = .{ null, null },
    bits: u2 = 0,
    more: bool = false,

    fn width(w: Widths, i: u1) Type {
        return if ((w.bits >> i) & 1 == 0) .f32 else .f64;
    }

    fn resolve(w: *Widths, c: *Checker, t: Type) Type {
        if (!isFloatParam(c, t)) return t;
        for (&w.params, 0..) |*p, i| {
            if (p.* != null and p.* != t) continue;
            p.* = t;
            return w.width(@intCast(i));
        }
        w.more = true;
        return w.width(0);
    }

    fn description(w: Widths, c: *Checker) ![]const u8 {
        if (w.more) return c.print("with `{s}` for all float type parameters", .{@tagName(w.width(0))});
        const first = try c.tn(w.params[0].?);
        if (w.params[1]) |second| return c.print("with `{s}` for `{s}` and `{s}` for `{s}`", .{ @tagName(w.width(0)), first, @tagName(w.width(1)), try c.tn(second) });
        return c.print("with `{s}` for `{s}`", .{ @tagName(w.width(0)), first });
    }
};

/// Whether `e`, of value `x`, spells it by its name, as a conversion between float types
/// may take it: a constant, a number type's, as `f64.INF`, or `-` of an infinity's
/// (`f64(ENDLESS)` of `const ENDLESS: f32 = f32(f64.INF)`). `-` of a NaN is no name.
fn named(c: *Checker, e: *const ast.Expr, x: f64) bool {
    const y = stripParens(e);
    return switch (y.kind) {
        .name, .path_call => c.constOf(y) != null,
        .field => |f| f.object.kind == .name and (Type.fromName(f.object.kind.name) != null or numeric.paramNamed(c, f.object.kind.name) != null),
        .unary => |u| u.op == .neg and !std.math.isNan(x) and named(c, u.operand, x),
        else => false,
    };
}

/// Reports `e`, an operation on constants whose value of type `t`, `x`, isn't finite, at
/// `at`: the edit writes the name of the value in its place, and its parentheses, but
/// for a `-` that may need them (not `bare`, see `scanIn`), as in `x < (-f64.INF)`.
fn notFinite(c: *Checker, e: *const ast.Expr, at: u32, x: f64, t: Type, bare: bool) !void {
    const name = try exprs.nonFiniteName(c, x, t);
    const place = if (name[0] == '-' and !bare) stripParens(e) else e;
    try c.reportEdit(at, "not-finite", try exprs.nonFiniteMessage(c, x, t), .of(place, name));
}

/// The value of `e`, checked as `v`, where it is a constant as a `const`'s value is: a literal, a constant, a number type's, as `f64.INF`, or an operator or a
/// number conversion of them; not a number of C's (design/expressions.md, Literals, operators and expressions). Null for any
/// other, and for one whose working out fails a check.
/// `value` of `x`, a binary operator checked as `v`, and those down its left side, as a long
/// `a + b + c`: in a loop from the leftmost operand, in the order of a recursion. Each
/// operator's check folds the run below it again, so the list is freed after, not kept in
/// the arena; where it can't be had, the value is unknown.
fn valueOfRun(c: *Checker, x: *const ast.Expr, v: *const C.Expr, widths: *Widths) ?Value {
    const lhs = stripParens(x.kind.binary.lhs);
    if (lhs.kind != .binary or v.kind.binary.lhs.kind != .binary) {
        const l = value(c, lhs, v.kind.binary.lhs, widths) orelse return null;
        const r = value(c, x.kind.binary.rhs, v.kind.binary.rhs, widths) orelse return null;
        return operate(x.kind.binary.op, widths.resolve(c, v.type), l, r);
    }
    const a = std.heap.smp_allocator;
    var run: std.ArrayList(struct { *const ast.Expr, *const C.Expr }) = .empty;
    defer run.deinit(a);
    var side = x;
    var checked = v;
    while (side.kind == .binary and checked.kind == .binary) {
        run.append(a, .{ side, checked }) catch return null;
        side = stripParens(side.kind.binary.lhs);
        checked = checked.kind.binary.lhs;
    }
    var l = value(c, side, checked, widths) orelse return null;
    while (run.pop()) |node| {
        const r = value(c, node[0].kind.binary.rhs, node[1].kind.binary.rhs, widths) orelse return null;
        l = operate(node[0].kind.binary.op, widths.resolve(c, node[1].type), l, r) orelse return null;
    }
    return l;
}

fn value(c: *Checker, e: *const ast.Expr, v: *const C.Expr, widths: *Widths) ?Value {
    const x = stripParens(e);
    switch (x.kind) {
        .int => |lit| if (lit.c == null) return known(c, v, widths),
        .float => |lit| if (lit.c == null) return known(c, v, widths),
        .name, .path_call => if (c.constOf(x) != null) return known(c, v, widths),
        .field => |f| if (f.object.kind == .name and (Type.fromName(f.object.kind.name) != null or v.kind == .type_const)) return known(c, v, widths),
        .unary => |u| if (u.op == .neg and v.kind == .neg) {
            return switch (value(c, u.operand, v.kind.neg.operand, widths) orelse return null) {
                .float => |f| Value{ .float = -f },
                .int => |n| fits(-@as(i256, n), v.type),
            };
        },
        .binary => if (v.kind == .binary) return valueOfRun(c, x, v, widths),
        .call => |call| if (isOperation(c, x)) {
            // Literals inside are of the conversion's type already: nothing is converted.
            if (v.kind != .convert) return value(c, call.args[0], v, widths);
            return convert(value(c, call.args[0], v.kind.convert.operand, widths) orelse return null, widths.resolve(c, v.type));
        },
        else => {},
    }
    return null;
}

/// The literal `v`, a constant's value as checked. A type parameter's value is the one
/// for the instance's width; concrete floats keep their checked value.
fn known(c: *Checker, v: *const C.Expr, widths: *Widths) ?Value {
    const t = widths.resolve(c, v.type);
    return switch (v.kind) {
        .int => |n| if (t.isFloat()) .{ .float = if (t == .f32) @as(f32, @floatFromInt(n)) else @floatFromInt(n) } else .{ .int = n },
        .float => |f| .{ .float = f },
        .param_float => |x| .{ .float = if (t == .f32) x.f32 else x.f64 },
        .type_const => |k| if (t.isFloat()) .{ .float = C.TypeConst.of(k, t).float } else null,
        else => null,
    };
}

/// A concrete float type or a type parameter constrained by `std::Float`.
fn isFloat(c: *Checker, t: Type) bool {
    return t.isFloat() or isFloatParam(c, t);
}

fn isFloatParam(c: *Checker, t: Type) bool {
    return numeric.setOf(c.table.types(), t).contains(.float);
}

/// `n` where an integer of type `t` holds it; null where it would fail the check.
fn fits(n: i256, t: Type) ?Value {
    return if (t.isInt() and n >= t.min() and n <= t.max()) .{ .int = @intCast(n) } else null;
}

/// `l op r`, an arithmetic operator on two values of type `t`, as the program works it
/// out: an `f32` in `f32`. Null where it fails a check, and for an operator this has no
/// need of.
fn operate(op: ast.BinOp, t: Type, l: Value, r: Value) ?Value {
    if (t.isFloat()) {
        if (l != .float or r != .float) return null;
        if (op != .add and op != .sub and op != .mul and op != .div and op != .rem) return null;
        // As `foldValue` works out a constant's; `%` as C's `fmod`, so `1.0 % 0.0` is a NaN.
        return .{ .float = if (t == .f32) exprs.floatOp(f32, op, @floatCast(l.float), @floatCast(r.float)) else exprs.floatOp(f64, op, l.float, r.float) };
    }
    if (l != .int or r != .int) return null;
    const a: i256 = l.int;
    const b: i256 = r.int;
    return switch (op) {
        .add => fits(a + b, t),
        .sub => fits(a - b, t),
        .mul => fits(a * b, t),
        .div => if (b == 0) null else fits(@divTrunc(a, b), t),
        .rem => if (b == 0) null else fits(@rem(a, b), t),
        else => null,
    };
}

/// `x` converted to the number type `t`, as `T(x)` converts it; null where that fails its
/// check: a float an `f32` can't hold, or one an integer type can't.
fn convert(x: Value, t: Type) ?Value {
    if (t.isFloat()) return switch (x) {
        .int => |n| .{ .float = if (t == .f32) @as(f32, @floatFromInt(n)) else @floatFromInt(n) },
        .float => |f| if (t == .f64 or !std.math.isFinite(f)) .{ .float = f } else if (std.math.isInf(@as(f32, @floatCast(f)))) null else .{ .float = @as(f32, @floatCast(f)) },
    };
    return switch (x) {
        .int => |n| fits(n, t),
        .float => |f| .{ .int = exprs.floatToInt(f, t) orelse return null },
    };
}

test "operations on constants, as the program works them out" {
    const inf = std.math.inf(f64);
    try std.testing.expectEqual(inf, operate(.div, .f64, .{ .float = 1 }, .{ .float = 0 }).?.float);
    // `f32` arithmetic is in `f32`: 1e38 * 10 is an infinity there, not in `f64`.
    try std.testing.expectEqual(inf, operate(.mul, .f32, .{ .float = 1e38 }, .{ .float = 10 }).?.float);
    try std.testing.expect(std.math.isFinite(operate(.mul, .f64, .{ .float = 1e38 }, .{ .float = 10 }).?.float));
    try std.testing.expect(std.math.isNan(operate(.mul, .f64, .{ .float = inf }, .{ .float = 0 }).?.float));
    // `%` is `fmod`: by zero, or of an infinity, a NaN; of a finite value by an infinity, that value.
    try std.testing.expect(std.math.isNan(operate(.rem, .f64, .{ .float = 1 }, .{ .float = 0 }).?.float));
    try std.testing.expect(std.math.isNan(operate(.rem, .f32, .{ .float = inf }, .{ .float = 2 }).?.float));
    try std.testing.expectEqual(@as(f64, -5.5), operate(.rem, .f64, .{ .float = -5.5 }, .{ .float = inf }).?.float);
    // An integer operation that fails its check is no constant's here.
    try std.testing.expectEqual(@as(?Value, null), operate(.add, .u8, .{ .int = 200 }, .{ .int = 100 }));
    // `f32(1e300)` fails its check; `f32(f64.INF)` gives an `f32` its infinity.
    try std.testing.expectEqual(@as(?Value, null), convert(.{ .float = 1e300 }, .f32));
    try std.testing.expectEqual(inf, convert(.{ .float = inf }, .f32).?.float);
    try std.testing.expectEqual(@as(i128, 3), convert(.{ .float = 3.9 }, .u8).?.int);
}

/// Whether `e`, checked as `v`, is a NaN constant: `f64.NAN`, a constant holding it, or
/// an `f32`'s.
fn isNan(c: *Checker, e: *const ast.Expr, v: *const C.Expr) bool {
    var widths: Widths = .{ .bits = 3 };
    const x = value(c, e, v, &widths) orelse return false;
    return x == .float and std.math.isNan(x.float);
}

/// `math::is_nan(x)`, the NaN test of `e`, of either float type or a type parameter under
/// `std::Float`, or with `not` its negation.
fn testText(c: *Checker, e: *const ast.Expr, not: bool) ![]const u8 {
    return c.print("{s}math::is_nan({s})", .{ if (not) "!" else "", try c.text(e) });
}

/// Reports `l op r`, `e`, which compares two floats of type `t`, either float type or a type
/// parameter under `std::Float` (`isFloat`), checked as `lv` and `rv`,
/// where it is the NaN test written another way: `==` or `!=` with a NaN constant, whose
/// answer is fixed, or a side compared with itself (`samePlace`) by `==`, `!=`, `<=` or
/// `>=`. `x < x` is no NaN test, and is left as on integers. The edit writes the test the
/// line means. Returns whether it reported.
pub fn nanTest(c: *Checker, e: *const ast.Expr, op: ast.BinOp, op_start: u32, l: *const ast.Expr, r: *const ast.Expr, lv: *const C.Expr, rv: *const C.Expr, t: Type) !bool {
    if (!isFloat(c, t)) return false;
    if (op == .eq or op == .ne) {
        const side: ?*const ast.Expr = if (isNan(c, r, rv)) l else if (isNan(c, l, lv)) r else null;
        if (side) |x| {
            const message = try c.print("`{s}` is always {s}, since a NaN equals nothing, itself included: the NaN test has one spelling", .{ c.source(e), if (op == .eq) "false" else "true" });
            try c.reportEdit(op_start, "nan-test", message, .{ .start = e.start, .end = e.end, .text = try testText(c, x, op == .ne), .import = "std::math", .lead = "to test for a NaN, write " });
            return true;
        }
    }
    if (op != .eq and op != .ne and op != .le and op != .ge) return false;
    if (!samePlace(l, r)) return false;
    const message = try c.print("`{s}` compares a float with itself, which is {s} only for a NaN: the NaN test has one spelling", .{ c.source(e), if (op == .ne) "true" else "false" });
    try c.reportEdit(op_start, "nan-test", message, .{ .start = e.start, .end = e.end, .text = try testText(c, l, op != .ne), .import = "std::math" });
    return true;
}

/// Whether `a` and `b` are one place: the same name, or the same path of fields and
/// indexes, each index a literal or a name, with no call. A number type's constant, as
/// `f64.INF`, is none.
fn samePlace(a: *const ast.Expr, b: *const ast.Expr) bool {
    const x = stripParens(a);
    const y = stripParens(b);
    if (std.meta.activeTag(x.kind) != std.meta.activeTag(y.kind)) return false;
    return switch (x.kind) {
        .name => |n| std.mem.eql(u8, n, y.kind.name),
        .field => |f| {
            const g = y.kind.field;
            if (f.object.kind == .name and Type.fromName(f.object.kind.name) != null) return false;
            return std.mem.eql(u8, f.name.text, g.name.text) and f.colons == g.colons and (f.arrow == null) == (g.arrow == null) and samePlace(f.object, g.object);
        },
        .index => |i| sameIndex(i.index, y.kind.index.index) and samePlace(i.object, y.kind.index.object),
        else => false,
    };
}

/// Whether `a` and `b`, two indexes, are one literal or one name.
fn sameIndex(a: *const ast.Expr, b: *const ast.Expr) bool {
    const x = stripParens(a);
    const y = stripParens(b);
    if (std.meta.activeTag(x.kind) != std.meta.activeTag(y.kind)) return false;
    return switch (x.kind) {
        .name => |n| std.mem.eql(u8, n, y.kind.name),
        .int => |n| n.magnitude == y.kind.int.magnitude and n.negative == y.kind.int.negative and n.c == y.kind.int.c,
        .char => |ch| ch == y.kind.char,
        .string => |s| std.mem.eql(u8, s, y.kind.string),
        else => false,
    };
}

/// Reports `testing::expect_equal(a, b)`, `e`, a call of `sig` given `args`, checked as
/// `out`, where a side is a NaN constant (`isNan`): a NaN equals nothing, so it fails every
/// time it runs. The edit tests the other side with `math::is_nan`. Returns whether it
/// reported.
pub fn nanExpected(c: *Checker, e: *const ast.Expr, sig: Signature, args: []const *ast.Expr, out: []const *C.Expr) !bool {
    if (!sig.src.in_std or !std.mem.eql(u8, sig.src.module, "std::testing") or !std.mem.eql(u8, sig.short, "expect_equal") or args.len != 2 or out.len != 2) return false;
    if (!isFloat(c, out[0].type)) return false;
    const other = if (isNan(c, args[1], out[1])) args[0] else if (isNan(c, args[0], out[0])) args[1] else return false;
    // The callee as written, `testing::expect_equal`, and `testing::expect` beside it.
    const name: ast.Name = switch (e.kind) {
        .path_call => |pc| pc.name,
        .call => |call| call.callee,
        else => return false,
    };
    const callee = c.src.text[e.start .. name.start + name.text.len];
    const expect = callee[0 .. callee.len - "_equal".len];
    const message = try c.print("`{s}` fails every time it runs, since a NaN equals nothing, itself included: the NaN test has one spelling", .{c.source(e)});
    try c.reportEdit(e.start, "nan-test", message, .{ .start = e.start, .end = e.end, .text = try c.print("{s}({s})", .{ expect, try testText(c, other, false) }), .import = "std::math" });
    return true;
}
