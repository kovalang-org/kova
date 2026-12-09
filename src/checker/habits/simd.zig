//! SIMD habits (design/expressions.md, SIMD vectors): a function lane by lane written as for
//! one number, or as another language writes it. `math::sqrt(v)` and `v.sqrt()` of a vector
//! are `simd::sqrt(v)`, Rust's `v.min(w)` is `simd::min(v, w)`, and `simd::sqrt(x)` of a
//! number is `math::sqrt(x)`. A function `std::simd` hasn't, `simd::sin(v)` or `math::sin(v)`,
//! runs per lane, a loop of `math::sin` over the lanes stored to an array. A vector the
//! function's constraint doesn't admit gets the form that works for it: `simd::abs(v)` of an
//! unsigned vector is `v`, `simd::saturating_add(a, b)` of floats `a + b`. Each fix is
//! `laneFix`'s, chosen from the vector's type, so it never names a call that fails again.

const std = @import("std");
const ast = @import("../../ast.zig");
const C = @import("../../checked.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const diag = @import("../../diag.zig");
const isOneOf = @import("../helpers.zig").isOneOf;
const needsContext = @import("../helpers.zig").needsContext;
const math = @import("math.zig");
const Lanes = @import("../vectors.zig").Lanes;

pub const call_rows = [_]habits.Row{
    // `simd::sin(v)`, `simd::sqrtf(v)`, Rust's `simd::add_sat(a, b)`: a name `std::simd`
    // hasn't.
    .{ .module = "std::simd", .handler = otherName },
};

/// The functions of `std::simd` and the constraint of each.
const functions = [_]struct { []const u8, Lanes }{
    .{ "sqrt", .float },  .{ "floor", .float },    .{ "ceil", .float },             .{ "round", .float },
    .{ "trunc", .float }, .{ "copysign", .float }, .{ "fma", .float },              .{ "abs", .signed },
    .{ "min", .vector },  .{ "max", .vector },     .{ "saturating_add", .integer }, .{ "saturating_sub", .integer },
};

/// The constraint of `std::simd`'s function `name`; null where it has none of that name.
pub fn lanesOf(name: []const u8) ?Lanes {
    for (functions) |f| if (std.mem.eql(u8, f[0], name)) return f[1];
    return null;
}

/// Another language's name for a saturating `+` or `-` lane by lane: Rust's `saturating_add`
/// and `add_sat`, Intel's `adds`; null for another.
fn saturatingName(name: []const u8) ?[]const u8 {
    if (isOneOf(name, &.{ "saturating_add", "add_sat", "adds", "add_saturate", "saturate_add", "sat_add", "add_saturating" })) return "saturating_add";
    if (isOneOf(name, &.{ "saturating_sub", "sub_sat", "subs", "sub_saturate", "saturate_sub", "sat_sub", "sub_saturating" })) return "saturating_sub";
    return null;
}

/// The function of `std::simd` or `std::math` that `name` is another spelling of, as `sqrtf`
/// or `add_sat`; null for any other name.
pub fn laneName(name: []const u8) ?[]const u8 {
    return saturatingName(name) orelse math.mathName(name);
}

/// The lanes of `args`, vectors of type `t`, worked on one by one, by `math::name`: stored to
/// arrays, `lanes` of one argument, `xs`, `ys` and `zs` of more, and loaded back, for what
/// has no function lane by lane.
fn perLane(c: *Checker, name: []const u8, t: Type, args: []const []const u8) ![]const u8 {
    const one = [_][]const u8{"lanes"};
    const more = [_][]const u8{ "xs", "ys", "zs" };
    const n = @max(@min(args.len, more.len), 1);
    const arrays: []const []const u8 = if (n == 1) &one else more[0..n];
    // An `f32` to and from the `f64` of a library function, an integer to `f64`.
    const library = math.mathName(name) != null and lanesOf(name) == null and !isOneOf(name, &.{ "clamp", "round_even", "is_nan", "is_inf", "is_finite" }) and !std.mem.startsWith(u8, name, "checked_");
    const widen = (t.lane() == .f32 and library) or (t.lane().isInt() and (library or lanesOf(name) == .float or std.mem.eql(u8, name, "round_even")));
    // An integer's lanes give `f64`s, which go to an array of their own.
    const floats = t.lane().isInt() and widen;
    var stores: std.ArrayList(u8) = .empty;
    var items: std.ArrayList(u8) = .empty;
    for (arrays, 0..) |a, k| {
        const x = if (k < args.len) args[k] else "v";
        try stores.print(c.arena, "{s}`{s}.store(mut {s})`", .{ if (k == 0) "" else if (k == n - 1) " and " else ", ", x, a });
        try items.print(c.arena, "{s}{s}{s}[i]{s}", .{ if (k > 0) ", " else "", if (widen) "f64(" else "", a, if (widen) ")" else "" });
    }
    const call = if (t.lane() == .f32 and library)
        try c.print("f32(math::{s}({s}))", .{ name, items.items })
    else
        try c.print("math::{s}({s})", .{ name, items.items });
    const lead = try c.print("store the lanes, {s} with `var {s}: [{d}]{s} = …`{s}", .{ stores.items, arrays[0], t.laneCount(), @tagName(t.lane()), if (n > 1) " and the others alike" else "" });
    if (floats) {
        const load = if (t.laneCount() == 2 or t.laneCount() == 4) try c.print(", and load them, `f64x{d}.load(out)`", .{t.laneCount()}) else "";
        return c.print("{s}, and write `out[i] = {s}` for each `i`, with `var out: [{d}]f64 = …`{s}", .{ lead, call, t.laneCount(), load });
    }
    return c.print("{s}, write `{s}[i] = {s}` for each `i`, and load them back, `{s}.load({s})`", .{ lead, arrays[0], call, @tagName(t), arrays[0] });
}

/// The arguments `args`, as written, joined by `, `.
fn joined(c: *Checker, args: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (args, 0..) |a, k| try out.print(c.arena, "{s}{s}", .{ if (k > 0) ", " else "", a });
    return out.items;
}

/// The fix of `e`, a call of `name`, a function of `std::simd` or `std::math`, on the lanes of
/// `t`, a vector, given `args`, as written, the vector first: `simd::name(args)` where
/// `std::simd` has it for `t`; else what works on `t`, or the loop over its lanes.
pub fn laneFix(c: *Checker, e: *const ast.Expr, name: []const u8, t: Type, args: []const []const u8) !math.Fixed {
    const ty = @tagName(t);
    const x = if (args.len > 0) args[0] else "v";
    const all = try joined(c, args);
    // `simd::floor(v)` of an integer vector: its lanes are whole numbers already.
    if (t.lane().isInt() and args.len == 1 and isOneOf(name, &.{ "floor", "ceil", "round", "trunc", "round_even" })) return .{ .fix = try c.fixOf(.{ .start = e.start, .end = e.end, .text = x, .lead = "write the vector itself, " }), .why = try c.print("{f}'s lanes are whole numbers already", .{diag.an(ty)}) };
    if (lanesOf(name)) |l| {
        if (l.meets(t)) return .{ .fix = try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("simd::{s}({s})", .{ name, all }), .import = "std::simd" }), .why = "a function lane by lane is `std::simd`'s" };
        if (std.mem.eql(u8, name, "abs") and args.len == 1) return .{ .fix = try c.fixOf(.{ .start = e.start, .end = e.end, .text = x, .lead = "write the vector itself, " }), .why = try c.print("{f}'s lanes are never negative", .{diag.an(ty)}) };
        if (std.mem.startsWith(u8, name, "saturating_") and args.len == 2) {
            const op = if (std.mem.eql(u8, name, "saturating_add")) "+" else "-";
            return .{ .fix = try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s} {s} {s}", .{ args[0], op, args[1] }) }), .why = try c.print("{f}'s `{s}` is IEEE's, which never wraps: past the largest number it gives an infinity", .{ diag.an(ty), op }) };
        }
        if (std.mem.eql(u8, name, "min") or std.mem.eql(u8, name, "max")) return .{ .fix = .{ .text = try c.print("pass two vectors, as `simd::{s}(a, b)`", .{name}) } };
        // A float's function of an integer vector: no conversion between lane types is built.
        return .{ .fix = .{ .text = try perLane(c, name, t, args) }, .why = "no conversion between lane types is built, so the lanes are worked on one by one" };
    }
    if (std.mem.eql(u8, name, "clamp") and args.len == 3) return .{ .fix = try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("simd::min(simd::max({s}, {s}), {s})", .{ args[0], args[1], args[2] }), .import = "std::simd" }), .why = "each lane is held between `lo`'s and `hi`'s by `simd::max` and `simd::min`" };
    if (std.mem.eql(u8, name, "is_nan") and t.lane().isFloat()) return .{ .fix = .{ .text = try c.print("write `{s} != {s}`, the mask of the lanes that are a NaN, the one value not equal to itself; `({s} != {s}).any()` where one is", .{ x, x, x, x }) }, .why = "a test lane by lane gives a mask" };
    if (std.mem.startsWith(u8, name, "checked_") and !t.lane().isFloat()) {
        const op = name["checked_".len..];
        if (std.mem.eql(u8, op, "add") or std.mem.eql(u8, op, "sub")) return .{ .fix = .{ .text = try c.print("write `{s}%`, which wraps each lane, or `simd::saturating_{s}({s})`, which holds each lane at its bounds", .{ if (op[0] == 'a') "+" else "-", op, all }) }, .why = "an integer vector's lanes have no checks" };
    }
    return .{ .fix = .{ .text = try perLane(c, name, t, args) }, .why = try c.print("`std::simd` has the exact functions only, and `math::{s}` runs on each lane", .{name}) };
}

/// `s`, a call of a function `std::simd` hasn't: another spelling of one it has, as
/// `simd::sqrtf(v)` or Rust's `simd::add_sat(a, b)`, or a function of `std::math` it hasn't,
/// as `simd::sin(v)`, which runs on each lane. False for another name.
fn otherName(c: *Checker, s: Shape) habits.Error!bool {
    const name = laneName(s.name) orelse return false;
    const a = try c.argsAlone(s.args);
    const lead = try s.missing(c);
    const t = for (a.types) |t| {
        if (t.isVector()) break t;
    } else {
        // Of numbers: `std::math`'s, as for one.
        if (lanesOf(name) == null and s.args.len > 0 and a.types[0].isNumber()) {
            const f = try math.callFix(c, s.e, name, try math.argsOf(c, s.args));
            try c.reportFix(s.missingAt(), "unknown-function", try c.print("{s}, and works on the lanes of vectors: a function of one number is `std::math`'s", .{lead}), f.fix);
            return true;
        }
        try c.report(s.missingAt(), "unknown-function", try c.print("{s}: `std::simd` has `sqrt`, `abs`, `floor`, `ceil`, `round`, `trunc`, `fma`, `copysign`, `min`, `max`, `saturating_add` and `saturating_sub`, on vectors", .{lead}), try c.print("pass a vector, as `simd::{s}(v)`", .{if (lanesOf(name) != null) name else "sqrt"}));
        return true;
    };
    const f = try laneFix(c, s.e, name, t, a.texts);
    try c.reportFix(s.missingAt(), "unknown-function", try c.print("{s}; {s}", .{ lead, f.why }), f.fix);
    return true;
}

/// Reports a call `e` of `sig`, a function of `std::simd`, given `args`, checked as `out`,
/// where its type argument of `type_args` is no vector its constraint admits: a number,
/// `simd::sqrt(x)`, whose function is `std::math`'s; a vector of other lanes, as
/// `simd::abs(v)` of an unsigned one; two masks given `simd::min`, which is `a & b`. Returns
/// whether it reported; for another type, `constraintsMet` reports.
pub fn unmet(c: *Checker, e: *const ast.Expr, sig: anytype, args: []const *ast.Expr, out: []const *C.Expr, type_args: []const Type) !bool {
    for (sig.type_params, type_args) |p, a| {
        const l = c.table.types()[p.namedIndex().?].lanes orelse continue;
        if (l.meets(a) or !(a.isNumber() or a.isLanes())) continue;
        const k = for (sig.params, args, 0..) |q, x, n| {
            if (q.type == p and !needsContext(x)) break n;
        } else 0;
        const texts = try c.arena.alloc([]const u8, args.len);
        for (args, texts) |x, *t| t.* = c.source(x);
        const name = sig.short;
        const lead = try c.print("`simd::{s}` takes {s} for `{s}`, and this is {f}", .{ name, l.admitted(), sig.params[k].name, diag.an(try c.tn(a)) });
        if (a.isNumber()) {
            if (std.mem.startsWith(u8, name, "saturating_")) {
                const op = name["saturating_".len..];
                if (a.isFloat() and texts.len == 2) {
                    try c.reportEdit(args[k].start, "unmet-constraint", try c.print("{s}: a float's `{s}` is IEEE's, which never wraps: past the largest number it gives an infinity", .{ lead, if (op[0] == 'a') "+" else "-" }), .{ .start = e.start, .end = e.end, .text = try c.print("{s} {s} {s}", .{ texts[0], if (op[0] == 'a') "+" else "-", texts[1] }) });
                    return true;
                }
                // The bound a saturated value is held at: an unsigned `-` stops at 0, a signed
                // one at the bound on `b`'s side.
                const b = if (texts.len > 1) texts[1] else "b";
                const checked = try c.print("math::checked_{s}({s})", .{ op, try joined(c, texts) });
                const bound = if (!a.isSigned())
                    try c.print("`{s} ?? {s}`", .{ checked, if (op[0] == 'a') try c.print("{s}.MAX", .{try c.tn(a)}) else "0" })
                else
                    try c.print("`{s} ?? {s}.MAX` where `{s}` is {s} 0, and `?? {s}.MIN` where it is {s}", .{ checked, try c.tn(a), b, if (op[0] == 'a') "above" else "below", try c.tn(a), if (op[0] == 'a') "below" else "above" });
                try c.report(args[k].start, "unmet-constraint", try c.print("{s}: a function lane by lane works on vectors", .{lead}), try c.print("for one number, `{s}` is null where `{s} {s} {s}` would overflow, as in {s}", .{ checked, texts[0], if (op[0] == 'a') "+" else "-", b, bound }));
                return true;
            }
            const xs = try c.arena.alloc(math.Arg, args.len);
            for (args, out, xs) |x, v, *o| o.* = .{ .e = x, .t = if (needsContext(x)) null else v.type };
            const f = try math.callFix(c, e, name, xs);
            try c.reportFix(args[k].start, "unmet-constraint", try c.print("{s}: a function of one number is `std::math`'s{s}{s}", .{ lead, if (f.why.len > 0) "; " else "", f.why }), f.fix);
            return true;
        }
        if (a.isMask()) {
            if (!(std.mem.eql(u8, name, "min") or std.mem.eql(u8, name, "max")) or texts.len != 2) {
                try c.report(args[k].start, "unmet-constraint", try c.print("{s}, one `bool` per lane", .{lead}), "a mask has `&`, `|` and `~`, and is read with `.any()`, `.all()`, `.count()` and `.first()`");
                return true;
            }
            const op = if (std.mem.eql(u8, name, "min")) "&" else "|";
            try c.reportEdit(args[k].start, "unmet-constraint", try c.print("{s}, one `bool` per lane: of two masks, `&` is true where both are, `|` where either is", .{lead}), .{ .start = e.start, .end = e.end, .text = try c.print("{s} {s} {s}", .{ texts[0], op, texts[1] }) });
            return true;
        }
        const f = try laneFix(c, e, name, a, texts);
        try c.reportFix(args[k].start, "unmet-constraint", try c.print("{s}: {s}", .{ lead, f.why }), f.fix);
        return true;
    }
    return false;
}
