//! Classify written names for syntax and checker diagnostics.

const std = @import("std");

/// Whether `name` is one of `names`.
pub fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// Whether `name` is what a loop names its position, as in `for i, x in xs`: as the second
/// name it reads as Zig's and Odin's order, `|x, i|`. The position is an index, never a key,
/// so `key` names the item, as in `for i, key in keys`.
pub fn isPositionName(name: []const u8) bool {
    const names: []const []const u8 = &.{ "i", "j", "idx", "index" };
    for (names) |n| {
        if (std.mem.eql(u8, name, n)) return true;
    }
    return false;
}

/// Whether `for x, i in xs` names the item first and the index second: `i` reads as an
/// index, `x` doesn't. `loop-order`'s fix swaps them; for `for mut x, i in xs`, `loop-mut`'s
/// (`parser.zig`), which writes the loop's `mut` where it goes too.
pub fn indexSecond(first: []const u8, second: []const u8) bool {
    return isPositionName(second) and !isPositionName(first) and !std.mem.eql(u8, first, "_");
}

/// `a` equals `b`, a word in lower case, ignoring case and `_`.
pub fn eqlLoose(a: []const u8, b: []const u8) bool {
    var n: usize = 0;
    for (a) |ch| if (ch != '_') {
        if (n == b.len or std.ascii.toLower(ch) != b[n]) return false;
        n += 1;
    };
    return n == b.len;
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
    for (other_names) |o| if (eqlLoose(name, o[0])) return o[1];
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
    return eqlLoose(a, buf[0..n]);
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
