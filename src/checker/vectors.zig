//! SIMD vectors and their masks (design/expressions.md, SIMD vectors): built-in types, plain
//! data, whose operators work lane by lane (`binary`, `opOk`), and whose comparisons give a
//! mask, never a `bool`: a mask is tested with `.any()` or `.all()` (`condition`,
//! `boolOperand`). The functions on the types and on values are `std`'s
//! (`std/vectors/vectors.kova`), called as any function `std` attaches to a built-in type
//! (`typeCall`, `method`); `mask.select(a, b)`, generic over the vectors of one mask, is
//! the compiler's. Vectors meet none of the numeric constraints, nor `std::Equality`,
//! `std::Order` or `std::Hash`: their `==` and `<` give masks. `std::simd`'s functions are
//! generic over constraints only `std` names and only vectors meet (`Lanes`).

const std = @import("std");
const binaryRangeBound = @import("../format.zig").binaryRangeBound;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const Method = @import("calls.zig").Method;
const isOneOf = @import("helpers.zig").isOneOf;
const lanes_habits = @import("habits/simd.zig");
const newOperator = @import("written_types.zig").newOperator;

const store_run = "{s}.store(mut ys[i..<" ++ binaryRangeBound("i + {d}") ++ "])";

/// The constraints of `std::simd`'s functions (`std/simd/simd.kova`), which only `std`'s
/// source names and only the vector types meet: overloading among built-in types, said
/// plainly. A type parameter under one is plain data, as under a numeric constraint, and its
/// body is the compiler's (`C.Function.Runtime.lanes`).
pub const Lanes = enum {
    /// Every vector: `simd::min` and `simd::max`.
    vector,
    /// The float vectors: `simd::sqrt` and the other exact functions of floats.
    float,
    /// The signed integer vectors and the float vectors: `simd::abs`.
    signed,
    /// The integer vectors: `simd::saturating_add` and `simd::saturating_sub`.
    integer,

    pub fn name(l: Lanes) []const u8 {
        return switch (l) {
            .vector => "std::Vector",
            .float => "std::FloatVector",
            .signed => "std::SignedVector",
            .integer => "std::IntegerVector",
        };
    }

    pub fn of(text: []const u8) ?Lanes {
        for (std.enums.values(Lanes)) |l| if (std.mem.eql(u8, text, l.name())) return l;
        return null;
    }

    /// Whether `t` meets it.
    pub fn meets(l: Lanes, t: Type) bool {
        if (!t.isVector()) return false;
        return switch (l) {
            .vector => true,
            .float => t.lane().isFloat(),
            .signed => t.lane().isFloat() or t.lane().isSigned(),
            .integer => t.lane().isInt(),
        };
    }

    /// Whether every vector `have` admits meets `l`: a type parameter under `have` is a type
    /// argument `l` takes, as `std::FloatVector`'s for `simd::abs`.
    pub fn implied(l: Lanes, have: Lanes) bool {
        return l == have or l == .vector or (l == .signed and have == .float);
    }

    /// What it admits, in words, as "a float vector".
    pub fn admitted(l: Lanes) []const u8 {
        return switch (l) {
            .vector => "a vector",
            .float => "a float vector",
            .signed => "a float vector or one of signed integers",
            .integer => "an integer vector",
        };
    }
};

/// The vector types `l` admits, as written in a message: `f32x4`, `f32x8`, `f64x2` or `f64x4`.
pub fn admittedList(c: *Checker, l: Lanes) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    for (Type.vectors) |t| {
        if (l.meets(t)) n += 1;
    }
    var k: usize = 0;
    for (Type.vectors) |t| if (l.meets(t)) {
        k += 1;
        try out.print(c.arena, "{s}`{s}`", .{ if (k == 1) "" else if (k == n) " or " else ", ", @tagName(t) });
    };
    return out.items;
}

/// The arguments of a call, as written, joined by `, `.
fn argsText(c: *Checker, args: []const *ast.Expr) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (args, 0..) |a, k| try out.print(c.arena, "{s}{s}", .{ if (k > 0) ", " else "", c.source(a) });
    return out.items;
}

/// Checks `T.name(…)`, `e`, on the vector or mask type `t`: a function `std` attaches to
/// it, or an error whose fix names the one for the job, as Rust's `f32x8::splat(x)`, which
/// is `f32x8.filled(x)` here.
pub fn typeCall(c: *Checker, e: *const ast.Expr, t: Type) !?Method {
    const call = e.kind.method_call;
    const name = call.name.text;
    const ty = @tagName(t);
    if (c.table.findBuiltin(t, name)) |i| {
        const sig = c.table.sigAt(i).*;
        if (!sig.on_value) return .{ .call = try c.checkArgs(i, e, call.name.start, null, null, call.args, try c.boundBy(i, t, false)) orelse return null };
        // `f32x8.sum(v)`: a function of a value, called on it.
        for (call.args) |a| try c.argAlone(a);
        const message = try c.print("`{s}.{s}` is declared on a value, `fn (v: {s}).{s}(…)`, so it is called on a value, not on the type", .{ ty, name, ty, name });
        if (call.args.len == 0) {
            try c.report(call.name.start, "call-on-value", message, try c.print("call it on {f}, as in `v.{s}()`", .{ diag.an(ty), name }));
        } else {
            try c.reportEdit(call.name.start, "call-on-value", message, .of(e, try c.print("{s}.{s}({s})", .{ try c.receiverText(call.args[0]), name, try argsText(c, call.args[1..]) })));
        }
        return null;
    }
    for (call.args) |a| try c.argAlone(a);
    const args = try argsText(c, call.args);
    const one = call.args.len == 1;
    const at = call.name.start;
    if (t.isVector()) {
        const mask = @tagName(t.maskOf());
        // The mask of the first `n` lanes is made on the mask type, as a comparison makes one.
        if (isOneOf(name, &.{ "first", "lanes_below", "first_n", "prefix" })) {
            try c.reportFix(at, "unknown-function", try c.print("`{s}` has no `{s}`: the mask of the first `n` lanes is made on the mask type, `{s}.lanes_below(n)`, as a comparison of `{s}`s gives a `{s}`", .{ ty, name, mask, ty, mask }), try c.fixIf(one, .of(e, try c.print("{s}.lanes_below({s})", .{ mask, if (one) args else "n" }))));
            return null;
        }
        // Rust's `f32x8::splat(x)`, Zig's `@splat(x)`, Go's `BroadcastFloat32x8(x)`.
        if (isOneOf(name, &.{ "splat", "broadcast", "fill", "full", "repeat", "set1" })) {
            try c.reportFix(at, "unknown-function", try c.print("`{s}` has no `{s}`: a vector with every lane `x` is `{s}.filled(x)`", .{ ty, name, ty }), try c.fixIf(one, .of(e, try c.print("{s}.filled({s})", .{ ty, if (one) args else "x" }))));
            return null;
        }
        // Rust's `f32x8::from_slice(xs)` and `load_or(xs, fill)`, Go's `LoadFloat32x8Slice(xs)`.
        if (isOneOf(name, &.{ "from_slice", "from_array", "load_slice", "loadu", "load_unaligned", "from" })) {
            try c.reportFix(at, "unknown-function", try c.print("`{s}` has no `{s}`: a vector is read from a slice of exactly {d} items with `{s}.load(xs)`, and from a shorter one with `{s}.load_padded(xs, fill)`", .{ ty, name, t.laneCount(), ty, ty }), try c.fixIf(one, .of(e, try c.print("{s}.load({s})", .{ ty, if (one) args else "xs" }))));
            return null;
        }
        if (isOneOf(name, &.{ "load_or", "load_partial", "load_or_default", "load_tail", "from_slice_or" })) {
            const two = call.args.len == 2;
            try c.reportFix(at, "unknown-function", try c.print("`{s}` has no `{s}`: the last items, fewer than {d}, are read with `{s}.load_padded(xs, fill)`, `fill` in each lane past their end", .{ ty, name, t.laneCount(), ty }), try c.fixIf(two, .of(e, try c.print("{s}.load_padded({s})", .{ ty, if (two) args else "xs, fill" }))));
            return null;
        }
        try c.report(at, "unknown-function", try c.print("`{s}` has no function `{s}`: a vector type has `{s}.filled(x)`, every lane `x`, `{s}.load(xs)`, of exactly {d} items, and `{s}.load_padded(xs, fill)`, of fewer", .{ ty, name, ty, ty, t.laneCount(), ty }), try c.print("declare it in the module, as in `fn {s}(…) {s}`, and call it `{s}({s})`", .{ name, ty, name, args }));
        return null;
    }
    if (isOneOf(name, &.{ "first", "first_n", "prefix", "first_lanes" })) {
        try c.reportFix(at, "unknown-function", try c.print("`{s}` has no `{s}`: the mask of the first `n` lanes is `{s}.lanes_below(n)`, and `m.first()` of a mask the index of its first true lane", .{ ty, name, ty }), try c.fixIf(one, .of(e, try c.print("{s}.lanes_below({s})", .{ ty, if (one) args else "n" }))));
        return null;
    }
    try c.report(at, "unknown-function", try c.print("`{s}` has no function `{s}`: a mask is what a comparison of two vectors gives, as `a < b`, and its type has `{s}.lanes_below(n)`, the first `n` lanes true", .{ ty, name, ty }), try c.print("compare two vectors, as in `a == b`, or write `{s}.lanes_below({d})` for every lane true", .{ ty, t.laneCount() }));
    return null;
}

/// Checks `x.name(…)`, `e`, on `receiver`, a vector or a mask, with no function `std`
/// attaches of that name: `mask.select(a, b)`, or an error whose fix names the one for
/// the job, as Rust's `v.reduce_sum()`, which is `v.sum()` here.
pub fn method(c: *Checker, e: *const ast.Expr, receiver: *C.Expr) !?Method {
    const call = e.kind.method_call;
    const name = call.name.text;
    const t = receiver.type;
    const ty = try c.tn(t);
    if (t.isMask() and std.mem.eql(u8, name, "select")) return select(c, e, receiver);
    for (call.args) |a| try c.argAlone(a);
    const x = try c.receiverText(call.object);
    const at = call.name.start;
    const none = call.args.len == 0;
    if (t.isVector()) {
        const instead: ?[]const u8 = if (isOneOf(name, &.{ "reduce_sum", "reduce_add", "horizontal_sum", "hsum", "sum_lanes", "add_lanes" }))
            "sum"
        else if (isOneOf(name, &.{ "reduce_max", "horizontal_max", "hmax", "max_lane", "max_element" }))
            "max"
        else if (isOneOf(name, &.{ "reduce_min", "horizontal_min", "hmin", "min_lane", "min_element" }))
            "min"
        else
            null;
        if (instead) |f| {
            try c.reportFix(at, "unknown-function", try c.print("{f} has no `{s}`: its lanes' {s} is `{s}.{s}()`", .{ diag.an(ty), name, if (f[1] == 'u') "sum" else if (f[1] == 'a') "largest" else "smallest", x, f }), try c.fixIf(none, .of(e, try c.print("{s}.{s}()", .{ x, f }))));
            return null;
        }
        // Rust's `v.copy_to_slice(ys)`, `v.to_array()`.
        if (isOneOf(name, &.{ "copy_to_slice", "write_to_slice", "store_slice", "to_array", "as_array", "to_slice", "storeu" })) {
            try c.report(at, "unknown-function", try c.print("{f} has no `{s}`: its lanes are written to a slice of exactly {d} items with `{s}.store(mut ys)`, and to a shorter one with `{s}.store_partial(mut ys)`", .{ diag.an(ty), name, t.laneCount(), x, x }), try c.print("write `" ++ store_run ++ "`, with `ys` a `var` array or list of `{s}`s", .{ x, t.laneCount(), @tagName(t.lane()) }));
            return null;
        }
        // A function lane by lane is `simd::`'s, `simd::sqrt(v)`; Rust's `v.min(w)` is
        // `simd::min(v, w)`; one `std::simd` hasn't, as `v.sin()`, runs on each lane.
        if (lanes_habits.laneName(name)) |f| if (!((std.mem.eql(u8, f, "min") or std.mem.eql(u8, f, "max")) and none)) {
            const texts = try c.arena.alloc([]const u8, call.args.len + 1);
            texts[0] = try c.text(call.object);
            for (call.args, texts[1..]) |a, *s| s.* = c.source(a);
            const fixed = try lanes_habits.laneFix(c, e, f, t, texts);
            try c.reportFix(at, "unknown-function", try c.print("{f} has no `{s}`; {s}", .{ diag.an(ty), name, fixed.why }), fixed.fix);
            return null;
        };
        if (isOneOf(name, &.{ "len", "lanes", "count", "size", "lane_count" })) {
            try c.report(at, "unknown-function", try c.print("{f} has no `{s}`: it has {d} lanes, the number its type's name ends in", .{ diag.an(ty), name, t.laneCount() }), try c.print("write `{d}`", .{t.laneCount()}));
            return null;
        }
        if (isOneOf(name, &.{ "any", "all", "select" })) {
            try c.report(at, "unknown-function", try c.print("{f} has no `{s}`: it is a mask's, which a comparison of two vectors gives", .{ diag.an(ty), name }), if (std.mem.eql(u8, name, "select"))
                try c.print("compare first, as in `({s} < b).select({s}, b)`", .{ x, x })
            else
                try c.print("compare first, as in `({s} != {s}.filled(0)).{s}()`", .{ x, ty, name }));
            return null;
        }
        try c.report(at, "unknown-function", try c.print("{f} has no function `{s}`: a vector has `v.store(mut ys)`, `v.store_partial(mut ys)`, `v.sum()`, `v.min()` and `v.max()`, and operators that work lane by lane", .{ diag.an(ty), name }), try c.print("declare a function that takes it, as in `fn {s}(v: {s}) …`, and call it `{s}({s})`", .{ name, ty, name, try c.text(call.object) }));
        return null;
    }
    const instead: ?[]const u8 = if (isOneOf(name, &.{ "count_ones", "popcount", "count_true", "count_set", "trues" }))
        "count"
    else if (isOneOf(name, &.{ "first_set", "first_true", "find_first", "first_index", "index", "position" }))
        "first"
    else if (isOneOf(name, &.{ "any_true", "is_any", "some" }))
        "any"
    else if (isOneOf(name, &.{ "all_true", "is_all", "every" }))
        "all"
    else
        null;
    if (instead) |f| {
        try c.reportFix(at, "unknown-function", try c.print("{f} has no `{s}`: it is `{s}.{s}()`", .{ diag.an(ty), name, x, f }), try c.fixIf(none, .of(e, try c.print("{s}.{s}()", .{ x, f }))));
        return null;
    }
    if (isOneOf(name, &.{ "none", "is_empty", "not_any" })) {
        try c.reportFix(at, "unknown-function", try c.print("{f} has no `{s}`: no lane is true where `{s}.any()` is false", .{ diag.an(ty), name, x }), try c.fixIf(none, .of(e, try c.print("!{s}.any()", .{x}))));
        return null;
    }
    try c.report(at, "unknown-function", try c.print("{f} has no function `{s}`: a mask has `m.any()`, `m.all()`, `m.count()`, `m.first()` and `m.select(a, b)`, and the operators `&`, `|` and `~`", .{ diag.an(ty), name }), try c.print("declare a function that takes it, as in `fn {s}(m: {s}) …`, and call it `{s}({s})`", .{ name, ty, name, try c.text(call.object) }));
    return null;
}

/// Checks `mask.select(a, b)`, `e`: the lanes of `a` where `mask`'s are true, else `b`'s,
/// two vectors of one type whose comparison gives `mask`'s type.
fn select(c: *Checker, e: *const ast.Expr, mask: *C.Expr) !?Method {
    const call = e.kind.method_call;
    const m = @tagName(mask.type);
    const x = try c.receiverText(call.object);
    if (call.arrow) {
        for (call.args) |a| try c.argAlone(a);
        try c.reportEdit(call.name.start, "extra-arrow", "`select` only reads the mask it is called on, so it is called with `.`: `->` marks a call that may change the value it is called on", .of(e, try c.print("{s}.select({s})", .{ x, try argsText(c, call.args) })));
        return null;
    }
    if (call.args.len != 2) {
        for (call.args) |a| try c.argAlone(a);
        try c.report(e.start, "argument-count", try c.print("`select` takes two vectors, the lanes where `{s}` is true and those where it is false, but is given {d}", .{ x, call.args.len }), try c.print("write `{s}.select(a, b)`", .{x}));
        return null;
    }
    const a = try c.expr(call.args[0], null);
    const b = try c.expr(call.args[1], if (a.type.isVector()) a.type else null);
    if (a.type == .err or b.type == .err) return null;
    const lanes = try c.print("{d} lanes of {d} bits", .{ mask.type.laneCount(), mask.type.lane().bits() });
    for ([_]*C.Expr{ a, b }, call.args) |v, arg| {
        if (v.type.isVector()) continue;
        const message = try c.print("`select` picks the lanes of two vectors, and `{s}` is {f}", .{ c.source(arg), diag.an(try c.tn(v.type)) });
        const other = if (v == a) b else a;
        if (other.type.isVector() and v.type == other.type.lane()) {
            try c.reportEdit(arg.start, "type-mismatch", message, .{ .start = arg.start, .end = arg.end, .text = try c.print("{s}.filled({s})", .{ @tagName(other.type), c.source(arg) }), .lead = "a number in every lane is a vector: write " });
        } else {
            try c.report(arg.start, "type-mismatch", message, try c.print("pass two vectors whose comparison gives {f}, {s}", .{ diag.an(m), lanes }));
        }
        return null;
    }
    if (a.type != b.type) {
        try c.report(call.args[1].start, "type-mismatch", try c.print("`select` takes two vectors of one type, and they are `{s}` and `{s}`", .{ @tagName(a.type), @tagName(b.type) }), "give both one type; there is no conversion between vector types");
        return null;
    }
    if (a.type.maskOf() != mask.type) {
        try c.report(call.args[0].start, "type-mismatch", try c.print("`{s}` is {f}, {s}, and `select` is given `{s}`s, whose comparison gives {f}", .{ x, diag.an(m), lanes, @tagName(a.type), diag.an(@tagName(a.type.maskOf())) }), try c.print("select with a mask of `{s}`s, as `(a < b).select(a, b)` with `a` and `b` `{s}`s", .{ @tagName(a.type), @tagName(a.type) }));
        return null;
    }
    return .{ .value = try c.new(a.type, .{ .select = .{ .mask = mask, .a = a, .b = b } }) };
}

/// Checks `l op r`, `e`, where a side is a vector or a mask, `lhs` and `rhs` as checked,
/// null for a literal no type was given: both sides of one type, and an operator the type
/// has (`opOk`). A comparison gives the vector's mask.
pub fn binary(c: *Checker, e: *const ast.Expr, op: ast.BinOp, op_start: u32, l: *const ast.Expr, r: *const ast.Expr, lhs: ?*C.Expr, rhs: ?*C.Expr) !*C.Expr {
    const lt: Type = if (lhs) |v| v.type else .err;
    const rt: Type = if (rhs) |v| v.type else .err;
    if ((lhs != null and lt == .err) or (rhs != null and rt == .err)) return c.err_expr;
    const t = if (lt.isLanes()) lt else rt;
    const symbol = op.symbol();
    if (lt != rt) {
        // A number beside a vector: in every lane, through `T.filled(x)`.
        const side, const side_t = if (lt == t) .{ r, rt } else .{ l, lt };
        // An optional of the vector: tested for null first.
        if (side_t.isOptional() and side_t.base() == t) {
            const other = c.source(if (side == l) r else l);
            try c.optionalUse(side, side_t, "its lanes can't be worked on", if (side == l) .{ "write `", try c.print(" {s} {s}`", .{ symbol, other }) } else .{ try c.print("write `{s} {s} ", .{ other, symbol }), "`" }, false);
            return c.err_expr;
        }
        const number = side_t == .err or side_t.isNumber();
        const message = try c.print("`{s}` works lane by lane on two {s}, and `{s}` is {s}", .{ symbol, try plural(c, t), c.source(side), if (side_t == .err) "a number" else try c.print("{f}", .{diag.an(try c.tn(side_t))}) });
        if (t.isVector() and number and (side_t == .err or side_t == t.lane())) {
            try c.reportEdit(side.start, "operand-type", message, .{ .start = side.start, .end = side.end, .text = try c.print("{s}.filled({s})", .{ @tagName(t), c.source(side) }), .lead = "a number in every lane is a vector: write " });
        } else if (t.isVector() and number) {
            try c.report(side.start, "operand-type", message, try c.print("a number in every lane is a vector, `{s}.filled(x)`, with `x` {f}, the type of a lane", .{ @tagName(t), diag.an(@tagName(t.lane())) }));
        } else if (t.isMask() and side_t == .bool) {
            try c.report(side.start, "operand-type", message, try c.print("a mask holds one `bool` per lane; for one `bool` of it, test `{s}.any()` or `{s}.all()`", .{ try c.receiverText(if (side == l) r else l), try c.receiverText(if (side == l) r else l) }));
        } else if (side_t.isLanes()) {
            try c.report(op_start, "type-mismatch", try c.print("`{s}` needs both sides to have the same type, but they are `{s}` and `{s}`", .{ symbol, try c.tn(lt), try c.tn(rt) }), try c.print("give both sides one type; there is no conversion between `{s}` and `{s}`", .{ try c.tn(lt), try c.tn(rt) }));
        } else {
            try c.report(side.start, "operand-type", message, try c.print("give both sides the type `{s}`", .{@tagName(t)}));
        }
        return c.err_expr;
    }
    if (!try opOk(c, op, op_start, t, e.start, e.end, c.source(l), c.source(r), false)) return c.err_expr;
    const result: Type = if (op.isComparison()) t.maskOf() else t;
    return newOperator(c, result, .{ .binary = .{ .op = op, .lhs = lhs.?, .rhs = rhs.?, .loc = c.loc(op_start) } });
}

/// `f32x8`s, as a message names two of `t`.
fn plural(c: *Checker, t: Type) ![]const u8 {
    return c.print("`{s}`s", .{@tagName(t)});
}

/// Whether `t`, a vector or a mask, has operator `op`, reporting it where it hasn't, with
/// the fix that rewrites `a op b`, the span `start`..`end`, or with `compound`, `a op= b`.
/// A float vector has IEEE's `+ - * /`; an integer vector the wrapping `+% -% *%`, the
/// bitwise operators and shifts, its amount a vector too, as an integer's is of the type
/// it shifts; a mask `&` and `|`. Each compares but a mask.
pub fn opOk(c: *Checker, op: ast.BinOp, op_start: u32, t: Type, start: u32, end: u32, a: []const u8, b: []const u8, compound: bool) !bool {
    const symbol = if (compound) try c.print("{s}=", .{op.symbol()}) else op.symbol();
    const ty = @tagName(t);
    const eq = if (compound) "=" else "";
    const rewrite = struct {
        fn of(cc: *Checker, s: u32, e: u32, x: []const u8, y: []const u8, sym: []const u8, as: []const u8, lead: []const u8) !Checker.Edit {
            return .{ .start = s, .end = e, .text = try cc.print("{s} {s}{s} {s}", .{ x, sym, as, y }), .lead = lead };
        }
    };
    if (t.isMask()) {
        if (op == .bit_and or op == .bit_or) return true;
        if (op == .bit_xor) {
            try c.report(op_start, "operand-type", try c.print("`^` doesn't join masks: a mask has `&`, `|` and `~`", .{}), try c.print("for the lanes where exactly one is true, write `({s} | {s}) & ~({s} & {s})`", .{ a, b, a, b }));
        } else if (op.isComparison()) {
            try c.report(op_start, "operand-type", try c.print("`{s}` doesn't compare masks: a mask has `&`, `|` and `~`, and is read with `.any()`, `.all()`, `.count()` and `.first()`", .{symbol}), try c.print("compare what you mean to know, as `{s}.count() {s} {s}.count()`", .{ a, symbol, b }));
        } else {
            try c.report(op_start, "operand-type", try c.print("`{s}` doesn't work on masks: a mask holds one `bool` per lane, and has `&`, `|` and `~`", .{symbol}), try c.print("for a number, count the true lanes, as `{s}.count()`", .{a}));
        }
        return false;
    }
    if (op.isComparison()) return true;
    const float = t.lane().isFloat();
    switch (op) {
        .add, .sub, .mul, .div => if (float) return true,
        .add_wrap, .sub_wrap, .mul_wrap, .bit_and, .bit_or, .bit_xor, .shl, .shr => if (!float) return true,
        else => {},
    }
    if (float) {
        switch (op) {
            .add_wrap, .sub_wrap, .mul_wrap => {
                const plain = op.symbol()[0..1];
                try c.reportEdit(op_start, "operand-type", try c.print("`{s}` wraps an integer vector, and `{s}` is {f}, whose `{s}` is IEEE's and never overflows", .{ symbol, a, diag.an(ty), plain }), try rewrite.of(c, start, end, a, b, plain, eq, "write "));
            },
            .rem => try c.report(op_start, "operand-type", try c.print("`%` is not built on a vector: a float's `%` is C's `fmod`, a loop", .{}), try c.print("store the lanes, `" ++ store_run ++ "`, and take `%` of each item", .{ a, t.laneCount() })),
            .bit_and, .bit_or => try c.report(op_start, "operand-type", try c.print("`{s}` works on integer vectors and masks, and `{s}` is {f}", .{ symbol, a, diag.an(ty) }), "to pick lanes, use a mask: `(a < b).select(a, b)` gives `a`'s lanes where `a < b`, else `b`'s"),
            // A float's shift is a scaling by a power of two.
            .shl, .shr => try c.report(op_start, "operand-type", try c.print("`{s}` works on integer vectors, and `{s}` is {f}", .{ symbol, a, diag.an(ty) }), try c.print("to scale each lane by a power of two, {s}: `{s} {s} {s}.filled(2.0)`", .{ if (op == .shl) "multiply" else "divide", a, if (op == .shl) "*" else "/", ty })),
            .bit_xor => try c.report(op_start, "operand-type", try c.print("`^` works on integer vectors, and `{s}` is {f}", .{ a, diag.an(ty) }), "a float vector has `+`, `-`, `*`, `/` and `-x`; to flip each lane's sign, write `-` before it"),
            else => try c.report(op_start, "operand-type", try c.print("`{s}` doesn't work on vectors", .{symbol}), null),
        }
        return false;
    }
    switch (op) {
        .add, .sub, .mul => {
            const wrap = try c.print("{s}%", .{op.symbol()});
            // `x += b` saturating is `x = simd::saturating_add(x, b)`.
            const assign = if (compound) try c.print("{s} = ", .{a}) else "";
            const saturating = switch (op) {
                .add => try c.print("; or `{s}simd::saturating_add({s}, {s})`, which holds each lane at its bounds", .{ assign, a, b }),
                .sub => try c.print("; or `{s}simd::saturating_sub({s}, {s})`, which holds each lane at its bounds", .{ assign, a, b }),
                else => "",
            };
            var edit = try rewrite.of(c, start, end, a, b, wrap, eq, "write ");
            edit.note = try c.print(", which wraps each lane{s}", .{saturating});
            try c.reportEdit(op_start, "vector-overflow", try c.print("`{s}` doesn't work on integer vectors: a check for overflow on every lane would cost what SIMD is for", .{symbol}), edit);
        },
        .div, .rem => try c.report(op_start, "operand-type", try c.print("`{s}` doesn't work on integer vectors: no instruction divides their lanes", .{symbol}), if (t.lane().isSigned())
            try c.print("store the lanes, `" ++ store_run ++ "`, and {s} each item", .{ a, t.laneCount(), if (op == .div) "divide" else "take `%` of" })
        else
            try c.print("{s} by a power of two, `2^k`, {s}; else store the lanes, `" ++ store_run ++ "`, and work on each item", .{ if (op == .div) "divide" else "take the remainder", if (op == .div) try c.print("shift right: `{s} >> {s}.filled(k)`", .{ a, ty }) else try c.print("keep the low bits: `{s} & {s}.filled(2^k - 1)`", .{ a, ty }), a, t.laneCount() })),
        else => try c.report(op_start, "operand-type", try c.print("`{s}` doesn't work on vectors", .{symbol}), null),
    }
    return false;
}

/// Reports `x`, `e`, a mask of type `t`, where one `bool` is needed: `so` says where, as
/// "an `if` condition is a `bool`", and the fix tests its lanes, `in` around the test, as
/// `if `…` {`.
pub fn notBool(c: *Checker, e: *const ast.Expr, t: Type, so: []const u8, in: [2][]const u8) !void {
    const x = try c.receiverText(e);
    try c.report(e.start, "mask-condition", try c.print("{s}, and `{s}` is {f}, one `bool` for each of its {d} lanes", .{ so, try c.text(e), diag.an(@tagName(t)), t.laneCount() }), try c.print("test its lanes: `{s}{s}.any(){s}` where any lane is true, `{s}{s}.all(){s}` where every one is", .{ in[0], x, in[1], in[0], x, in[1] }));
}

/// Checks `-x` or `~x`, `e`, of `operand`, a vector or a mask: `-` on a float vector,
/// `~` on an integer vector or a mask.
pub fn unary(c: *Checker, e: *const ast.Expr, op: enum { neg, bit_not }, op_start: u32, operand: *C.Expr, operand_e: *const ast.Expr) !*C.Expr {
    const t = operand.type;
    const ty = @tagName(t);
    const x = try c.text(operand_e);
    switch (op) {
        .neg => {
            if (t.isVector() and t.lane().isFloat()) return newOperator(c, t, .{ .neg = .{ .operand = operand, .loc = c.loc(op_start) } });
            if (t.isVector()) {
                try c.reportEdit(op_start, "vector-overflow", "`-` doesn't negate an integer vector: a check for overflow on every lane would cost what SIMD is for", .{ .start = e.start, .end = e.end, .text = try c.print("{s}.filled(0) -% {s}", .{ ty, try c.receiverText(operand_e) }), .note = ", which wraps each lane" });
            } else {
                try c.report(op_start, "operand-type", try c.print("`-` doesn't negate a mask, `{s}`, one `bool` per lane", .{x}), try c.print("flip its lanes with `~{s}`", .{x}));
            }
        },
        .bit_not => {
            if (t.isMask() or !t.lane().isFloat()) return newOperator(c, t, .{ .bit_not = operand });
            try c.report(op_start, "operand-type", try c.print("`~` flips the bits of an integer vector or a mask, and `{s}` is {f}", .{ x, diag.an(ty) }), "to negate each lane, write `-` before it");
        },
    }
    return c.err_expr;
}
