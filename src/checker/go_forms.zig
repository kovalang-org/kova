//! Go's statements of several values, which the parser reads for the checker to report.
//! `return 0, err` (`ast.Return.go_more`), by the function's result type: of a `T!E`, the
//! value alone for Go's `v, nil` and the error alone for `0, err`; of a `?T`, the value
//! for `v, true` and `null` for `v, false`; else a struct of the values. `a, b = b, a`
//! (`ast.Assign.go_more`): a swap, by `mem::swap` or a slice's `->swap`; else one
//! assignment a line. The forms are syntax the language doesn't have, so like a parse error
//! they stay errors in code no test reaches.

const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Checker = @import("../checker.zig").Checker;
const needsContext = @import("helpers.zig").needsContext;
const stripParens = @import("helpers.zig").stripParens;

pub const multi_return = "multi-return";
pub const multi_assign = "multi-assign";

/// Reports `r`, a `return` of several values. Each value is checked, so the names it
/// reads have no errors of their own.
pub fn ret(c: *Checker, r: ast.Return) !void {
    const name = multi_return;
    const first = r.value.?;
    const last = r.go_more[r.go_more.len - 1];
    const two = r.go_more.len == 1;
    var types: std.ArrayList(C.Type) = .empty;
    for (0..r.go_more.len + 1) |i| {
        const v = if (i == 0) first else r.go_more[i - 1];
        // Go's `nil`, `true` and `false` say which value it is, and are not checked.
        const t: C.Type = if (isNil(v) or v.kind == .bool) .err else (try c.exprAny(v, if (needsContext(v)) .err else null)).type;
        try types.append(c.arena, t);
    }
    const message_start = "a `return` gives one value";
    const sig = c.sig orelse return c.report(first.start, name, try c.print("{s}, and a test returns none", .{message_start}), "write `return` alone, which ends the test as a pass");
    const fn_name = try c.named(sig);
    const result = sig.ret orelse return c.report(first.start, name, try c.print("{s}, and `{s}` returns none", .{ message_start, fn_name }), "write `return` alone");
    const returns = try c.print("{s}, and `{s}` returns {f}", .{ message_start, fn_name, diag.an(try c.tn(result)) });
    const whole: [2]u32 = .{ r.start, last.end };
    if (result.isUnion() and two) {
        const value = try c.tn(result.unionValue());
        const holds = try c.print("{s}, which holds a `{s}` or an error", .{ returns, value });
        // Go's `return v, nil`: the value.
        if (isNil(last)) return c.reportEdit(first.start, name, try c.print("{s}: Go's `nil` error is the value alone", .{holds}), .{ .start = whole[0], .end = whole[1], .text = try c.print("return {s}", .{c.source(first)}), .fragment = true });
        // Go's `return 0, err`: the error.
        const t = types.items[1];
        if (t != .err and t == result.unionError()) return c.reportEdit(first.start, name, try c.print("{s}: a failure returns the error alone", .{holds}), .{ .start = whole[0], .end = whole[1], .text = try c.print("return {s}", .{c.source(last)}), .fragment = true });
        return c.report(first.start, name, try c.print("{s}: a failure returns the error alone, a variant of `{s}`, and a success the value alone", .{ holds, try c.tn(result.unionError()) }), try c.print("return the error, as in `return {s}.{s}`; or the value, `return {s}`", .{ try c.tn(result.unionError()), firstVariant(c, result.unionError()) orelse "Variant", c.source(first) }));
    }
    if (result.isOptional() and two and last.kind == .bool) {
        const holds = try c.print("{s}, which holds a `{s}` or null", .{ returns, try c.tn(result.item()) });
        if (last.kind.bool) return c.reportEdit(first.start, name, try c.print("{s}: Go's `{s}, true` is the value alone", .{ holds, c.source(first) }), .{ .start = whole[0], .end = whole[1], .text = try c.print("return {s}", .{c.source(first)}), .fragment = true });
        return c.reportEdit(first.start, name, try c.print("{s}: Go's `false` is `null`", .{holds}), .{ .start = whole[0], .end = whole[1], .text = "return null", .fragment = true });
    }
    // Go's `return v, ok` of a `?T`: the value where `ok` is true, else null.
    if (result.isOptional() and two and types.items[1] == .bool) {
        const ok = c.source(last);
        return c.report(first.start, name, try c.print("{s}, which holds a `{s}` or null: Go's `{s}, {s}` is the value where `{s}` is true, and null where not", .{ returns, try c.tn(result.item()), c.source(first), ok, ok }), try c.print("write `if {s} {{ return {s} }}`, then `return null`, on lines of their own", .{ ok, c.source(first) }));
    }
    // A struct of as many fields: each value by its field's name, in order.
    if (result.namedIndex()) |k| {
        const info = c.table.typeAt(k).*;
        if (info.variants == null and !info.param and info.fields.len == r.go_more.len + 1) {
            var literal: std.ArrayList(u8) = .empty;
            try literal.print(c.arena, "{s}{{ ", .{try c.tn(result)});
            for (info.fields, 0..) |f, i| {
                const v = if (i == 0) first else r.go_more[i - 1];
                try literal.print(c.arena, "{s}{s}: {s}", .{ if (i == 0) "" else ", ", f.name, c.source(v) });
            }
            try literal.appendSlice(c.arena, " }");
            return c.report(first.start, name, try c.print("{s}, a struct of {d} fields", .{ returns, info.fields.len }), try c.print("return the struct, as in `return {s}`", .{literal.items}));
        }
    }
    try c.report(first.start, name, try c.print("{s}, one value", .{returns}), try c.print("return one value; to give {d}, declare a struct of them and return it, as in `return Pair{{ a: x, b: y }}`, with `{s}(…) Pair {{`", .{ r.go_more.len + 1, try c.table.head(c.arena, sig.*) }));
}

/// Reports `a`, Go's assignment of several values, `more` those after the first. Each
/// target and value is checked, so the names they read have no errors of their own.
pub fn assign(c: *Checker, a: ast.Assign, more: ast.Assign.GoMore) !void {
    var texts: std.ArrayList([]const u8) = .empty;
    var first_type: C.Type = .err;
    for (0..more.targets.len + 1) |i| {
        const t = if (i == 0) a.target else more.targets[i - 1];
        const v = try c.exprAny(t, null);
        if (i == 0) first_type = v.type;
        try texts.append(c.arena, c.source(t));
    }
    for (0..more.values.len + 1) |i| {
        const v = if (i == 0) a.value else more.values[i - 1];
        _ = try c.exprAny(v, if (needsContext(v)) .err else null);
    }
    const last = if (more.values.len > 0) more.values[more.values.len - 1] else a.value;
    const message = "there is no assignment of several values: an assignment changes one place";
    // Go's swap, `a, b = b, a`.
    if (more.targets.len == 1 and more.values.len == 1 and std.mem.eql(u8, c.source(a.value), texts.items[1]) and std.mem.eql(u8, c.source(more.values[0]), texts.items[0])) {
        const whole = try c.arena.create(ast.Expr);
        whole.* = .{ .start = a.target.start, .end = last.end, .kind = .bad };
        // Two items of one list: the slice's own `->swap`, as `mem::swap` can't borrow both.
        const x = stripParens(a.target);
        const y = stripParens(more.targets[0]);
        if (x.kind == .index and y.kind == .index and std.mem.eql(u8, c.source(x.kind.index.object), c.source(y.kind.index.object))) {
            const ix = x.kind.index;
            return c.reportEdit(a.op_start, multi_assign, message, .{ .start = whole.start, .end = whole.end, .text = try c.print("{s}->swap({s}, {s})", .{ c.source(ix.object), c.source(ix.index), c.source(y.kind.index.index) }), .fragment = true, .note = ", which swaps them" });
        }
        // Go's parameters are copies, which its swap leaves the caller's as they are: a
        // swap of copies, where `mem::swap`'s fix would take them `mut`, for the caller to see.
        if (try paramCopies(c, texts.items)) |copies| return c.report(a.op_start, multi_assign, message, try c.print("a parameter taken read-only can't change: copy them into `var`s and swap those, as `var {s}_copy = {s}` and `var {s}_copy = {s}`, then `mem::swap(mut {s}_copy, mut {s}_copy)`, and read the copies after it", .{ texts.items[0], copies[0], texts.items[1], copies[1], texts.items[0], texts.items[1] }));
        const fix = (try c.memFix(whole, "swap", texts.items, first_type)).?;
        return c.reportFix(a.op_start, multi_assign, message, fix);
    }
    // Go works out every value before it assigns: the second is kept first.
    if (more.targets.len == 1 and more.values.len == 1) {
        const next = try c.freshNamed("next");
        return c.report(a.op_start, multi_assign, message, try c.print("write one assignment a line, the second value kept first: `let {s} = {s}`, then `{s} = {s}` and `{s} = {s}`", .{ next, c.source(more.values[0]), texts.items[0], c.source(a.value), texts.items[1], next }));
    }
    try c.report(a.op_start, multi_assign, message, "write one assignment a line; where a value reads a place assigned before it, keep the value in a `let` first");
}

/// For a swap of `names`, either a parameter taken read-only, the copies of the two, as
/// written; null for any other.
fn paramCopies(c: *Checker, names: []const []const u8) !?[2][]const u8 {
    var param = false;
    var copies: [2][]const u8 = undefined;
    for (names, &copies) |n, *copy| {
        const i = c.findLocal(n) orelse return null;
        const l = c.locals.items[i];
        if (l.param and !l.mutable) param = true;
        copy.* = try c.copyOf(n, l.type) orelse return null;
    }
    return if (param) copies else null;
}

/// Whether `e` is Go's `nil`.
fn isNil(e: *const ast.Expr) bool {
    return e.kind == .null or (e.kind == .name and std.mem.eql(u8, e.kind.name, "nil"));
}

/// The name of the first variant of the error type `t`, an enum.
fn firstVariant(c: *Checker, t: C.Type) ?[]const u8 {
    const info = c.table.typeAt(t.namedIndex() orelse return null).*;
    const variants = info.variants orelse return null;
    if (variants.len == 0) return null;
    return variants[0].name.text;
}
