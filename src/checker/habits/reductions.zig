//! Reduction habits: other languages' sum, largest and smallest of a run of items, which are
//! the slice's own functions here, `xs.sum()`, `xs.max()` and `xs.min()` (design/memory.md, Arrays and slices), and so a list's and an array's: Python's `sum(xs)` and
//! `max(xs)`, `math::sum(xs)`, Rust's `xs.iter().sum()` and `xs.iter().max()`, Go's
//! `slices.Max(xs)`, Zig's `std.mem.max(u32, xs)`. `math::max(xs)` and `max(xs)` of one value
//! are `std::math`'s rows, whose handlers call `oneSlice` here.

const std = @import("std");
const ast = @import("../../ast.zig");
const C = @import("../../checked.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const diag = @import("../../diag.zig");
const habits = @import("../habits.zig");
const numeric = @import("../numeric.zig");
const isOneOf = @import("../helpers.zig").isOneOf;
const stripParens = @import("../helpers.zig").stripParens;

pub const call_rows = [_]habits.Row{
    // Python's `sum(xs)`, and `math::sum(xs)`.
    .{ .qualifiers = &.{""}, .names = &.{"sum"}, .handler = sumCall },
    .{ .module = "std::math", .names = &.{"sum"}, .handler = sumCall },
    // Go's `slices.Max(xs)` and `slices.Min(xs)`; Zig's `std.mem.max(u32, xs)`.
    .{ .qualifiers = &.{ "slices", "std.mem", "mem" }, .names = &.{ "max", "min" }, .loose = true, .handler = otherModule },
};

/// Python's `sum(xs)` and `math::sum(xs)`, `s`: of one list, array or slice, `xs.sum()`.
/// Another shape, as Python's `sum(xs, start)`, is left to the next row.
fn sumCall(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (s.args.len != 1) return false;
    const t = try c.argAloneType(s.args[0]);
    const lead = try s.missing(c);
    if (c.table.list.itemsOf(t)) |item| {
        try oneSlice(c, s.e, s.missingAt(), "unknown-function", lead, "sum", s.args[0], item);
    } else {
        const what = if (t == .err) "" else try c.print(", and `{s}` is {f}", .{ c.source(stripParens(s.args[0])), diag.an(try c.tn(t)) });
        try c.report(s.missingAt(), "unknown-function", try c.print("{s}: `xs.sum()` adds the numbers of a list, an array or a slice{s}", .{ lead, what }), "call `.sum()` on what holds the numbers, as `xs.sum()`");
    }
    return true;
}

/// Go's `slices.Max(xs)`, Zig's `std.mem.max(u32, xs)`, `s`: the slice's `max` or `min`,
/// of the last argument, which the call names the items of.
fn otherModule(c: *Checker, s: habits.Shape) habits.Error!bool {
    const name = if (habits.eqlLoose(s.name, "max")) "max" else "min";
    // Zig's first argument is the items' type, which the slice's function needs no word of.
    var t: Type = .err;
    for (s.args) |x| {
        const v = stripParens(x);
        if (v.kind == .name and Type.fromName(v.kind.name) != null) continue;
        t = try c.argAloneType(x);
    }
    const lead = try s.missing(c);
    if (s.args.len > 0) if (c.table.list.itemsOf(t)) |item| {
        try oneSlice(c, s.e, s.missingAt(), "unknown-function", lead, name, s.args[s.args.len - 1], item);
        return true;
    };
    try c.report(s.missingAt(), "unknown-function", try c.print("{s}: the {s} of a list's, an array's or a slice's items is its own function, `xs.{s}()`", .{ lead, most(name), name }), try c.print("call `.{s}()` on what holds the items, as `xs.{s}()`, null where there are none", .{ name, name }));
    return true;
}

/// Rust's `xs.iter().sum()`, `xs.iter().max()` and `xs.iter().min()`, `e`, where `xs` is a
/// local that holds a list, an array or a slice: the slice's own function. Called before
/// the value called on is checked; false for any other call.
pub fn iterChain(c: *Checker, e: *const ast.Expr) habits.Error!bool {
    if (try @import("containers.zig").collectChain(c, e)) return true;
    const call = e.kind.method_call;
    const name = call.name.text;
    if (!isOneOf(name, &.{ "sum", "max", "min" }) or call.args.len > 0) return false;
    const iter = stripParens(call.object);
    if (iter.kind != .method_call) return false;
    const inner = iter.kind.method_call;
    if (!isOneOf(inner.name.text, &.{ "iter", "into_iter" }) or inner.args.len > 0 or inner.arrow) return false;
    const xs = stripParens(inner.object);
    if (xs.kind != .name) return false;
    const local = c.findLocal(xs.kind.name) orelse return false;
    const t = c.locals.items[local].type;
    const item = c.table.list.itemsOf(t) orelse return false;
    _ = try c.argAloneType(xs);
    const lead = try c.print("`{s}` is {f}, which has no function `{s}`", .{ xs.kind.name, diag.an(try c.tn(t)), inner.name.text });
    try oneSlice(c, e, inner.name.start, "unknown-function", lead, name, xs, item);
    return true;
}

/// "largest" for `max`, "smallest" for `min`.
fn most(name: []const u8) []const u8 {
    return if (std.mem.eql(u8, name, "max")) "largest" else "smallest";
}

/// Reports `e`, a call that means `xs.{name}()` of `xs`, a list, an array or a slice of
/// `item`s, at `at` with `code`: `lead`, then the slice's function, written in place of `e`
/// where the items have it, else what they lack.
pub fn oneSlice(c: *Checker, e: *const ast.Expr, at: u32, code: []const u8, lead: []const u8, name: []const u8, xs: *const ast.Expr, item: Type) habits.Error!void {
    const v = stripParens(if (xs.kind == .borrow_mut) xs.kind.borrow_mut else xs);
    const plain = switch (v.kind) {
        .name, .field, .call, .method_call, .path_call, .index, .slice => true,
        else => false,
    };
    const x = if (plain) c.source(v) else try c.print("({s})", .{c.source(v)});
    const item_name = try c.tn(item);
    if (std.mem.eql(u8, name, "sum")) {
        if (!item.isNumber() and numeric.setOf(c.table.types(), item).count() == 0) {
            try c.report(at, code, try c.print("{s}: `xs.sum()` adds the numbers of a list, an array or a slice, and `{s}` holds `{s}`s", .{ lead, x, item_name }), try c.print("add what is counted in a loop: `var total: u64 = 0`, then `for x in {s} {{ total += … }}`", .{x}));
            return;
        }
        try c.reportEdit(at, code, try c.print("{s}: the sum of a list's, an array's or a slice's items is its own function, `{s}.sum()`", .{ lead, x }), .{ .start = e.start, .end = e.end, .text = try c.print("{s}.sum()", .{x}), .note = ", 0 where there are none" });
        return;
    }
    if (!c.table.list.ordered(item)) {
        const order = try @import("../interfaces.zig").stdUnmetFix(c.diags, c.table.list, item, .ord, c.src);
        try c.report(at, code, try c.print("{s}: the {s} of a list's, an array's or a slice's items is its own function, `xs.{s}()`, of items with an order, and `{s}` has none", .{ lead, most(name), name, item_name }), if (order) |o| o.fix else null);
        return;
    }
    const message = try c.print("{s}: the {s} of a list's, an array's or a slice's items is its own function, `{s}.{s}()`, null where there are none", .{ lead, most(name), x, name });
    // Where an item is wanted, the writer says what none gives.
    if (c.type_hint) |h| if (h != .err and !h.isOptional()) {
        try c.report(at, code, message, try c.print("write `{s}.{s}() ?? …`, with what it gives where there are none", .{ x, name }));
        return;
    };
    try c.reportEdit(at, code, message, .of(e, try c.print("{s}.{s}()", .{ x, name })));
}
