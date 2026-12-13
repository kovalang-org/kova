//! Math habits: `x ** y`, a power operator other languages have and this one doesn't
//! (design/expressions.md, `std::math`); the parser reports it, and the fix, which
//! needs the types, is written here. And a float's bits as other languages read them:
//! Rust's `x.to_bits()` and `f64::from_bits(n)`, Go's `math.Float64bits(x)`, which are
//! `f64.to_bits(x)` and `f64.from_bits(n)` here. And two of other languages' names for what is
//! written another way here: a float's remainder, C's `fmod(x, y)`, Go's `math.Mod(x, y)`
//! and Python's `math.fmod(x, y)`, which is `x % y`; and rounding a half to even, C's
//! `roundeven(x)`, Go's `math.RoundToEven(x)` and Rust's `x.round_ties_even()`, which is
//! `math::round_even(x)`.
//!
//! And every other spelling of a call of `std::math` (design/expressions.md, `std::math`):
//! `x.sqrt()`, `f64.sqrt(x)`, `f64::sqrt(x)`, C's `fabs(x)` and `isnan(x)`, Go's
//! `math.Sqrt(x)`, JavaScript's `Math.sqrt(x)`, `a.checked_add(b)`, a rotation as Rust's
//! `x.rotate_left(n)`, C++'s `std::rotl(x, s)` or Go's `bits.RotateLeft64(x, k)`, its amount
//! converted to `x`'s type so that it rotates as there (`rotation`), and a real `math::` call
//! given what the function doesn't take, as `math::abs(n)` of an unsigned integer,
//! `math::sqrt(n)` of an integer, `math::sin(x)` of an `f32` or `math::ceil(a / b)`: each fix
//! is `callFix`'s, chosen from the arguments' types, so it never names a call that fails again.
//! A square, `math::pow(x, 2.0)` in any spelling, is `x * x`, a value with a call bound on
//! the line before where that keeps when it runs (`Twice`). Other languages' constants of
//! numbers (`M_PI`, `Math.PI`, `HUGE_VAL`, `f64.parse("inf")`) get `math::PI` and `f64.INF`.

const infoAt = @import("../tables.zig").infoAt;
const std = @import("std");
const ast = @import("../../ast.zig");
const C = @import("../../checked.zig");
const Type = C.Type;
const TypeInfo = @import("../types.zig").TypeInfo;
const Checker = @import("../../checker.zig").Checker;
const needsContext = @import("../helpers.zig").needsContext;
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const diag = @import("../../diag.zig");
const isOneOf = @import("../helpers.zig").isOneOf;
const stripParens = @import("../helpers.zig").stripParens;
const stmtStart = @import("../match.zig").stmtStart;
const literalValue = @import("../loops.zig").literalValue;
const reductions = @import("reductions.zig");
const numeric = @import("../numeric.zig");
const ImportRow = @import("types.zig").ImportRow;
const typed_locals = @import("../typed_locals.zig");

pub const import_rows = [_]ImportRow{
    .{ .names = &.{"std::cmp"}, .fix = .{ .advice = "import `std::math`, which holds `math::min`, `math::max` and `math::clamp`" } },
    .{ .names = &.{"std::f64"}, .fix = .{ .advice = "import `std::math` for `math::PI`; a float's other constants are on its type, as `f64.INF`, which needs no import" } },
    .{ .names = &.{"std::float"}, .fix = .{ .advice = "remove this line: text becomes an `f64` through `f64.parse(text)`, a function on the number type, which needs no import" } },
};

pub const CheckerState = struct {
    /// The number conversion whose argument is being checked, as `u64(…)` of
    /// `u64(math::ceil(a / b))`: a fix of the argument may compile only there, or replace
    /// the conversion too (see `converted`).
    conversion: ?struct { call: *const ast.Expr, arg: *const ast.Expr, target: Type } = null,

    /// Whether a walk of a loop changes each field (see `Checker.walk_state`).
    pub const walk_state = .{
        .conversion = .unchanged, // `operators.conversion` restores it
    };
};

/// The target of the number conversion `e` is the argument of, as `u64` for
/// `u64(math::ceil(a / b))`, and the conversion; null where `e` is no conversion's argument.
fn converted(c: *Checker, e: *const ast.Expr) ?struct { call: *const ast.Expr, target: Type } {
    const k = c.math.conversion orelse return null;
    if (stripParens(k.arg) != e) return null;
    return .{ .call = k.call, .target = k.target };
}

pub const call_rows = [_]habits.Row{
    // Rust's `f64::from_bits(n)` and `f64::to_bits(x)`; with `.`, they are the calls here.
    .{ .qualifiers = &.{ "f64", "f32" }, .names = &.{ "from_bits", "to_bits" }, .on_types = true, .handler = rustBits },
    // Rust's `mem::transmute(x)` of a float or to one: its bits.
    .{ .qualifiers = &.{ "", "mem" }, .names = &.{"transmute"}, .handler = transmuteBits },
    // Go's `math.Float64bits(x)` and `math.Float64frombits(n)`, and `f32`'s.
    .{ .module = "std::math", .names = &.{ "float64bits", "float64frombits", "float32bits", "float32frombits" }, .loose = true, .handler = goBits },
    // C's `fmod(x, y)` and `fmodf`; Go's `math.Mod(x, y)`, Python's `math.fmod(x, y)`.
    .{ .qualifiers = &.{""}, .names = &.{ "fmod", "fmodf" }, .handler = floatRemainder },
    .{ .module = "std::math", .names = &.{ "fmod", "mod" }, .loose = true, .handler = floatRemainder },
    // C's `roundeven(x)`; Go's `math.RoundToEven(x)`.
    .{ .qualifiers = &.{""}, .names = &.{"roundeven"}, .handler = roundEven },
    .{ .module = "std::math", .names = &.{ "roundeven", "roundtoeven" }, .loose = true, .handler = roundEven },
    // Go's `max(a, b)`, C++'s `std::max`, Rust's `cmp::max`, Go's `math.Max`, JavaScript's
    // `Math.max`.
    .{ .qualifiers = &.{ "", "std", "cmp", "math", "Math" }, .names = &.{ "max", "min", "fmax", "fmin" }, .loose = true, .handler = minMax },
    .{ .module = "std::math", .names = &.{"dot"}, .handler = geometryDot },
    // A bit rotation: C++'s `std::rotl(x, s)`, Go's `bits.RotateLeft64(x, k)`, Java's
    // `Long.rotateLeft(x, n)`, C#'s `BitOperations.RotateLeft(x, n)`.
    .{ .qualifiers = &.{ "std", "bits", "Long", "Integer", "BitOperations" }, .names = &.{ "rotl", "rotr", "rotateleft", "rotateright", "rotateleft8", "rotateleft16", "rotateleft32", "rotateleft64" }, .loose = true, .handler = otherName },
    // Another name or form of a function of `std::math`: C's `fabs(x)`, `isnan(x)` and
    // `sqrtf(x)`, Python's `round(x, 2)` and `float("inf")`, Go's `math.Sqrt(x)`,
    // `math.IsInf(x, 1)` and `math.Inf(1)`, JavaScript's `Math.sqrt(x)` and `Number.isNaN(x)`.
    .{ .qualifiers = &.{ "", "Math", "Number" }, .handler = otherName },
    .{ .module = "std::math", .handler = otherName },
    // Rust's `f64::sqrt(x)` and `i64::abs(n)`.
    .{ .qualifiers = &.{ "f64", "f32", "u8", "u16", "u32", "u64", "usize", "i8", "i16", "i32", "i64", "isize" }, .on_types = true, .handler = typePath },
};

pub const method_rows = [_]habits.MethodRow{.{ .handler = geometryMethod }};

/// A geometry vector's own type, not a SIMD vector or a program's namesake.
fn geometry(c: *Checker, i: u32) ?struct { fields: []const TypeInfo.Field, float: bool } {
    const types = c.table.types();
    const info = infoAt(types, i).*;
    const decl = infoAt(types, info.generic orelse return null).*;
    if (!decl.src.in_std or !std.mem.eql(u8, decl.src.module, "std::math") or
        !isOneOf(decl.declared_name orelse return null, &.{ "Vector2", "Vector3", "Vector4" })) return null;
    const t = info.args[0];
    return .{ .fields = decl.fields, .float = t.isFloat() or numeric.setOf(types, t).contains(.float) };
}

fn geometryDot(c: *Checker, s: Shape) habits.Error!bool {
    if (s.args.len != 2) return false;
    const a, const b = .{ s.args[0], s.args[1] };
    const t = try c.argAloneType(a);
    const other = try c.argAloneType(b);
    const why = "a geometry vector's dot product is a method on the first vector";
    const same_vectors = if (t.namedIndex()) |i| t == other and geometry(c, i) != null else false;
    // Finish the diagnostic here even on a mismatch: falling through would check
    // the arguments again, replaying any moves they made.
    if (!same_vectors or a.kind == .borrow_mut or a.kind == .give or b.kind == .borrow_mut or b.kind == .give) {
        try c.report(s.name_at, "unknown-function", why, "write `a.dot(b)` with two geometry vectors of the same type");
        return true;
    }
    const receiver = switch (a.kind) {
        .@"if", .match => try c.print("({s})", .{c.source(a)}),
        else => try c.receiverText(a),
    };
    try c.reportEdit(s.name_at, "unknown-function", why, s.edit(try c.print("{s}.dot({s})", .{ receiver, c.source(b) })));
    return true;
}

fn geometryMethod(c: *Checker, m: habits.Method) habits.Error!bool {
    const name = m.name.text;
    const new = std.mem.eql(u8, name, "new");
    const zero = std.mem.eql(u8, name, "zero");
    const length = isOneOf(name, &.{ "len", "magnitude" });
    const normalized = isOneOf(name, &.{ "normalize", "unit" });
    if (if (m.on_type) !new and !zero else !length and !normalized) return false;
    const v = geometry(c, m.s) orelse return false;
    const object = c.source(m.object);
    if (m.on_type and new and m.args.len == v.fields.len) {
        var out: std.ArrayList(u8) = .empty;
        try out.print(c.arena, "{s}{{ ", .{object});
        for (v.fields, m.args, 0..) |f, a, i| {
            try out.print(c.arena, "{s}{s}: {s}", .{ if (i == 0) "" else ", ", f.name, c.source(a) });
        }
        try out.appendSlice(c.arena, " }");
        try c.reportEdit(m.name.start, "unknown-function", "a geometry vector literal names its components", m.edit(out.items));
    } else if (m.on_type and zero and m.args.len == 0) {
        try vectorZero(c, m.name.start, object, v.float, m.e);
    } else if (!m.on_type and m.args.len == 0) {
        return vectorMagnitude(c, m.name.start, m.object, m.e, length, v.float, "unknown-function");
    } else return false;
    return true;
}

pub fn geometryField(c: *Checker, s: u32, e: *const ast.Expr, on_type: bool) habits.Error!bool {
    const f = e.kind.field;
    if (on_type) {
        if (!std.mem.eql(u8, f.name.text, "ZERO")) return false;
        const v = geometry(c, s) orelse return false;
        try vectorZero(c, f.name.start, c.source(f.object), v.float, e);
        return true;
    }
    if (!isOneOf(f.name.text, &.{ "len", "magnitude" })) return false;
    const v = geometry(c, s) orelse return false;
    return vectorMagnitude(c, f.name.start, f.object, e, true, v.float, "unknown-field");
}

fn vectorZero(c: *Checker, at: u32, name: []const u8, float: bool, e: *const ast.Expr) !void {
    try c.reportEdit(at, "vector-zero", "a zero vector is a vector with every component filled with zero", .of(e, try c.print("{s}.filled({s})", .{ name, if (float) "0.0" else "0" })));
}

fn vectorMagnitude(c: *Checker, at: u32, object: *const ast.Expr, e: *const ast.Expr, length: bool, float: bool, code: []const u8) !bool {
    const why = if (length) "a geometry vector's magnitude is its `length()`; `len()` counts items" else "`normalized()` returns a unit vector without changing the original";
    if (float and !length and e.kind == .method_call and e.kind.method_call.arrow) {
        try c.report(at, code, why, "assign the result back to the vector, as in `v = v.normalized()`");
    } else if (float) {
        try c.reportEdit(at, code, why, .of(e, try c.print("{s}.{s}()", .{ c.source(object), if (length) "length" else "normalized" })));
    } else {
        try c.report(at, code, why, if (length) "use `length_squared()` for number components, or convert the components to floats before calling `length()`" else "convert the components to floats before calling `normalized()`");
    }
    return true;
}

pub const value_rows = [_]habits.ValueRow{ .{ .handler = toBits }, .{ .handler = roundTiesEven }, .{ .handler = numberMethod } };

pub const args_rows = [_]habits.ArgsRow{
    .{ .functions = &.{ "math::pow", "math::log", "math::max", "math::min", "math::round" }, .handler = mathArgs },
};

/// Another language's remainder of floats, `s`, as C's `fmod(x, y)`: `x % y`, an edit given
/// two arguments of number types, or a literal beside one. The operands take one float
/// type: where one has a float type, `f32` where each that has a type is an `f32`; where
/// none has, the float the context wants; else `f64`, as C's `fmod` gives a `double`. Another is converted, and a
/// literal takes the type, the first converted where both are literals and the context
/// gives no float.
fn floatRemainder(c: *Checker, s: Shape) habits.Error!bool {
    const message = try c.print("{s}: a float's remainder is `x % y`, as an integer's, with the sign of `x`", .{try s.missing(c)});
    var types: [2]?Type = .{ null, null };
    var numbers = s.args.len == 2;
    for (s.args, 0..) |a, k| {
        const t = try aloneType(c, a);
        if (k < 2) types[k] = t;
        if (needsContext(a)) continue;
        if (t == null or !t.?.isNumber()) numbers = false;
    }
    if (!numbers) {
        try c.reportFix(s.name_at, "unknown-function", message, .{ .text = "write `x % y`" });
        return true;
    }
    const wanted: ?Type = if (c.type_hint) |h| (if (h.isFloat()) h else null) else null;
    const any_float = (types[0] != null and types[0].?.isFloat()) or (types[1] != null and types[1].?.isFloat());
    const float: Type = if (!any_float)
        wanted orelse .f64
    else if ((types[0] orelse .f32) == .f32 and (types[1] orelse .f32) == .f32) .f32 else .f64;
    // Literals alone take the context's float, or the first is converted.
    const convert_first = types[0] == null and types[1] == null and wanted == null;
    var texts: [2][]const u8 = undefined;
    for (s.args, types, &texts, 0..) |a, t, *x, k| {
        x.* = if ((t != null and t.? != float) or (convert_first and k == 0))
            try c.print("{s}({s})", .{ @tagName(float), c.source(a) })
        else
            try operandText(c, a);
    }
    try c.reportFix(s.name_at, "unknown-function", message, try c.fixOf(s.edit(try c.print("{s} % {s}", .{ texts[0], texts[1] }))));
    return true;
}

/// `math::round_even` called on `x`, `e`, of type `t`, written another way, as C's
/// `roundeven(x)`: `callFix`'s fix, by the type; null where `x` isn't a number.
fn roundEvenFix(c: *Checker, e: *const ast.Expr, t: Type, x: *const ast.Expr) !?Checker.Fix {
    if (!t.isNumber()) return null;
    return (try callFix(c, e, "round_even", &.{.{ .e = x, .t = if (needsContext(x)) null else t }})).fix;
}

/// C's `roundeven(x)` and Go's `math.RoundToEven(x)`: `math::round_even(x)`.
fn roundEven(c: *Checker, s: Shape) habits.Error!bool {
    const message = try c.print("{s}: a half rounded to even is `math::round_even(x)`", .{try s.missing(c)});
    for (s.args[@min(s.args.len, 1)..]) |a| try c.argAlone(a);
    const fix = if (s.args.len == 1) fix: {
        const x = s.args[0];
        // A literal is an `f64`'s.
        const t = try aloneType(c, x) orelse if (needsContext(x)) .f64 else break :fix null;
        break :fix try roundEvenFix(c, s.e, t, x);
    } else null;
    try c.reportFix(s.name_at, "unknown-function", message, fix orelse .{ .text = "write `math::round_even(x)`, with `import std::math` at the top of the file" });
    return true;
}

/// Rust's `x.round_ties_even()` on a float: `math::round_even(x)`.
fn roundTiesEven(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    const call = e.kind.method_call;
    if (!t.isFloat() or !std.mem.eql(u8, call.name.text, "round_ties_even")) return false;
    for (call.args) |a| try c.argAlone(a);
    const x = try c.text(call.object);
    const message = try c.print("`{s}` is {f}, which has no functions attached to it: a half rounded to even is `math::round_even(x)`", .{ x, diag.an(try c.tn(t)) });
    const fix = if (call.args.len == 0) try roundEvenFix(c, e, t, call.object) else null;
    try c.reportFix(call.name.start, "no-function", message, fix orelse .{ .text = try c.print("write `math::round_even({s})`, with `import std::math` at the top of the file", .{x}) });
    return true;
}

/// `float.to_bits(given)`, the call that reads a float's bits, or with `from`,
/// `float.from_bits(given)`, which makes it of an integer's.
fn bitsCall(c: *Checker, float: Type, from: bool, given: []const u8) ![]const u8 {
    return c.print("{s}.{s}({s})", .{ @tagName(float), if (from) "from_bits" else "to_bits", given });
}

/// How a float's bits are read, for an error's message, or with `from`, how a float is made
/// of them.
fn bitsWay(c: *Checker, float: Type, from: bool) ![]const u8 {
    const ints = @tagName(float.bitsPair().?);
    if (from) return c.print("{f} is made of {f}'s bits with `{s}.from_bits(n)`, on the type", .{ diag.an(@tagName(float)), diag.an(ints), @tagName(float) });
    return c.print("{f}'s bits are read with `{s}.to_bits(x)`, on the type, as {f}", .{ diag.an(@tagName(float)), @tagName(float), diag.an(ints) });
}

/// The fix of a call of another language's that reads or makes a float's bits, `s`, of
/// `float`, or with `from`, makes it, reported as `code`: an edit given one argument, checked.
fn reportBits(c: *Checker, s: Shape, code: []const u8, float: Type, from: bool, message: []const u8) !bool {
    const one = s.args.len == 1;
    const given = if (one) c.source(s.args[0]) else if (from) "n" else "x";
    for (s.args) |a| try c.argAlone(a);
    try c.reportFix(s.name_at, code, message, try c.fixIf(one, s.edit(try bitsCall(c, float, from, given))));
    return true;
}

/// Rust's `f64::from_bits(n)` and `f64::to_bits(x)`: `f64.from_bits(n)` and
/// `f64.to_bits(x)`, with `.`, which the number type's call checks.
fn rustBits(c: *Checker, s: Shape) habits.Error!bool {
    if (s.form != .path) return false;
    const float: Type = if (std.mem.eql(u8, s.qualifier, "f64")) .f64 else .f32;
    const from = s.name[0] == 'f';
    return reportBits(c, s, "type-path", float, from, try c.print("`::` follows a module, and `{s}` is a type: {s}", .{ s.qualifier, try bitsWay(c, float, from) }));
}

/// Go's `math.Float64bits(x)` and `math.Float64frombits(n)`, and `f32`'s: `f64.to_bits(x)`
/// and `f64.from_bits(n)`, functions of the number type.
fn goBits(c: *Checker, s: Shape) habits.Error!bool {
    const float: Type = if (std.mem.indexOf(u8, s.name, "64") != null) .f64 else .f32;
    const from = std.ascii.findIgnoreCase(s.name, "from") != null;
    const go = try c.print("math.Float{s}{s}bits({s})", .{ if (float == .f64) "64" else "32", if (from) "from" else "", if (from) "n" else "x" });
    return reportBits(c, s, "unknown-function", float, from, try c.print("{s}: Go's `{s}` is `{s}` here, a function of the number type", .{ try s.missing(c), go, try bitsCall(c, float, from, if (from) "n" else "x") }));
}

/// Rust's `mem::transmute(x)` of a float, or of an integer where a float is wanted: its
/// bits read, `f64.to_bits(x)`, or the float made of them, `f64.from_bits(n)`.
fn transmuteBits(c: *Checker, s: Shape) habits.Error!bool {
    if (s.args.len != 1) return false;
    const t = try c.argAloneType(s.args[0]);
    if (!t.isNumber()) return false;
    const want = s.want orelse .err;
    const from = !t.isFloat();
    // An integer becomes the float of its width only where a float is wanted; else the fix
    // is words, as it may be meant as another integer.
    const float = if (!from) t else if (want.isFloat()) want else t.bitsPair() orelse return false;
    if (from and float.bitsPair().? != t) return false;
    if (!from and want != .err and want != float.bitsPair().?) return false;
    const message = try c.print("{s}: a value isn't reinterpreted as another type; {s}", .{ try s.missing(c), try bitsWay(c, float, from) });
    const call = try bitsCall(c, float, from, c.source(s.args[0]));
    if (from and !want.isFloat()) {
        try c.report(s.name_at, "unknown-function", message, try c.print("for the float of its bits, write `{s}`; for another integer, convert it, as in `i64.wrap({s})`", .{ call, c.source(s.args[0]) }));
        return true;
    }
    try c.reportEdit(s.name_at, "unknown-function", message, s.edit(call));
    return true;
}

/// Rust's `x.to_bits()` on a float, and `x.bits()`: `f64.to_bits(x)`.
fn toBits(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    const call = e.kind.method_call;
    if (!t.isFloat() or !isOneOf(call.name.text, &.{ "to_bits", "bits" })) return false;
    for (call.args) |a| try c.argAlone(a);
    const x = try c.text(call.object);
    const message = try c.print("`{s}` is {f}, which has no functions attached to it: {s}", .{ x, diag.an(try c.tn(t)), try bitsWay(c, t, false) });
    try c.reportFix(call.name.start, "no-function", message, try c.fixIf(call.args.len == 0, .of(e, try bitsCall(c, t, false, x))));
    return true;
}

/// When `e`, a bad expression, is an `x ** y` the parser read, writes its error from the
/// types, which replaces the parser's (`ast.File.powers`). `want` is the type the context
/// asks for, which gives literals theirs.
pub fn powerHabit(c: *Checker, e: *const ast.Expr, want: ?Type) !void {
    const r = for (c.file.powers) |*r| {
        if (r.base.start == e.start and r.exponent.end == e.end) break r;
    } else return;
    const base_v = try aloneValue(c, r.base);
    const base_any = if (base_v) |v| v.type else null;
    const exp_any = try aloneType(c, r.exponent);
    // C's `x * *p` written `x**p`: what the pointer points to, read, and no power.
    if (exp_any) |pt| if (c.table.list.pointee(pt) != null) {
        const read = try c.print("{s} * ptr::read({s})", .{ try c.text(r.base), try c.text(r.exponent) });
        return write(c, r, try c.print("`{s}` is a raw pointer, so this is C's `{s} * *{s}`, and what a raw pointer points to is read with `ptr::read(p)`", .{ try c.text(r.exponent), try c.text(r.base), try c.text(r.exponent) }), try c.fixOf(.{ .start = e.start, .end = e.end, .text = read, .import = "std::ptr" }));
    };
    // A base that isn't a number has no power: the parser's error stands.
    if (base_any) |bt| if (!bt.isNumber()) return;
    const base_t = number(base_any);
    const exp_t = number(exp_any);
    const base = r.base.stripParens();
    // The numbers' type: the base's, else the context's, else the exponent's. A float
    // literal makes it a float.
    var t: ?Type = base_t orelse if (want != null and want.?.isNumber()) want.? else exp_t;
    if (base.kind == .float and (t == null or !t.?.isFloat())) t = .f64;
    const n = wholeLiteral(r.exponent);
    const x = try baseText(c, r.base);
    const y = try c.text(r.exponent);
    const called = hasCall(r.base);
    const bind = if (called) try c.freshName() else x;
    // An integer power of 2 is a shift, but its square.
    const two = base.kind == .int and base.kind.int.magnitude == 2 and !base.kind.int.negative;
    const shift = t != null and t.?.isInt() and two and !isNegative(r.exponent) and (n == null or n.? != 2);
    // A small whole power, the square first, is the base multiplied by itself: the one
    // spelling that needs no type.
    if (!shift and n != null and n.? >= 2 and n.? <= 4 and !(n.? > 2 and t != null and t.?.isFloat())) {
        const why = if (n.? == 2) "a square is the number times itself" else "a small whole power is the number multiplied by itself";
        // A base with a call is bound on the line before, where that runs it once.
        var twice: Twice = .{ .c = c, .e = e };
        const once = try twice.of(.{ .e = r.base, .t = base_t, .v = base_v });
        var product: std.ArrayList(u8) = .empty;
        for (0..n.?) |k| try product.print(c.arena, "{s}{s}", .{ if (k == 0) "" else " * ", once });
        var edit: Checker.Edit = .of(e, product.items);
        edit.product = true;
        return write(c, r, why, try twice.fix(edit));
    }
    const ty = t orelse return;
    const tn = try c.tn(ty);
    // The base bound first, where it holds a call, so the loop doesn't run it each time.
    const first = if (called) try c.print("bind `{s}` on the line before, as `let {s} = {s}`, and ", .{ try c.text(r.base), bind, try c.text(r.base) }) else "";
    if (ty.isInt()) {
        // A power below 0 is a fraction, which no integer holds: in `f64`, 1 over the power.
        const below: ?[]const u8 = switch (literal(r.exponent)) {
            .negative_whole => |k| try c.print("{d}", .{k}),
            else => switch (r.exponent.stripParens().kind) {
                .unary => |u| if (u.op == .neg) try c.boundText(u.operand) else null,
                else => null,
            },
        };
        if (below) |k| {
            const p = try c.freshNamed("p");
            return write(c, r, "a power below 0 is a fraction, which no integer holds", .{ .text = try c.print("{s}write it in `f64`: `var {s}: f64 = 1.0`, then `for _ in 0..<{s} {{ {s} *= f64({s}) }}`, and `1.0 / {s}` in its place", .{ first, p, k, p, bind, p }) });
        }
        if (shift) {
            const k = if (exp_t == null or exp_t.? == ty) y else try c.print("{s}({s})", .{ tn, y });
            return write(c, r, "a power of 2 is a shift", try c.fixOf(.of(e, try c.print("{s}(1) << {s}", .{ tn, k }))));
        }
        // A plain loop: `*` panics on overflow, as a power should.
        const count = if (n) |v| try c.print("{d}", .{v}) else try c.boundText(r.exponent);
        const p = try c.freshNamed("p");
        return write(c, r, "an integer power is the number multiplied in a loop", .{ .text = try c.print("{s}write `var {s}: {s} = 1`, then `for _ in 0..<{s} {{ {s} *= {s} }}`, and `{s}` in its place", .{ first, p, tn, count, p, bind, p }) });
    }
    // `math::pow` is the library's, `f64` only: an `f32` converts at the call, and so does
    // an exponent that isn't an `f64`.
    const exponent = if (exp_t == null or exp_t.? == .f64) y else try c.print("f64({s})", .{y});
    const pow = if (ty == .f32)
        try c.print("f32(math::pow(f64({s}), {s}))", .{ try c.text(r.base), exponent })
    else
        try c.print("math::pow({s}, {s})", .{ try c.text(r.base), exponent });
    return write(c, r, "a power is `math::pow(base, exponent)`", try c.fixOf(.{ .start = e.start, .end = e.end, .text = pow, .import = "std::math" }));
}

/// The loop of `checked_mul` that raises `x` to the power `count` in type `ty`, a fix's
/// words for Rust's `checked_pow` (`rustIntCall`), whose writer asked for a checked result.
pub fn powerLoop(c: *Checker, ty: []const u8, count: []const u8, x: []const u8) ![]const u8 {
    const p = try c.freshNamed("p");
    const q = try c.freshNamed("q");
    const import = if (c.file.modules.find("std::math")) |m| try c.file.importIt(c.arena, m) else "";
    return c.print("write `var {s}: {s} = 1` and a loop `for _ in 0..<{s} {{` whose body is `let {s} = math::checked_mul({s}, {s})`, `if {s} == null {{ {s} }}` and `{s} = {s}`{s}", .{ p, ty, count, q, p, x, q, try c.guardLeave(q, .null_value), p, q, import });
}

fn write(c: *Checker, r: *ast.Power, why: []const u8, fix: Checker.Fix) !void {
    r.written = .{ .message = try c.print("{s}: {s}", .{ ast.power_message, why }), .fix = fix.text, .edit = fix.edit };
    try @import("../../result_hashes.zig").noteDiagnostic();
}

/// The type of `x`, an operand of `**`, checked alone; null for a literal, which takes
/// its type from the other side, and for one that doesn't check.
fn aloneType(c: *Checker, x: *const ast.Expr) !?Type {
    return if (try aloneValue(c, x)) |v| v.type else null;
}

/// `x` checked alone, as `aloneType`.
fn aloneValue(c: *Checker, x: *const ast.Expr) !?*const C.Expr {
    if (needsContext(x)) return null;
    const v = try c.argAloneValue(x);
    return if (v.type == .err) null else v;
}

/// `t` where it is a number type.
fn number(t: ?Type) ?Type {
    return if (t != null and t.?.isNumber()) t else null;
}

/// `x` as a fix writes it twice: in parentheses where it is more than a name, a path, a
/// call or a literal.
fn baseText(c: *Checker, x: *const ast.Expr) ![]const u8 {
    const inner = x.stripParens();
    const bare = switch (inner.kind) {
        .name, .field, .index, .call, .method_call, .path_call => true,
        .int => |lit| !lit.negative,
        .float => |lit| !lit.negative,
        else => false,
    };
    const t = try c.text(x);
    return if (bare) t else c.print("({s})", .{t});
}

/// `x` as an operand of `%`: in parentheses where it is an operation that binds less
/// tightly, or as tightly, as `x + 1.0`; a negation binds more tightly, as in `-x % y`.
fn operandText(c: *Checker, x: *const ast.Expr) ![]const u8 {
    const t = try c.text(x);
    return switch (x.kind) {
        .name, .field, .index, .call, .method_call, .path_call, .int, .float, .unary, .paren => t,
        else => c.print("({s})", .{t}),
    };
}

/// What `x`, an exponent, is as a literal: a whole number, as `3` or `3.0`, one below
/// zero, a fraction, or none.
fn literal(x: *const ast.Expr) union(enum) { whole: u64, negative_whole: u64, fraction, none } {
    const inner = x.stripParens();
    switch (inner.kind) {
        .int => |lit| return if (lit.negative) .{ .negative_whole = lit.magnitude } else .{ .whole = lit.magnitude },
        .float => |lit| {
            const v = std.fmt.parseFloat(f64, lit.digits) catch return .none;
            if (v != @floor(v)) return .fraction;
            if (v >= 1e9) return .none;
            const k: u64 = @intFromFloat(v);
            return if (lit.negative) .{ .negative_whole = k } else .{ .whole = k };
        },
        else => return .none,
    }
}

/// The exponent `x` when it is a whole literal that isn't negative.
fn wholeLiteral(x: *const ast.Expr) ?u64 {
    return switch (literal(x)) {
        .whole => |k| k,
        else => null,
    };
}

fn isNegative(x: *const ast.Expr) bool {
    return switch (x.stripParens().kind) {
        .int => |lit| lit.negative,
        .float => |lit| lit.negative,
        .unary => |u| u.op == .neg,
        else => false,
    };
}

/// Whether `x` holds a call, which a fix that writes it twice would run twice. A number
/// conversion, as `f64(n)`, is none.
fn hasCall(x: *const ast.Expr) bool {
    const Find = struct {
        found: bool = false,
        pub fn expr(f: *@This(), e: *const ast.Expr) void {
            switch (e.kind) {
                .call => |k| if (Type.fromName(k.callee.text) == null) {
                    f.found = true;
                },
                .method_call, .path_call, .spawn => f.found = true,
                else => {},
            }
            e.children(f);
        }
    };
    var f: Find = .{};
    ast.walk(x, &f);
    return f.found;
}

/// The functions of `std::math`, for the names other languages call them by.
const functions = [_][]const u8{ "min", "max", "clamp", "abs", "sqrt", "floor", "ceil", "round", "round_even", "trunc", "copysign", "fma", "is_nan", "is_inf", "is_finite", "checked_add", "checked_sub", "checked_mul", "checked_div", "rotate_left", "rotate_right", "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "sinh", "cosh", "tanh", "asinh", "acosh", "atanh", "exp", "exp2", "expm1", "log", "log2", "log10", "log1p", "cbrt", "hypot", "pow" };

/// Other languages' names for a function of `std::math`, each compared ignoring case and
/// `_`, and the function: Rust's `x.ln()` and `x.is_infinite()`, C's `fabs(x)` and `fmax`,
/// C++'s and Zig's `rotl`, MSVC's `_rotl64`, Go's `bits.RotateLeft64`.
const other_names = [_]struct { []const u8, []const u8 }{
    .{ "ln", "log" },
    .{ "rotl", "rotate_left" },
    .{ "rotr", "rotate_right" },
    .{ "rotl8", "rotate_left" },
    .{ "rotl16", "rotate_left" },
    .{ "rotl64", "rotate_left" },
    .{ "rotr8", "rotate_right" },
    .{ "rotr16", "rotate_right" },
    .{ "rotr64", "rotate_right" },
    .{ "rotateleft8", "rotate_left" },
    .{ "rotateleft16", "rotate_left" },
    .{ "rotateleft32", "rotate_left" },
    .{ "rotateleft64", "rotate_left" },
    .{ "fabs", "abs" },
    .{ "isinfinite", "is_inf" },
    .{ "powf", "pow" },
    .{ "powi", "pow" },
    .{ "muladd", "fma" },
};

/// The function of `std::math` that `name` is another spelling of: its own name, in another
/// case or without its `_` (Go's `Sqrt`, `IsNaN`), another language's name for it
/// (`other_names`), or C's for its `float` version, with an `f` after (`sqrtf`, `fabsf`).
/// Null for any other name.
pub fn mathName(name: []const u8) ?[]const u8 {
    for (functions) |f| if (eqlLooseName(name, f)) return f;
    for (other_names) |o| if (habits.eqlLoose(name, o[0])) return o[1];
    if (name.len > 2 and name[name.len - 1] == 'f') {
        const stem = name[0 .. name.len - 1];
        for (functions) |f| if (std.mem.eql(u8, stem, f)) return f;
        for (other_names) |o| if (std.mem.eql(u8, stem, o[0])) return o[1];
    }
    return null;
}

/// `a` equals the name `f` ignoring case and `_`.
fn eqlLooseName(a: []const u8, f: []const u8) bool {
    var buf: [16]u8 = undefined;
    var n: usize = 0;
    for (f) |ch| if (ch != '_') {
        buf[n] = ch;
        n += 1;
    };
    return habits.eqlLoose(a, buf[0..n]);
}

/// An argument of a call of `std::math` written another way: as written, and its type:
/// null for a literal, which takes its type where it goes, `.err` for one that doesn't check;
/// `v`, its checked value, where known, whose alias a `let` of it shows.
pub const Arg = struct { e: *const ast.Expr, t: ?Type, v: ?*const C.Expr = null };

/// `x` checked alone, as an `Arg`.
pub fn argOf(c: *Checker, x: *const ast.Expr) !Arg {
    if (needsContext(x)) return .{ .e = x, .t = null };
    const v = try c.argAloneValue(x);
    return .{ .e = x, .t = v.type, .v = v };
}

/// Each of `xs` checked alone, as an `Arg`.
pub fn argsOf(c: *Checker, xs: []const *ast.Expr) ![]Arg {
    const out = try c.arena.alloc(Arg, xs.len);
    for (xs, out) |x, *a| a.* = try argOf(c, x);
    return out;
}

/// The fix of a call of `std::math` written another way, and why it is written so, for
/// the message: empty where the plain `math::` call is the fix.
pub const Fixed = struct { fix: Checker.Fix, why: []const u8 = "" };

/// The fix for `e`, a call of `std::math`'s function `name` written another way, as
/// `x.sqrt()`, `f64.sqrt(x)`, C's `fabs(x)` or `math::sqrt(n)` of an integer, given `args`,
/// the value it is called on first. The fix is chosen from the types, so it never names a
/// call that fails again (design/expressions.md, `std::math`): a square, `math::pow(x, 2.0)`,
/// is `x * x`; a generic function takes the `math::` call as it is, of an `f32` too, but an
/// integer given a float's converts (`math::sqrt(f64(n))`), and a float given a checked
/// function is the operator, which has no check to fail; a function of the library's takes
/// an `f64`, so an `f32` converts each argument and the result back
/// (`f32(math::sin(f64(x)))`); an integer takes its own rows (`abs`, `pow`, rounding, an
/// integer `a / b`), and any other function converts it.
pub fn callFix(c: *Checker, e: *const ast.Expr, name: []const u8, args: []const Arg) !Fixed {
    const m = c.file.modules.find("std::math").?;
    // A check that reads only the modules imported has no `std::math` to name.
    const i = c.moduleFn(m, name) orelse return .{ .fix = .{ .text = try c.print("write `math::{s}(…)`", .{name}) } };
    const sig = c.table.sigAt(i).*;
    const import = try c.file.importIt(c.arena, m);
    // Python's `math.log(x, b)`, Rust's `x.log(b)`.
    if (std.mem.eql(u8, name, "log") and args.len == 2) return logBase(c, e, args[0], args[1]);
    var shown: std.ArrayList(u8) = .empty;
    for (sig.params, 0..) |p, k| try shown.print(c.arena, "{s}{s}", .{ if (k > 0) ", " else "", p.name });
    const words: Fixed = .{ .fix = .{ .text = try c.print("write `math::{s}({s})`{s}", .{ name, shown.items, import }) } };
    if (args.len != sig.params.len) return words;
    for (args) |a| if (a.t) |t| if (t == .err) return words;
    for (args) |a| if (a.t) |t| if (!t.isNumber()) return argWords(c, name, sig, args, import);
    if (try rotation(c, e, name, args)) |f| return f;
    const want = c.type_hint;
    if (std.mem.eql(u8, name, "pow")) {
        if (wholeLiteral(args[1].e) == 2) return square(c, e, args[0]);
        if (try integerPower(c, e, args[0], args[1])) |f| return f;
    }
    const first = args[0];
    if (first.t) |t| if (t.isInt()) {
        if (try integerFix(c, e, name, first, t)) |f| return f;
    };
    var texts: std.ArrayList(u8) = .empty;
    if (sig.type_params.len > 0) {
        const s = c.table.typeAt(sig.type_params[0].namedIndex().?).numeric;
        if (checkedSymbol(name)) |sym| for (args) |a| if (a.t != null and a.t.?.isFloat()) {
            const why = if (sym[0] == '/') "arithmetic on a float has no checks: `/` by zero gives an infinity or NaN" else "arithmetic on a float has no checks: past the largest value it gives an infinity";
            return .{ .fix = try c.fixOf(.of(e, try c.print("{s} {s} {s}", .{ try c.defaultSide(args[0].e), sym, try c.defaultSide(args[1].e) }))), .why = why };
        };
        // Each argument takes one type, `T`: the first one's with a type, or an `f64` where
        // that is an integer given a float's function; another converts, and a literal takes
        // it, where it holds it.
        const typed = for (args) |a| {
            if (a.t) |t| break t;
        } else null;
        const target: ?Type = if (typed) |t| (if (s.contains(.float) and t.isInt()) .f64 else t) else null;
        for (args, 0..) |a, k| {
            const sep = if (k > 0) ", " else "";
            const x = c.source(stripParens(if (a.e.kind == .borrow_mut) a.e.kind.borrow_mut else a.e));
            if (a.t != null and target != null and a.t.? != target.?) {
                try texts.print(c.arena, "{s}{s}({s})", .{ sep, try c.tn(target.?), x });
            } else {
                if (target != null and target.?.isInt() and a.t == null) if (literalValue(a.e)) |v| if (v < target.?.min() or v > target.?.max()) return argWords(c, name, sig, args, import);
                try texts.print(c.arena, "{s}{s}", .{ sep, x });
            }
        }
        const call = try c.print("math::{s}({s})", .{ name, texts.items });
        // An integer's result is an `f64`, where an integer may be wanted: words, unless an
        // `f64`, or a conversion's argument, as `u32(math::sqrt(n))`, is.
        const converts = typed != null and target.? != typed.?;
        const gives_t = sig.ret != null and sig.ret.? == sig.type_params[0];
        if (converts and gives_t and want != Type.f64 and converted(c, e) == null) return .{ .fix = .{ .text = try c.print("write `{s}`, which is an `f64`{s}", .{ call, import }) } };
        return .{ .fix = try c.fixOf(.{ .start = e.start, .end = e.end, .text = call, .import = "std::math" }) };
    }
    // Each argument that isn't an `f64` converted; an integer literal written as an `f64`.
    var narrow = false;
    for (args, 0..) |a, k| {
        const sep = if (k > 0) ", " else "";
        if (a.t) |t| {
            if (t == .f32) narrow = true;
            if (t != .f64) {
                try texts.print(c.arena, "{s}f64({s})", .{ sep, c.source(a.e) });
                continue;
            }
        } else if (stripParens(a.e).kind == .int) {
            try texts.print(c.arena, "{s}{s}.0", .{ sep, c.source(stripParens(a.e)) });
            continue;
        }
        try texts.print(c.arena, "{s}{s}", .{ sep, c.source(a.e) });
    }
    var call = try c.print("math::{s}({s})", .{ name, texts.items });
    // An `f32` gets an `f32` back, where no `f64` is wanted.
    if (narrow and sig.ret == .f64 and want != Type.f64) call = try c.print("f32({s})", .{call});
    // An integer's result is an `f64`, where an integer may be wanted: words, unless an
    // `f64`, or a conversion's argument, as `u32(math::sin(n))`, is.
    if (first.t != null and first.t.?.isInt() and want != Type.f64 and converted(c, e) == null) return .{ .fix = .{ .text = try c.print("write `{s}`, which is an `f64`{s}", .{ call, import }) } };
    return .{ .fix = try c.fixOf(.{ .start = e.start, .end = e.end, .text = call, .import = "std::math" }) };
}

/// The words of a call of `name`, of `sig`, given `args`, one for each parameter, where an
/// argument is no number it takes: each that is written as it is, and the rest by the
/// parameter's name and the type it takes, as `math::checked_add(n, b)`, where `b` is a
/// `u32`. A type parameter's type is the first argument's that gives it.
fn argWords(c: *Checker, name: []const u8, sig: anytype, args: []const Arg, import: []const u8) !Fixed {
    const generic: ?Type = if (sig.type_params.len > 0) sig.type_params[0] else null;
    const t_arg: ?Type = for (sig.params, args) |p, a| {
        if (generic != null and p.type == generic.? and a.t != null and a.t.?.isNumber()) break a.t.?;
    } else null;
    var texts: std.ArrayList(u8) = .empty;
    var wheres: std.ArrayList(u8) = .empty;
    for (sig.params, args, 0..) |p, a, k| {
        const want: ?Type = if (generic != null and p.type == generic.?) t_arg else p.type;
        const fits = if (a.t) |t| want != null and t == want.? else if (want) |w| (if (literalValue(a.e)) |v| w.isFloat() or (v >= w.min() and v <= w.max()) else w.isFloat() and stripParens(a.e).kind == .float) else true;
        try texts.print(c.arena, "{s}{s}", .{ if (k > 0) ", " else "", if (fits) c.source(stripParens(a.e)) else p.name });
        if (!fits) if (want) |w| try wheres.print(c.arena, "{s}`{s}` is {f}", .{ if (wheres.items.len > 0) " and " else ", where ", p.name, diag.an(try c.tn(w)) });
    }
    return .{ .fix = .{ .text = try c.print("write `math::{s}({s})`{s}{s}", .{ name, texts.items, wheres.items, import }) } };
}

fn isRotation(name: []const u8) bool {
    return isOneOf(name, &.{ "rotate_left", "rotate_right" });
}

/// `math::rotate_left(x, n)` or `rotate_right` of `args`, an integer `x` and an amount, which
/// takes `x`'s type, as a shift's does, and is taken modulo the width: an amount of another
/// type converts by `T(n)` where that always holds it, else by `T.wrap(n)`, which keeps the
/// rotation (Go's `int` amount, which may be negative); a negative literal of an unsigned `x`
/// rotates the other way by its magnitude, as Go's `bits.RotateLeft64(x, -8)` does, and a
/// literal past `T` is taken modulo the width. A float's bits rotate as its integer of
/// the same width. Null for another function, or an `x` that isn't a typed number.
fn rotation(c: *Checker, e: *const ast.Expr, name: []const u8, args: []const Arg) !?Fixed {
    if (!isRotation(name) or args.len != 2) return null;
    const t = args[0].t orelse return null;
    if (t.isFloat()) {
        const f = try c.tn(t);
        const bits_type = if (t == .f32) "u32" else "u64";
        return .{ .fix = .{ .text = try c.print("for its bits, write `{s}.from_bits(math::{s}({s}.to_bits({s}), n))`, where `n` is a `{s}`", .{ f, name, f, c.source(stripParens(args[0].e)), bits_type }) }, .why = "a rotation moves an integer's bits" };
    }
    if (!t.isInt()) return null;
    const n = args[1];
    var call = name;
    const amount = if (n.t) |u| text: {
        if (!u.isInt()) return null;
        const x = c.source(stripParens(n.e));
        if (u == t) break :text x;
        if (u.min() >= t.min() and u.max() <= t.max()) break :text try c.print("{s}({s})", .{ try c.tn(t), x });
        break :text try c.print("{s}.wrap({s})", .{ try c.tn(t), x });
    } else text: {
        const v = literalValue(n.e) orelse return null;
        if (v >= t.min() and v <= t.max()) break :text c.source(stripParens(n.e));
        if (v < 0 and -v <= t.max()) {
            call = if (std.mem.eql(u8, name, "rotate_left")) "rotate_right" else "rotate_left";
            break :text try c.print("{d}", .{-v});
        }
        break :text try c.print("{d}", .{@mod(v, t.bits())});
    };
    const text = try c.print("math::{s}({s}, {s})", .{ call, c.source(stripParens(args[0].e)), amount });
    return .{ .fix = try c.fixOf(.{ .start = e.start, .end = e.end, .text = text, .import = "std::math" }) };
}

/// Reports `args[k]` of a call `e` of `std::math`'s `name`, a rotation whose `x` is of `t`,
/// when it is the amount and of another integer type `n`, or, `n` null, a literal `t`
/// doesn't hold: the fix converts it as `rotation`'s does, so Go's `int` amount becomes
/// `T.wrap(k)` and keeps its sign's direction, where `T(k)` would panic. Returns whether it
/// reported.
pub fn rotationAmount(c: *Checker, e: *const ast.Expr, name: []const u8, args: []const *ast.Expr, k: usize, t: Type, n: ?Type) !bool {
    if (!isRotation(name) or args.len != 2 or k != 1 or !t.isInt()) return false;
    const amount = stripParens(args[1]);
    if (n) |u| {
        if (!u.isInt() or u == t) return false;
    } else {
        const v = literalValue(amount) orelse return false;
        if (v >= t.min() and v <= t.max()) return false;
    }
    const f = try rotation(c, e, name, &.{ .{ .e = args[0], .t = t }, .{ .e = amount, .t = n } }) orelse return false;
    const message = if (n) |u|
        try c.print("`math::{s}` takes `x`'s type, {f}, for `n`, but this is {f}", .{ name, diag.an(try c.tn(t)), diag.an(try c.tn(u)) })
    else
        try c.doesntFit(amount, t);
    try c.reportFix(amount.start, if (n == null) "literal-range" else "type-mismatch", message, f.fix);
    return true;
}

/// The operator of `std::math`'s checked function `name`, as `+` of `checked_add`; null for
/// another function.
fn checkedSymbol(name: []const u8) ?[]const u8 {
    const ops = [_]struct { []const u8, []const u8 }{ .{ "checked_add", "+" }, .{ "checked_sub", "-" }, .{ "checked_mul", "*" }, .{ "checked_div", "/" } };
    for (ops) |o| if (std.mem.eql(u8, name, o[0])) return o[1];
    return null;
}

/// `math::log(x)` of base `b`, Python's `math.log(x, b)`: `math::log2(x)` and
/// `math::log10(x)` for those bases, else `math::log(x) / math::log(b)`.
fn logBase(c: *Checker, e: *const ast.Expr, x: Arg, b: Arg) !Fixed {
    const why = "`math::log(x)` is base e, and a logarithm in base `b` is `math::log(x) / math::log(b)`, or `math::log2(x)` and `math::log10(x)`";
    const xs = try asF64(c, x);
    const text = if (wholeLiteral(b.e)) |k| switch (k) {
        2 => try c.print("math::log2({s})", .{xs}),
        10 => try c.print("math::log10({s})", .{xs}),
        else => try c.print("math::log({s}) / math::log({s})", .{ xs, try asF64(c, b) }),
    } else try c.print("math::log({s}) / math::log({s})", .{ xs, try asF64(c, b) });
    const narrow = x.t != null and x.t.? == .f32;
    const call = if (narrow and c.type_hint != Type.f64) try c.print("f32({s})", .{text}) else text;
    return .{ .fix = try c.fixOf(.{ .start = e.start, .end = e.end, .text = call, .import = "std::math" }), .why = why };
}

/// `a` as an `f64` argument: converted where it has another type, and an integer literal
/// written as a float.
fn asF64(c: *Checker, a: Arg) ![]const u8 {
    if (a.t) |t| return if (t == .f64) c.source(a.e) else c.print("f64({s})", .{c.source(a.e)});
    if (stripParens(a.e).kind == .int) return c.print("{s}.0", .{c.source(stripParens(a.e))});
    return c.source(a.e);
}

/// The square of `base`, `math::pow(x, 2.0)` and every other spelling of it: `x * x`, the
/// correctly rounded square (design/expressions.md, `std::math`).
pub fn square(c: *Checker, e: *const ast.Expr, base: Arg) !Fixed {
    var twice: Twice = .{ .c = c, .e = e };
    const x = try twice.of(base);
    var edit: Checker.Edit = .of(e, try c.print("{s} * {s}", .{ x, x }));
    edit.product = true;
    return .{ .fix = try twice.fix(edit), .why = square_why };
}

pub const square_why = "a square is the number times itself, `x * x`, which is correctly rounded, where `math::pow` misses by an ulp on about 1 input in 1,000";

/// `math::pow(n, k)` of integers, Rust's `n.pow(k)`: a power of 2 is a shift, `T(1) << k`,
/// and any other a loop of `checked_mul`. Null where the base or the exponent isn't an
/// integer.
fn integerPower(c: *Checker, e: *const ast.Expr, base: Arg, exponent: Arg) !?Fixed {
    const want: ?Type = if (c.type_hint) |h| (if (h.isInt()) h else null) else null;
    const exp_int = if (exponent.t) |t| t.isInt() else stripParens(exponent.e).kind == .int;
    if (!exp_int) return null;
    const ty: Type = if (base.t) |t| (if (t.isInt()) t else return null) else if (stripParens(base.e).kind != .int) return null else want orelse exponent.t orelse return null;
    const tn = try c.tn(ty);
    const k = c.source(exponent.e);
    const b = stripParens(base.e);
    if (b.kind == .int and b.kind.int.magnitude == 2 and !b.kind.int.negative) {
        const shift = if (exponent.t == null or exponent.t.? == ty) k else try c.print("{s}({s})", .{ tn, k });
        return .{ .fix = try c.fixOf(.of(e, try c.print("{s}(1) << {s}", .{ tn, shift }))), .why = "a power of 2 is a shift" };
    }
    return .{ .fix = .{ .text = try powerLoop(c, tn, try c.boundText(exponent.e), try baseText(c, base.e)) }, .why = "an integer power is the number multiplied in a loop, where `math::checked_mul` finds an overflow" };
}

/// The integer rows of a function of `std::math` given `n`, of the integer type `t`
/// (design/expressions.md, `std::math`): `abs` of an unsigned integer, rounding a whole
/// number, and an integer `a / b` given to `sqrt` or rounding. Null for another function,
/// and for `abs` of a signed integer, which `math::abs` takes.
fn integerFix(c: *Checker, e: *const ast.Expr, name: []const u8, n: Arg, t: Type) !?Fixed {
    const want = c.type_hint;
    const inner = stripParens(n.e);
    const rounds = isOneOf(name, &.{ "ceil", "floor", "round", "trunc" });
    if (inner.kind == .binary and inner.kind.binary.op == .div and (rounds or std.mem.eql(u8, name, "sqrt")) and !std.mem.eql(u8, name, "trunc")) return try division(c, e, name, inner, t);
    if (std.mem.eql(u8, name, "abs")) {
        var twice: Twice = .{ .c = c, .e = e };
        if (!t.isSigned()) {
            if (inner.kind == .binary and inner.kind.binary.op == .sub) {
                const a = try twice.of(.{ .e = inner.kind.binary.lhs, .t = t });
                const b = try twice.of(.{ .e = inner.kind.binary.rhs, .t = t });
                var edit: Checker.Edit = .of(e, try c.print("math::max({s}, {s}) - math::min({s}, {s})", .{ a, b, a, b }));
                edit.import = "std::math";
                return .{ .fix = try twice.fix(edit), .why = try c.print("{f} is never negative, and `{s}` fails its check where the right side is the larger: the distance between two values is the larger less the smaller", .{ diag.an(try c.tn(t)), c.source(inner) }) };
            }
            return .{ .fix = try c.fixOf(.of(e, c.source(inner))), .why = try c.print("{f} is never negative", .{diag.an(try c.tn(t))}) };
        }
        return null;
    }
    if (rounds) {
        const text = if (want) |w| (if (w.isFloat()) try c.print("{s}({s})", .{ @tagName(w), c.source(inner) }) else if (w.isInt() and w != t) try c.print("{s}({s})", .{ try c.tn(w), c.source(inner) }) else try baseText(c, n.e)) else try baseText(c, n.e);
        return .{ .fix = try c.fixOf(.of(e, text)), .why = "an integer is already a whole number" };
    }
    return null;
}

/// `math::ceil(a / b)` and the like, `name` given `d`, an integer `a / b` of type `t`, as
/// Python's `math.ceil(a / b)` is written: integer `/` has already dropped the fraction. An
/// `f64` result, wanted or from `sqrt` or `round`, divides in `f64`, `f64(a) / f64(b)`; a
/// rounding where an integer is wanted, or nothing, is the exact integer form, as Python's
/// gives an `int`.
fn division(c: *Checker, e: *const ast.Expr, name: []const u8, d: *const ast.Expr, t: Type) !Fixed {
    const why = "integer `/` has already dropped the fraction";
    const want = c.type_hint;
    const a = d.kind.binary.lhs;
    const b = d.kind.binary.rhs;
    const float = !isOneOf(name, &.{ "ceil", "floor" }) or (want != null and want.?.isFloat());
    if (float) {
        const call = try c.print("math::{s}(f64({s}) / f64({s}))", .{ name, c.source(a), c.source(b) });
        const text = if (want) |w| (if (w != Type.f64 and w.isNumber()) try c.print("{s}({s})", .{ try c.tn(w), call }) else call) else call;
        return .{ .fix = try c.fixOf(.{ .start = e.start, .end = e.end, .text = text, .import = "std::math" }), .why = why };
    }
    var twice: Twice = .{ .c = c, .e = e };
    const x = try twice.of(.{ .e = a, .t = t });
    const y = try twice.of(.{ .e = b, .t = t });
    const tn = try c.tn(t);
    const ceil = std.mem.eql(u8, name, "ceil");
    var text = if (!t.isSigned())
        (if (ceil) try c.print("{s} / {s} + {s}({s} % {s} != 0)", .{ x, y, tn, x, y }) else try c.print("{s} / {s}", .{ x, y }))
    else text: {
        // Integer `/` truncates toward zero: a quotient below zero is already rounded up.
        const sign = try signTest(c, a, b, x, y, ceil);
        break :text if (ceil) try c.print("{s} / {s} + {s}({s} % {s} != 0 && {s})", .{ x, y, tn, x, y, sign }) else try c.print("{s} / {s} - {s}({s} % {s} != 0 && {s})", .{ x, y, tn, x, y, sign });
    };
    if (want) |w| if (w.isInt() and w != t) {
        text = try c.print("{s}({s})", .{ try c.tn(w), text });
    };
    // A conversion to `t` around it, as `u64(math::ceil(a / b))` of `u64`s, goes too.
    if (converted(c, e)) |k| if (k.target == t) {
        var edit: Checker.Edit = .of(k.call, text);
        edit.note = try c.print(" in place of `{s}`", .{c.source(k.call)});
        return .{ .fix = try twice.fix(edit), .why = why };
    };
    return .{ .fix = try twice.fix(.of(e, text)), .why = why };
}

/// Whether `a` and `b`, written `x` and `y`, have the same sign, or with `!same` different
/// ones, as a fix writes it: a literal's sign is known, so the test is the other's.
fn signTest(c: *Checker, a: *const ast.Expr, b: *const ast.Expr, x: []const u8, y: []const u8, same: bool) ![]const u8 {
    const la = stripParens(a);
    const lb = stripParens(b);
    if (la.kind == .int) return c.print("{s} {s} 0", .{ y, if (la.kind.int.negative == same) "<" else ">" });
    if (lb.kind == .int) return c.print("{s} {s} 0", .{ x, if (lb.kind.int.negative == same) "<" else ">" });
    return c.print("({s} < 0) {s} ({s} < 0)", .{ x, if (same) "==" else "!=", y });
}

/// A fix that writes values more than once, as a square writes its base: each that holds a
/// call is bound first, by a `let` on the line before the statement, where that line runs
/// it once, as the place written did; elsewhere, as in a loop's condition, an `else if` or the
/// right of `&&`, `||` or `??`, the fix says so in words (design/expressions.md, `std::math`).
pub const Twice = struct {
    c: *Checker,
    /// What the fix replaces.
    e: *const ast.Expr,
    names: std.ArrayList([]const u8) = .empty,
    values: std.ArrayList([]const u8) = .empty,
    /// Each value, with its type and checked value where its producer knows them, which
    /// its `let` shows.
    args: std.ArrayList(Arg) = .empty,

    /// `x` as the fix writes it each time: the name it is bound to where it holds a call,
    /// else as written, in parentheses where it is more than a name, a path or a literal.
    pub fn of(t: *Twice, x: Arg) ![]const u8 {
        if (!hasCall(x.e)) return baseText(t.c, x.e);
        const name = try t.c.freshAvoiding("y", t.names.items);
        try t.names.append(t.c.arena, name);
        try t.values.append(t.c.arena, try t.c.text(x.e));
        try t.args.append(t.c.arena, x);
        return name;
    }

    /// The fix `edit`, with each value bound first, by a `let` typed here.
    pub fn fix(t: *Twice, edit: Checker.Edit) !Checker.Fix {
        const c = t.c;
        if (t.names.items.len == 0) return c.fixOf(edit);
        const at = lineBefore(c, t.e);
        // Where the statement starts, whose names the types are written with.
        const from = if (at) |a| a.start + @as(u32, @intCast(a.indent.len)) else t.e.start;
        var x = edit;
        x.typed = true;
        var lets: std.ArrayList(u8) = .empty;
        var lines: std.ArrayList(u8) = .empty;
        var values: std.ArrayList(u8) = .empty;
        for (t.names.items, t.values.items, t.args.items, 0..) |n, v, arg, k| {
            const sep = if (k == 0) "" else if (k + 1 == t.names.items.len) " and " else ", ";
            const typed = try typed_locals.binding(c, "let", n, arg.t orelse .err, v, arg.v, from);
            // An edit takes two imports; words alone don't say one. A type that needs
            // another stays unwritten.
            const b = if (typed.imports.len == 0 or (at != null and typed.importInto(&x))) typed.text else try c.print("let {s} = {s}", .{ n, v });
            try lets.print(c.arena, "{s}`{s}`", .{ sep, b });
            try values.print(c.arena, "{s}`{s}`", .{ sep, v });
            if (at) |a| try lines.print(c.arena, "{s}{s}\n", .{ a.indent, b });
        }
        if (at) |a| {
            const pieces = try c.arena.alloc(diag.Piece, 1);
            pieces[0] = .{ .start = a.start, .end = a.start, .text = lines.items };
            x.also = pieces;
            x.note = try c.print("{s}, with {s} on the line before, so {s} runs once", .{ edit.note, lets.items, values.items });
            return c.fixOf(x);
        }
        return .{ .text = try c.print("bind {s} first, {s}, where it runs once each time this does, and write `{s}` here: not on the line before, which would run it once where this part runs it again or not at all", .{ values.items, lets.items, edit.text }), .typed = true };
    }
};

/// Where a `let` goes on the line before the statement being checked, so that it runs
/// `target` once, as the statement did: the start of the statement's line, and its
/// indentation. Null where the statement doesn't start its line, or runs `target` more than
/// once, or maybe not at all, or after a call that a `let` before it would now follow.
pub fn lineBefore(c: *Checker, target: *const ast.Expr) ?struct { start: u32, indent: []const u8 } {
    const s = c.statement.current orelse return null;
    const start = stmtStart(s);
    const text = c.src.text;
    const line_start: u32 = if (std.mem.lastIndexOfScalar(u8, text[0..start], '\n')) |k| @intCast(k + 1) else 0;
    const indent = text[line_start..start];
    for (indent) |ch| if (ch != ' ' and ch != '\t') return null;
    var w: Where = .{ .target = target };
    switch (s) {
        .local, .assign, .ret, .expr, .panic, .debug_print => ast.walk(s, &w),
        .@"for" => |f| switch (f.header) {
            .range, .each => ast.walk(f.header, &w),
            else => return null,
        },
        else => return null,
    }
    if (!(w.found orelse false)) return null;
    return .{ .start = line_start, .indent = indent };
}

/// Finds `target` in a statement: whether it runs once each time the statement does, and
/// before any other call of the statement, so a `let` on the line before keeps when it runs.
const Where = struct {
    target: *const ast.Expr,
    /// Inside a part that may run more than once or not at all.
    depth: u32 = 0,
    /// A call has run before.
    called: bool = false,
    found: ?bool = null,

    pub fn expr(w: *Where, e: *const ast.Expr) void {
        if (w.found != null) return;
        if (e == w.target) {
            w.found = w.depth == 0 and !w.called;
            return;
        }
        switch (e.kind) {
            .binary => |b| if (b.op == .@"and" or b.op == .@"or" or b.op == .default) {
                w.expr(b.lhs);
                w.depth += 1;
                w.expr(b.rhs);
                w.depth -= 1;
                return;
            },
            .@"if" => |i| {
                w.expr(i.branches[0].cond);
                w.depth += 1;
                e.children(w);
                w.depth -= 1;
                return;
            },
            .match => |m| {
                w.expr(m.subject);
                w.depth += 1;
                e.children(w);
                w.depth -= 1;
                return;
            },
            .anon => {
                w.depth += 1;
                e.children(w);
                w.depth -= 1;
                return;
            },
            else => {},
        }
        e.children(w);
        if (w.found == null and isCallNode(e)) w.called = true;
    }
};

/// Whether `e` itself is a call, a number conversion, as `f64(n)`, not counted.
fn isCallNode(e: *const ast.Expr) bool {
    return switch (e.kind) {
        .call => |k| Type.fromName(k.callee.text) == null,
        .method_call, .spawn => true,
        .path_call => |p| !p.value,
        else => false,
    };
}
/// `max(a, b)` or `min(a, b)`, of any module or none, as `std::max` and `Math.max`: the
/// function is `std::math`'s, and of two whole numbers written out, the one it picks
/// (`math::max(1, 2)` supplies no type for its arguments).
fn minMax(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const max = std.ascii.findIgnoreCase(s.name, "max") != null;
    const name = if (max) "max" else "min";
    const message = try c.print("{s}: the {s} of two values is `math::{s}(a, b)`, of `std::math`", .{ try s.missing(c), if (max) "larger" else "smaller", name });
    // Two whole numbers written out: the one picked, written itself.
    if (s.args.len == 2) if (literalValue(s.args[0])) |x| if (literalValue(s.args[1])) |y| {
        try c.report(s.missingAt(), "unknown-function", message, try c.print("write `{s}`: of two literals, the {s} is known as the program compiles", .{ a.texts[if ((x < y) == max) 1 else 0], if (max) "larger" else "smaller" }));
        return true;
    };
    if (s.args.len == 1) if (c.table.list.itemsOf(a.types[0])) |item| {
        try reductions.oneSlice(c, s.e, s.missingAt(), "unknown-function", try s.missing(c), name, s.args[0], item);
        return true;
    };
    if (s.args.len != 2) {
        try c.report(s.missingAt(), "unknown-function", message, try c.print("write `math::{s}(a, b)`, with `import std::math` at the top of the file", .{name}));
        return true;
    }
    var fix = s.edit(try c.print("math::{s}({s}, {s})", .{ name, a.texts[0], a.texts[1] }));
    fix.import = "std::math";
    try c.reportEdit(s.missingAt(), "unknown-function", message, fix);
    return true;
}

/// `s`, a call of a function of `std::math` by another name or of another language's module,
/// as C's `fabs(x)`, Go's `math.Sqrt(x)` or JavaScript's `Math.sqrt(x)`: the `math::` call,
/// by `callFix`. And the names of a constant called, Go's `math.Inf(1)`, Go's
/// `math.IsInf(x, 1)`, and the functions not built, by their recipes.
fn otherName(c: *Checker, s: Shape) habits.Error!bool {
    if (try constantCall(c, s)) return true;
    // A bare name in capitals is a type's or a constant's, as `Floor(x)` is a struct's.
    if (s.form == .bare and (ast.isTypeShaped(s.name) or ast.isConstantName(s.name))) return false;
    const name = mathName(s.name) orelse return recipeCall(c, s, s.args, null, try s.missing(c), s.missingAt(), "unknown-function");
    const exact = std.mem.eql(u8, name, s.name);
    // `math.sqrt(x)`, of the module, is called with `::`: `moduleDot`'s error.
    if (exact and s.form == .dot and s.module != null and std.mem.eql(u8, c.file.modules.path(s.module.?), "std::math")) return false;
    const lead = if (exact and s.form == .bare)
        try c.print("there is no function `{s}` in this module, and `std::math` has one", .{name})
    else
        try c.print("{s}: it is `math::{s}`{s}", .{ try s.missing(c), name, if (s.module != null and std.mem.eql(u8, c.file.modules.path(s.module.?), "std::math")) "" else ", of `std::math`" });
    if (std.mem.eql(u8, name, "round") and s.args.len == 2) return roundDigits(c, s.args, lead, s.missingAt(), "unknown-function");
    // Zig's `math.rotl(u64, x, r)` names the type first; here `x` gives it.
    const args = if (isRotation(name) and s.args.len == 3 and Type.fromName(c.source(stripParens(s.args[0]))) != null) s.args[1..] else s.args;
    const f = try callFix(c, s.e, name, try argsOf(c, args));
    try c.reportFix(s.missingAt(), "unknown-function", try because(c, lead, f.why), f.fix);
    return true;
}

/// `lead`, then `why` where there is one.
fn because(c: *Checker, lead: []const u8, why: []const u8) ![]const u8 {
    if (why.len == 0) return lead;
    return c.print("{s}; {s}", .{ lead, why });
}

/// Go's `math.Inf(sign)` and `math.NaN()`, Python's `float("inf")`: a constant, called;
/// Go's `math.IsInf(x, sign)`: a test of one infinity is `==`. False for another call.
fn constantCall(c: *Checker, s: Shape) habits.Error!bool {
    const narrow = c.type_hint != null and c.type_hint.? == .f32;
    // Python's `float("inf")`: the text names the constant.
    if (s.form == .bare and std.mem.eql(u8, s.name, "float") and s.args.len == 1 and s.args[0].kind == .string) {
        const k = namedConstant(s.args[0].kind.string) orelse return false;
        try c.reportEdit(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), constantWay(k) }), .of(s.e, constantText(k, narrow)));
        return true;
    }
    if (s.form == .bare) return false;
    if (habits.eqlLoose(s.name, "inf") and s.args.len <= 1) {
        const sign: ?bool = if (s.args.len == 0) false else switch (stripParens(s.args[0]).kind) {
            .int => |n| n.negative,
            .float => |n| n.negative,
            else => null,
        };
        for (s.args) |a| if (!needsContext(a)) try c.argAlone(a);
        const message = try c.print("{s}: {s}", .{ try s.missing(c), constantWay(.inf) });
        if (sign) |below| {
            try c.reportEdit(s.missingAt(), "unknown-function", message, .of(s.e, constantText(if (below) .neg_inf else .inf, narrow)));
        } else try c.report(s.missingAt(), "unknown-function", message, "write `f64.INF` where the sign isn't below 0, else `-f64.INF`");
        return true;
    }
    if (habits.eqlLoose(s.name, "nan") and s.args.len == 0) {
        try c.reportEdit(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), constantWay(.nan) }), .of(s.e, constantText(.nan, narrow)));
        return true;
    }
    if (habits.eqlLoose(s.name, "isinf") and s.args.len == 2) {
        const x = try argOf(c, s.args[0]);
        const sign: ?i2 = switch (stripParens(s.args[1]).kind) {
            .int => |n| if (n.magnitude == 0) 0 else if (n.negative) -1 else 1,
            else => null,
        };
        if (!needsContext(s.args[1])) try c.argAlone(s.args[1]);
        const message = try c.print("{s}: an infinity of one sign is tested with `==`, `x == f64.INF` or `x == -f64.INF`, and of either with `math::is_inf(x)`", .{try s.missing(c)});
        const xt = x.t orelse Type.f64;
        const v = try operandText(c, x.e);
        const fix: Checker.Fix = if (sign) |k| switch (k) {
            0 => (try callFix(c, s.e, "is_inf", &.{x})).fix,
            else => try c.fixOf(.of(s.e, try c.print("{s} == {s}", .{ v, constantText(if (k < 0) .neg_inf else .inf, xt == .f32) }))),
        } else .{ .text = try c.print("write `{s} == f64.INF` for a sign above 0, `{s} == -f64.INF` below, and `math::is_inf({s})` for 0", .{ v, v, c.source(x.e) }) };
        try c.reportFix(s.missingAt(), "unknown-function", message, fix);
        return true;
    }
    return false;
}

const Constant = enum { inf, neg_inf, nan };

/// The constant text such as Python's `float(…)` takes names, as `"inf"` or `"-Infinity"`.
fn namedConstant(text: []const u8) ?Constant {
    const neg = std.mem.startsWith(u8, text, "-");
    const rest = if (neg or std.mem.startsWith(u8, text, "+")) text[1..] else text;
    if (std.ascii.eqlIgnoreCase(rest, "inf") or std.ascii.eqlIgnoreCase(rest, "infinity")) return if (neg) .neg_inf else .inf;
    if (std.ascii.eqlIgnoreCase(rest, "nan")) return .nan;
    return null;
}

/// How the message says constant `k` is written.
fn constantWay(k: Constant) []const u8 {
    return switch (k) {
        .inf, .neg_inf => "an infinity is the constant `f64.INF`, and `-f64.INF` below zero",
        .nan => "a NaN is the constant `f64.NAN`",
    };
}

/// Constant `k`, or with `narrow`, an `f32`'s.
fn constantText(k: Constant, narrow: bool) []const u8 {
    return switch (k) {
        .inf => if (narrow) "f32.INF" else "f64.INF",
        .neg_inf => if (narrow) "-f32.INF" else "-f64.INF",
        .nan => if (narrow) "f32.NAN" else "f64.NAN",
    };
}

/// Python's `round(x, 2)`, rounding to digits: printed, `${x:.2}`; as a value,
/// `math::round(x * 100.0) / 100.0`.
fn roundDigits(c: *Checker, args: []const *ast.Expr, lead: []const u8, at: u32, code: []const u8) !bool {
    for (args) |a| if (!needsContext(a)) try c.argAlone(a);
    const x = try baseText(c, args[0]);
    const digits = c.source(args[1]);
    const scale: ?[]const u8 = if (wholeLiteral(args[1])) |k| (if (k <= 15) try c.print("1{s}.0", .{"000000000000000"[0..k]}) else null) else null;
    const value = if (scale) |s| try c.print("`math::round({s} * {s}) / {s}`", .{ x, s, s }) else try c.print("`math::round({s} * s) / s`, with `s` 10 to the power {s}, as an `f64`", .{ x, digits });
    const shown = if (wholeLiteral(args[1]) != null) digits else "2";
    try c.report(at, code, try c.print("{s}: `math::round` rounds to a whole number, and takes no count of digits", .{lead}), try c.print("to print it to {s} digits, write `${{{s}:.{s}}}`; for the value, {s}{s}", .{ digits, c.source(args[0]), shown, value, try c.file.importIt(c.arena, c.file.modules.find("std::math").?) }));
    return true;
}

/// A function on numbers that isn't built, as Rust's `x.fract()`, called with `args` (the
/// value it is called on first) or on `on`, reported with its recipe in what is built.
/// False for another name.
fn recipeCall(c: *Checker, s: Shape, args: []const *ast.Expr, on: ?Arg, lead: []const u8, at: u32, code: []const u8) !bool {
    const Recipe = enum { fract, signum, degrees, radians };
    const name = s.name;
    const r: Recipe = if (habits.eqlLoose(name, "fract")) .fract else if (habits.eqlLoose(name, "signum") or habits.eqlLoose(name, "sign")) .signum else if (habits.eqlLoose(name, "todegrees") or habits.eqlLoose(name, "degrees")) .degrees else if (habits.eqlLoose(name, "toradians") or habits.eqlLoose(name, "radians")) .radians else return false;
    // Bare, only the names no program's own function would have: GLSL's `fract(x)`, not
    // `sign(x)` or `degrees(x)`, which may be a helper not yet declared.
    if (s.form == .bare and on == null and !(std.mem.eql(u8, name, "fract") or std.mem.eql(u8, name, "signum"))) return false;
    const given = (if (on != null) @as(usize, 1) else 0) + args.len;
    if (given != 1) return false;
    const x: Arg = on orelse try argOf(c, args[0]);
    if (x.t != null and (x.t.? == .err or !x.t.?.isFloat())) return false;
    const message = try because(c, lead, try c.print("`{s}` is not built, and is written with what is", .{name}));
    var twice: Twice = .{ .c = c, .e = s.e };
    const v = try twice.of(x);
    // `math::PI` is an `f64`.
    const f64_only = x.t == null or x.t.? == .f64;
    switch (r) {
        .fract => {
            var edit: Checker.Edit = .of(s.e, try c.print("{s} - math::trunc({s})", .{ v, v }));
            edit.import = "std::math";
            try c.reportFix(at, code, message, try twice.fix(edit));
        },
        .signum => try c.report(at, code, message, try c.print("write an `if`: `if {s} > 0.0 {{ 1.0 }} else if {s} < 0.0 {{ -1.0 }} else {{ {s} }}`, which gives a zero and a NaN back", .{ v, v, v })),
        .degrees, .radians => {
            var edit: Checker.Edit = .of(s.e, try c.print("{s} * ({s})", .{ v, if (r == .degrees) "180.0 / math::PI" else "math::PI / 180.0" }));
            edit.import = "std::math";
            edit.product = true;
            const fix = if (f64_only) try twice.fix(edit) else Checker.Fix{ .text = try c.print("write `{s} * f32({s})`", .{ v, if (r == .degrees) "180.0 / math::PI" else "math::PI / 180.0" }) };
            try c.reportFix(at, code, message, fix);
        },
    }
    return true;
}

/// Rust's `f64::sqrt(x)` and `i64::abs(n)`: a function on numbers is `std::math`'s.
fn typePath(c: *Checker, s: Shape) habits.Error!bool {
    if (s.form != .path) return false;
    const name = mathName(s.name) orelse return false;
    const f = try callFix(c, s.e, name, try argsOf(c, s.args));
    const lead = try c.print("`::` follows a module, and `{s}` is a type: a function on numbers is `std::math`'s, as `math::{s}`", .{ s.qualifier, name });
    try c.reportFix(s.name_at - 2, "type-path", try because(c, lead, f.why), f.fix);
    return true;
}

/// `x.sqrt()` on a number, Rust's `x.powi(2)`, `x.ln()` and `x.is_infinite()`: the
/// `math::` call, by `callFix`; and the functions not built, by their recipes.
fn numberMethod(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    const call = e.kind.method_call;
    if (!t.isNumber() or c.findFn(call.name.text) != null) return false;
    const lead = try c.print("`{s}` is {f}, which has no functions attached to it: a struct, an enum and the types of `std` do", .{ try c.text(call.object), diag.an(try c.tn(t)) });
    const name = mathName(call.name.text) orelse {
        const s: Shape = .{ .form = .dot, .qualifier = "", .name = call.name.text, .args = call.args, .e = e, .at = e.start, .name_at = call.name.start, .module = null };
        return recipeCall(c, s, call.args, .{ .e = call.object, .t = t }, lead, call.name.start, "no-function");
    };
    if (std.mem.eql(u8, name, "round") and call.args.len == 1) {
        const all = try std.mem.concat(c.arena, *ast.Expr, &.{ &.{call.object}, call.args });
        return roundDigits(c, all, lead, call.name.start, "no-function");
    }
    const args = try c.arena.alloc(Arg, call.args.len + 1);
    args[0] = .{ .e = call.object, .t = t };
    for (call.args, args[1..]) |a, *x| x.* = try argOf(c, a);
    const f = try callFix(c, e, name, args);
    try c.reportFix(call.name.start, "no-function", try because(c, lead, f.why), f.fix);
    return true;
}

/// A call of a function of `std::math` given what another language passes it: a power of
/// 2, `math::pow(x, 2.0)`, which is `x * x`; Python's `math.log(x, b)` and
/// `round(x, 2)`; `math::max(xs)` of a list, `xs.max()`.
fn mathArgs(c: *Checker, a: habits.Args) habits.Error!bool {
    const name = a.sig.short;
    const n = a.args.len;
    if (std.mem.eql(u8, name, "pow") and n == 2 and wholeLiteral(a.args[1]) == 2) {
        const f = try square(c, a.e, try argOf(c, a.args[0]));
        try c.reportFix(a.e.start, "square", try c.print("`math::pow` of 2 doesn't compile: {s}", .{f.why}), f.fix);
        return true;
    }
    if (std.mem.eql(u8, name, "log") and n == 2) {
        const f = try callFix(c, a.e, "log", try argsOf(c, a.args));
        try c.reportFix(a.e.start, "argument-count", try c.print("`math::log` takes 1 value, but is given 2: {s}", .{f.why}), f.fix);
        return true;
    }
    if (std.mem.eql(u8, name, "round") and n == 2) return roundDigits(c, a.args, "`math::round` takes 1 value, but is given 2", a.e.start, "argument-count");
    if ((std.mem.eql(u8, name, "max") or std.mem.eql(u8, name, "min")) and n == 1) {
        const t = try c.argAloneType(a.args[0]);
        const message = try c.print("`math::{s}` takes 2 values, but is given 1", .{name});
        if (c.table.list.itemsOf(t)) |item| {
            try reductions.oneSlice(c, a.e, a.e.start, "argument-count", message, name, a.args[0], item);
        } else try c.report(a.e.start, "argument-count", message, try c.print("write `math::{s}(a, b)`", .{name}));
        return true;
    }
    return false;
}

/// Reports an argument of a call `e` of `sig`, a function of `std::math`'s library, that is
/// a number other than the `f64` it takes, `args[k]` of type `t`: the fix of the whole call, by
/// `callFix`. `done` holds the arguments before it, checked; those after it are checked
/// here.
pub fn mismatch(c: *Checker, e: *const ast.Expr, sig: anytype, args: []const *ast.Expr, done: []const *C.Expr, k: usize, t: Type) !void {
    if (t.isVector()) {
        for (args[k + 1 ..]) |a| try c.argAlone(a);
        return vectorArg(c, e, sig.short, args, k, t);
    }
    const xs = try c.arena.alloc(Arg, args.len);
    for (args, xs, 0..) |a, *x, n| x.* = if (n < k)
        (if (needsContext(a)) Arg{ .e = a, .t = null } else Arg{ .e = a, .t = done[n].type })
    else if (n == k) Arg{ .e = a, .t = t } else try argOf(c, a);
    const f = try callFix(c, e, sig.short, xs);
    const lead = try c.print("`math::{s}` takes an `f64` for `{s}`, but this is {f}", .{ sig.short, sig.params[k].name, diag.an(try c.tn(t)) });
    try c.reportFix(args[k].start, "type-mismatch", try because(c, lead, f.why), f.fix);
}

/// Reports `e`, a call of `std::math`'s function `name` given `args`, of which `args[k]` is
/// of `t`, a vector: a function lane by lane is `std::simd`'s, `simd::sqrt(v)`, or a loop
/// over the lanes (`simd.laneFix`).
fn vectorArg(c: *Checker, e: *const ast.Expr, name: []const u8, args: []const *ast.Expr, k: usize, t: Type) !void {
    const texts = try c.arena.alloc([]const u8, args.len);
    for (args, texts) |x, *s| s.* = c.source(x);
    const f = try @import("simd.zig").laneFix(c, e, name, t, texts);
    try c.reportFix(args[k].start, "type-mismatch", try c.print("`math::{s}` works on one number, and `{s}` is {f}; {s}", .{ name, c.source(args[k]), diag.an(try c.tn(t)), f.why }), f.fix);
}

/// Reports a call `e` of `sig`, a generic function of `std::math`, given `args`, checked as
/// `out`, where a type argument of `type_args` is a number its numeric constraints don't
/// admit: `math::sqrt(n)` of an integer, `math::abs(n)` of an unsigned one,
/// `math::checked_add(a, b)` of floats. The fix of the whole call, by `callFix`, at the
/// first argument that gives it. Returns whether it reported.
pub fn unmet(c: *Checker, e: *const ast.Expr, sig: anytype, args: []const *ast.Expr, out: []const *C.Expr, type_args: []const Type) !bool {
    for (sig.type_params, type_args) |p, a| {
        if (a.isVector()) {
            const k = for (sig.params, args, out, 0..) |q, x, v, n| {
                if (q.type == p and !needsContext(x) and v.type == a) break n;
            } else 0;
            try vectorArg(c, e, sig.short, args, k, a);
            return true;
        }
        const s = numeric.setOf(c.table.types(), p);
        if (s.count() == 0 or !a.isNumber() or numeric.admits(s, a)) continue;
        const k = for (sig.params, args, 0..) |q, x, n| {
            if (q.type == p and !needsContext(x)) break n;
        } else 0;
        const xs = try c.arena.alloc(Arg, args.len);
        for (args, out, xs) |x, v, *o| o.* = .{ .e = x, .t = if (needsContext(x)) null else v.type };
        const f = try callFix(c, e, sig.short, xs);
        const kind = if (s.contains(.float)) "a float, `f32` or `f64`," else if (s.contains(.integer)) "an integer" else "a signed integer or a float";
        const lead = try c.print("`math::{s}` takes {s} for `{s}`, but this is {f}", .{ sig.short, kind, sig.params[k].name, diag.an(try c.tn(a)) });
        try c.reportFix(args[k].start, "unmet-constraint", try because(c, lead, f.why), f.fix);
        return true;
    }
    return false;
}

/// What another language's constant of numbers is here: its text, and how the message says
/// it is written.
const Named = struct { text: []const u8, way: []const u8, import: ?[]const u8 = null };

/// Another language's spelling of a constant of numbers, `name`, bare or after
/// `qualifier`, as C's `M_PI` and `HUGE_VAL`, JavaScript's `Math.PI`, `Infinity` and
/// `Number.EPSILON`, Go's `math.Pi`, Python's `math.inf` and Rust's `f64::NEG_INFINITY`:
/// `math::PI`, `f64.INF` and the rest, an `f32`'s where one is wanted (design/expressions.md,
/// `std::math`). Null for another name.
pub fn namedConstantOf(c: *Checker, qualifier: []const u8, name: []const u8) !?Named {
    const bare = qualifier.len == 0;
    const narrow = c.type_hint != null and c.type_hint.? == .f32;
    const known = bare or isOneOf(qualifier, &.{ "math", "Math", "Number", "f64", "f32", "consts", "std::math", "f64::consts", "std::f64::consts" });
    if (!known) return null;
    const loose = struct {
        fn is(n: []const u8, words: []const []const u8) bool {
            for (words) |w| if (habits.eqlLoose(n, w)) return true;
            return false;
        }
    }.is;
    const pi = if (bare) std.mem.eql(u8, name, "M_PI") else loose(name, &.{"pi"});
    if (pi) return .{ .text = if (narrow) "f32(math::PI)" else "math::PI", .way = "pi is the constant `math::PI`, of `std::math`", .import = "std::math" };
    const e = if (bare) std.mem.eql(u8, name, "M_E") else std.mem.eql(u8, name, "E");
    if (e) return .{ .text = if (narrow) "f32(math::exp(1.0))" else "math::exp(1.0)", .way = "Euler's number is `math::exp(1.0)`, as `std::math` has no constant for it: a constant `E` would read as a type's name", .import = "std::math" };
    const k: ?Constant = if (bare)
        (if (isOneOf(name, &.{ "HUGE_VAL", "Infinity" })) .inf else if (std.mem.eql(u8, name, "NaN")) .nan else null)
    else if (loose(name, &.{ "inf", "infinity", "positiveinfinity" })) .inf else if (loose(name, &.{ "neginfinity", "negativeinfinity" })) .neg_inf else if (loose(name, &.{"nan"})) .nan else null;
    if (k) |x| return .{ .text = constantText(x, narrow), .way = constantWay(x) };
    if (std.mem.eql(u8, name, "EPSILON")) return .{ .text = if (narrow) "f32.EPSILON" else "f64.EPSILON", .way = "the gap above 1.0 is the constant `f64.EPSILON`" };
    if (bare) return null;
    if (habits.eqlLoose(name, "minpositive")) return .{ .text = if (narrow) "f32(1.1754943508222875e-38)" else "2.2250738585072014e-308", .way = "the smallest positive normal `f64` is `2.2250738585072014e-308`, a number, as no constant is built" };
    if (habits.eqlLoose(name, "maxvalue")) return .{ .text = if (narrow) "f32.MAX" else "f64.MAX", .way = "the largest finite `f64` is the constant `f64.MAX`" };
    return null;
}

/// Reports `q.name` or `q::name`, another language's constant of numbers, written in the
/// bytes `start..end`, at `at`, with its fix (see `namedConstantOf`). Returns whether it did.
pub fn constantHabit(c: *Checker, start: u32, end: u32, at: u32, qualifier: []const u8, name: []const u8) !bool {
    const k = try namedConstantOf(c, qualifier, name) orelse return false;
    try c.reportEdit(at, "unknown-name", try c.print("there is no `{s}`: {s}", .{ c.src.text[start..end], k.way }), .{ .start = start, .end = end, .text = k.text, .import = k.import });
    return true;
}

/// Reports `f64.parse("inf")`, `e`, of the literal `text`, which is always null, as the
/// writer meant the constant: where `??` follows it, the `a ?? b` is the constant, and where
/// an `f64` is wanted, as the value of a `let x: f64` or of a `return` of an `f64`, the call
/// is. Anywhere else it tests the parser, and is left alone. Returns whether it reported.
pub fn parseConstant(c: *Checker, e: *const ast.Expr, text: *const ast.Expr) !bool {
    if (stripParens(text).kind != .string) return false;
    const k = namedConstant(stripParens(text).kind.string) orelse return false;
    const replaced: *const ast.Expr = replaced: {
        if (c.statement.defaulted) |d| if (stripParens(d.e.kind.binary.lhs) == e) break :replaced d.e;
        const s = c.statement.current orelse return false;
        if (c.statement.value != e) return false;
        const wanted = switch (s) {
            .local => |l| l.type_name != null and std.mem.eql(u8, l.type_name.?.text, "f64"),
            .ret => c.sig != null and c.sig.?.ret != null and c.sig.?.ret.? == .f64,
            else => false,
        };
        if (!wanted) return false;
        break :replaced e;
    };
    try c.reportEdit(e.start, "parse-constant", try c.print("`{s}` is always null: `f64.parse` reads digits only, and {s}", .{ c.source(e), constantWay(k) }), .of(replaced, constantText(k, false)));
    return true;
}

test mathName {
    const t = std.testing;
    try t.expectEqualStrings("sqrt", mathName("sqrt").?);
    try t.expectEqualStrings("sqrt", mathName("Sqrt").?);
    try t.expectEqualStrings("is_nan", mathName("IsNaN").?);
    try t.expectEqualStrings("is_nan", mathName("isnan").?);
    try t.expectEqualStrings("is_inf", mathName("is_infinite").?);
    try t.expectEqualStrings("sqrt", mathName("sqrtf").?);
    try t.expectEqualStrings("abs", mathName("fabsf").?);
    try t.expectEqualStrings("log", mathName("ln").?);
    try t.expectEqualStrings("fma", mathName("mul_add").?);
    try t.expect(mathName("len") == null);
    try t.expect(mathName("inf") == null);
}
