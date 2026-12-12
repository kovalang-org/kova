//! Numeric constraints (design/expressions.md, Numeric constraints): `std::Number`,
//! `std::Integer`, `std::Float` and `std::Signed`, which only the built-in numbers meet.
//! A type parameter under one is plain data, never a parameter's type and no interface,
//! and gets the operators its constraints grant (`granted`), its type's constants
//! (`C.TypeConst`), and number literals each type the constraints admit holds
//! (`literal`). The body is checked once, on the type parameter; each operator, literal and
//! constant is its type argument's in an instance (`instances.zig`), so an integer's `+`
//! is checked and a float's IEEE.

const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const TypeInfo = @import("types.zig").TypeInfo;

pub const Numeric = enum {
    number,
    integer,
    float,
    signed,

    pub fn name(n: Numeric) []const u8 {
        return switch (n) {
            .number => "std::Number",
            .integer => "std::Integer",
            .float => "std::Float",
            .signed => "std::Signed",
        };
    }

    pub fn of(text: []const u8) ?Numeric {
        for (std.enums.values(Numeric)) |n| if (std.mem.eql(u8, text, n.name())) return n;
        return null;
    }

    /// The one another language's name for a numeric constraint means, with or without
    /// `std::` before it, or the name without `std::`: Rust's `Num` and `PrimInt`, Swift's
    /// `Numeric`, `BinaryInteger` and `FloatingPoint`, Go's `constraints.Integer`. `std::Number`
    /// itself is none.
    pub fn habit(text: []const u8) ?Numeric {
        const bare = if (std.mem.lastIndexOf(u8, text, "::")) |k| text[k + 2 ..] else text;
        const names = [_]struct { []const u8, Numeric }{
            .{ "Number", .number },    .{ "Num", .number },           .{ "Numeric", .number },   .{ "Integer", .integer },
            .{ "Int", .integer },      .{ "PrimInt", .integer },      .{ "Integral", .integer }, .{ "BinaryInteger", .integer },
            .{ "Unsigned", .integer }, .{ "Float", .float },          .{ "Real", .float },       .{ "FloatingPoint", .float },
            .{ "Signed", .signed },    .{ "SignedNumeric", .signed },
        };
        for (names) |n| if (std.mem.eql(u8, bare, n[0]) and of(text) == null) return n[1];
        return null;
    }

    /// Whether the built-in number `t` meets it: See design/expressions.md, Numeric constraints.
    pub fn meets(n: Numeric, t: Type) bool {
        return switch (n) {
            .number => t.isNumber(),
            .integer => t.isInt(),
            .float => t.isFloat(),
            .signed => t.isSigned() or t.isFloat(),
        };
    }
};

pub const Set = std.EnumSet(Numeric);

/// Whether the built-in number `t` meets every constraint of `s`.
pub fn admits(s: Set, t: Type) bool {
    for (std.enums.values(Numeric)) |n| if (s.contains(n) and !n.meets(t)) return false;
    return t.isNumber();
}

/// The numeric constraints on `t`, a bare type parameter; empty for any other type.
pub fn setOf(types: []const TypeInfo, t: Type) Set {
    const i = t.namedIndex() orelse return .empty;
    return if (infoAt(types, i).param) infoAt(types, i).numeric else .empty;
}

/// `s` with what another of it extends removed: `std::Number` beside any other, which each
/// extends, and `std::Signed` beside `std::Float`, which extends it. What a fix writes.
pub fn reduced(s: Set) Set {
    var r = s;
    if (s.count() > 1) r.remove(.number);
    if (s.contains(.float)) r.remove(.signed);
    return r;
}

/// The fix that adds `n` to the constraints `s` of `p`, saying `why`: `add std::Signed, as
/// in T: std::Integer & std::Signed`, or, where `n` extends one of them, `constrain T by
/// std::Signed in place of std::Number`.
fn addFix(c: *Checker, s: Set, n: Numeric, p: []const u8, why: []const u8) ![]const u8 {
    var to = s;
    to.insert(n);
    to = reduced(to);
    if (to.supersetOf(s)) return c.print("add `{s}`, as in `{s}: {s}`: {s}", .{ n.name(), p, try spelled(c, to), why });
    return c.print("constrain `{s}` by `{s}` in place of `{s}`: {s}", .{ p, try spelled(c, to), try spelled(c, s), why });
}

/// The constraints `s`, which admit floats, as a fix writes them for integers alone:
/// `std::Integer`, and `std::Integer & std::Signed` of `std::Signed`.
pub fn integerOf(c: *Checker, s: Set) ![]const u8 {
    var to = s;
    to.insert(.integer);
    return spelled(c, reduced(to));
}

/// `s` as written after a type parameter's `:`, as `std::Integer & std::Signed`.
pub fn spelled(c: *Checker, s: Set) ![]const u8 {
    return spelledIn(c.arena, s);
}

fn spelledIn(arena: std.mem.Allocator, s: Set) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (std.enums.values(Numeric)) |n| if (s.contains(n)) try out.print(arena, "{s}{s}", .{ if (out.items.len > 0) " & " else "", n.name() });
    return out.items;
}

/// The fix where `std::Hash` is wanted of `p`, a type parameter under the numeric
/// constraints `s`, which admit a float, which has none: `std::Integer`, which extends it,
/// in place of what admits floats; under `std::Float`, an integer key the caller computes.
pub fn hashFix(diags: *diag.List, s: Set, p: []const u8) ![]const u8 {
    if (s.contains(.float)) return diags.print("`{s}` under `std::Float` is a float, which has no `std::Hash`, as it isn't equal to itself when it is NaN: key by an integer that counts what the float measures, computed in the caller, where the type is known", .{p});
    var to = s;
    to.remove(.number);
    to.insert(.integer);
    return diags.print("constrain `{s}` by `{s}` in place of `{s}`: `std::Integer` extends `std::Hash`, which a float has none of, as it isn't equal to itself when it is NaN", .{ p, try spelledIn(diags.arena, to), try spelledIn(diags.arena, s) });
}

/// What a numeric constraint grants a body, besides `==` and the order of `std::Equality`
/// and `std::Order`, which each extends through `std::Number`. A constraint grants what
/// every type it admits does with one meaning: `std::Signed` and
/// `std::Float` extend `std::Number`, and `std::Float` extends `std::Signed`.
pub const Grant = enum {
    /// `+`, `-`, `*` and their assignments: every numeric constraint.
    arithmetic,
    /// `/`, `%` and theirs: `std::Integer` and `std::Float`, whose instances all mean one
    /// thing by them.
    divide,
    /// `T(x)`, and a `T` converted to a number type, `f64(x)`: `std::Integer` and
    /// `std::Float`, whose every instance converts as its type does.
    convert,
    /// `T.MAX`: `std::Integer` and `std::Float`.
    max,
    /// The bitwise operators, shifts, `+%`, `-%`, `*%` and `~`: `std::Integer`.
    bits,
    /// `T.MIN`, `T.checked(x)` and `T.wrap(x)`: `std::Integer`.
    integer,
    /// `T.INF`, `T.NAN` and `T.EPSILON`: `std::Float`.
    float,
    /// Unary `-`: `std::Signed` and `std::Float`.
    negate,

    /// What needs it of the binary operators: none for a comparison or `&&` and `||`.
    pub fn ofOp(op: ast.BinOp) ?Grant {
        return switch (op) {
            .add, .sub, .mul => .arithmetic,
            .div, .rem => .divide,
            .add_wrap, .sub_wrap, .mul_wrap, .bit_and, .bit_or, .bit_xor, .shl, .shr => .bits,
            else => null,
        };
    }

    /// What needs `T.name`, a constant of a number type, and which.
    pub fn ofConstant(name: []const u8) ?struct { Grant, C.TypeConst } {
        const all = [_]struct { []const u8, Grant, C.TypeConst }{
            .{ "MIN", .integer, .min }, .{ "MAX", .max, .max },           .{ "INF", .float, .inf },
            .{ "NAN", .float, .nan },   .{ "EPSILON", .float, .epsilon },
        };
        for (all) |k| if (std.mem.eql(u8, k[0], name)) return .{ k[1], k[2] };
        return null;
    }
};

/// Whether `t` is an integer type, or a type parameter under `std::Integer`, whose every
/// instance is one: what counts a range and converts to an index.
pub fn isInt(types: []const TypeInfo, t: Type) bool {
    return t.isInt() or granted(setOf(types, t), .integer);
}

pub fn granted(s: Set, g: Grant) bool {
    return switch (g) {
        .arithmetic => s.count() > 0,
        .divide, .convert, .max => s.contains(.integer) or s.contains(.float),
        .bits, .integer => s.contains(.integer),
        .float => s.contains(.float),
        .negate => s.contains(.signed) or s.contains(.float),
    };
}

/// Reports `what`, at `at`, on `x` where it is an operator's operand, of the type
/// parameter `t`, which needs `g` and isn't granted it: the error names the constraint
/// that grants it. Returns false when it reported.
pub fn grantOk(c: *Checker, g: Grant, what: []const u8, at: u32, x: ?[]const u8, t: Type) !bool {
    const s = setOf(c.table.types(), t);
    if (granted(s, g)) return true;
    const p = try c.tn(t);
    const now = try spelled(c, s);
    const why: []const u8 = if (s.count() == 0)
        "a body can move or drop a value of a type parameter, and use what its constraints grant"
    else switch (g) {
        .divide => if (s.contains(.number))
            "`std::Number` has no `/` and `%`, which drop the fraction for an integer and keep it for a float, so the line would mean two things by its caller"
        else
            try c.print("`{s}` admits integers and floats, which `/` and `%` treat two ways", .{now}),
        .convert => try c.print("`{s}` has no `{s}(x)`, which panics for an integer that can't hold `x` and rounds for a float, so the line would mean two things by its caller", .{ now, p }),
        .max => try c.print("`{s}` has no `{s}.MAX`, where a running minimum starts for an integer, as a float's starts at `{s}.INF`", .{ now, p, p }),
        .bits => try c.print("{s} works on integers only, and `{s}` admits {s}", .{ what, now, if (s.contains(.float)) "floats only" else "floats" }),
        .integer => try c.print("{s} is an integer type's, and `{s}` admits {s}", .{ what, now, if (s.contains(.float)) "floats only" else "floats" }),
        .float => try c.print("{s} is a float type's, and `{s}` admits integers", .{ what, now }),
        // `std::Number` or `std::Integer`, which admit them.
        .negate => try c.print("`{s}` admits the unsigned integers, for which `-` would be wrong for every value but zero", .{now}),
        // Every numeric constraint grants it.
        .arithmetic => unreachable,
    };
    const message = if (x) |operand|
        try c.print("{s} can't work on `{s}`, {f}: {s}", .{ what, operand, diag.an(p), why })
    else
        try c.print("{s} isn't granted to `{s}`; {s}", .{ what, p, why });
    const instead = if (s.count() > 0) try c.print(" in place of `{s}`", .{now}) else "";
    const fix = switch (g) {
        .arithmetic => try c.print("constrain `{s}` by `std::Number`, as in `{s}: std::Number` where `{s}` is declared: it grants `+`, `-` and `*`", .{ p, p, p }),
        .divide, .convert, .max => try c.print("constrain `{s}` by `{s}` or `std::Float`{s}, as in `{s}: std::Float`: each grants `/`, `%`, `{s}(x)` and `{s}.MAX`", .{ p, try integerOf(c, s), instead, p, p, p }),
        .bits => try c.print("constrain `{s}` by `std::Integer`{s}, as in `{s}: std::Integer`: it grants the bitwise operators, the shifts, `+%`, `-%` and `*%`", .{ p, instead, p }),
        .integer => try c.print("constrain `{s}` by `std::Integer`{s}, as in `{s}: std::Integer`: it grants `{s}.MIN`, `{s}.checked(x)` and `{s}.wrap(x)`", .{ p, instead, p, p, p, p }),
        .float => try c.print("constrain `{s}` by `std::Float`{s}, as in `{s}: std::Float`: it grants `{s}.INF`, `{s}.NAN` and `{s}.EPSILON`", .{ p, instead, p, p, p, p }),
        .negate => if (s.count() == 0)
            try c.print("constrain `{s}` by `std::Signed`, as in `{s}: std::Signed`: it grants `-x`", .{ p, p })
        else
            try addFix(c, s, .signed, p, "it grants `-x`"),
    };
    try c.report(at, "type-parameter", message, fix);
    return false;
}

/// The checked number literal `e`, an `int` or a `float`, where `w`, a type parameter
/// under the numeric constraints `s`, is wanted: of `w` where every type `s` admits holds
/// it (an integer literal each integer type in range, any float rounded), else its error,
/// whose fix converts a value with a type, `T(u32(200))`. A float literal is kept rounded
/// to each float type (`C.Expr.Kind.param_float`).
pub fn literal(c: *Checker, e: *const ast.Expr, w: Type, s: Set) !*C.Expr {
    const p = try c.tn(w);
    const now = try spelled(c, s);
    const x = try c.text(e);
    // The integer type it would be converted from in a fix, and the integer types `s` admits.
    switch (e.kind) {
        .int => |lit| {
            const v: i128 = if (lit.negative) -@as(i128, lit.magnitude) else lit.magnitude;
            // The narrowest admitted integer type that can't hold it.
            const short = for (Type.integers) |t| {
                if (admits(s, t) and (v < t.min() or v > t.max())) break t;
            } else return c.new(w, .{ .int = v });
            const from = @import("exprs.zig").widerType(if (v < 0) .i32 else .u32, v, v) orelse (if (v < 0) Type.i64 else Type.u64);
            // A negative literal among unsigned types: what they hold is the mistake.
            if (v < 0 and v >= -128 and !s.contains(.signed)) {
                try c.report(e.start, "literal-range", try c.print("`{s}` doesn't fit every type `{s}` admits: `{s}`, given for `{s}`, holds {d} to {d}", .{ x, now, try c.tn(short), p, short.min(), short.max() }), try addFix(c, s, .signed, p, "its types each hold -128 to 127"));
                return c.err_expr;
            }
            try c.report(e.start, "literal-range", try c.print("`{s}` doesn't fit every type `{s}` admits: `{s}`, given for `{s}`, holds {d} to {d}", .{ x, now, try c.tn(short), p, short.min(), short.max() }), try convertFix(c, s, p, try c.print("{s}({s})", .{ try c.tn(from), x })));
            return c.err_expr;
        },
        .float => |lit| {
            if (!s.contains(.float)) {
                try c.report(e.start, "type-mismatch", try c.print("`{s}` is a float, and `{s}` under `{s}` may be an integer", .{ x, p, now }), try c.print("constrain `{s}` by `std::Float`{s}, whose every type holds a float literal", .{ p, if (s.count() > 0) try c.print(" in place of `{s}`", .{now}) else "" }));
                return c.err_expr;
            }
            const x64 = std.fmt.parseFloat(f64, lit.digits) catch unreachable;
            const x32: f64 = std.fmt.parseFloat(f32, lit.digits) catch unreachable;
            if (std.math.isInf(x64) or std.math.isInf(x32)) {
                const holds = if (std.math.isInf(x64)) "`f64`, which holds about -1.8e308 to 1.8e308" else "`f32`, which holds about -3.4e38 to 3.4e38";
                try c.report(e.start, "literal-range", try c.print("`{s}` doesn't fit every type `{s}` admits: {s}", .{ x, now, holds }), if (std.math.isInf(x64)) "the largest type is `f64`" else try convertFix(c, s, p, try c.print("f64({s})", .{x})));
                return c.err_expr;
            }
            const sign: f64 = if (lit.negative) -1 else 1;
            return c.new(w, .{ .param_float = .{ .f64 = sign * x64, .f32 = sign * x32 } });
        },
        else => unreachable,
    }
}

/// The fix of a literal past what the constraints `s` of type parameter `p` admit:
/// `T(typed)`, a value with a type converted, which a body under `std::Integer` or
/// `std::Float` has.
pub fn convertFix(c: *Checker, s: Set, p: []const u8, typed: []const u8) ![]const u8 {
    if (granted(s, .convert)) return c.print("convert a value with a type, as in `{s}({s})`, which fails its check for a type argument that can't hold it", .{ p, typed });
    return c.print("take the value as a parameter of type `{s}`; or constrain `{s}` by `std::Integer` or `std::Float`, which grant `{s}({s})`", .{ p, p, p, typed });
}

test "admits" {
    var s: Set = .empty;
    s.insert(.integer);
    try std.testing.expect(admits(s, .u8) and !admits(s, .f32));
    s.insert(.signed);
    try std.testing.expect(admits(s, .i8) and !admits(s, .u8) and !admits(s, .f64));
    var f: Set = .empty;
    f.insert(.signed);
    try std.testing.expect(admits(f, .f32) and admits(f, .i64) and !admits(f, .usize));
}

/// Whether the type argument `a` meets the numeric constraints `s`: a built-in number
/// each of them admits, or a type parameter whose constraints admit only such numbers.
pub fn meetsAll(types: []const TypeInfo, s: Set, a: Type) bool {
    if (a.isNumber()) return admits(s, a);
    const theirs = setOf(types, a);
    if (theirs.count() == 0) return false;
    for (Type.integers ++ Type.floats) |t| if (admits(theirs, t) and !admits(s, t)) return false;
    return true;
}

/// A number type admitted by `s`, for a diagnostic's example.
pub fn exampleType(s: Set) ?Type {
    for ([_]Type{ .f64, .i64, .u64 } ++ Type.integers ++ Type.floats) |t| if (admits(s, t)) return t;
    return null;
}

/// The message and the fix of `a`, written `a_name`, a type argument given for `param` of
/// `of`, which doesn't meet its numeric constraints `s` (`meetsAll`), in the words of
/// `arg_is`, as "`T` is a `Point` in this call".
pub fn unmet(diags: *diag.List, types: []const TypeInfo, s: Set, of: []const u8, param: []const u8, a: Type, a_name: []const u8, arg_is: []const u8) !struct { message: []const u8, fix: []const u8 } {
    var list: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    for (Type.integers ++ Type.floats) |t| if (admits(s, t)) {
        n += 1;
    };
    // A long list is said in words.
    var k: usize = 0;
    if (n == Type.integers.len) try list.appendSlice(diags.arena, "an integer type") else if (n > Type.integers.len) try list.appendSlice(diags.arena, "a number type") else for (Type.integers ++ Type.floats) |t| if (admits(s, t)) {
        k += 1;
        try list.print(diags.arena, "{s}`{s}`", .{ if (k == 1) "" else if (k == n) " or " else ", ", @tagName(t) });
    };
    const example = exampleType(s) orelse .f64;
    const now = try spelledIn(diags.arena, s);
    const is_param = if (a.namedIndex()) |i| infoAt(types, i).param else false;
    const fix = if (a.isNumber())
        try diags.print("pass {s}: `{s}(x)` converts a number to one", .{ list.items, @tagName(example) })
    else if (is_param) fix: {
        // The caller's constraints with `s`'s, less what one of them extends.
        const theirs = setOf(types, a);
        var both = theirs;
        both.setUnion(s);
        both = reduced(both);
        const any = for (Type.integers ++ Type.floats) |t| {
            if (admits(both, t)) break true;
        } else false;
        const to = try spelledIn(diags.arena, if (any) both else theirs);
        if (!any) break :fix try diags.print("no type meets both `{s}` and `{s}`: call `{s}` where the type is known, in the caller of this function", .{ to, now, of });
        if (!both.supersetOf(theirs)) break :fix try diags.print("constrain `{s}` by `{s}` in place of `{s}`, where the caller declares it", .{ a_name, to, try spelledIn(diags.arena, theirs) });
        break :fix try diags.print("constrain `{s}` by `{s}` too, as in `{s}: {s}` where the caller declares it", .{ a_name, now, a_name, to });
    } else try diags.print("pass {s}, as `{s}`: only the built-in numbers meet `{s}`", .{ list.items, @tagName(example), now });
    return .{ .message = try diags.print("`{s}` takes {f} under `{s}`, {s}, and {s}", .{ of, diag.an(param), now, list.items, arg_is }), .fix = fix };
}

/// The type parameter of this body named `name`, if one is.
pub fn paramNamed(c: *Checker, name: []const u8) ?Type {
    for (c.typeScope()) |x| if (std.mem.eql(u8, x.name, name)) return x.type;
    return null;
}

/// `T.MIN`, `T.MAX`, `T.INF`, `T.NAN` or `T.EPSILON`, `e`, of a type parameter `T` of this
/// body: its constant where a constraint grants it, else its error, and an error value.
/// Null for any other expression.
pub fn constant(c: *Checker, e: *const ast.Expr) !?*C.Expr {
    if (e.kind != .field or e.kind.field.object.kind != .name or e.kind.field.colons or e.kind.field.arrow != null) return null;
    const f = e.kind.field;
    const t = paramNamed(c, f.object.kind.name) orelse return null;
    const g, const k = Grant.ofConstant(f.name.text) orelse return null;
    if (!try grantOk(c, g, try c.print("`{s}`", .{c.source(e)}), e.start, null, t)) return c.err_expr;
    return try c.new(t, .{ .type_const = k });
}

/// Whether `x`, `arg`, of `t`, a type parameter, converts out of it in `callee(x)`, as
/// `f64(x)`, `usize.checked(x)` or `U(x)`: where `std::Integer` or `std::Float` grants it,
/// each instance converting as its type does. Else its error, which names them.
pub fn convertsOut(c: *Checker, callee: []const u8, arg: *const ast.Expr, t: Type) !bool {
    const s = setOf(c.table.types(), t);
    if (granted(s, .convert)) return true;
    const p = try c.tn(t);
    const x = try c.text(arg);
    const why = if (s.count() == 0)
        "a body can move or drop a value of a type parameter, and use what its constraints grant"
    else
        try c.print("`{s}` admits integers and floats, so a conversion out of `{s}` would mean two things by its caller: `u8({s})` drops a fraction for one and none for another", .{ try spelled(c, s), p, x });
    const one = try integerOf(c, s);
    const instead = if (s.count() > 0) try c.print(" in place of `{s}`", .{try spelled(c, s)}) else "";
    try c.report(arg.start, "type-parameter", try c.print("`{s}({s})` can't convert `{s}`, {f}: {s}", .{ callee, x, x, diag.an(p), why }), try c.print("constrain `{s}` by `{s}` or `std::Float`{s}, as in `{s}: {s}`: each converts a `{s}` to any number type, as its type does", .{ p, one, instead, p, one, p }));
    return false;
}

/// Whether a value of type `t` converts to a type parameter under a numeric constraint:
/// a number, a type parameter under one, or a `bool` where every type `s` admits is an
/// integer, as for an integer type.
fn convertsFrom(c: *Checker, s: Set, t: Type) bool {
    if (t.isNumber() or setOf(c.table.types(), t).count() > 0) return true;
    return t == .bool and s.contains(.integer);
}

/// Checks `T(x)`, of `t`, a type parameter of this body named `callee`, given `args`:
/// the conversion an instance makes of its type argument, where `std::Integer` or
/// `std::Float` grants it. A literal expression inside takes `T`, as in `u32(5)`.
pub fn conversion(c: *Checker, t: Type, callee: ast.Name, args: []const *ast.Expr) !*C.Expr {
    const p = callee.text;
    if (!try grantOk(c, .convert, try c.print("`{s}(x)`", .{p}), callee.start, null, t)) {
        for (args) |a| try c.argAlone(a);
        return c.err_expr;
    }
    if (args.len != 1) {
        for (args) |a| try c.argAlone(a);
        try c.report(callee.start, "argument-count", try c.print("a conversion takes one value, but is given {d}", .{args.len}), try c.print("write `{s}(x)`", .{p}));
        return c.err_expr;
    }
    const arg = args[0];
    // The constant expression inside takes `T`, as `u32(2 * 3)` takes `u32`.
    if (@import("helpers.zig").needsContext(arg)) return c.expr(arg, t);
    const operand = try c.expr(arg, null);
    if (operand.type == .err) return c.err_expr;
    const x = try c.text(arg);
    if (operand.type.isOptional()) {
        try c.optionalUse(arg, operand.type, "it can't be converted", .{ try c.print("write `{s}(", .{p}), ")`" }, false);
        return c.err_expr;
    }
    if (setOf(c.table.types(), operand.type).count() > 0 and !try convertsOut(c, p, arg, operand.type)) return c.err_expr;
    if (!convertsFrom(c, setOf(c.table.types(), t), operand.type)) {
        try c.report(arg.start, "operand-type", try c.print("there is no conversion from `{s}` to `{s}`: `{s}(x)` converts a number", .{ try c.tn(operand.type), p, p }), try c.print("a conversion takes a number; to convert a field, write it, as in `{s}({s}.x)`", .{ p, x }));
        return c.err_expr;
    }
    return c.new(t, .{ .convert = .{ .operand = operand, .loc = c.loc(callee.start) } });
}

/// Checks `T.checked(x)` or `T.wrap(x)`, `e`, on `t`, a type parameter of this body,
/// which `std::Integer` grants: as on an integer type, of the number `x`, an integer for
/// `wrap`. Null for another function's name, and after an error.
pub fn typeCall(c: *Checker, e: *const ast.Expr, t: Type) !?@import("calls.zig").Method {
    const call = e.kind.method_call;
    const wrap = std.mem.eql(u8, call.name.text, "wrap");
    const p = c.source(call.object);
    const callee = try c.print("{s}.{s}", .{ p, call.name.text });
    if (!try grantOk(c, .integer, try c.print("`{s}(x)`", .{callee}), call.name.start, null, t) or call.args.len != 1) {
        for (call.args) |a| try c.argAlone(a);
        if (call.args.len != 1 and granted(setOf(c.table.types(), t), .integer)) try c.report(call.name.start, "argument-count", try c.print("`{s}` takes one value, but is given {d}", .{ callee, call.args.len }), try c.print("write `{s}(x)`", .{callee}));
        return null;
    }
    const arg = call.args[0];
    if (@import("helpers.zig").needsContext(arg)) {
        try c.argAlone(arg);
        try c.report(arg.start, "checked-literal", try c.print("`{s}` is a literal, whose value is known when the program compiles, so it needs no check when it runs", .{try c.text(arg)}), try c.print("write `{s}({s})`, which compiles where every type `{s}` admits holds it", .{ p, try c.text(arg), try spelled(c, setOf(c.table.types(), t)) }));
        return null;
    }
    const operand = try c.expr(arg, null);
    if (operand.type == .err) return null;
    const from = operand.type;
    if (!wrap and setOf(c.table.types(), from).count() > 0 and !try convertsOut(c, callee, arg, from)) return null;
    const ok = if (wrap) from.isInt() or granted(setOf(c.table.types(), from), .integer) else from.isNumber() or setOf(c.table.types(), from).count() > 0;
    if (!ok) {
        try c.report(arg.start, "type-mismatch", try c.print("`{s}` converts {s}, and `{s}` is {f}", .{ callee, if (wrap) "an integer" else "a number", try c.text(arg), diag.an(try c.tn(from)) }), if (wrap) try c.print("convert it to an integer first, as in `{s}(i64({s}))`", .{ callee, try c.text(arg) }) else "pass a number");
        return null;
    }
    if (wrap) return .{ .value = try c.new(t, .{ .wrap_convert = operand }) };
    return .{ .value = try c.new(t.optional(), .{ .checked_convert = operand }) };
}
