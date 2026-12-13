//! Operators and conversions: number and string conversions, operands, logic, binary operators,
//! time arithmetic.

const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const declared = @import("declared_operators.zig");
const binaryRangeBound = @import("../format.zig").binaryRangeBound;
const calls = @import("calls.zig");
const written_types = @import("written_types.zig");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const lexer = @import("../lexer.zig");
const Allocator = std.mem.Allocator;
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const Method = @import("calls.zig").Method;
const Cond = @import("flow.zig").Cond;
const Tested = @import("flow.zig").Tested;
const Tests = @import("flow.zig").Tests;
const TestRoot = @import("flow.zig").CheckerState.TestRoot;
const intersect = @import("flow.zig").intersect;
const unite = @import("flow.zig").unite;
const string_made = @import("habits/types.zig").string_made;
const endian = @import("habits/byte_order.zig");
const parse_radix = @import("habits/parse_radix.zig");
const dottedExtension = @import("habits/paths.zig").dottedExtension;
const tagCompare = @import("habits/crypto.zig").tagCompare;
const copiedBytes = @import("habits/strings.zig").copiedBytes;
const arrayExample = @import("helpers.zig").arrayExample;
const callFree = @import("helpers.zig").callFree;
const exampleType = @import("helpers.zig").exampleType;
const fromC = @import("helpers.zig").fromC;
const isOneOf = @import("helpers.zig").isOneOf;
const literalValue = @import("loops.zig").literalValue;
const needsContext = @import("helpers.zig").needsContext;
const stripParens = @import("helpers.zig").stripParens;
const floatDefaultOf = @import("helpers.zig").floatDefaultOf;
const floatDefault = @import("helpers.zig").floatDefault;
const valueName = @import("helpers.zig").valueName;
const exprs = @import("exprs.zig");
const widerType = @import("exprs.zig").widerType;
const StdIface = @import("interfaces.zig").StdIface;
const numeric = @import("numeric.zig");
const equalityFix = @import("interfaces.zig").equalityFix;
const hashFix = @import("interfaces.zig").hashFix;
const lackText = @import("interfaces.zig").lackText;
const conditionWhy = @import("interfaces.zig").conditionWhy;
const orderFix = @import("interfaces.zig").orderFix;
const Types = @import("types.zig").Types;
const TakenOver = @import("views.zig").TakenOver;
const lastName = @import("tables.zig").lastName;
const ofDep = @import("tables.zig").ofDep;
const sameModule = @import("tables.zig").sameModule;
const math_habits = @import("habits/math.zig");
const containers = @import("habits/containers.zig");
const formats = @import("habits/formats.zig");

/// The fix of `.hash()` on a value of type parameter `t`, which nothing constrains by
/// `std::Hash`: the constraint, or under a numeric constraint `std::Integer`, which extends it.
fn hashParamFix(c: *Checker, t: Type) ![]const u8 {
    const p = try c.tn(t);
    const s = numeric.setOf(c.table.types(), t);
    if (s.count() > 0) return numeric.hashFix(c.diags, s, p);
    return c.print("constrain `{s}` by `std::Hash`, as in `{s}: std::Hash` where `{s}` is declared: it grants `.hash()`", .{ p, p, p });
}

/// Whether an operand of type `t` gives a literal on the other side of `op` its type.
fn givesContext(c: *Checker, op: ast.BinOp, t: Type) bool {
    if (op == .eq or op == .ne) return t != .err;
    return t.isNumber() or numeric.setOf(c.table.types(), t).count() > 0;
}

pub fn isNull(e: *const ast.Expr) bool {
    return stripParens(e).kind == .null;
}

const ShiftAmount = struct { magnitude: u64, negative: bool };

/// The integer literal `e` writes, through parentheses and `-`, as `-(1)`: a shift amount
/// known where it is written. Null for any other expression.
fn shiftLiteral(e: *const ast.Expr) ?ShiftAmount {
    const inner = stripParens(e);
    switch (inner.kind) {
        .int => |v| return .{ .magnitude = v.magnitude, .negative = v.negative },
        .unary => |u| if (u.op == .neg) {
            const x = shiftLiteral(u.operand) orelse return null;
            return .{ .magnitude = x.magnitude, .negative = !x.negative and x.magnitude != 0 };
        },
        else => {},
    }
    return null;
}

/// Whether a conversion from the number type `from` to `to` never fails: one integer type
/// to another that holds all its values, an integer to a float, which only rounds, or
/// `f32` to `f64`.
fn holdsAll(to: Type, from: Type) bool {
    if (to.isFloat()) return !from.isFloat() or to == .f64;
    if (from.isFloat()) return false;
    return to.holdsAll(from);
}

/// Checks `String.name(args)`, `e`: `from(list)`, which takes over the bytes
/// of a `List<u8>`, moved in, and `over(bytes)`, which reads bytes as a `String` in place.
pub fn stringTypeCall(c: *Checker, e: *const ast.Expr) !?Method {
    const call = e.kind.method_call;
    const object = stripParens(call.object);
    const ty = try c.resolveType(.{ .text = object.kind.name, .start = object.start });
    if (ty == .err) {
        for (call.args) |a| try c.argAlone(a);
        return null;
    }
    const name = call.name.text;
    if (std.mem.eql(u8, name, "new") and call.args.len == 0) {
        try @import("habits/strings.zig").emptyString(c, e, call.name.start);
        return null;
    }
    if (std.mem.eql(u8, name, "over")) return .{ .value = try stringOver(c, e) orelse return null };
    if (!std.mem.eql(u8, name, "from")) {
        // C's string, `String.from_c(p)`, is read by `ptr::read_string(p)`.
        if (try c.stringFromC(e)) return null;
        for (call.args) |a| try c.argAlone(a);
        try c.report(call.name.start, "unknown-function", try c.print("`String` has no function `{s}` called on the type", .{name}), string_made);
        return null;
    }
    if (call.args.len != 1) {
        for (call.args) |a| try c.argAlone(a);
        try c.report(e.start, "argument-count", try c.print("`String.from` takes 1 value, the list of bytes, but is given {d}", .{call.args.len}), string_from_usage);
        return null;
    }
    const arg = call.args[0];
    const list = try c.byteList();
    const inner = stripParens(arg);
    if (inner.kind == .borrow_mut) {
        const bytes = inner.kind.borrow_mut;
        const v = try c.expr(bytes, null);
        if (v.type == .err) return null;
        const borrow: Checker.Fix = .{ .text = try stringFromFix(c, bytes, v.type) };
        const fix = if (v.type == list) try takeOver(c, bytes, e, borrow, false) orelse borrow else borrow;
        try c.reportFix(arg.start, "extra-mut", "`String.from` takes an owned `List<u8>`, not a `mut` borrow", fix);
        return null;
    }
    const v = try c.moveValue(arg, list, .{ .into = "into `String.from`", .span = .{ e.start, e.end }, .string_from = true });
    if (v.type == .err) return null;
    if (v.type != list) {
        try c.report(arg.start, "type-mismatch", try c.print("`String.from` takes an owned `List<u8>`, and `{s}` is {f}", .{ c.source(arg), diag.an(try c.tn(v.type)) }), try stringFromFix(c, @import("helpers.zig").pastOwn(arg), v.type));
        return null;
    }
    try copiedBytes(c, e, v);
    return .{ .value = try c.new(.string, .{ .list_str = v }) };
}

const string_from_usage = "write `String.from(own list)` to take over a `List<u8>`";

fn stringFromFix(c: *Checker, arg: *const ast.Expr, ty: Type) ![]const u8 {
    const bytes = c.source(stripParens(arg));
    if (c.table.list.itemsOf(ty) == .u8) return stringOverAlternatives(c, bytes);
    if (ty.isOptional() and c.table.list.itemsOf(ty.item()) == .u8) {
        return c.print("test for null first; for the non-null value, {s}", .{try stringOverAlternatives(c, bytes)});
    }
    if (ty == .string) return c.print("`{s}` is a string already; a copy of it is `{s}`", .{ bytes, (try c.copyOf(bytes, .string)).? });
    return string_from_usage;
}

/// Alternatives when a byte run cannot be taken over by `String.from`.
pub fn stringOverAlternatives(c: *Checker, bytes: []const u8) ![]const u8 {
    return c.print("borrow the bytes with `String.over({s})`, or copy them with `String.over({s}).clone()` if you need an owned string", .{ bytes, bytes });
}

/// The bytes of `e` when it is written `String.over(bytes)`, else null.
pub fn stringOverOf(e: *const ast.Expr) ?*const ast.Expr {
    if (e.kind != .method_call) return null;
    const call = e.kind.method_call;
    const object = stripParens(call.object);
    if (object.kind != .name or !std.mem.eql(u8, object.kind.name, "String") or !std.mem.eql(u8, call.name.text, "over") or call.args.len != 1) return null;
    return call.args[0];
}

/// Checks `String.over(bytes)`, `e`: the bytes of anything borrowed as a read-only `[]u8`, a
/// slice, a `List<u8>` or a `[N]u8`, read as a `String` with no copy and no check, a view
/// that lies where they do, as `fn String.over(bytes: []u8) String in bytes` (design/strings.md, What a `String` does). Null after an error.
fn stringOver(c: *Checker, e: *const ast.Expr) !?*C.Expr {
    const call = e.kind.method_call;
    if (call.args.len != 1) {
        for (call.args) |a| try c.argAlone(a);
        try c.report(e.start, "argument-count", try c.print("`String.over` takes 1 value, the bytes, but is given {d}", .{call.args.len}), "write `String.over(bytes)`, where `bytes` is a `[]u8`, a `List<u8>` or a `[N]u8`");
        return null;
    }
    const arg = call.args[0];
    const bytes = try c.table.list.slice(.u8);
    const v = try c.expr(arg, bytes);
    if (v.type == .err) return null;
    // A string is read as it is wherever a `String` is: the call says nothing.
    if (v.type == .string) {
        try c.reportEdit(arg.start, "type-mismatch", try c.print("`String.over` reads bytes as a `String`, and `{s}` is a `String` already", .{c.source(arg)}), .of(e, c.source(arg)));
        return null;
    }
    // Bytes that may be absent are tested first, as wherever a `?T` is given for a `T`.
    if (v.type.isOptional() and c.table.list.itemsOf(v.type.item()) == .u8) {
        try c.report(arg.start, "type-mismatch", try c.print("`String.over` takes bytes, and `{s}` is {f}, which may be null", .{ c.source(arg), diag.an(try c.tn(v.type)) }), try c.guardFix(arg, .{ "write `String.over(", ")`" }));
        return null;
    }
    if (c.table.list.itemsOf(v.type) != .u8) {
        try c.report(arg.start, "type-mismatch", try c.print("`String.over` takes bytes, a `[]u8`, a `List<u8>` or a `[N]u8`, and `{s}` is {f}", .{ c.source(arg), diag.an(try c.tn(v.type)) }), try c.print("give it bytes; there is no conversion from `{s}`", .{try c.tn(v.type)}));
        return null;
    }
    try c.views.within.put(c.arena, e, try c.withinOf(arg));
    return try c.new(.string, .{ .bytes_str = try c.asSlice(v, bytes) });
}

/// The fix for `arg`, bytes of type `t` (a `[]u8`, a `List<u8>` or a `[N]u8`), given where
/// `want`, a `String` or a `?String`, is read: `String.over(arg)`, and `.clone()` after it
/// where the place owns its value (`owner`: a field, `own`, a `var`, a result not `in`),
/// which a view can't be; or there, for a `List<u8>` the function owns and uses no more,
/// `String.from(own arg)`, which takes it over with no copy. The caller reports the fix
/// next, as the error `takeOverFixes` may give the copy. Null for another type or place.
pub fn bytesAsString(c: *Checker, arg: *const ast.Expr, t: Type, want: Type, owner: bool) !?Checker.Fix {
    if ((if (want.isOptional()) want.item() else want) != .string or t == .string or c.table.list.itemsOf(t) != .u8) return null;
    const x = c.source(stripParens(arg));
    var edit: Checker.Edit = .of(arg, try c.print("String.over({s}){s}", .{ x, if (owner) ".clone()" else "" }));
    edit.lead = if (owner) "copy the bytes into a `String`, as an owner goes here: " else "read the bytes as a `String`, with no copy: ";
    const fix = try c.fixOf(edit);
    if (!owner or t != try c.byteList()) return fix;
    return try takeOver(c, arg, arg, fix, false) orelse fix;
}

/// The fix that takes `list`, a `List<u8>` the function owns and uses no more, over as a
/// `String` with no copy: `String.from(own list)` written in place of `at`. Where the list
/// is used after, `copy` takes its place on the error reported next, or with `warning` the
/// warning (see `takeOverFixes`). Null where `list` is no such local.
pub fn takeOver(c: *Checker, list: *const ast.Expr, at: *const ast.Expr, copy: Checker.Fix, warning: bool) !?Checker.Fix {
    const i = (try ownedList(c, list)) orelse return null;
    try rememberTakeOver(c, i, copy, warning);
    return try c.fixOf(.{ .start = at.start, .end = at.end, .text = try c.print("String.from(own {s})", .{c.source(stripParens(list))}), .lead = "take the list over as a `String`, with no copy, as nothing uses it after: " });
}

/// Save the non-consuming fix for the next diagnostic, in case a later read needs the list.
fn rememberTakeOver(c: *Checker, i: u32, copy: Checker.Fix, warning: bool) !void {
    // The locals in scope that hold a view of it, which a later read keeps borrowed.
    var viewers: std.ArrayList([2]u32) = .empty;
    for (c.locals.items, 0..) |v, k| if (!v.hidden) for (v.views.holds) |w| {
        if (w == .place and w.place.local == i) {
            try viewers.append(c.arena, .{ @intCast(k), v.uses() });
            break;
        }
    };
    const l = &c.locals.items[i];
    const n = (if (warning) c.warnings else c.diags).items.items.len;
    l.views.taken_over = try std.mem.concat(c.arena, TakenOver, &.{ l.views.taken_over, &.{.{ .diag = n, .warning = warning, .uses = l.uses(), .viewers = viewers.items, .copy = copy }} });
}

/// The local `arg` names, when it is one the function owns and may move here: not a
/// parameter that borrows, a view, a name a pattern or a loop binds, nor one declared
/// outside the loop or the anonymous function being checked, which a later pass or call
/// would read moved. Null for any other.
fn ownedList(c: *Checker, arg: *const ast.Expr) !?u32 {
    if (stripParens(arg).kind != .name or c.anon) return null;
    const p = try c.pathOf(arg);
    const i = p.local orelse return null;
    if (p.fields.len > 0) return null;
    const l = c.locals.items[i];
    if (l.param or l.binding != null or l.loop.item != null or l.views.within.len > 0) return null;
    if (c.loop.flows.getLastOrNull()) |f| if (i < f.locals) return null;
    return i;
}

/// Gives each error whose fix takes a `List<u8>` over with `String.from` the fix that
/// copies it, where the list, or a view of it, is used after (see `takeOver`).
pub fn takeOverFixes(c: *Checker) void {
    for (c.locals.items) |l| for (l.views.taken_over) |o| if (o.uses != l.uses() or for (o.viewers) |v| {
        if (c.locals.items[v[0]].uses() != v[1]) break true;
    } else false) {
        const d = &(if (o.warning) c.warnings else c.diags).items.items[o.diag];
        d.fix = o.copy.text;
        d.edit = o.copy.edit;
    };
}

/// Reports Rust's `a.checked_rem(b)`, `checked_neg`, `checked_pow` and the
/// `saturating_` and `overflowing_` forms of `add`, `sub` and `mul` on an integer of type
/// `t`, none of which is built, with what is written today. False for another name.
pub fn rustIntCall(c: *Checker, e: *const ast.Expr, t: Type) !bool {
    const call = e.kind.method_call;
    const name = call.name.text;
    const Fn = enum { checked_rem, checked_neg, checked_pow, saturating, overflowing };
    const f: Fn = std.meta.stringToEnum(Fn, name) orelse if (std.mem.startsWith(u8, name, "saturating_")) .saturating else if (std.mem.startsWith(u8, name, "overflowing_")) .overflowing else return false;
    const op = name[std.mem.indexOfScalar(u8, name, '_').? + 1 ..];
    const sym: []const u8 = if (std.mem.eql(u8, op, "add")) "+" else if (std.mem.eql(u8, op, "sub")) "-" else if (std.mem.eql(u8, op, "mul")) "*" else "";
    if ((f == .saturating or f == .overflowing) and sym.len == 0) return false;
    for (call.args) |a| try c.argAlone(a);
    const a = try c.defaultSide(call.object);
    const b = if (call.args.len == 1) try c.defaultSide(call.args[0]) else "b";
    const ty = try c.tn(t);
    const message = try c.print("`{s}` is not built yet", .{name});
    switch (f) {
        .checked_rem => {
            const lit: ?ast.Expr.Kind = if (call.args.len == 1) stripParens(call.args[0]).kind else null;
            const literal = lit != null and lit.? == .int;
            // A literal 0 makes it always null.
            const fix: Checker.Fix = if (literal and lit.?.int.magnitude == 0)
                try c.fixOf(try nullFix(c, e, ty))
            else if (literal)
                try c.fixOf(.of(e, try c.print("{s} % {s}", .{ a, b })))
            else
                .{ .text = try c.print("test it first, as in `if {s} == 0 {{ {s} }}`, then write `{s} % {s}`", .{ b, try c.guardLeave(b, .zero_value), a, b }) };
            const why = if (literal and lit.?.int.magnitude == 0) "the divisor is 0, so this is always null" else "`%` fails only where the divisor is 0";
            try c.reportFix(call.name.start, "not-built", try c.print("{s}: {s}", .{ message, why }), fix);
        },
        .checked_neg => {
            var edit: Checker.Edit = .of(e, try c.print("math::checked_sub({s}(0), {s})", .{ ty, c.source(stripParens(call.object)) }));
            edit.import = "std::math";
            try c.reportEdit(call.name.start, "not-built", try c.print("{s}: a negation is a subtraction from 0", .{message}), edit);
        },
        .checked_pow => try c.report(call.name.start, "not-built", try c.print("{s}, nor a power: it is a loop of `math::checked_mul`", .{message}), try c.powerLoop(ty, b, try c.text(call.object))),
        .saturating => {
            const lo = if (op[0] == 's') "MIN" else "MAX";
            const hi = if (op[0] == 's') "MAX" else "MIN";
            const b_text = if (call.args.len == 1) try c.text(stripParens(call.args[0])) else "b";
            const lit: ?ast.Expr.Kind = if (call.args.len == 1 and op[0] != 'm') stripParens(call.args[0]).kind else null;
            // A literal's sign is known, or the type has none: one bound.
            const bound = if (t.isSigned() and lit != null and lit.? == .int)
                try c.print("{s}.{s}", .{ ty, if (lit.?.int.negative) hi else lo })
            else if (t.isSigned())
                null
            else if (op[0] == 's') "0" else try c.print("{s}.MAX", .{ty});
            const code = try c.print("math::checked_{s}({s}, {s}) ?? {s}", .{ op, c.source(stripParens(call.object)), b_text, bound orelse try c.print("{s}.{s}", .{ ty, lo }) });
            const message_ = try c.print("{s}: `math::checked_{s}` gives null where `{s}` would fail its check, and `??` gives the bound instead", .{ message, op, sym });
            if (bound != null) {
                var edit: Checker.Edit = .of(e, code);
                edit.import = "std::math";
                try c.reportFix(call.name.start, "not-built", message_, try c.fixIf(call.args.len == 1, edit));
            } else {
                try c.report(call.name.start, "not-built", message_, try c.print("write `{s}`, or `?? {s}.{s}` where {s}{s}", .{ code, ty, hi, if (op[0] == 'm') try c.print("`{s}` and `{s}` differ in sign", .{ try c.text(stripParens(call.object)), b_text }) else try c.print("`{s}` is negative", .{b_text}), try mathImport(c) }));
            }
        },
        .overflowing => try c.report(call.name.start, "not-built", try c.print("{s}: the value that wraps and whether it overflowed are two expressions", .{message}), try c.print("write `{s} {s}% {s}` for the value, and `math::checked_{s}({s}, {s}) == null` for whether it overflowed{s}", .{ a, sym, b, op, c.source(stripParens(call.object)), if (call.args.len == 1) c.source(stripParens(call.args[0])) else "b", try mathImport(c) })),
    }
    return true;
}

/// ", with `import std::math` at the top of the file" where a fix's words name a function of
/// `std::math` and the file doesn't import it.
fn mathImport(c: *Checker) ![]const u8 {
    const m = c.file.modules.find("std::math") orelse return "";
    return c.file.importIt(c.arena, m);
}

/// Reports `T.name(…)`, `e`, on the number type `t`, where `name` is a function of
/// `std::math`, which holds every function on numbers but the ways into a type
/// (design/expressions.md, `std::math`), with `callFix`'s fix, by the types of the
/// arguments, `types`, checked. False where `std::math` has
/// no such function.
fn mathOnType(c: *Checker, e: *const ast.Expr, t: Type, types: []const Type) !bool {
    const call = e.kind.method_call;
    const name = call.name.text;
    const f = math_habits.mathName(name) orelse return false;
    const i = c.moduleFn(c.file.modules.find("std::math") orelse return false, f) orelse return false;
    if (c.table.sigAt(i).params.len != call.args.len and !(std.mem.eql(u8, f, "log") and call.args.len == 2)) return false;
    const xs = try c.arena.alloc(math_habits.Arg, call.args.len);
    for (call.args, types, xs) |a, at, *x| x.* = .{ .e = a, .t = if (needsContext(a)) null else at };
    const fixed = try math_habits.callFix(c, e, f, xs);
    const message = try c.print("`{s}` has no function `{s}`: a function on numbers is `std::math`'s, as `math::{s}`", .{ @tagName(t), name, f });
    try c.reportFix(call.name.start, "unknown-function", if (fixed.why.len > 0) try c.print("{s}; {s}", .{ message, fixed.why }) else message, fixed.fix);
    return true;
}

const NumberTypeOp = union(enum) {
    byte_order: endian.Op,
    byte_order_habit: endian.TypeHabit,
    parse,
    parse_unsigned,
    parse_binary,
    checked,
    wrap,
    bits,
};

/// The name dispatch before the generic fallback, including spellings that only get a repair.
pub fn numberTypeOp(name: []const u8) ?NumberTypeOp {
    if (endian.Op.of(name)) |op| return .{ .byte_order = op };
    if (endian.TypeHabit.of(name)) |habit| return .{ .byte_order_habit = habit };
    if (std.mem.eql(u8, name, "parse")) return .parse;
    if (isOneOf(name, &.{ "parse_hex", "parse_octal" })) return .parse_unsigned;
    if (std.mem.eql(u8, name, "parse_binary")) return .parse_binary;
    if (std.mem.eql(u8, name, "checked")) return .checked;
    if (std.mem.eql(u8, name, "wrap")) return .wrap;
    if (isOneOf(name, &.{ "to_bits", "from_bits", "bits" })) return .bits;
    return null;
}

/// Checks `T.name(…)`, `e`, on the number type or `bool`, `t`: `T.parse(text)`,
/// `T.checked(x)`, `T.wrap(x)`, `T.to_bits(x)` and `T.from_bits(n)`, which the compiler knows, or any other name, an error
/// whose fix names the one for the job: text is parsed (Rust's `u32.from_str(s)`,
/// `f64.try_from(s)`, `f64.parse_float(s)`), a number converted (`i64.from(n)`,
/// `u8.try_from(n)`), and the rest name what the type has.
pub fn numberTypeCall(c: *Checker, e: *const ast.Expr, t: Type) !?Method {
    const call = e.kind.method_call;
    const name = call.name.text;
    if (numberTypeOp(name)) |op| switch (op) {
        .byte_order => |order| return endianCall(c, e, t, order),
        .byte_order_habit => |habit| if (try endian.typeCall(c, e, t, habit)) return null,
        .parse => return parseCall(c, e, t),
        .parse_unsigned => {
            if (t.isInt() and !t.isSigned()) return parseCall(c, e, t);
            try parse_radix.unsupportedTypeCall(c, e, t, false);
            return null;
        },
        .parse_binary => {
            try parse_radix.unsupportedTypeCall(c, e, t, true);
            return null;
        },
        .checked => return checkedConvert(c, e, t),
        .wrap => return wrapConvert(c, e, t),
        .bits => return bitsConvert(c, e, t),
    };
    const one = call.args.len == 1;
    var given_type: Type = .err;
    const types = try c.arena.alloc(Type, call.args.len);
    for (call.args, types) |a, *at| {
        given_type = try c.argAloneType(a);
        at.* = given_type;
    }
    const ty_name = @tagName(t);
    const given = if (one) c.source(stripParens(if (call.args[0].kind == .borrow_mut) call.args[0].kind.borrow_mut else call.args[0])) else "x";
    const at = call.name.start;
    // Given text, or named for it, it is `T.parse`, as Rust's `TryFrom<&str>` is `FromStr`.
    if ((one and given_type == .string) or isOneOf(name, &.{ "from_str", "from_string" }) or std.mem.startsWith(u8, name, "parse_")) {
        try c.reportFix(at, "unknown-function", try c.print("`{s}` has no `{s}`: {s}", .{ ty_name, name, try parseWay(c, t) }), try textFix(c, e, t, if (one) given else "text", one));
        return null;
    }
    // Rust's conversions of a number.
    if (isOneOf(name, &.{ "from", "try_from" })) {
        if (t == .bool) {
            try c.report(at, "unknown-function", try c.print("`bool` has no `{s}`: there is no conversion to `bool`", .{name}), try c.print("compare instead, as in `{s} != 0`", .{given}));
        } else if (t.isInt() and name[0] == 't') {
            try c.reportFix(at, "unknown-function", try c.print("`{s}` has no `try_from`: a conversion that may not fit is `{s}.checked(x)`, which gives null where it doesn't", .{ ty_name, ty_name }), try c.fixIf(one, .of(e, try c.print("{s}.checked({s})", .{ ty_name, given }))));
        } else {
            const unless = if (t.isInt()) try c.print(", or `{s}.checked(x)` where it may not fit", .{ty_name}) else "";
            try c.reportFix(at, "unknown-function", try c.print("`{s}` has no `{s}`: a number becomes {f} through the conversion `{s}(x)`{s}", .{ ty_name, name, diag.an(ty_name), ty_name, unless }), try c.fixIf(one, .of(e, try c.print("{s}({s})", .{ ty_name, given }))));
        }
        return null;
    }
    // Rust's `u8::max_value()`, and `u8.MAX()`: a constant.
    if (t.isInt() and call.args.len == 0 and isOneOf(name, &.{ "max", "min", "max_value", "min_value", "MAX", "MIN" })) {
        const largest = std.ascii.toLower(name[1]) == 'a';
        const bound = if (largest) "MAX" else "MIN";
        try c.reportEdit(at, "unknown-function", try c.print("`{s}` has no function `{s}`: its {s} value is the constant `{s}.{s}`", .{ ty_name, name, if (largest) "largest" else "smallest", ty_name, bound }), .of(e, try c.print("{s}.{s}", .{ ty_name, bound })));
        return null;
    }
    // `f64.MAX()`, and Rust's `f64::INFINITY()`: a constant.
    if (t == .f64 and call.args.len == 0) if (try c.f64ConstantText(name)) |k| {
        try c.reportEdit(at, "unknown-function", try c.print("`f64` has no function `{s}`: the constant `{s}` is not called", .{ name, k }), .of(e, k));
        return null;
    };
    // `bool.not(a)`, `bool.and(a, b)`: the operators, as `not`, `and` and `or` can't name a function.
    if (t == .bool and ((one and std.mem.eql(u8, name, "not")) or (call.args.len == 2 and isOneOf(name, &.{ "and", "or" })))) {
        const op = if (one) try c.print("!{s}", .{try c.defaultSide(call.args[0])}) else try c.print("{s} {s} {s}", .{ try c.defaultSide(call.args[0]), if (name[0] == 'a') "&&" else "||", try c.defaultSide(call.args[1]) });
        try c.reportEdit(at, "unknown-function", try c.print("`bool` has no function `{s}`: it is the operator `{s}`", .{ name, if (one) "!" else if (name[0] == 'a') "&&" else "||" }), .of(e, op));
        return null;
    }
    // One of an interface another built-in type's line names, `u8.deserialize(mut d)`.
    if (try @import("calls.zig").lineFunction(c, e, t, "unknown-function")) return null;
    if (t != .bool) if (try mathOnType(c, e, t, types)) return null;
    const has = if (t.isInt() and !t.isSigned()) blk: {
        const bits = if (t.bitsPair()) |f| try c.print("; {f}'s bits are read as {f} with `{s}.to_bits(x)`", .{ diag.an(@tagName(f)), diag.an(ty_name), @tagName(f) }) else "";
        break :blk try c.print("`{s}` has the functions `{s}.parse(text)`, `{s}.parse_hex(text)`, `{s}.parse_octal(text)`, `{s}.checked(x)` and `{s}.wrap(x)`, and the conversion `{s}(x)`{s}", .{ ty_name, ty_name, ty_name, ty_name, ty_name, ty_name, ty_name, bits });
    } else if (t.isInt() and t.bitsPair() != null)
        try c.print("`{s}` has the functions `{s}.parse(text)`, `{s}.checked(x)` and `{s}.wrap(x)`, and the conversion `{s}(x)`; {f}'s bits are read as {f} with `{s}.to_bits(x)`", .{ ty_name, ty_name, ty_name, ty_name, ty_name, diag.an(@tagName(t.bitsPair().?)), diag.an(ty_name), @tagName(t.bitsPair().?) })
    else if (t.isInt())
        try c.print("an integer type has the functions `{s}.parse(text)`, `{s}.checked(x)` and `{s}.wrap(x)`, and the conversion `{s}(x)`", .{ ty_name, ty_name, ty_name, ty_name })
    else if (t == .f64)
        "`f64` has the functions `f64.parse(text)`, `f64.to_bits(x)` and `f64.from_bits(n)`, and the conversion `f64(x)`"
    else if (t == .f32)
        "`f32` has the functions `f32.parse(text)`, `f32.checked(x)`, `f32.to_bits(x)` and `f32.from_bits(n)`, and the conversion `f32(x)`"
    else
        "a `bool` is `true` or `false`, and has no functions";
    const orders = try endian.ways(c, t);
    var args: std.ArrayList(u8) = .empty;
    for (call.args, 0..) |a, i| try args.print(c.arena, "{s}{s}", .{ if (i > 0) ", " else "", c.source(a) });
    try c.report(at, "unknown-function", try c.print("`{s}` has no function `{s}`: {s}{s}", .{ ty_name, name, has, orders }), try c.print("declare it in the module, as in `fn {s}(…) …`, and call it `{s}({s})`", .{ name, name, args.items }));
    return null;
}

/// How text becomes a value of `t`, a number type or `bool`, for an error's message.
fn parseWay(c: *Checker, t: Type) ![]const u8 {
    return switch (t) {
        .bool => "a `bool` is `true` or `false`, and text that spells one is compared",
        else => try c.print("text becomes {f} through `{s}.parse(text)`", .{ diag.an(@tagName(t)), @tagName(t) }),
    };
}

/// The fix for text, `given`, to become a value of `t`, a number type or `bool`, in place
/// of `e`: `T.parse(given)`, an edit when `exact`, or for `bool`, which has no `parse`, the
/// words for what to write.
fn textFix(c: *Checker, e: *const ast.Expr, t: Type, given: []const u8, exact: bool) !Checker.Fix {
    return switch (t) {
        .bool => .{ .text = try c.print("compare the text, as in `{s} == \"true\"`", .{given}) },
        else => try c.fixIf(exact, .of(e, try c.print("{s}.parse({s})", .{ @tagName(t), given }))),
    };
}

/// The one value of `e`, a call of a function the compiler knows on the number type, which
/// reads it, as `u32.parse(text)`. `callee` names the function in the errors, `what` its
/// value, and `fix` is the call written right, with a name for the value where it isn't
/// one. Null after an error, which is reported.
fn soleArg(c: *Checker, e: *const ast.Expr, callee: []const u8, what: []const u8, fix: []const u8) !?*const ast.Expr {
    const call = e.kind.method_call;
    if (call.arrow or call.args.len != 1) {
        for (call.args) |a| try c.argAlone(a);
        if (call.arrow) {
            const message = try c.print("`{s}` is called on the type, with `.`: with `->`, the call borrows a value it may change, and a type is not one", .{call.name.text});
            try c.reportFix(call.name.start, "extra-arrow", message, try c.fixIf(call.args.len == 1, .of(e, fix)));
        } else {
            try c.report(e.start, "argument-count", try c.print("`{s}` takes 1 value, {s}, but is given {d}", .{ callee, what, call.args.len }), try c.print("write `{s}`", .{fix}));
        }
        return null;
    }
    const arg = call.args[0];
    if (arg.kind == .borrow_mut) {
        _ = try c.expr(arg.kind.borrow_mut, null);
        try c.reportEdit(arg.start, "extra-mut", try c.print("`{s}` takes {s} read-only, so it is passed without `mut`: `mut` marks a value the call may change", .{ callee, what }), .of(e, fix));
        return null;
    }
    return arg;
}

/// Call std with the argument already checked. For byte order `t` is the unsigned word.
fn numberBuiltinCall(c: *Checker, e: *const ast.Expr, t: Type, arg: *C.Expr) !?C.Call {
    const i = try c.requiredMethod(t, e.kind.method_call.name) orelse return null;
    try c.calls.append(c.arena, i);
    return .{ .func = i, .args = try c.arena.dupe(*C.Expr, &.{arg}), .loc = try c.loc(e.start).save(c.arena) };
}

/// Checks `T.parse(text)`, `e`, on the number type or `bool`, `t`: for every number type
/// `fn T.parse(text: String) ?T`, the value of the text, null when it is no number of the
/// grammar or doesn't fit; compiler-known for `f64` (see `C.Expr.parse`), `std`'s for `f32`
/// and an integer type, including `parse_hex` and `parse_octal` for unsigned types.
fn parseCall(c: *Checker, e: *const ast.Expr, t: Type) !?Method {
    const call = e.kind.method_call;
    const ty_name = @tagName(t);
    const given = if (call.args.len == 1) c.source(stripParens(if (call.args[0].kind == .borrow_mut) call.args[0].kind.borrow_mut else call.args[0])) else "text";
    const name = call.name.text;
    const decimal = std.mem.eql(u8, name, "parse");
    if (t == .bool) {
        for (call.args) |a| try c.argAlone(a);
        const message = try c.print("`bool` has no `parse`: {s}", .{try parseWay(c, t)});
        try c.reportFix(call.name.start, "unknown-function", message, try textFix(c, e, t, given, false));
        return null;
    }
    const callee = try c.print("{s}.{s}", .{ ty_name, name });
    const arg = try soleArg(c, e, callee, "the text", try c.print("{s}({s})", .{ callee, given })) orelse return null;
    // A number literal, which would be read as text. A float one converts to an
    // integer type as the integer it holds, since a float literal doesn't convert.
    if (decimal) switch (stripParens(arg).kind) {
        .int, .float => |_, kind| {
            const value = if (kind == .float and t.isInt()) blk: {
                const lit = stripParens(arg).kind.float;
                const x = std.fmt.parseFloat(f64, lit.digits) catch unreachable;
                if (!std.math.isFinite(x) or x >= 1e30) break :blk given;
                break :blk try c.print("{d}", .{@as(i128, @intFromFloat(@trunc(if (lit.negative) -x else x)))});
            } else given;
            var fix = try literalFix(c, e, ty_name, value);
            fix.lead = "a number literal is not parsed: write ";
            try c.reportEdit(arg.start, "type-mismatch", try c.print("`{s}` takes a `String`, and `{s}` is a number", .{ callee, given }), fix);
            return null;
        },
        else => {},
    };
    if (!decimal and stripParens(arg).kind == .int and stripParens(arg).kind.int.c == null) {
        try c.report(arg.start, "type-mismatch", try c.print("`{s}` takes a `String`, and `{s}` is an integer literal", .{ callee, given }), try c.print("pass the digits as text, as in `{s}(\"17\")`", .{callee}));
        return null;
    }
    const v = try c.expr(arg, .string);
    if (v.type == .err) return null;
    if (v.type != .string) {
        const message = try c.print("`{s}` takes a `String`, and `{s}` is {f}", .{ callee, given, diag.an(try c.tn(v.type)) });
        if (decimal and v.type.isNumber()) {
            try c.reportEdit(arg.start, "type-mismatch", message, .{ .start = e.start, .end = e.end, .text = try c.print("{s}({s})", .{ ty_name, given }), .lead = "a number is converted, not parsed: write " });
        } else {
            try c.report(arg.start, "type-mismatch", message, try c.print("pass the text, as in `{s}(\"{s}\")`", .{ callee, if (t.isFloat()) "1.5" else if (decimal) "15" else "17" }));
        }
        return null;
    }
    if (decimal and try parse_radix.prefix(c, e, arg, t)) return null;
    if (t == .f64) if (try math_habits.parseConstant(c, e, arg)) return null;
    if (t == .f64) return .{ .value = try c.new(t.optional(), .{ .parse = .{ .text = v, .loc = c.loc(e.start) } }) };
    // An integer type's is `std`'s, `fn u32.parse(text: String) ?u32` (`std/string.kova`),
    // and so is `f32`'s (`std/f32.kova`), called with the text checked here.
    return .{ .call = try numberBuiltinCall(c, e, t, v) orelse return null };
}

/// Checks `T.checked(x)`, `e`, on the number type or `bool`, `t`: for every integer type
/// and `f32`, the conversion `T(x)` of a number, as a `?T` that is null where the conversion
/// would fail its check. An integer type's is compiler-known; `f32`'s is `std`'s for an
/// `f64` (`std/f32.kova`), and `f32(x)` of any other number, which never fails.
fn checkedConvert(c: *Checker, e: *const ast.Expr, t: Type) !?Method {
    const call = e.kind.method_call;
    const ty_name = @tagName(t);
    const given = if (call.args.len == 1) c.source(stripParens(if (call.args[0].kind == .borrow_mut) call.args[0].kind.borrow_mut else call.args[0])) else "x";
    if (!t.isInt() and t != .f32) {
        var given_text = false;
        for (call.args) |a| given_text = try c.argAloneType(a) == .string;
        if (given_text and call.args.len == 1) {
            try c.reportFix(call.name.start, "type-mismatch", try c.print("there is no `{s}.checked`, and `{s}` is a `String`, which `T.checked` doesn't take: it converts a number to an integer type or `f32`", .{ ty_name, given }), try textFix(c, e, t, given, true));
        } else if (t == .bool) {
            try c.report(call.name.start, "operand-type", "there is no conversion to `bool`", try c.print("compare instead, as in `{s} != 0`", .{given}));
        } else {
            try c.report(call.name.start, "unknown-function", "there is no `f64.checked`: `f64(x)` of any number never fails its check, so it gives no null", try c.print("convert with `f64({s})`", .{given}));
        }
        return null;
    }
    const callee = try c.print("{s}.checked", .{ty_name});
    const arg = try soleArg(c, e, callee, "the number", try c.print("{s}.checked({s})", .{ ty_name, given })) orelse return null;
    // A number of `c.h` is a name, whose value differs by target: a value of C's type.
    const from_c = cType(arg);
    // A literal's value is known when the program compiles: `u8(5)` checks it then.
    const lit = stripParens(arg);
    if (from_c == null and (lit.kind == .int or lit.kind == .float)) {
        const message = try c.print("`{s}` is a literal, whose value is known when the program compiles, so it needs no check when it runs", .{given});
        if (t == .f32) {
            // An `f32` holds every integer literal's value, rounded; a float literal past its
            // range rounds to an infinity.
            const x = if (lit.kind == .float) std.fmt.parseFloat(f32, lit.kind.float.digits) catch unreachable else 0;
            if (std.math.isInf(x)) {
                try c.reportEdit(arg.start, "checked-literal", try c.print("{s}: it rounds to an infinity in an `f32`, so this is always null", .{message}), try nullFix(c, e, ty_name));
            } else {
                try c.reportEdit(arg.start, "checked-literal", message, try literalFix(c, e, ty_name, given));
            }
        } else if (lit.kind == .float) {
            try c.report(arg.start, "checked-literal", message, try c.print("write an integer literal, as in `{s}(1)`", .{ty_name}));
        } else {
            const n: i128 = if (lit.kind.int.negative) -@as(i128, lit.kind.int.magnitude) else lit.kind.int.magnitude;
            if (n >= t.min() and n <= t.max()) {
                try c.reportEdit(arg.start, "checked-literal", message, try literalFix(c, e, ty_name, given));
            } else {
                try c.reportEdit(arg.start, "checked-literal", try c.print("{s}: {s}, so this is always null", .{ message, try c.doesntFit(lit, t) }), try nullFix(c, e, ty_name));
            }
        }
        return null;
    }
    if (from_c == null and needsContext(arg)) {
        try c.untyped(arg, try c.print("give it a type first, as in `let x: i64 = {s}`, then write `{s}.checked(x)`", .{ given, ty_name }));
        return null;
    }
    const operand = try c.expr(arg, from_c);
    if (operand.type == .err) return null;
    if (operand.type.isOptional()) {
        try c.optionalUse(arg, operand.type, "it can't be converted", .{ try c.print("write `{s}.checked(", .{ty_name}), ")`" }, false);
        return null;
    }
    // Of a `T`: each instance's own, where a constraint grants it.
    if (numeric.setOf(c.table.types(), operand.type).count() > 0) {
        if (!try numeric.convertsOut(c, callee, arg, operand.type)) return null;
        if (t == .f32) return f32Checked(c, e, operand, numeric.granted(numeric.setOf(c.table.types(), operand.type), .float));
        return .{ .value = try c.new(t.optional(), .{ .checked_convert = operand }) };
    }
    if (!operand.type.isNumber()) {
        const message = try c.print("`{s}` converts a number, and `{s}` is {f}", .{ callee, given, diag.an(try c.tn(operand.type)) });
        const fix: Checker.Fix = if (operand.type == .string)
            try c.fixOf(try parsed(c, e, ty_name, given))
        else if (operand.type == .bool)
            try c.fixOf(.{ .start = e.start, .end = e.end, .text = if (t == .f32) try c.print("f32(u8({s}))", .{given}) else try c.print("{s}({s})", .{ ty_name, given }), .lead = "a `bool` always fits, as 0 or 1: write " })
        else
            .{ .text = try c.print("convert a field that holds a number, as in `{s}.checked({s}.x)`", .{ ty_name, given }) };
        try c.reportFix(arg.start, "type-mismatch", message, fix);
        return null;
    }
    if (t == .f32) return f32Checked(c, e, operand, operand.type == .f64);
    return .{ .value = try c.new(t.optional(), .{ .checked_convert = operand }) };
}

/// `f32.checked(operand)`, `e`: where it may be an `f64` (`float`), `std`'s
/// `fn f32.checked(x: f64) ?f32`, given the `f64` that holds it exactly; of an integer or an
/// `f32`, `f32(operand)`, which never fails.
fn f32Checked(c: *Checker, e: *const ast.Expr, operand: *C.Expr, float: bool) !?Method {
    const loc = c.loc(e.start);
    if (!float) return .{ .value = try c.new(Type.f32.optional(), .{ .wrap = try c.new(.f32, .{ .convert = .{ .operand = operand, .loc = loc } }) }) };
    const x = if (operand.type == .f64) operand else try c.new(.f64, .{ .convert = .{ .operand = operand, .loc = loc } });
    return .{ .call = try numberBuiltinCall(c, e, .f32, x) orelse return null };
}

/// The type C gives `arg`, where it is a literal expression with a number of `c.h` in it
/// (see `fromC`).
fn cType(arg: *const ast.Expr) ?Type {
    if (!needsContext(arg)) return null;
    const k = fromC(arg) orelse return null;
    return Type.fromName(k.type orelse return null);
}

/// Checks `T.wrap(x)`, `e`, on the number type or `bool`, `t`: compiler-known for every
/// integer type as the conversion of an integer that keeps its low bits, two's
/// complement, where `T(x)` would fail its check. A float or a `bool` has no bits to
/// keep, and a literal's result is known when the program compiles.
fn wrapConvert(c: *Checker, e: *const ast.Expr, t: Type) !?Method {
    const call = e.kind.method_call;
    const ty_name = @tagName(t);
    const given = if (call.args.len == 1) c.source(stripParens(if (call.args[0].kind == .borrow_mut) call.args[0].kind.borrow_mut else call.args[0])) else "x";
    if (!t.isInt()) {
        for (call.args) |a| try c.argAlone(a);
        if (t == .bool) {
            try c.report(call.name.start, "operand-type", "there is no conversion to `bool`", try c.print("compare instead, as in `{s} != 0`", .{given}));
        } else {
            try c.report(call.name.start, "unknown-function", try c.print("`{s}` has no `wrap`: `T.wrap(x)` keeps the low bits of an integer, so `T` is an integer type", .{ty_name}), try c.print("convert with `{s}({s})`, which is exact or rounds to the nearest", .{ ty_name, given }));
        }
        return null;
    }
    const callee = try c.print("{s}.wrap", .{ty_name});
    const arg = try soleArg(c, e, callee, "the integer", try c.print("{s}.wrap({s})", .{ ty_name, given })) orelse return null;
    // A number of `c.h` is a name, whose value differs by target: a value of C's type.
    const from_c = cType(arg);
    // A literal's value is known when the program compiles, and so is what it wraps to.
    const lit = stripParens(arg);
    if (from_c == null and lit.kind == .float) {
        try c.report(arg.start, "wrap-literal", try c.print("`{s}` keeps the low bits of an integer, and `{s}` is a float literal", .{ callee, given }), try c.print("write an integer literal, as in `{s}(1)`", .{ty_name}));
        return null;
    }
    // A character literal is a byte below 128, which every integer type holds.
    if (lit.kind == .char) {
        try c.reportEdit(arg.start, "wrap-literal", try c.print("`{s}` is a literal, whose value is known when the program compiles, so nothing is left to wrap when it runs", .{given}), .of(e, try c.print("{s}({s})", .{ ty_name, given })));
        return null;
    }
    if (from_c == null and lit.kind == .int) {
        const n: i128 = if (lit.kind.int.negative) -@as(i128, lit.kind.int.magnitude) else lit.kind.int.magnitude;
        const message = try c.print("`{s}` is a literal, whose value is known when the program compiles, so nothing is left to wrap when it runs", .{given});
        if (n >= t.min() and n <= t.max()) {
            try c.reportEdit(arg.start, "wrap-literal", message, try literalFix(c, e, ty_name, given));
            return null;
        }
        const span = @as(i128, 1) << @intCast(t.bits());
        var low = @mod(n, span);
        if (low > t.max()) low -= span;
        const fix: Checker.Edit = if (low == t.max()) .of(e, try c.print("{s}.MAX", .{ty_name})) else if (low == t.min() and t.isSigned()) .of(e, try c.print("{s}.MIN", .{ty_name})) else try literalFix(c, e, ty_name, try c.print("{d}", .{low}));
        try c.reportEdit(arg.start, "wrap-literal", try c.print("{s}: {s}, and its low {d} bits are always {d}", .{ message, try c.doesntFit(lit, t), t.bits(), low }), fix);
        return null;
    }
    if (from_c == null and needsContext(arg)) {
        try c.untyped(arg, try c.print("give it a type first, as in `let x: i64 = {s}`, then write `{s}.wrap(x)`", .{ given, ty_name }));
        return null;
    }
    const operand = try c.expr(arg, from_c);
    if (operand.type == .err) return null;
    if (operand.type.isOptional()) {
        try c.optionalUse(arg, operand.type, "it can't be converted", .{ try c.print("write `{s}.wrap(", .{ty_name}), ")`" }, false);
        return null;
    }
    const s = numeric.setOf(c.table.types(), operand.type);
    if (!operand.type.isInt() and !numeric.granted(s, .integer)) {
        const under = if (s.count() > 0) try c.print(" under `{s}`", .{try numeric.spelled(c, s)}) else if (c.isParam(operand.type)) ", a type parameter" else "";
        const message = try c.print("`{s}` keeps the low bits of an integer, and `{s}` is {f}{s}", .{ callee, given, diag.an(try c.tn(operand.type)), under });
        const fix: Checker.Fix = if (operand.type.isFloat() or s.contains(.float))
            .{ .text = try c.print("convert it to an integer first, which drops its fraction and checks that it fits: `{s}.wrap(i64({s}))`; or `{s}({s})` alone, which checks that it fits in {f}", .{ ty_name, given, ty_name, given, diag.an(ty_name) }) }
        else if (operand.type == .bool)
            try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}({s})", .{ ty_name, given }), .lead = "a `bool` converts to 0 or 1, which always fits: write " })
        else if (operand.type == .string)
            try c.fixOf(try parsed(c, e, ty_name, given))
        else if (intField(c, operand.type)) |f|
            try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}.wrap({s}.{s})", .{ ty_name, given, f }), .lead = "convert the field that holds the integer: " })
        else if (c.isParam(operand.type)) fix: {
            // Under `std::Number`, `std::Signed` or none: `std::Integer` grants it.
            const p = try c.tn(operand.type);
            const to = try numeric.integerOf(c, s);
            const instead = if (s.count() > 0) try c.print(" in place of `{s}`", .{try numeric.spelled(c, s)}) else "";
            break :fix .{ .text = try c.print("constrain `{s}` by `{s}`{s}, as in `{s}: {s}`: `{s}.wrap(x)` of a `{s}` then keeps its low bits", .{ p, to, instead, p, to, ty_name, p }) };
        } else .{ .text = try c.print("pass an integer, as in `{s}.wrap(n)` with `n` an `i64`", .{ty_name}) };
        try c.reportFix(arg.start, "type-mismatch", message, fix);
        return null;
    }
    return .{ .value = try c.new(t, .{ .wrap_convert = operand }) };
}

/// The one number or the exact run of bytes a byte-order conversion reads. The
/// unsigned primitives are declared in std like `parse`; signed integers and floats
/// use the same primitives without a numeric conversion that changes their bits.
fn endianCall(c: *Checker, e: *const ast.Expr, t: Type, op: endian.Op) !?Method {
    const call = e.kind.method_call;
    const callee = try c.print("{s}.{s}", .{ @tagName(t), @tagName(op) });
    const given = if (call.args.len == 1) try c.text(if (call.args[0].kind == .borrow_mut) call.args[0].kind.borrow_mut else call.args[0]) else if (op.from()) "bytes" else "n";
    const arg = try soleArg(c, e, callee, if (op.from()) "the bytes" else "the number", try c.print("{s}({s})", .{ callee, given })) orelse return null;
    const word = endian.word(t) orelse {
        const bytes = try c.table.list.slice(.u8);
        const v = try c.expr(arg, if (op.from()) bytes else t);
        if (v.type != .err) try endian.report(c, e, call.name.start, callee, op, t, arg, v.type, null);
        return null;
    };
    const bytes = try c.table.list.slice(.u8);
    var operand = try c.expr(arg, if (op.from()) bytes else t);
    if (operand.type == .err) return null;
    if (op.from()) {
        operand = try c.wholeSlice(arg, operand, bytes);
        const width = word.bits() / 8;
        if (operand.type != bytes) {
            try c.report(arg.start, "type-mismatch", try c.print("`{s}` takes {d} bytes, and `{s}` is {f}", .{ callee, width, given, diag.an(try c.tn(operand.type)) }), try c.print("pass a `[]u8` of exactly {d} bytes or a `[{d}]u8`", .{ width, width }));
            return null;
        }
        if (byteLength(c, operand)) |got| if (got != width) {
            try c.report(arg.start, "byte-order-length", try c.print("`{s}` needs exactly {d} bytes, and `{s}` holds {d}", .{ callee, width, given, got }), try byteLengthFix(c, arg, operand, width, got));
            return null;
        };
    } else if (operand.type != t) {
        const got = operand.type;
        const fix = if (endian.word(got) != null)
            try c.print("write `{s}.{s}({s})` for that width and type, or `{s}({s}({s}))` to convert the number first", .{ @tagName(got), @tagName(op), given, callee, @tagName(t), given })
        else if (got.isNumber())
            try c.print("convert to the field's type first: `{s}({s}({s}))`", .{ callee, @tagName(t), given })
        else
            try c.print("pass {f}, as in `{s}(0)`", .{ diag.an(@tagName(t)), callee });
        try c.report(arg.start, "type-mismatch", try c.print("`{s}` takes {f}, and `{s}` is {f}", .{ callee, diag.an(@tagName(t)), given, diag.an(try c.tn(got)) }), fix);
        return null;
    }
    if (!op.from() and t != word) operand = try endianBits(c, word, operand);
    const lowered = try numberBuiltinCall(c, e, word, operand) orelse return null;
    if (!op.from() or t == word) return .{ .call = lowered };
    return .{ .value = try endianBits(c, t, try c.new(word, .{ .call = lowered })) };
}

/// The number of bytes a checked string or byte run is known to hold.
pub fn byteLength(c: *Checker, v: *const C.Expr) ?u64 {
    return switch (v.kind) {
        .local => |i| blk: {
            const l = c.locals.items[i];
            if (l.mutable or l.once) break :blk null;
            const b = l.bound orelse break :blk null;
            break :blk byteLength(c, b.value);
        },
        .array_slice => |a| c.table.list.arrayOf(a.type).?.len,
        .str_bytes => |s| byteLength(c, s),
        .string => |s| s.len,
        inline .list_slice, .str_slice => |s| @import("slice_length.zig").range(s.start, s.end, s.inclusive, if (s.end == null) byteLength(c, s.object) else null),
        else => null,
    };
}

/// Keep the field's offset when proposing a new end. If there cannot be a field
/// of this width at that offset, don't suggest a slice that would panic instead.
fn byteLengthFix(c: *Checker, arg: *const ast.Expr, operand: *const C.Expr, width: u64, got: u64) ![]const u8 {
    const e = stripParens(arg);
    const v = if (operand.kind == .str_bytes) operand.kind.str_bytes else operand;
    if (e.kind == .slice) switch (v.kind) {
        inline .list_slice, .str_slice => |s| {
            const whole = byteLength(c, s.object);
            const available = @import("slice_length.zig").range(s.start, null, false, whole);
            const x = e.kind.slice;
            const bytes = try c.defaultSide(x.object);
            if (available == null or available.? >= width) {
                if (x.start) |start| {
                    const at = try c.boundText(start);
                    return c.print("pass the exact field: `{s}[{s}..<" ++ binaryRangeBound("{s} + {d}") ++ "]`", .{ bytes, at, at, width });
                }
                return c.print("pass the exact field: `{s}[..<{d}]`", .{ bytes, width });
            }
            if (whole == width) return c.print("if the field starts at byte 0, pass all of `{s}`; otherwise read from a buffer with {d} bytes at the field's offset", .{ bytes, width });
        },
        else => {},
    };
    if (got > width) return c.print("slice the field out of the input: `{s}[at..<" ++ binaryRangeBound("at + {d}") ++ "]`, where `at` is its byte offset", .{ try c.defaultSide(arg), width });
    return c.print("read from a byte source with {d} bytes at the field's offset, then pass `bytes[at..<" ++ binaryRangeBound("at + {d}") ++ "]`", .{ width, width });
}

fn endianBits(c: *Checker, t: Type, operand: *C.Expr) !*C.Expr {
    return c.new(t, if (t.isFloat() or operand.type.isFloat()) .{ .bits_convert = operand } else .{ .wrap_convert = operand });
}

/// Checks `T.to_bits(x)` or `T.from_bits(n)`, `e`, on the number type or `bool`, `t`:
/// compiler-known for `f64` and `f32`, a float's bits as the unsigned integer of
/// its width (`Type.bitsPair`), and the float made of them. A literal takes the type the
/// call gives it: `f64.from_bits(0x7FF8000000000001)` is the one spelling of a NaN with a
/// payload. On any other type, given another type, or as `T.bits(x)`, the error names the
/// call that does the job.
fn bitsConvert(c: *Checker, e: *const ast.Expr, t: Type) !?Method {
    const call = e.kind.method_call;
    const from = call.name.text[0] == 'f';
    const given = if (call.args.len == 1) c.source(stripParens(if (call.args[0].kind == .borrow_mut) call.args[0].kind.borrow_mut else call.args[0])) else if (from or (t.isFloat() and call.name.text[0] == 'b')) "n" else "x";
    if (!t.isFloat() or std.mem.eql(u8, call.name.text, "bits")) return noBits(c, e, t, given);
    const ints = t.bitsPair().?;
    const callee = try c.print("{s}.{s}", .{ @tagName(t), call.name.text });
    const arg = try soleArg(c, e, callee, if (from) "the integer" else "the float", try c.print("{s}({s})", .{ callee, given })) orelse return null;
    const want = if (from) ints else t;
    const operand = try c.expr(arg, want);
    if (operand.type == .err) return null;
    if (operand.type.isOptional()) {
        try c.optionalUse(arg, operand.type, "its bits can't be read", .{ try c.print("write `{s}(", .{callee}), ")`" }, false);
        return null;
    }
    if (operand.type != want) {
        const got = operand.type;
        const message = if (from)
            try c.print("`{s}` makes {f} of the bits of {f}, and `{s}` is {f}", .{ callee, diag.an(@tagName(t)), diag.an(@tagName(ints)), given, diag.an(try c.tn(got)) })
        else
            try c.print("`{s}` gives the bits of {f}, and `{s}` is {f}", .{ callee, diag.an(@tagName(t)), given, diag.an(try c.tn(got)) });
        // `f64.to_bits(n)` of its bits, the wrong way: the float made of them. Another
        // integer, a `u32` too, is converted to the bits' type.
        const fix = if (!from and got == ints)
            try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}.from_bits({s})", .{ @tagName(t), given }), .lead = try c.print("{f} holds the bits of {f}, which `from_bits` makes: write ", .{ diag.an(@tagName(got)), diag.an(@tagName(t)) }) })
        else
            try bitsFix(c, e, if (from) t else ints, got, given);
        try c.reportFix(arg.start, "type-mismatch", message, fix);
        return null;
    }
    return .{ .value = try c.new(if (from) t else ints, .{ .bits_convert = operand }) };
}

/// Reports `T.bits(…)`, `e`, on the number type or `bool`, `t`, or `T.to_bits(…)` or
/// `T.from_bits(…)` on one that isn't a float, given `given`, its one argument: a float's
/// bits are read and made on the float's type.
fn noBits(c: *Checker, e: *const ast.Expr, t: Type, given: []const u8) !?Method {
    const call = e.kind.method_call;
    var got: Type = .err;
    for (call.args) |a| got = try c.argAloneType(a);
    if (call.args.len != 1) got = .err;
    const at = call.name.start;
    const message = try c.print("`{s}` has no `{s}`: a float's bits are read on its type, `f64.to_bits(x)` as a `u64` and `f32.to_bits(x)` as a `u32`, and `f64.from_bits(n)` and `f32.from_bits(n)` make the float back", .{ @tagName(t), call.name.text });
    if (t != .bool and got != .err) {
        try c.reportFix(at, "unknown-function", message, try bitsFix(c, e, t, got, given));
    } else {
        try c.report(at, "unknown-function", message, try c.print("write one of them, as in {s}", .{try bitsExample(c, t)}));
    }
    return null;
}

/// The call of the bits of a float that makes, or with an integer `t`, reads, a `t`, for
/// an error's fix: `f64.from_bits(n)` with `n` a `u64`, `f64.to_bits(x)` with `x` an `f64`.
fn bitsExample(c: *Checker, t: Type) ![]const u8 {
    const p = t.bitsPair() orelse return "`f64.to_bits(x)` with `x` an `f64`";
    if (t.isFloat()) return c.print("`{s}.from_bits(n)` with `n` {f}", .{ @tagName(t), diag.an(@tagName(p)) });
    return c.print("`{s}.to_bits(x)` with `x` {f}", .{ @tagName(p), diag.an(@tagName(p)) });
}

/// The fix of a value of `t` made of the bits of `given`, `e`, of type `got`, where no call
/// of the bits of a float does it as written: between integers `T.wrap`, which keeps the
/// bits, or a widening, which can't fail; a float's bits read on its type, wrapped to a
/// signed `t` of their width; and an integer made a float through the unsigned type of its
/// width, as `f64.from_bits(u64.wrap(i))`, or read back as the float a float's bits came from:
/// `f64.from_bits(y)` of an `f64` meant `f64.to_bits(y)`.
fn bitsFix(c: *Checker, e: *const ast.Expr, t: Type, got: Type, given: []const u8) !Checker.Fix {
    const ty_name = @tagName(t);
    const got_name = try c.tn(got);
    if (t.isInt() and got.isInt()) {
        if (t == got) return c.fixOf(.{ .start = e.start, .end = e.end, .text = given, .lead = try c.print("it is already {f}, with its bits: write ", .{diag.an(ty_name)}) });
        // A widening can't fail, and is written as one: `u64(b)` of a `u8`.
        if (t.holdsAll(got)) return c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}({s})", .{ ty_name, given }), .lead = try c.print("{f} always fits in {f}: write ", .{ diag.an(got_name), diag.an(ty_name) }) });
        return c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}.wrap({s})", .{ ty_name, given }), .lead = if (t.bits() < got.bits()) "between integer types, `T.wrap(x)` keeps the low bits: write " else "between integer types, `T.wrap(x)` keeps the bits: write " });
    }
    if (got.isFloat()) {
        const bits = got.bitsPair().?;
        const read = try c.print("{s}.to_bits({s})", .{ got_name, given });
        if (t.isFloat()) return c.fixOf(.{ .start = e.start, .end = e.end, .text = read, .lead = try c.print("for the bits of `{s}`, write ", .{given}), .note = if (t == got) "" else try c.print(", or `{s}({s})` for its value as {f}", .{ ty_name, given, diag.an(ty_name) }) });
        if (t.isSigned() and t.bits() == bits.bits()) return c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}.wrap({s})", .{ ty_name, read }), .lead = try c.print("the bits of {f} are {f}; as {f}, write ", .{ diag.an(got_name), diag.an(@tagName(bits)), diag.an(ty_name) }) });
        return c.fixOf(.{ .start = e.start, .end = e.end, .text = read, .lead = try c.print("the bits of {f} are {f}: write ", .{ diag.an(got_name), diag.an(@tagName(bits)) }) });
    }
    if (!got.isInt()) return .{ .text = try c.print("pass the number whose bits it {s}, as in {s}", .{ if (t.isFloat()) "takes" else "reads", try bitsExample(c, t) }) };
    // An integer made a float: of the float of its width, through the unsigned type of it;
    // a narrower one, of `t`'s.
    const unsigned: Type = switch (got.bits()) {
        64 => .u64,
        32 => .u32,
        else => t.bitsPair().?,
    };
    const float = unsigned.bitsPair().?;
    const inner = if (got == unsigned) given else if (unsigned.holdsAll(got)) try c.print("{s}({s})", .{ @tagName(unsigned), given }) else try c.print("{s}.wrap({s})", .{ @tagName(unsigned), given });
    const lead = if (float != t)
        try c.print("{f} holds the bits of {f}: write ", .{ diag.an(got_name), diag.an(@tagName(float)) })
    else if (got == unsigned)
        try c.print("{f} is made of {f}'s bits on its type: write ", .{ diag.an(ty_name), diag.an(got_name) })
    else
        try c.print("make it {f} first, keeping its bits: write ", .{diag.an(@tagName(unsigned))});
    return c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}.from_bits({s})", .{ @tagName(float), inner }), .lead = lead });
}

/// The side of `e`, `l op r`, that isn't a literal, `l` where `left`, checked as a comparison
/// checks it, where a search's fix sees the comparison (`containers.searchTest`).
fn searchSide(c: *Checker, e: *const ast.Expr, op: ast.BinOp, l: *const ast.Expr, r: *const ast.Expr, left: bool, want: ?Type) !*C.Expr {
    const side = if (left) l else r;
    const saved = c.containers.search_test;
    c.containers.search_test = containers.searchTest(e, op, l, r);
    defer c.containers.search_test = saved;
    return if (op == .eq or op == .ne) c.exprAny(side, want) else c.expr(side, want);
}

/// The point of time the left side of `l op r` is, where the right side or the place
/// shows it before the left is checked: `r`'s declared type for `P - P` or a comparison
/// of points when `r` is a local or a field of one, the place's type for `P + D` and
/// `P - D`. So another language's clock read on the left reads that point's clock, as
/// `Date.now() - start` (`Clock.wanted`), and its fix doesn't mix the two clocks.
fn pointLeft(c: *Checker, op: ast.BinOp, r: *const ast.Expr, want: ?Type) !?Type {
    if (op == .sub or op.isComparison()) {
        if (@import("views.zig").pathType(c, try c.pathOf(stripParens(r)))) |t| if (isPoint(c, t.base())) return t.base();
    }
    if (op == .add or op == .sub) if (want) |w| if (isPoint(c, w.base())) return w.base();
    return null;
}

/// Whether the right side of `l op r` is a point of `l`'s type `t`, as `start - Date.now()`
/// (see `pointLeft`).
fn pointRight(c: *Checker, op: ast.BinOp, t: Type) bool {
    return (op == .sub or op.isComparison()) and isPoint(c, t);
}

/// `null` in place of `e`, a value that is always null; `null` alone has no type, so in
/// the `let` or `var` without one whose value it is, the declaration gets `?ty`. As the
/// left side of `??`, the `??` is its right side instead, since `null ?? b` doesn't compile.
fn nullFix(c: *Checker, e: *const ast.Expr, ty: []const u8) !Checker.Edit {
    // `null ?? b` is `b`, a literal given the type where the place doesn't give one.
    if (c.statement.defaulted) |d| if (stripParens(d.e.kind.binary.lhs) == e) {
        const b = try c.text(d.e.kind.binary.rhs);
        return if (needsContext(d.e.kind.binary.rhs) and !d.typed) literalFix(c, d.e, ty, b) else .of(d.e, b);
    };
    if (c.statement.untyped_let) |u| if (u.value == e) return .{ .start = u.span[0], .end = u.span[1], .text = try c.print("{s}: ?{s} = null", .{ u.decl, ty }) };
    return .of(e, "null");
}

/// `ty(lit)`, the number literal `lit` given a type, in place of `e`; `fixOf` writes it as the
/// formatter does, `let x: ty = lit`, in the `let` or `var` without a type whose value `e` is.
fn literalFix(c: *Checker, e: *const ast.Expr, ty: []const u8, lit: []const u8) !Checker.Edit {
    return .of(e, try c.print("{s}({s})", .{ ty, lit }));
}

/// `T.parse(given)` in place of `e`, a conversion of text.
fn parsed(c: *Checker, e: *const ast.Expr, ty_name: []const u8, given: []const u8) !Checker.Edit {
    return .{ .start = e.start, .end = e.end, .text = try c.print("{s}.parse({s})", .{ ty_name, given }), .lead = try c.print("text becomes a number through `{s}.parse(text)`: write ", .{ty_name}) };
}

/// The name of the first integer field of `t`, a struct of the program's own, for a fix;
/// null for any other type, or a struct with no such field.
fn intField(c: *Checker, t: Type) ?[]const u8 {
    const s = t.namedIndex() orelse return null;
    const info = c.table.typeAt(s).*;
    if (info.src.in_std or info.variants != null or info.iface != null or info.param or info.pointer or info.func != null or info.array != null) return null;
    for (info.fields) |f| if (f.type.isInt()) return f.name;
    return null;
}

/// Whether `.hash()` on a value of type `t` is the compiler's (see `hashCall`): a
/// number, a `bool`, a `String`, an array, a type parameter whose interface has no
/// `hash`, or a struct or an enum that implements `std::Hash` and doesn't write `hash`.
pub fn compilerHashes(c: *Checker, t: Type) bool {
    if (t.isNumber() or t == .bool or t == .string or c.table.list.arrayOf(t) != null) return true;
    const s = t.namedIndex() orelse return false;
    const info = c.table.typeAt(s).*;
    if (info.param) return c.table.findAttached(s, "hash") == null;
    if (info.iface != null) return false;
    const d = c.table.typeAt(info.decl(s)).*;
    return d.std_ifaces.contains(.hash) and !d.own_hash;
}

/// Checks `x.hash()` on `receiver`, `x`, of a type `compilerHashes` accepts: an integer,
/// a `bool`, a `String`, an array, or a type parameter that `std::Hash` constrains, whose
/// type argument's hash the instance takes. Reports it on a float, on an array whose items
/// have none, and on a type parameter without `std::Hash`. The `hash` of a struct or an enum that implements
/// `std::Hash` is an ordinary call.
pub fn hashCall(c: *Checker, e: *const ast.Expr, receiver: *C.Expr) !?Method {
    const call = e.kind.method_call;
    const t = receiver.type;
    const param = t.namedIndex() != null;
    for (call.args) |a| try c.argAlone(a);
    const x = c.source(call.object);
    if (t.isFloat()) {
        try c.report(call.name.start, "no-function", try c.print("`{s}` is {f}, which has no `.hash()`: a float isn't equal to itself when it is NaN, so it can't find itself as a key", .{ x, diag.an(try c.tn(t)) }), "hash an integer that counts what the float measures, as `u64(x * 1000.0)` for thousandths");
        return null;
    }
    if (param and !c.table.typeAt(t.namedIndex().?).param) if (c.table.list.unhashed(t)) |b| {
        // In a generic body, the fix is the constraint, as `T` in `Pair<T, u8>` needs.
        if (b.namedIndex() != null and c.table.typeAt(b.namedIndex().?).param) {
            const p = try c.tn(b);
            const holds = if (c.table.list.whyLacks(t.base(), .hash)) |u|
                try c.print("and {s}", .{try conditionWhy(c.diags, c.table.list, u, c.src)})
            else
                try c.print("which holds the type parameter `{s}`", .{p});
            try c.report(call.name.start, "type-parameter", try c.print("`{s}` is {f}, {s}: `.hash()` needs `{s}: std::Hash`, and a body can move or drop a value of a type parameter, and use what its constraints grant", .{ x, diag.an(try c.tn(t)), holds, p }), try hashParamFix(c, b));
            return null;
        }
        const why = try lackText(c.diags, c.table.list, t, .hash, c.src) orelse try c.print("it holds {f}, which has none", .{diag.an(try c.tn(b))});
        try c.report(call.name.start, "no-function", try c.print("`{s}` is {f}, which has no `.hash()`: {s}", .{ x, diag.an(try c.tn(t)), why }), try hashFix(c.diags, c.table.types(), b, c.src));
        return null;
    };
    if (param and !c.table.list.hashed(t)) {
        const p = try c.tn(t);
        const s = numeric.setOf(c.table.types(), t);
        const why = if (s.count() > 0) try c.print("`{s}` doesn't extend it", .{try numeric.spelled(c, s)}) else "a body can move or drop a value of a type parameter, and use what its constraints grant";
        try c.report(call.name.start, "type-parameter", try c.print("`{s}` is {f}, a type parameter, and `.hash()` needs `{s}: std::Hash`: {s}", .{ x, diag.an(p), p, why }), try hashParamFix(c, t));
        return null;
    }
    if (call.arrow) {
        try c.reportEdit(call.name.start, "extra-arrow", try c.print("`hash` only reads `{s}`, so it is called with `.`: `->` marks a call that may change the value it is called on", .{x}), .of(e, try c.print("{s}.hash()", .{try c.receiverText(call.object)})));
        return null;
    }
    if (call.args.len > 0) {
        try c.reportEdit(e.start, "argument-count", try c.print("`hash` takes no values besides the `{s}` it is called on, but is given {d}", .{ try c.tn(t), call.args.len }), .of(e, try c.print("{s}.hash()", .{try c.receiverText(call.object)})));
        return null;
    }
    return .{ .value = try c.new(.u64, .{ .hash = .{ .operand = receiver, .loc = c.loc(call.name.start) } }) };
}

/// Whether `name` is a function of an interface of the module that a value of type `t`
/// has: `t` is the interface, a type parameter it constrains, or a type that gives it
/// the function.
pub fn ifaceFunction(c: *Checker, t: Type, name: []const u8) bool {
    const s = t.namedIndex() orelse return false;
    if (c.table.typeAt(s).iface != null) return true;
    const f = c.table.findAttached(s, name) orelse return false;
    if (c.table.sigAt(f).kind == .constraint) return true;
    const by = c.table.sigAt(f).fixed_by orelse return false;
    return !std.mem.startsWith(u8, by, "std::");
}

/// A comparison-shaped call with no named method. Only offer an infix edit when
/// the same type and constraint checks that admit an operator admit these operands.
pub fn operatorCall(c: *Checker, e: *const ast.Expr, receiver: ?Type, type_on: ?Type) !bool {
    const call = e.kind.method_call;
    const base = declared.comparisonHabit(call.name.text) orelse return false;
    if (call.arrow or call.args.len != @as(usize, if (receiver == null) 2 else 1)) return false;
    const a = if (receiver == null) call.args[0] else call.object;
    const b = call.args[call.args.len - 1];
    const op = base.binary().?;
    const lt = receiver orelse try c.argAloneType(a);
    const rt = if (lt != .err and try calls.scanLiteral(c, b) and givesContext(c, op, lt))
        (try c.expr(b, try contextFor(c, lt, b))).type
    else
        try c.argAloneType(b);
    const message = try c.print("there is no comparison function `{s}`", .{call.name.text});
    if (lt == rt and lt != .err and (type_on == null or type_on.? == lt) and
        (if (base == .eq) c.table.list.unequal(lt) == null else c.table.list.ordered(lt)))
    {
        const text = try c.print("{s} {s} {s}", .{ try c.defaultSide(a), op.symbol(), try c.defaultSide(b) });
        try c.reportEdit(call.name.start, "operator-function", try c.print("{s}: use the `{s}` operator", .{ message, op.symbol() }), .of(e, text));
        // The operand types agree. Recheck the edit for rules that also need the
        // expression, such as a comparison against a bound that settles its result.
        c.diags.items.items[c.diags.items.items.len - 1].verify_edit = .compile;
    } else {
        try c.report(call.name.start, "unknown-function", message, "use a named function that accepts these operands");
    }
    return true;
}

/// Whether `T(x)` converts a value of `from` to `to`, a different type: between number
/// types, and from `bool` to an integer type.
pub fn converts(from: Type, to: Type) bool {
    return (to.isNumber() and from.isNumber()) or (from == .bool and to.isInt());
}

/// `x` converted to `to`, for a fix: `T(x)`, or the number a `bool` literal gives,
/// so `size = true` is fixed by `size = 1`, not `size = u8(true)`.
pub fn converted(c: *Checker, to: Type, x: *const ast.Expr) ![]const u8 {
    if (x.kind == .bool) return if (x.kind.bool) "1" else "0";
    return c.print("{s}({s})", .{ try c.tn(to), try c.text(x) });
}

/// The words before `converted(to, x)` in a fix: a `bool` literal is replaced, not
/// converted.
pub fn convertVerb(x: *const ast.Expr, comptime object: []const u8) []const u8 {
    return if (x.kind == .bool) "write the number" else "convert " ++ object;
}

/// A step of integer arithmetic on literals alone, as `200 + 100`, and its value, or one
/// that divides by zero.
const Step = struct { e: *const ast.Expr, value: i256 = 0, by_zero: bool = false };

/// The values an integer of a type holds, `lo` to `hi`, and how a step that can't fail its
/// check (`+%`, a shift, `&`, `~`) comes out past them: wrapped in `one`, the type itself;
/// unknown in a type parameter, whose instances differ there; and unknown in `exact`
/// arithmetic, which has no type to wrap in.
const Range = struct {
    lo: i256,
    hi: i256,
    one: ?Type = null,
    exact: bool = false,

    fn of(t: Type) Range {
        return .{ .lo = t.min(), .hi = t.max(), .one = t };
    }

    fn holds(r: Range, v: i256) bool {
        return v >= r.lo and v <= r.hi;
    }

    /// `v`, the exact value of a step that can't fail its check, as the program has it.
    fn wrapped(r: Range, v: i256) ?i256 {
        if (r.exact) return null;
        if (r.holds(v)) return v;
        const t = r.one orelse return null;
        const m = @as(i256, 1) << @intCast(t.bits());
        return @mod(v - t.min(), m) + t.min();
    }
};

/// The value of `e`, integer literals joined by arithmetic, each step worked out in `r` as
/// the program would at run time; null for another form, a literal `r` doesn't hold, which
/// has its own error (`exprOf`), or a shift by what its own check refuses; and null with
/// `over` set at the first step that would fail its check: one `r` doesn't hold, as
/// `200 + 100` in `u8(200 + 100 - 100)`, or a division by zero.
fn folded(e: *const ast.Expr, r: Range, over: *?Step) ?i256 {
    const v: i256 = switch (e.kind) {
        .int => |n| {
            const v: i256 = if (n.negative) -@as(i256, n.magnitude) else n.magnitude;
            return if (r.holds(v)) v else null;
        },
        .paren => |inner| return folded(inner, r, over),
        .unary => |u| switch (u.op) {
            .neg => -(folded(u.operand, r, over) orelse return null),
            .bit_not => return r.wrapped(-(folded(u.operand, r, over) orelse return null) - 1),
            else => return null,
        },
        .binary => |b| blk: {
            const x = folded(b.lhs, r, over) orelse return null;
            const y = folded(b.rhs, r, over) orelse return null;
            if ((b.op == .div or b.op == .rem) and y == 0) {
                over.* = .{ .e = e, .by_zero = true };
                return null;
            }
            // A shift by a type's width or more has its own error; a type parameter's
            // narrowest is 8 bits.
            const width: i256 = if (r.one) |t| t.bits() else 8;
            if ((b.op == .shl or b.op == .shr) and (y < 0 or y >= width)) return null;
            break :blk switch (b.op) {
                .add => x + y,
                .sub => x - y,
                .mul => x * y,
                .div => @divTrunc(x, y),
                .rem => @rem(x, y),
                .add_wrap => return r.wrapped(x + y),
                .sub_wrap => return r.wrapped(x - y),
                .mul_wrap => return r.wrapped(x * y),
                .shl => return r.wrapped(x << @intCast(y)),
                .shr => return r.wrapped(x >> @intCast(y)),
                .bit_and => return r.wrapped(x & y),
                .bit_or => return r.wrapped(x | y),
                .bit_xor => return r.wrapped(x ^ y),
                else => return null,
            };
        },
        else => return null,
    };
    if (r.holds(v)) return v;
    over.* = .{ .e = e, .value = v };
    return null;
}

/// Whether an integer literal expression and all its arithmetic steps fit in `t`.
pub fn integerFits(e: *const ast.Expr, t: Type) bool {
    var over: ?Step = null;
    return folded(e, .of(t), &over) != null;
}

/// Whether `t`, an integer type, holds every integer literal of `e`, the items of an array
/// literal and a call's arguments included, and each step of arithmetic on literals alone:
/// a type a fix may give `e`. What isn't a literal, as a name, isn't looked at.
pub fn literalsHold(e: *const ast.Expr, t: Type) bool {
    return switch (e.kind) {
        .int => integerFits(e, t),
        .paren => |inner| literalsHold(inner, t),
        .unary, .binary => {
            const parts: [2]?*const ast.Expr = if (e.kind == .unary) .{ e.kind.unary.operand, null } else .{ e.kind.binary.lhs, e.kind.binary.rhs };
            for (parts) |p| if (p) |x| if (!literalsHold(x, t)) return false;
            var over: ?Step = null;
            _ = folded(e, .of(t), &over);
            return over == null;
        },
        .array_lit => |items| for (items) |x| {
            if (!literalsHold(x, t)) break false;
        } else true,
        inline .call, .path_call, .method_call => |call| for (call.args) |x| {
            if (!literalsHold(x, t)) break false;
        } else true,
        else => true,
    };
}

/// Reports the first step of `e`, integer arithmetic on literals alone given the type `t`
/// (`needsContext`), that fails its check where the program works it out in `t`, as
/// `200 + 100` in `let x: u8 = 200 + 100 - 100`, or divides by zero; returns whether it
/// reported one. `t` is an integer type, or a type
/// parameter under numeric constraints, whose every integer type each step must fit, as
/// its literals must. Wherever a type reaches such arithmetic it is checked here
/// (`exprOf`), a conversion's and a `const`'s included. It is worked out only to check it:
/// what runs is never replaced by its value.
pub fn literalSteps(c: *Checker, e: *const ast.Expr, t: Type) !bool {
    const x = stripParens(e);
    if (x.kind != .binary and x.kind != .unary) return false;
    const s = numeric.setOf(c.table.types(), t);
    if (!t.isInt() and s.count() == 0) return false;
    // Of a type parameter, what every integer type it admits holds.
    var r: Range = if (t.isInt()) .of(t) else .{ .lo = std.math.minInt(i256), .hi = std.math.maxInt(i256) };
    if (!t.isInt()) for (Type.integers) |i| if (numeric.admits(s, i)) {
        r.lo = @max(r.lo, i.min());
        r.hi = @min(r.hi, i.max());
    };
    if (!t.isInt() and r.lo == std.math.minInt(i256)) return false;
    var over: ?Step = null;
    _ = folded(x, r, &over);
    const step = over orelse return false;
    if (step.by_zero) {
        try c.report(step.e.start, "literal-range", try c.print("`{s}` divides by zero", .{c.source(step.e)}), "correct the value");
        return true;
    }
    const value = std.math.lossyCast(i128, step.value);
    const each: []const u8 = if (stripParens(step.e) == x) "" else try c.print(": each step is worked out in `{s}`, as the program would run it", .{try c.tn(t)});
    // The whole fits where a step doesn't, as `u32(1 - 2 + 5)`: the steps' order is the fault.
    var exact_over: ?Step = null;
    const exact = folded(x, .{ .lo = std.math.minInt(i128), .hi = std.math.maxInt(i128), .exact = true }, &exact_over);
    const ordered = if (exact != null and r.holds(exact.?)) try c.print("order the steps so that each fits in `{s}`, or write the value it comes to, `{d}`", .{ try c.tn(t), exact.? }) else null;
    if (t.isInt()) {
        const fix = ordered orelse if (wholeIn(x, t, value)) |w| try c.print("use a type that holds it, such as `{s}`", .{try c.tn(w)}) else "correct the value";
        try c.report(step.e.start, "literal-range", try c.print("`{s}` is {d}, which doesn't fit in `{s}`, which holds {d} to {d}{s}", .{ c.source(step.e), step.value, try c.tn(t), t.min(), t.max(), each }), fix);
        return true;
    }
    // The narrowest admitted type that can't hold it, as `numeric.literal` names.
    const short = for (Type.integers) |i| {
        if (numeric.admits(s, i) and (step.value < i.min() or step.value > i.max())) break i;
    } else unreachable;
    const p = try c.tn(t);
    const fix = ordered orelse if (wholeIn(x, if (value < 0) .i32 else .u32, value)) |from| try numeric.convertFix(c, s, p, try c.print("{s}({s})", .{ try c.tn(from), c.source(x) })) else "correct the value";
    try c.report(step.e.start, "literal-range", try c.print("`{s}` is {d}, which doesn't fit every type `{s}` admits: `{s}`, given for `{s}`, holds {d} to {d}{s}", .{ c.source(step.e), step.value, try numeric.spelled(c, s), try c.tn(short), p, short.min(), short.max(), each }), fix);
    return true;
}

/// The narrowest integer type at least as wide as `t` that holds `value`, the step that
/// failed, and works out every step of `x`, as `u32` for `100 * 100 * 100` where `u16`
/// holds 10000 and not the whole; null if none does.
fn wholeIn(x: *const ast.Expr, t: Type, value: i128) ?Type {
    const floors: []const Type = if (t.isSigned()) &.{ .i8, .i16, .i32, .i64 } else &.{ .u8, .u16, .u32, .u64 };
    for (floors) |f| if (f.bits() >= t.bits()) if (widerType(f, value, value)) |w| {
        var over: ?Step = null;
        if (folded(x, .of(w), &over) != null) return w;
    };
    return null;
}

/// Checks `T(x)`, `call`, with `callee` the type it names and `args` its arguments.
pub fn conversion(c: *Checker, call: *const ast.Expr, callee: ast.Name, args: []*ast.Expr) !*C.Expr {
    const target = Type.fromName(callee.text) orelse {
        try c.report(callee.start, "unknown-name", try c.print("there is no type or function `{s}`", .{callee.text}), "a conversion names a number type, as in `u32(x)`");
        return c.err_expr;
    };
    return conversionTo(c, call, callee, args, target);
}

pub fn conversionTo(c: *Checker, call: *const ast.Expr, callee: ast.Name, args: []*ast.Expr, target: Type) !*C.Expr {
    if (target.isLanes()) {
        for (args) |a| try c.argAlone(a);
        const one = args.len == 1;
        const message = try c.print("there is no conversion to `{s}`: conversions between lane types are not built yet", .{callee.text});
        if (target.isVector()) {
            try c.reportFix(callee.start, "operand-type", try c.print("{s}, and a vector with every lane `x` is `{s}.filled(x)`", .{ message, callee.text }), try c.fixIf(one, .{ .start = call.start, .end = call.end, .text = try c.print("{s}.filled({s})", .{ callee.text, if (one) c.source(args[0]) else "x" }), .lead = "for every lane `x`, write " }));
        } else {
            try c.report(callee.start, "operand-type", message, "a mask is what a comparison of two vectors gives, as `a < b`");
        }
        return c.err_expr;
    }
    if (target == .bool) {
        try c.report(callee.start, "operand-type", "there is no conversion to `bool`", try c.print("compare instead, as in `{s} != 0`", .{if (args.len == 1) try c.text(args[0]) else "x"}));
        return c.err_expr;
    }
    if (args.len != 1) {
        try c.report(callee.start, "argument-count", try c.print("a conversion takes one value, but is given {d}", .{args.len}), try c.print("write `{s}(x)`", .{callee.text}));
        return c.err_expr;
    }
    const arg = args[0];
    const cast_probe = if (c.src.cast_probe) |p| (if (p.at == call.start) p else null) else null;
    if (cast_probe) |p| p.checked = true;
    // The constant expression inside takes the conversion's type, as a `let` with the type
    // written gives it: `u8(255 - 44)` is a `u8`, `u8(300)` doesn't compile, and each step
    // of integer arithmetic is worked out in the type, as it would be at run time, so
    // `u8(200 + 100)` doesn't either (`literalSteps`). Nothing is converted at run time.
    if (needsContext(arg)) {
        // Float arithmetic converted to an integer type: computed as an `f64`, then
        // converted, which drops the fraction.
        if (target.isInt() and stripParens(arg).kind != .float and floatDefault(arg)) {
            const ty = std.mem.trimEnd(u8, c.src.text[call.start..arg.start], "( ");
            try c.reportEdit(arg.start, "type-mismatch", try c.print("`{s}` is float arithmetic, which `{s}(…)` can't give its type: `{s}` is an integer type", .{ c.source(arg), ty, ty }), .{ .start = call.start, .end = call.end, .text = try c.print("{s}(f64({s}))", .{ ty, c.source(arg) }), .lead = "work it out as an `f64` and convert that: ", .note = ", which drops the fraction" });
            return c.err_expr;
        }
        return c.expr(arg, target);
    }
    const outer = c.math.conversion;
    c.math.conversion = .{ .call = call, .arg = arg, .target = target };
    const operand = try c.expr(arg, null);
    c.math.conversion = outer;
    if (operand.type == .err) return c.err_expr;
    if (operand.type.isOptional()) {
        try c.optionalUse(arg, operand.type, "it can't be converted", .{ try c.print("write `{s}(", .{callee.text}), ")`" }, false);
        return c.err_expr;
    }
    if (operand.type.namedIndex()) |s| if (c.table.typeAt(s).isEnum()) {
        const info = c.table.typeAt(s).*;
        try c.report(arg.start, "operand-type", try c.print("there is no conversion from `{s}`, an enum, to a number", .{try c.named(info)}), try c.print("write a `match` with an assignment or `return` on the line inside each arm, or a function on `{s}` that returns the number, as in `fn ({s}: {s}).code() {s}`", .{ try c.named(info), valueName("_", try c.named(info)), try c.named(info), callee.text }));
        return c.err_expr;
    };
    // A `bool` converts to an integer type, as 0 or 1, so branchless code adds a
    // comparison's result, as `b += usize(right)`.
    if (operand.type == .bool and target.isFloat()) {
        const fix = if (arg.kind == .bool)
            try c.print("write the number, as in `{s}`", .{try boolNumber(c, target, arg)})
        else
            try c.print("convert it to an integer first, as in `{s}`, which gives 0 or 1", .{try boolNumber(c, target, arg)});
        try c.report(arg.start, "operand-type", "there is no conversion from `bool` to a float", fix);
        return c.err_expr;
    }
    // `f64(x)` of a `T`: each instance's own conversion, where a constraint grants it.
    if (c.isParam(operand.type)) {
        if (!try numeric.convertsOut(c, callee.text, arg, operand.type)) return c.err_expr;
        if (cast_probe != null) try c.report(callee.start, "cast-choice", "this conversion may fail for some types of the argument", "choose what should happen to values outside the target type's range");
        return c.new(target, .{ .convert = .{ .operand = operand, .loc = c.loc(callee.start) } });
    }
    if (!converts(operand.type, target)) {
        const fix = if (operand.type == .string)
            try c.print("a conversion takes a number; to convert a byte, write `{s}({s}[i])`", .{ callee.text, try c.text(arg) })
        else
            try c.print("a conversion takes a number; to convert a field, write it, as in `{s}({s}.x)`", .{ callee.text, try c.text(arg) });
        try c.report(arg.start, "operand-type", try c.print("there is no conversion from `{s}`", .{try c.tn(operand.type)}), fix);
        return c.err_expr;
    }
    const site = c.loc(callee.start);
    if (try exprs.intConversionFails(c, target, arg, operand, site)) return c.err_expr;
    if (cast_probe != null) try checkCastRange(c, callee, target, arg, operand.type);
    return c.new(target, .{ .convert = .{ .operand = operand, .loc = site } });
}

/// An edit can't pick what to do to out-of-range values: the foreign cast may wrap
/// or saturate rather than fail the way Kova's numeric conversion does.
fn checkCastRange(c: *Checker, callee: ast.Name, target: Type, arg: *const ast.Expr, from: Type) !void {
    const wraps = target.isInt() and from.isInt() and !target.holdsAll(from);
    const may_fail = wraps or (target.isInt() and from.isFloat()) or (target == .f32 and from == .f64);
    if (!may_fail) return;
    const x = c.source(arg);
    const range = try c.print("`{s}.checked({s})` to get `null` if the value does not fit, or `{s}({s})` to convert and panic if it does not fit", .{ callee.text, x, callee.text, x });
    const fix = if (wraps)
        try c.print("write `{s}.wrap({s})` to keep the low bits, {s}", .{ callee.text, x, range })
    else
        try c.print("write {s}", .{range});
    try c.report(callee.start, "cast-choice", "the conversion can fail for values outside the target type's range", fix);
}

/// Checks `[N]T(lit)` or `[_]T(lit)`, which gives the array literal `lit` its type, as
/// `u32(5)` gives one to a number; `_` is its length. An array is not converted whole:
/// anything but a literal is reported, with the loop that converts it item by item.
pub fn arrayConversion(c: *Checker, callee: ast.Name, args: []*ast.Expr) !*C.Expr {
    if (args.len != 1) {
        for (args) |a| _ = try c.expr(a, .err);
        try c.report(callee.start, "argument-count", try c.print("a conversion takes one value, but is given {d}", .{args.len}), try c.print("give the items in one literal: `{s}([a, b])`", .{callee.text}));
        return c.err_expr;
    }
    const arg = args[0];
    if (arg.kind == .array_lit) return c.arrayLit(arg, try c.resolveTypeOver(callee, arg.kind.array_lit.len));
    const close = std.mem.indexOfScalar(u8, callee.text, ']').?;
    const len_text = callee.text[1..close];
    const item_text = callee.text[close + 1 ..];
    if (needsContext(arg)) {
        try c.report(arg.start, "array-conversion", try c.print("`{s}(…)` gives a type to an array literal directly inside it, and `{s}` is a number", .{ callee.text, try c.text(arg) }), try c.print("for an array of one value, write `[{s}]{s}.filled({s})`", .{ if (std.mem.eql(u8, len_text, "_")) "4" else len_text, item_text, try c.text(arg) }));
        return c.err_expr;
    }
    // The array or list `arg` is, to convert it in a loop.
    const v = try c.expr(arg, null);
    if (v.type == .err) return c.err_expr;
    const len: ?u64 = if (c.table.list.arrayOf(v.type)) |a| a.len else null;
    const x = try c.text(arg);
    const item = try c.resolveType(.{ .text = item_text, .start = callee.start + @as(u32, @intCast(close)) + 1 });
    if (item == .err) return c.err_expr;
    const conv = if (item.isNumber()) try c.print("{s}(x)", .{item_text}) else "x";
    const fix = if (len != null or !std.mem.eql(u8, len_text, "_")) blk: {
        const n = if (std.mem.eql(u8, len_text, "_")) try c.print("{d}", .{len.?}) else len_text;
        break :blk try c.print("convert each item in a loop: `var out = [{s}]{s}.filled({s})`, then `for i, x in {s} {{ out[i] = {s} }}`", .{ n, item_text, try c.valueExample(item), x, conv });
    } else try c.print("convert each item in a loop: `var out = List<{s}>.new()`, then `for x in {s} {{ out->push({s}) }}`", .{ item_text, x, conv });
    try c.report(arg.start, "array-conversion", try c.print("`{s}(…)` gives a type to an array literal directly inside it, and `{s}` is no literal: an array is not converted whole", .{ callee.text, x }), fix);
    return c.err_expr;
}

/// Whether the program can change the declaration of struct or enum `s`: not one of
/// `std`'s or of a dependency, which a fix never asks to edit.
fn editable(c: *Checker, s: u32) bool {
    const types = c.table.types();
    const src = infoAt(types, infoAt(types, s).decl(s)).src;
    return @import("tables.zig").editableSource(src);
}

/// The fix of `op` on `e`, a value of struct `s` it doesn't work on. One rule for every
/// struct, so no fix names a field the module can't see or asks for an edit to `std` or a
/// dependency: what to use instead, a field the operator works on that this module
/// sees, else a function of `s` that takes nothing more and gives one; then, of a type
/// the program can change, what to declare on it, and of another, what it offers.
pub fn structFix(c: *Checker, op: ast.BinOp, e: *const ast.Expr, s: u32, declaration: ?[]const u8) ![]const u8 {
    const info = c.table.typeAt(s).*;
    const x = try c.text(e);
    const compare = op.isComparison();
    const verb = if (compare) "compare" else "compute with";
    const Works = struct {
        fn on(ts: *const Types, ord: bool, t: Type) bool {
            return if (ord) ts.ordered(t) else t.isNumber();
        }
    };
    const field = for (info.fields, 0..) |f, k| {
        if (c.seesField(s, @intCast(k)) and Works.on(c.table.list, compare, f.type)) break f.name;
    } else null;
    const owners = try c.ownersOf(s, false);
    const function = if (field != null) null else for (0..c.table.sigScanEnd()) |i| {
        const sig = c.table.sigAt(i).*;
        // Not one an interface fixes, as `hash`: what it gives is no measure of the value.
        // Not one that changes or takes the value, which `x.f()` doesn't call or uses up.
        if (!owners.has(sig.owner) or !sig.on_value or sig.params.len != 1 or sig.params[0].mut or sig.params[0].own or sig.fixed_by != null or !c.reaches(@intCast(i))) continue;
        const r = sig.ret orelse continue;
        if (r != .err and !r.isOptional() and !r.isUnion() and Works.on(c.table.list, compare, r)) break sig.short;
    } else null;
    const use: ?[]const u8 = if (field) |f|
        try c.print("{s} a field, as in `{s}.{s} {s} …`", .{ verb, x, f, op.symbol() })
    else if (function) |f|
        try c.print("{s} what a function of it gives, as in `{s}.{s}() {s} …`", .{ verb, x, f, op.symbol() })
    else
        null;
    const alternative = declaration orelse if (editable(c, s))
        (if (compare) try orderFix(c.diags, c.table.list, s, c.src) else "give the operation a function name")
    else
        null;
    if (alternative) |fix| return if (use) |u| c.print("{s}; or {s}", .{ u, fix }) else fix;
    // Of a type `std` or a dependency declares: what it has. Its functions are long to
    // list where one serves.
    const eq = compare and c.table.list.unequal(Type.ofNamed(s)) == null;
    if (use) |u| return if (eq) c.print("{s}; `==` and `!=` compare two `{s}`s", .{ u, try c.named(info) }) else u;
    return c.attachedList(s, "", false);
}

/// Name the missing declaration without giving a literal an implicit type.
fn missingArithmetic(c: *Checker, op: ast.Operator, l: *const ast.Expr, r: *const ast.Expr, lt: ?Type, rt: ?Type) !bool {
    const bin = op.binary().?;
    const left = lt orelse if (bin == .mul) scalarExample(l) else .err;
    const right = rt orelse if (bin == .mul or bin == .div) scalarExample(r) else .err;
    const commuted = bin == .mul and givesContext(c, bin, left);
    const declaration = try declared.declarationFix(c, op, if (commuted) right else left, if (commuted) left else right) orelse return false;
    const use_left = !commuted and left.namedIndex() != null;
    const object = if (use_left) l else r;
    const nominal = (if (use_left) left else right).namedIndex().?;
    const message = if (lt == null or rt == null)
        try c.print("`{s}` has no declared scaling operator for a `{s}`", .{ op.symbol(), try c.tn(if (lt == null) right else left) })
    else
        try c.print("`{s}` is not declared for `{s}` and `{s}`", .{ op.symbol(), try c.tn(left), try c.tn(right) });
    try c.report(object.start, "operand-type", message, try structFix(c, bin, object, nominal, declaration));
    return true;
}

fn scalarExample(e: *const ast.Expr) Type {
    return switch (stripParens(e).kind) {
        .int => .i64,
        .float => .f64,
        else => .err,
    };
}

/// `b`, a `bool`, as a number of type `to`, for a fix: the number a literal gives, `T(b)`
/// of an integer type, and of a float, which a `bool` doesn't convert to, `f64(u8(b))`.
fn boolNumber(c: *Checker, to: Type, b: *const ast.Expr) ![]const u8 {
    if (to.isFloat()) {
        if (b.kind == .bool) return if (b.kind.bool) "1.0" else "0.0";
        return c.print("{s}(u8({s}))", .{ try c.tn(to), try c.text(b) });
    }
    return converted(c, to, b);
}

pub fn enumNumberFix(c: *Checker, e: *const ast.Expr) ![]const u8 {
    return c.print("write a `match` on `{s}` that gives a number for each variant", .{try c.text(e)});
}

/// Checks one operand of `op` against the rule for its operator. Reports and returns
/// false if it breaks it. `other_e` is the other side, `other` its value where it has
/// one, and `want` the type the context asks of the result.
fn operandOk(c: *Checker, op: ast.BinOp, side: enum { left, right }, e: *const ast.Expr, operand: ?*C.Expr, other: ?*C.Expr, other_e: *const ast.Expr, want: ?Type) !bool {
    const t = (operand orelse return true).type;
    if (t == .err) return true;
    // A generic body uses only what a constraint grants: `std::Equality` grants `==` and
    // `std::Order` grants `<`, and a numeric constraint arithmetic (`numeric.Grant`).
    if (c.isParam(t)) if (numeric.Grant.ofOp(op)) |g| return numeric.grantOk(c, g, try c.print("`{s}`", .{op.symbol()}), e.start, try c.text(e), t);
    if (op != .@"and" and op != .@"or") if (c.table.list.firstParam(t)) |p| {
        const granted: ?StdIface = if (op == .eq or op == .ne) .eq else if (op.isComparison()) .ord else null;
        // Of `<`, a type that holds one, as `Pair<T>` or `?T`, is judged below, as any
        // type is.
        const blocker: ?Type = if (granted) |s| switch (s) {
            // Of `==`, a type without it that holds the type parameter, as
            // `Pair<T, Socket>`, is judged below, as any type is.
            .eq => if (c.table.list.unequal(t)) |b| (if (c.isParam(b)) b else null) else null,
            .ord => if (t == p and !c.table.list.ordered(t)) p else null,
            .hash, .format, .any_thread, .clone => unreachable,
        } else p;
        if (blocker) |b| {
            const param = c.table.typeAt(b.namedIndex().?).name;
            // Of `==`, the field that needs the constraint, as `first` of `Pair<T, T>`.
            const lack: ?Types.Unmet = if (granted == .eq and t.base() != b) c.table.list.whyLacks(t.base(), .eq) else null;
            const holds = if (t.base() == b)
                ""
            else if (lack) |u|
                try c.print(", and {s}", .{try conditionWhy(c.diags, c.table.list, u, c.src)})
            else
                try c.print(", which holds the type parameter `{s}`", .{param});
            const message = try c.print("`{s}` can't {s} `{s}`, {f}{s}: a body can move or drop a value of a type parameter, and use what its constraints grant", .{ op.symbol(), if (op.isComparison()) "compare" else "work on", try c.text(e), diag.an(try c.tn(t)), holds });
            const fix = if (granted) |s|
                try c.print("constrain `{s}` by `{s}`, as in `{s}: {s}` where `{s}` is declared: it grants {s}", .{ param, s.name(), param, s.name(), param, s.grants() })
            else
                try c.print("compute where the type is known, in the caller, and pass the result in; or write the function for one type, as `u32` in place of `{s}`", .{param});
            try c.report(e.start, "type-parameter", message, fix);
            return false;
        }
    };
    if (op != .@"and" and op != .@"or") if (c.table.list.iface(t) != null) {
        const x = try c.text(e);
        // Every interface has `format`, which gives nothing: of one with no other
        // function, as `std::Format` and `std::Error`, what it writes is compared.
        const it = c.table.list.iface(t).?;
        // A function of it that takes nothing more and gives what the operator works on.
        const usable = for (it.slots) |slot| {
            if (slot.format) continue;
            const sig = c.table.sigAt(slot.sig).*;
            const r = sig.ret orelse continue;
            if (sig.params.len != 1 or r == .err or r.isUnion()) continue;
            const works = switch (op) {
                .eq, .ne => c.table.list.unequal(r) == null,
                .lt, .le, .gt, .ge => c.table.list.ordered(r),
                else => r.isNumber(),
            };
            if (works) break sig.short;
        } else null;
        const fix = if (usable) |f|
            try c.print("call a function of `{s}` that gives what to {s}, as in `{s}.{s}()`", .{ try c.tn(t), if (op.isComparison()) "compare" else "compute with", x, f })
        else if (it.functions() > 0)
            try c.print("add a function to `{s}` that gives what to {s}, as `fn (x: Self).id() u32` in its declaration, and call it: `{s}.id()`", .{ try c.tn(t), if (op.isComparison()) "compare" else "compute with", x })
        else if (op.isComparison())
            try c.print("compare what it writes, as in `\"${{{s}}}\" {s} …`", .{ x, op.symbol() })
        else
            "compute where its type is known, in the caller, and pass the result in";
        try c.report(e.start, "operand-type", try c.print("`{s}` can't {s} `{s}`, {f}: an interface value is a borrow of a value of any type that implements it, and has only the interface's functions", .{ op.symbol(), if (op.isComparison()) "compare" else "work on", x, diag.an(try c.tn(t)) }), fix);
        return false;
    };
    // `x && …` on an optional tests for null in C and JavaScript: the fix compares it.
    if (op != .eq and op != .ne and op != .@"and" and op != .@"or" and t.isOptional()) {
        try c.optionalUse(e, t, try c.print("it can't be an operand of `{s}`", .{op.symbol()}), .{ "write `", try c.print(" {s} …`", .{op.symbol()}) }, false);
        return false;
    }
    switch (op) {
        // Whether the type has `==` is judged once both sides have one type (see
        // `equalOk`).
        .eq, .ne => return true,
        .@"and", .@"or" => {
            if (t == .bool) return true;
            if (t.isMask()) {
                const x = try c.receiverText(e);
                const lane_op = if (op == .@"and") "&" else "|";
                try c.report(e.start, "mask-condition", try c.print("`{s}` needs `bool` operands, and `{s}` is {f}, one `bool` for each of its {d} lanes", .{ op.symbol(), try c.text(e), diag.an(@tagName(t)), t.laneCount() }), try c.print("join masks lane by lane with `{s}`, as `(a < b) {s} (b < c)`; or test this one's lanes: `{s}.any()` where any lane is true, `{s}.all()` where every one is", .{ lane_op, lane_op, x, x }));
                return false;
            }
            try c.report(e.start, "operand-type", try c.print("`{s}` needs `bool` operands, not {f}", .{ op.symbol(), diag.an(try c.tn(t)) }), try c.print("compare it, as in `{s}`", .{try c.boolOf(e, t)}));
        },
        else => {
            if (op.isIntegerOnly() and t.isFloat()) {
                try c.floatBits(e.start, .{ .bin = op }, try c.text(e), t);
                return false;
            }
            if (t.isNumber()) return true;
            const numbers = if (op.isIntegerOnly()) "integers" else "numbers";
            if (t == .string) {
                // Two strings compare by their bytes: the first that differs decides.
                if (op.isComparison()) return true;
                try c.report(e.start, "operand-type", try c.print("`{s}` works on {s} only, not on a `String`", .{ op.symbol(), numbers }), try c.print("to compute with a byte, write `{s}[i]`, a `u8`", .{try c.text(e)}));
                return false;
            }
            if (op.isComparison() and c.table.list.ordered(t)) return true;
            // C's `p + i` and `p < q` (design/memory.md, Raw pointers).
            if (c.table.list.pointee(t) != null) {
                const x = try c.text(e);
                if (op.isComparison()) {
                    try c.report(e.start, "operand-type", try c.print("`{s}` doesn't compare raw pointers: two addresses are equal or not, with `==` and `!=`", .{op.symbol()}), "compare with `==` or `!=`, or compare the offsets the pointers were given by");
                } else {
                    try c.report(e.start, "operand-type", try c.print("`{s}` doesn't work on `{s}`, {f}, a raw pointer: the address `i` items on is `ptr::add({s}, i)`, which marks its line", .{ op.symbol(), x, diag.an(try c.tn(t)), x }), try c.print("write `ptr::add({s}, i)`, with `import std::ptr`", .{x}));
                }
                return false;
            }
            if (t.namedIndex()) |s| {
                if (ast.Operator.fromBinary(op)) |kind| {
                    const other_type = if (other) |v| v.type else null;
                    if (try (if (side == .left) missingArithmetic(c, kind, e, other_e, t, other_type) else missingArithmetic(c, kind, other_e, e, other_type, t))) return false;
                }
                const info = c.table.typeAt(s).*;
                if (info.isEnum()) {
                    if (op.isComparison()) {
                        const fix = try c.print("compare with `==` or `!=`, or write a `match` on `{s}`", .{try c.text(e)});
                        try c.report(e.start, "operand-type", try c.print("`{s}` can't compare two `{s}`s: the variants of an enum have no order, unless it implements `std::Order`", .{ op.symbol(), try c.named(info) }), if (editable(c, s)) try c.print("{s}; or {s}", .{ fix, try orderFix(c.diags, c.table.list, s, c.src) }) else fix);
                    } else {
                        try c.report(e.start, "operand-type", try c.print("`{s}` works on {s} only, not on {f}", .{ op.symbol(), numbers, diag.an(try c.named(info)) }), try enumNumberFix(c, e));
                    }
                    return false;
                }
                const message = if (op.isComparison())
                    try c.print("`{s}` compares numbers, `String`s and types that implement `std::Order`, and `{s}` doesn't", .{ op.symbol(), try c.named(info) })
                else
                    try c.print("`{s}` works on {s} only, not on {f}", .{ op.symbol(), numbers, diag.an(try c.named(info)) });
                try c.report(e.start, "operand-type", message, try structFix(c, op, e, s, null));
                return false;
            }
            // The number type a `bool` here would convert to: the other side's, or the
            // one a literal there takes, signed for a negative one.
            const to: ?Type = if (other) |o|
                (if (o.type.isNumber()) o.type else null)
            else if (want != null and want.?.isNumber())
                want
            else switch (stripParens(other_e).kind) {
                .int => |n| if (n.negative) .i32 else .u32,
                .float => .f64,
                else => null,
            };
            const fix: ?[]const u8 = if (t != .bool)
                null
            else if (op.isComparison())
                "`bool`s compare only with `==` and `!=`"
            else if (to) |n|
                try c.print("`bool`s take `&&`, `||` and `!`; {s}, as in `{s}`", .{ if (e.kind == .bool) "write the number" else "to count one as 0 or 1, convert it", try boolNumber(c, n, e) })
            else
                "`bool`s take `&&`, `||` and `!`";
            try c.report(e.start, "operand-type", try c.print("`{s}` needs {s}, not {f}", .{ op.symbol(), numbers, diag.an(try c.tn(t)) }), fix);
        },
    }
    return false;
}

/// Checks `e`, the condition of what `of` says, and what it shows about the values it
/// tests for null. Its type is the caller's to judge.
pub fn testOf(c: *Checker, e: *const ast.Expr, of: TestRoot.Head) error{OutOfMemory}!Cond {
    const saved = c.flow.test_root;
    c.flow.test_root = .{ .expr = e, .of = of };
    defer c.flow.test_root = saved;
    return testIn(c, e);
}

/// Checks `e`, a condition or a part of one or of a value: an operand of `&&`, `||` or `!`.
fn testIn(c: *Checker, e: *const ast.Expr) error{OutOfMemory}!Cond {
    const inner = stripParens(e);
    if (inner.kind == .unary and inner.kind.unary.op == .not) return notOf(c, inner.kind.unary.operand);
    if (inner.kind == .binary) {
        const b = inner.kind.binary;
        if (isLogic(inner)) return logic(c, b.op, b.op_start, b.lhs, b.rhs);
        if ((b.op == .eq or b.op == .ne) and (isNull(b.lhs) or isNull(b.rhs))) {
            const value = try nullTest(c, inner, b.op, b.op_start, b.lhs, b.rhs);
            if (value.type == .err) return .{ .value = value };
            const side = stripParens(if (isNull(b.lhs)) b.rhs else b.lhs);
            const one = try c.arena.alloc(Tested, 1);
            one[0] = .{ .path = (try c.pathOf(side)).narrowable(), .test_ = inner };
            const ne = b.op == .ne;
            // `x.error`, the error of a `T!E`: where it is null, `x` is the value, and
            // where it isn't, `x` holds an error.
            if (side.kind == .field and std.mem.eql(u8, side.kind.field.name.text, "error")) {
                const both = try c.arena.alloc(Tested, 2);
                both[0] = one[0];
                both[1] = .{ .path = (try c.pathOf(side.kind.field.object)).narrowable(), .test_ = inner };
                const err = both[0..1];
                const x = both[1..2];
                return .{ .value = value, .tests = if (ne)
                    .{ .some_true = err, .none_false = err, .some_false = x, .none_true = x, .all = both }
                else
                    .{ .some_false = err, .none_true = err, .some_true = x, .none_false = x, .all = both } };
            }
            return .{ .value = value, .tests = if (ne)
                .{ .some_true = one, .none_false = one, .all = one }
            else
                .{ .some_false = one, .none_true = one, .all = one } };
        }
    }
    return .{ .value = try c.expr(e, .bool) };
}

/// Checks `!x`, where `x` is `operand`, and what it shows: what `x` shows, where it holds
/// and where it fails swapped.
pub fn notOf(c: *Checker, operand: *const ast.Expr) error{OutOfMemory}!Cond {
    const inner = try testIn(c, operand);
    const t = inner.tests;
    const tests: Tests = .{
        .some_true = t.some_false,
        .some_false = t.some_true,
        .none_true = t.none_false,
        .none_false = t.none_true,
        .ended_true = t.ended_false,
        .ended_false = t.ended_true,
        .all = t.all,
    };
    const v = inner.value;
    if (v.type == .err) return .{ .value = c.err_expr, .tests = tests };
    if (v.type.isOptional()) {
        // `!x` tests for null in C and JavaScript.
        if (v.type.item() == .bool) {
            try c.optionalUse(operand, v.type, "`!` can't be applied to it", .{ "write `!", "`" }, false);
        } else {
            try c.report(operand.start, "operand-type", try c.print("`!` needs a `bool`, not {f}", .{diag.an(try c.tn(v.type))}), try c.print("to test for null, write `{s} == null`", .{try c.text(operand)}));
        }
        return .{ .value = c.err_expr, .tests = tests };
    }
    if (v.type.isMask()) {
        const x = try c.receiverText(operand);
        try c.reportEdit(operand.start, "operand-type", try c.print("`!` needs a `bool`, and `{s}` is {f}, one `bool` for each of its {d} lanes", .{ try c.text(operand), diag.an(@tagName(v.type)), v.type.laneCount() }), .{ .start = operand.start - 1, .end = operand.end, .text = try c.print("~{s}", .{x}), .lead = "flip its lanes with `~`: write ", .note = try c.print("; or, for one `bool`, `!{s}.any()`", .{x}) });
        return .{ .value = c.err_expr, .tests = tests };
    }
    // Python's `not s` and JavaScript's `!s` of text or a list: whether it is empty.
    if (try c.emptyTest(operand, v.type, true)) |empty| {
        const before = std.mem.trimEnd(u8, c.src.text[0..operand.start], " \t");
        const op_at: u32 = @intCast(if (std.mem.endsWith(u8, before, "not")) before.len - 3 else before.len - 1);
        try c.reportEdit(operand.start, "operand-type", try c.print("`!` needs a `bool`, not {f}: {f} is tested for empty by its length", .{ diag.an(try c.tn(v.type)), diag.an(try c.tn(v.type)) }), .{ .start = op_at, .end = operand.end, .text = empty });
        return .{ .value = c.err_expr, .tests = tests };
    }
    if (v.type != .bool) {
        try c.report(operand.start, "operand-type", try c.print("`!` needs a `bool`, not {f}", .{diag.an(try c.tn(v.type))}), if (v.type.isNumber()) try c.print("to test a number, compare it, as in `{s} == 0`", .{try c.text(operand)}) else try c.print("compare it, as in `{s} != …`", .{try c.text(operand)}));
        return .{ .value = c.err_expr, .tests = tests };
    }
    return .{ .value = try written_types.newOperator(c, .bool, .{ .not = v }), .tests = tests };
}

/// Checks `l && r` or `l || r`. What `l` shows narrows `r`, as in `x != null && x > 0`.
/// The `&&` and `||` down the left side, as in a long `a || b || c || …`, are checked in a
/// loop from the leftmost operand, in the order a recursion through `testIn` would take,
/// so the stack doesn't grow with the length of the run.
fn logic(c: *Checker, op: ast.BinOp, op_start: u32, l: *const ast.Expr, r: *const ast.Expr) error{OutOfMemory}!Cond {
    const a = std.heap.smp_allocator;
    var run: std.ArrayList(*const ast.Expr) = .empty;
    defer run.deinit(a);
    var leftmost = l;
    while (isLogic(stripParens(leftmost))) : (leftmost = run.getLast().kind.binary.lhs) {
        try run.append(a, stripParens(leftmost));
    }
    var left = try testIn(c, leftmost);
    while (run.pop()) |x| {
        const b = x.kind.binary;
        left = try logicAfter(c, b.op, b.op_start, b.lhs, b.rhs, left);
    }
    return logicAfter(c, op, op_start, l, r, left);
}

fn isLogic(e: *const ast.Expr) bool {
    return e.kind == .binary and (e.kind.binary.op == .@"and" or e.kind.binary.op == .@"or");
}

/// The rest of `logic`, given `left`, what `l` showed.
fn logicAfter(c: *Checker, op: ast.BinOp, op_start: u32, l: *const ast.Expr, r: *const ast.Expr, left: Cond) error{OutOfMemory}!Cond {
    const is_and = op == .@"and";
    const mark = c.flow.notes.items.len;
    try c.enter(left.tests, is_and);
    const before = try c.save();
    const prefix_from = c.flow.prefix_from;
    defer c.flow.prefix_from = prefix_from;
    if (lengthTest(c, op, l, r)) |at| c.flow.prefix_from = .{ .compare = stripParens(r), .start = at };
    const right = try testIn(c, r);
    // The code after is reached with or without the right side run.
    try c.skippable(before, .{ .why = .right_side, .at = op_start });
    // What `l` narrowed still holds after `r`, unless an assignment in `r` ended it.
    var kept: std.ArrayList(Tested) = .empty;
    var ended: std.ArrayList(Tested) = .empty;
    for (c.flow.notes.items[mark..]) |n| {
        if (n.kind != .narrowed) continue;
        try (if (n.ended == null) &kept else &ended).append(c.arena, .{ .path = n.path, .test_ = n.test_, .ended = n.ended, .by = n.by });
    }
    // What `l` showed null is null after `r` too, unless `r` gave it a value or passed it with `mut`.
    var none: std.ArrayList(Tested) = .empty;
    for (c.flow.notes.items[mark..]) |n| {
        if (n.kind == .null_here and n.ended == null) try none.append(c.arena, .{ .path = n.path, .test_ = n.test_ });
    }
    c.flow.notes.shrinkRetainingCapacity(mark);
    for (if (is_and) left.tests.some_true else left.tests.some_false) |x| {
        if (x.path.local != null) try c.flow.notes.append(c.arena, .{ .path = x.path, .test_ = x.test_, .kind = .after_operand });
    }
    const a = left.tests;
    const b = right.tests;
    const arena = c.arena;
    // Each list holds what shows in every way the result can come out so.
    const tests: Tests = if (is_and) .{
        .some_true = try unite(arena, kept.items, b.some_true),
        .none_true = try unite(arena, none.items, b.none_true),
        .some_false = try intersect(arena, a.some_false, b.some_false),
        .none_false = try intersect(arena, a.none_false, b.none_false),
        .ended_true = try unite(arena, ended.items, b.ended_true),
        .all = try unite(arena, a.all, b.all),
    } else .{
        .some_true = try intersect(arena, a.some_true, b.some_true),
        .none_true = try intersect(arena, a.none_true, b.none_true),
        .some_false = try unite(arena, kept.items, b.some_false),
        .none_false = try unite(arena, none.items, b.none_false),
        .ended_false = try unite(arena, ended.items, b.ended_false),
        .all = try unite(arena, a.all, b.all),
    };
    // One error per operator: the right side is judged only if the left is right.
    const l_ok = try operandOk(c, op, .left, l, left.value, right.value, r, .bool);
    const r_ok = l_ok and try operandOk(c, op, .right, r, right.value, left.value, l, .bool);
    if (!l_ok or !r_ok or left.value.type == .err or right.value.type == .err) return .{ .value = c.err_expr, .tests = tests };
    return .{ .value = try written_types.newOperator(c, .bool, .{ .binary = .{ .op = op, .lhs = left.value, .rhs = right.value, .loc = c.loc(op_start) } }), .tests = tests };
}

/// `x == null` or `x != null`, `e`, with `null` on either side: a condition, a value or a
/// part of one, as after `=` or `&&`.
fn nullTest(c: *Checker, e: *const ast.Expr, op: ast.BinOp, op_start: u32, l: *const ast.Expr, r: *const ast.Expr) !*C.Expr {
    if (isNull(l) and isNull(r)) {
        try c.report(e.start, "untyped-null", "`null` on both sides compares nothing: `null` always equals `null`", "compare a value with `null`, as in `x == null`");
        return c.err_expr;
    }
    const side = if (isNull(l)) r else l;
    const holds = op == .ne;
    const always = if (holds) "true" else "false";
    if (needsContext(side)) {
        try c.reportFix(side.start, "never-null", try c.print("`{s}` is a number, which is never null, so this test is always {s}", .{ try c.text(side), always }), try neverNullFix(c, e, side, holds));
        return c.err_expr;
    }
    // A handle's pointer is tested where it lies (see `pointers.inPlace`).
    try c.enterInPlace(side);
    const saved = c.containers.search_test;
    const asked = containers.searchTest(e, op, l, r);
    c.containers.search_test = asked;
    const reader = c.flow.error_reader;
    c.flow.error_reader = .{ .at = e, .side = side };
    const checked = c.exprAny(side, null);
    c.flow.error_reader = reader;
    c.containers.search_test = saved;
    c.leaveInPlace();
    const v = try checked;
    if (v.type == .err) return c.err_expr;
    if (try indexTest(c, asked, v)) return c.err_expr;
    if (v.type.isUnion()) {
        const x = try c.text(side);
        const t = try c.tn(v.type);
        if (v.type.unionValue().isOptional()) {
            try c.report(side.start, "error-first", try c.print("`{s}` is {f}, whose error is tested first: only where `{s}.error` is null is it the `{s}`, which may be null", .{ x, diag.an(t), x, try c.tn(v.type.unionValue()) }), try c.print("{s}; then test it for null", .{try c.resultGuard(side, v.type)}));
        } else {
            const fix: Checker.Edit = if (op == .eq)
                .{ .start = e.start, .end = e.end, .text = try c.print("{s}.error != null", .{try c.receiverText(side)}), .lead = "to test whether it holds an error, write " }
            else
                .{ .start = e.start, .end = e.end, .text = try c.print("{s}.error == null", .{try c.receiverText(side)}), .lead = "to test whether it holds a value, write " };
            try c.reportEdit(side.start, "never-null", try c.print("`{s}` is {f}, a value or an error, which is never null", .{ x, diag.an(t) }), fix);
        }
        return c.err_expr;
    }
    if (!v.type.isOptional()) {
        if (try c.narrowedBy(side)) |n| {
            try c.reportFix(side.start, "never-null", try c.print("`{s}` is {f} here: {s}, so this test is always {s}", .{ try c.text(side), diag.an(try c.tn(v.type)), try c.whyNarrowed(n), always }), try neverNullFix(c, e, side, holds));
            return c.err_expr;
        }
        try c.reportFix(side.start, "never-null", try c.print("`{s}` is {f}, which is never null, so this test is always {s}", .{ try c.text(side), diag.an(try c.tn(v.type)), always }), try neverNullFix(c, e, side, holds));
        return c.err_expr;
    }
    const n = try c.new(v.type, .null);
    const lhs, const rhs = if (isNull(l)) .{ n, v } else .{ v, n };
    return c.new(.bool, .{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs, .loc = c.loc(op_start) } });
}

/// The fix of `e`, a null test of `side`, which is never null (or always null, as `x.error`
/// where `x` holds no error), so that the test always `holds`. The constant goes as far
/// through the `&&`, `||`, `!` and parentheses around the test as it decides them (see
/// `fold`): `x != null && n > 1` becomes `n > 1`, and `x == null && n > 1` becomes `false`.
/// Where that is the whole condition of an `if` or a loop, the `if` or the loop goes, or
/// the block that always runs takes its place (`match.constantCondition`). An edit only
/// where `side` calls nothing, as the edit drops the call.
pub fn neverNullFix(c: *Checker, e: *const ast.Expr, side: *const ast.Expr, holds: bool) !Checker.Fix {
    const root = c.flow.test_root;
    const f = try fold(c, if (root) |r| r.expr else e, e, holds);
    const has_call = !callFree(side);
    const keep_call = try c.print("`{s}` on the line before if its call must still run", .{try c.text(side)});
    if (root) |r| if (r.of != .value and f.at == r.expr and f.to == .value) {
        const fix = try @import("match.zig").constantCondition(c, r.of, f.to.value);
        if (has_call) return .{ .text = try c.print("{s}, and write {s}", .{ fix.text, keep_call }) };
        if (fix.edit.len == 0) return fix;
        return editFix(c, try renameGone(c, fix));
    };
    const place = if (f.at == e) "the test" else try c.print("`{s}`", .{c.source(f.at)});
    switch (f.to) {
        .value => |v| {
            const always = if (v) "true" else "false";
            if (has_call) return .{ .text = try c.print("write `{s}` in place of {s}, and {s}", .{ always, place, keep_call }) };
            return c.fixOf(.{ .start = f.at.start, .end = f.at.end, .text = always, .note = try c.print(" in place of {s}", .{place}) });
        },
        .operand => |kept| {
            const words = try c.print("write `{s}` in place of {s}", .{ c.source(kept), place });
            if (has_call) return .{ .text = try c.print("{s}, and {s}", .{ words, keep_call }) };
            // What is around the operand goes; the operand stays as written.
            const pieces = try c.arena.dupe(diag.Piece, &.{
                .{ .start = f.at.start, .end = kept.start, .text = "" },
                .{ .start = kept.end, .end = f.at.end, .text = "" },
            });
            return editFix(c, try renameGone(c, .{ .text = words, .edit = pieces }));
        },
    }
}

/// What the constant of a test decides of the `&&`, `||`, `!` and parentheses around it.
const Folded = struct {
    /// The test, or what is around it that the constant decides.
    at: *const ast.Expr,
    /// What `at` comes to: the constant, or the operand of an `&&` or `||` that is left,
    /// parentheses and all unless `at` stands alone or in parentheses itself.
    to: union(enum) { value: bool, operand: *const ast.Expr },
};

/// Folds `holds`, the value of `e`, through `root`'s `&&`, `||`, `!` and parentheses above
/// it: `!` turns it, `false &&` and `true ||` are decided, as the right side of one is
/// where the left side calls nothing, and `true &&` and `false ||` leave the other side.
fn fold(c: *Checker, root: *const ast.Expr, e: *const ast.Expr, holds: bool) !Folded {
    var path: std.ArrayList(*const ast.Expr) = .empty;
    if (!try pathTo(c.arena, root, e, &path)) return .{ .at = e, .to = .{ .value = holds } };
    const up = path.items;
    var k = up.len - 1;
    var v = holds;
    while (k > 0) : (k -= 1) {
        const parent = up[k - 1];
        switch (parent.kind) {
            .paren => {},
            .unary => v = !v,
            .binary => |b| {
                const other = if (b.lhs == up[k]) b.rhs else b.lhs;
                if (v != (b.op == .@"or")) {
                    // `a && b`, or `a || b`, as the other side, and the parentheses around
                    // it that the other side doesn't need: none beside `&&` or `||` but for
                    // one of them or `??`, none after `!` but for an operation.
                    const kept = stripParens(other);
                    const op: ?ast.BinOp = if (kept.kind == .binary) kept.kind.binary.op else null;
                    var j = k - 1;
                    while (j > 1 and up[j - 1].kind == .paren) : (j -= 1) {
                        const outer = up[j - 2];
                        if (outer.kind == .unary and (op != null or kept.kind == .unary)) break;
                        if (outer.kind == .binary and (op == .@"and" or op == .@"or" or op == .default)) break;
                    }
                    if (j == 1 and up[0].kind == .paren) j = 0;
                    const alone = j == 0 or up[j - 1].kind == .paren;
                    return .{ .at = up[j], .to = .{ .operand = if (alone) stripParens(other) else other } };
                }
                if (other == b.lhs and !callFree(other)) break;
            },
            else => unreachable,
        }
    }
    return .{ .at = up[k], .to = .{ .value = v } };
}

/// Appends to `path` the `&&`, `||`, `!` and parentheses from `x` down to `e`, both
/// included; false, and nothing appended, where `e` isn't reached so.
fn pathTo(arena: Allocator, x: *const ast.Expr, e: *const ast.Expr, path: *std.ArrayList(*const ast.Expr)) !bool {
    try path.append(arena, x);
    if (x == e) return true;
    const found = switch (x.kind) {
        .paren => |inner| try pathTo(arena, inner, e, path),
        .unary => |u| u.op == .not and try pathTo(arena, u.operand, e, path),
        .binary => |b| (b.op == .@"and" or b.op == .@"or") and (try pathTo(arena, b.lhs, e, path) or try pathTo(arena, b.rhs, e, path)),
        else => false,
    };
    if (!found) _ = path.pop();
    return found;
}

/// `fix`, an edit whose pieces only remove code, renaming `_` each parameter it removes
/// every use of, which would be left unused.
fn renameGone(c: *Checker, fix: Checker.Fix) !Checker.Fix {
    var words = fix.text;
    var pieces: std.ArrayList(diag.Piece) = .empty;
    try pieces.appendSlice(c.arena, fix.edit);
    var scope: ?*Checker = c;
    while (scope) |s| : (scope = s.statement.enclosing) {
        for (discardableParams(s), 0..) |p, k| {
            if (!canDiscard(s, p, k)) continue;
            var uses: UsesIn = .{ .name = p.name, .pieces = fix.edit };
            ast.walk(s.statement.body, &uses);
            if (uses.outside or !uses.inside) continue;
            words = try c.print("{s}, and rename `{s}` to `_`", .{ words, p.name });
            try pieces.append(c.arena, .{ .start = p.start, .end = @intCast(p.start + p.name.len), .text = "_" });
        }
    }
    return .{ .text = words, .edit = pieces.items };
}

/// Whether the uses of `name` are inside `pieces`, or outside them.
const UsesIn = struct {
    name: []const u8,
    pieces: []const diag.Piece,
    inside: bool = false,
    outside: bool = false,

    pub fn expr(u: *UsesIn, x: *const ast.Expr) void {
        if (calls.namesUse(x, u.name)) {
            const in = for (u.pieces) |p| {
                if (x.start >= p.start and x.start < p.end) break true;
            } else false;
            if (in) u.inside = true else u.outside = true;
        }
        x.children(u);
    }
};

/// `fix` with the import its edit removes the last use of removed too, as `fixOf` does.
pub fn editFix(c: *Checker, fix: Checker.Fix) !Checker.Fix {
    const gone = try c.file.leftUnused(c.arena, fix.edit) orelse return fix;
    const pieces = try std.mem.concat(c.arena, diag.Piece, &.{ fix.edit, &.{gone.piece} });
    return .{ .text = try c.print("{s}, and remove `{s}`: nothing else in this file uses `{s}`", .{ fix.text, gone.line, gone.bind }), .edit = pieces };
}

fn discardableParams(c: *Checker) []const Checker.LocalDecl {
    const sig = c.sig orelse return &.{};
    if (!c.anon and !sig.public and c.fixedBy() == null) return &.{};
    if (sig.is_main) return &.{};
    const first = if (c.anon) c.statement.first_param else 0;
    return c.locals.items[first..][0..sig.params.len];
}

fn canDiscard(c: *Checker, p: Checker.LocalDecl, k: usize) bool {
    // `in p` still needs the name; `own` has its own use rule.
    return p.param and !p.discard and c.sig.?.view != @as(u32, @intCast(k));
}

/// When all uses of a parameter lie in editable null tests, those tests and the
/// parameter rename are one fix. Do this after checking the body so a captured use
/// can be covered by a fix inside a callback as well.
pub fn completeNeverNullFixes(c: *Checker, errors: usize) !void {
    const params = discardableParams(c);
    if (params.len == 0) return;
    var fixes: std.ArrayList(*diag.Diagnostic) = .empty;
    for (c.diags.items.items[errors..]) |*d| {
        if (!std.mem.eql(u8, d.name, "never-null") or !std.mem.eql(u8, d.file, c.src.name) or d.edit.len == 0 or !boolPiece(d.edit[0])) continue;
        try fixes.append(c.arena, d);
    }
    if (fixes.items.len == 0) return;
    const used = try c.arena.alloc(bool, fixes.items.len);
    for (params, 0..) |p, k| {
        if (!canDiscard(c, p, k)) continue;
        @memset(used, false);
        var uses: NullFixUses = .{ .name = p.name, .fixes = fixes.items, .used = used };
        ast.walk(c.statement.body, &uses);
        if (uses.uncovered or std.mem.indexOfScalar(bool, used, true) == null) continue;
        try joinNullFixes(c, fixes.items, used, p);
    }
}

fn boolPiece(p: diag.Piece) bool {
    return std.mem.eql(u8, p.text, "true") or std.mem.eql(u8, p.text, "false");
}

const NullFixUses = struct {
    name: []const u8,
    fixes: []const *diag.Diagnostic,
    used: []bool,
    uncovered: bool = false,

    pub fn expr(u: *NullFixUses, x: *const ast.Expr) void {
        if (u.uncovered) return;
        if (@import("calls.zig").namesUse(x, u.name)) {
            var covered = false;
            for (u.fixes, u.used) |d, *used| {
                for (d.edit) |p| if (boolPiece(p) and x.start >= p.start and x.start < p.end) {
                    used.* = true;
                    covered = true;
                    break;
                };
            }
            if (!covered) {
                u.uncovered = true;
                return;
            }
        }
        x.children(u);
    }
};

fn joinNullFixes(c: *Checker, fixes: []const *diag.Diagnostic, used: []const bool, p: Checker.LocalDecl) !void {
    var pieces: std.ArrayList(diag.Piece) = .empty;
    for (fixes, used) |d, take| {
        if (!take) continue;
        for (d.edit) |part| {
            if (part.text.len == 0) continue; // `fixOf` checks imports for the joined edit.
            // A constant folded past another test's takes its place.
            if (inPiece(pieces.items, part)) continue;
            var k: usize = 0;
            while (k < pieces.items.len) {
                if (inPiece(&.{part}, pieces.items[k])) _ = pieces.orderedRemove(k) else k += 1;
            }
            try pieces.append(c.arena, part);
        }
    }
    try pieces.append(c.arena, .{ .start = p.start, .end = @intCast(p.start + p.name.len), .text = "_" });
    // The constants first, in the order they stand, then the renames.
    std.mem.sort(diag.Piece, pieces.items, {}, constantFirst);
    const first = pieces.items[0];
    const together = for (pieces.items[1..]) |part| {
        if (boolPiece(part)) break true;
    } else false;
    var note: []const u8 = try c.print(" in place of {s}", .{try placeOf(c, first, together)});
    for (pieces.items[1..]) |part| {
        if (boolPiece(part)) {
            note = try c.print("{s}, write `{s}` in place of {s}", .{ note, part.text, try placeOf(c, part, true) });
        } else {
            note = try c.print("{s}, and rename `{s}` to `_`", .{ note, c.src.text[part.start..part.end] });
        }
    }
    const fix = try c.fixOf(.{ .start = first.start, .end = first.end, .text = first.text, .note = note, .also = pieces.items[1..] });
    for (fixes, used) |d, take| {
        if (!take) continue;
        d.fix = fix.text;
        d.edit = fix.edit;
    }
}

fn constantFirst(_: void, a: diag.Piece, b: diag.Piece) bool {
    if (boolPiece(a) != boolPiece(b)) return boolPiece(a);
    return a.start < b.start;
}

/// Whether `part` lies inside one of `pieces`.
fn inPiece(pieces: []const diag.Piece, part: diag.Piece) bool {
    for (pieces) |p| {
        if (p.start <= part.start and part.end <= p.end) return true;
    }
    return false;
}

/// What a joined fix's constant `part` replaces: the null test, or the `&&`, `||`, `!` or
/// parentheses around one that it decides, as written; with its place where the fix has
/// more than one.
fn placeOf(c: *Checker, part: diag.Piece, located: bool) ![]const u8 {
    const code = c.src.text[part.start..part.end];
    const at = c.src.lineCol(part.start);
    const decided = code[0] == '(' or code[0] == '!' or std.mem.indexOf(u8, code, "&&") != null or std.mem.indexOf(u8, code, "||") != null;
    if (decided) return if (located) c.print("`{s}` at {d}:{d}", .{ code, at.line, at.col }) else c.print("`{s}`", .{code});
    return if (located) c.print("the null test at {d}:{d}", .{ at.line, at.col }) else "the test";
}

/// Reports `t`, a test against -1 or 0 as Java tests a position, as `at != -1`, whose side,
/// `v` checked, is an optional of an unsigned integer, as a position `index_of` gave: null
/// where there is none, never -1, so the test is against `null` (design/strings.md, What a `String` does).
fn minusOneTest(c: *Checker, t_: ?containers.SearchTest, v: *C.Expr) !bool {
    const t = t_ orelse return false;
    if (!t.minus_one or !v.type.isOptional()) return false;
    const held = v.type.item();
    if (!held.isInt() or held.isSigned()) return false;
    const x = c.source(t.call);
    try c.reportEdit(t.e.start, "optional-value", try c.print("`{s}` asks whether `{s}` holds a value: it is {f}, null where there is none, never -1, so the test is against `null`", .{ c.source(t.e), x, diag.an(try c.tn(v.type)) }), .of(t.e, try c.print("{s} {s} null", .{ x, if (t.holds) "!=" else "==" })));
    return true;
}

/// Reports `t`, a search test, as `s.index_of(part) != null` or `!= -1`, whose call, `v`
/// checked, is a `String`'s `index_of` or `last_index_of`, or a `[]T`'s `index_of`: where the
/// match position goes unread, so the fix uses `contains`. A `[]T`'s `index_where(test) != null`
/// is how a test asks whether any item passes.
fn indexTest(c: *Checker, t_: ?containers.SearchTest, v: *C.Expr) !bool {
    const t = t_ orelse return false;
    if (v.kind != .call or v.kind.call.through != null) return false;
    const sig = c.table.sigAt(v.kind.call.func).*;
    if (try @import("habits.zig").utf8.indexTest(c, t, sig)) return true;
    if (t.call.kind != .method_call) return false;
    if (!sig.src.in_std or !isOneOf(sig.name, &.{ "String.index_of", "String.last_index_of", "[]T.index_of" })) return false;
    const call = t.call.kind.method_call;
    const asks = try c.print("{s}.contains({s})", .{ c.source(call.object), c.source(call.args[0]) });
    const never = if (t.minus_one) try c.print(": `{s}` gives null where there is none, never -1, and", .{sig.short}) else ", and never reads where it is:";
    try c.reportEdit(t.e.start, "index-test", try c.print("`{s}` asks only whether there is a match{s} whether `{s}` holds `{s}` is `contains`", .{ c.source(t.e), never, c.source(call.object), c.source(call.args[0]) }), .of(t.e, if (t.holds) asks else try c.print("!{s}", .{asks})));
    return true;
}

/// A prefix compared by its length, `s[..<n] == "text"` or `s[0..<n] != "text"`, `n` the
/// literal's length, on either side: the string it is a prefix of, as written, and the
/// literal.
fn prefixOf(c: *Checker, l: *const ast.Expr, r: *const ast.Expr) ?struct { object: []const u8, literal: *const ast.Expr } {
    for ([_]*const ast.Expr{ l, r }, [_]*const ast.Expr{ r, l }) |a, b| {
        const slice = stripParens(a);
        const literal = stripParens(b);
        if (slice.kind != .slice or literal.kind != .string or slice.kind.slice.inclusive) continue;
        const x = slice.kind.slice;
        if (x.start) |start| if (literalValue(start) != 0) continue;
        const end = x.end orelse continue;
        if (literalValue(end) != literal.kind.string.len) continue;
        return .{ .object = c.source(x.object), .literal = literal };
    }
    return null;
}

/// Where the length test before `r`, `l` or the last test `&&` joins in it, starts, where `r`
/// is a prefix compared by its length (see `prefixOf`) and the test says the same of its
/// length: `s.len() >= n && s[..<n] == "text"`, `s.len() < n || s[..<n] != "text"`.
fn lengthTest(c: *Checker, op: ast.BinOp, l: *const ast.Expr, r: *const ast.Expr) ?u32 {
    const compare = stripParens(r);
    if (compare.kind != .binary) return null;
    const cmp = compare.kind.binary;
    if (cmp.op != (if (op == .@"and") ast.BinOp.eq else .ne)) return null;
    const prefix = prefixOf(c, cmp.lhs, cmp.rhs) orelse return null;
    var test_ = stripParens(l);
    if (test_.kind == .binary and test_.kind.binary.op == op) test_ = stripParens(test_.kind.binary.rhs);
    if (test_.kind != .binary or test_.kind.binary.op != (if (op == .@"and") ast.BinOp.ge else .lt)) return null;
    const len = stripParens(test_.kind.binary.lhs);
    if (len.kind != .method_call or !std.mem.eql(u8, len.kind.method_call.name.text, "len") or len.kind.method_call.args.len != 0) return null;
    if (!std.mem.eql(u8, c.source(len.kind.method_call.object), prefix.object)) return null;
    if (literalValue(test_.kind.binary.rhs) != prefix.literal.kind.string.len) return null;
    return test_.start;
}

/// Reports `s[..<n] == "text"`, `e`, a prefix compared by its length (see `prefixOf`): it is
/// `s.starts_with("text")`, and the fix takes the length test before it too (see
/// `lengthTest`). A part after it, `s[n..]`, is `s.trim_prefix("text")`.
fn prefixCompare(c: *Checker, e: *const ast.Expr, op: ast.BinOp, l: *const ast.Expr, r: *const ast.Expr) !bool {
    const prefix = prefixOf(c, l, r) orelse return false;
    const lit = c.source(prefix.literal);
    const start = if (c.flow.prefix_from) |p| if (p.compare == e) p.start else e.start else e.start;
    const rest = try c.print("{s}[{d}..]", .{ prefix.object, prefix.literal.kind.string.len });
    const after = if (std.mem.indexOf(u8, c.src.text[e.end..], rest) != null) try c.print(", and `{s}` after it is `{s}.trim_prefix({s})`", .{ rest, prefix.object, lit }) else "";
    try c.reportEdit(e.start, "prefix-length", try c.print("`{s}` compares a prefix by its length: whether `{s}` starts with {s} is `starts_with`", .{ c.source(e), prefix.object, lit }), .{ .start = start, .end = e.end, .text = try c.print("{s}{s}.starts_with({s})", .{ if (op == .ne) "!" else "", prefix.object, lit }), .note = after });
    return true;
}

/// A side of `a + b` on strings as the interpolation that joins them writes it: a string
/// literal's text, and `${a}` for any other value.
pub fn joinPart(c: *Checker, e: *const ast.Expr) ![]const u8 {
    const inner = stripParens(e);
    const x = c.source(inner);
    if ((inner.kind == .string or inner.kind == .interp) and x[0] == '"' and lexer.quoteWidth(x, 0) == 1) return x[1 .. x.len - 1];
    return c.print("${{{s}}}", .{x});
}

/// The fix for `l` and `r` of types `lt` and `rt`, one a `String` and the other a
/// `u8`, when the side that is a literal has the other quotes: `c == "+"` compares a
/// byte with `'+'`, and `s == 'a'` a string with `"a"`.
fn quoteFix(c: *Checker, l: *const ast.Expr, r: *const ast.Expr, lt: Type, rt: Type) !?[]const u8 {
    for ([_]*const ast.Expr{ l, r }, [_]Type{ rt, lt }) |side, other| {
        const inner = stripParens(side);
        const x = c.source(inner);
        if (inner.kind == .string and other == .u8 and inner.kind.string.len == 1 and inner.kind.string[0] < 0x80) {
            return try c.print("a byte is written in single quotes: `{s}`", .{try c.byteLiteral(inner.kind.string[0])});
        }
        if (inner.kind == .char and other == .string) {
            return try c.print("a string is written in double quotes: `\"{s}\"`", .{x[1 .. x.len - 1]});
        }
    }
    return null;
}

/// The type `side`, an operand of a comparison, is checked for beside an operand of
/// type `t`: `t`, or for an array literal beside a list, an array or a slice, a slice of
/// their items, which an array literal is given as an array.
fn contextFor(c: *Checker, t: Type, side: *const ast.Expr) !Type {
    if (stripParens(side).kind != .array_lit) return t;
    const item = c.table.list.itemsOf(t) orelse return t;
    return c.table.list.slice(item);
}

/// Reports `l == r` or `l != r`, whose sides are of type `t`, when `t` has no `==`: a
/// struct or an enum that doesn't implement `std::Equality`, or an instance of one with a
/// field that doesn't compare, which the error names.
fn equalOk(c: *Checker, op: ast.BinOp, l: *const ast.Expr, t: Type) !bool {
    const b = c.table.list.unequal(t) orelse return true;
    const name = try c.tn(b);
    if (t.base() == b and @import("c_callbacks.zig").cFunction(c.table.types(), b) != null) {
        try c.report(l.start, "operand-type", try c.print("`{s}` doesn't compare two C function pointers, `{s}`: one is tested against `null` only, as one function may have an address for each C type it is passed as", .{ op.symbol(), name }), "test each against `null`; to know which function C was given, keep that in the context beside it");
        return false;
    }
    const message = if (b.isLanes())
        try c.print("`{s}` can't compare {f} for equality: `{s}`'s lane comparison gives a mask, not a `bool`", .{ op.symbol(), diag.an(try c.tn(t)), name })
    else if (t.base() == b)
        try c.print("`{s}` compares numbers, `bool`s, `String`s and types that implement `std::Equality`, and `{s}` doesn't", .{ op.symbol(), name })
    else if (c.table.list.sliceItem(t.base()) != null)
        try c.print("`{s}` compares the items of a list, an array or a slice only when they have `{s}`, and `{s}` doesn't", .{ op.symbol(), op.symbol(), name })
    else if (try lackText(c.diags, c.table.list, t.base(), .eq, c.src)) |why|
        try c.print("`{s}` can't compare {f}: {s}", .{ op.symbol(), diag.an(try c.tn(t.base())), why })
    else
        try c.print("`{s}` compares {f} only when what it holds compares, and `{s}` doesn't", .{ op.symbol(), diag.an(try c.tn(t.base())), name });
    try c.report(l.start, "operand-type", message, try equalityFix(c.diags, c.table.types(), b, c.src));
    return false;
}

/// Reject a comparison on its own parameters (or copies of them). A call with
/// a changed operand can make progress, as can a comparison of indirect fields.
fn selfCompare(c: *Checker, op: ast.BinOp, op_start: u32, l: *const ast.Expr, r: *const ast.Expr, t: Type) !bool {
    const sig = c.sig orelse return false;
    const base = (ast.Operator.comparison(op) orelse return false).base;
    if (sig.fixed_by == null or sig.operator != base) return false;
    const ordering = base == .lt;
    if (sig.params.len != 2 or t != sig.params[0].type) return false;
    const left = paramIn(c, l) orelse return false;
    const right = paramIn(c, r) orelse return false;
    const a = sig.params[0].name;
    const b = sig.params[1].name;
    const info = c.table.typeAt(t.namedIndex().?).*;
    const fix = if (!info.isEnum() and info.fields.len > 0) fix: {
        // A field the operator works on; of a generic type, one of a type parameter
        // needs its constraint first.
        const has = struct {
            fn works(ts: *const Types, ord: bool, f: Type) bool {
                return if (ord) ts.ordered(f) else ts.unequal(f) == null;
            }
        };
        const ts = c.table.list;
        const f = for (info.fields) |f| {
            if (has.works(ts, ordering, f.type)) break f;
        } else info.fields[0];
        const compare = try c.print("compare their fields, as in `{s}.{s} {s} {s}.{s}`", .{ a, f.name, op.symbol(), b, f.name });
        if (has.works(ts, ordering, f.type)) break :fix compare;
        const iface = if (ordering) "std::Order" else "std::Equality";
        const blocker = if (ordering) f.type else ts.unequal(f.type).?;
        const bi = blocker.namedIndex() orelse break :fix compare;
        if (c.table.typeAt(bi).param) {
            const d = c.table.typeAt(info.decl(t.namedIndex().?)).*;
            const param = c.table.typeAt(bi).name;
            var params: std.ArrayList(u8) = .empty;
            for (d.args, 0..) |x, k| {
                const name = try c.tn(x);
                try params.print(c.arena, "{s}{s}{s}", .{ if (k > 0) ", " else "", name, if (std.mem.eql(u8, name, param)) try c.print(": {s}", .{iface}) else "" });
            }
            break :fix try c.print("{s}, with `{s}` constrained by `{s}` on `{s}`'s line, as `{s}<{s}>`", .{ compare, param, iface, try c.named(d), try c.named(d), params.items });
        }
        break :fix try c.print("{s}, once `{s}` has `{s}`: {s}", .{ compare, try c.named(c.table.typeAt(bi).*), op.symbol(), if (ordering) try orderFix(c.diags, c.table.list, bi, c.src) else try equalityFix(c.diags, c.table.types(), blocker, c.src) });
    } else try c.print("compare what decides, as a `match` on `{s}` that gives a number for each variant", .{a});
    try c.report(op_start, "recursive-operator", try c.print("`{s}` on {s} and {s} applies `{s}` to its own parameters, so it can recurse without progress", .{ op.symbol(), try paramText(c, l, left), try paramText(c, r, right), try c.named(sig) }), fix);
    return true;
}

/// The parameter of the function being checked that `e` names, through parentheses
/// and `.clone()`, which gives a value equal to it: its name.
fn paramIn(c: *Checker, e: *const ast.Expr) ?[]const u8 {
    var inner = stripParens(e);
    while (inner.kind == .method_call) {
        const m = inner.kind.method_call;
        if (m.arrow or m.args.len != 0) break;
        if (!std.mem.eql(u8, m.name.text, "clone")) break;
        inner = stripParens(m.object);
    }
    if (inner.kind != .name) return null;
    const i = c.findLocal(inner.kind.name) orelse return null;
    return if (c.locals.items[i].param) inner.kind.name else null;
}

/// `e`, which names parameter `named` (see `paramIn`), for a message: "`a`", or "`a.clone()`,
/// a copy of `a`".
fn paramText(c: *Checker, e: *const ast.Expr, named: []const u8) ![]const u8 {
    const x = stripParens(e);
    if (x.kind == .name) return c.print("`{s}`", .{named});
    return c.print("`{s}`, a copy of `{s}`", .{ c.source(x), named });
}

/// Reports `e`, written in the `format` a type writes for itself, as `${e}` or as the
/// value `e.format(…)` is called on, at `at`, when it is the parameter that `format` is
/// called on, or its `.clone()`: it would call that `format` again, which
/// would recurse until the stack overflows. Its fields can be written, as `${c.degrees}`.
pub fn recursiveFormat(c: *Checker, e: *const ast.Expr, at: u32, how: enum { interp, call }) !bool {
    const sig = c.sig orelse return false;
    const by = sig.fixed_by orelse return false;
    if (!std.mem.eql(u8, by, StdIface.format.name()) or sig.params.len != 2) return false;
    const named = paramIn(c, e) orelse return false;
    const self = sig.params[0];
    if (!std.mem.eql(u8, named, self.name)) return false;
    const out = sig.params[1].name;
    const info = c.table.typeAt(self.type.namedIndex() orelse return false).*;
    const fix = if (info.isEnum() and info.variants.?.len > 0)
        try c.print("write what each variant is: a `match` on `{s}` whose arms write text, as `{s}->append(\"{s}\")`", .{ self.name, out, info.variants.?[0].name.text })
    else if (info.fields.len == 0 or info.isEnum())
        try c.print("write its name, `{s}->append(\"{s}{{}}\")`, and name the parameter `{s}` `_`, which it then doesn't read", .{ out, try c.named(info), self.name })
    else if (how == .interp)
        try c.print("write its fields, as in `${{{s}.{s}}}`", .{ self.name, info.fields[0].name })
    else if (info.fields[0].type == .string)
        try c.print("write its fields, as in `{s}->append({s}.{s})`", .{ out, self.name, info.fields[0].name })
    else
        try c.print("write its fields, as in `{s}.{s}.format(mut {s})`", .{ self.name, info.fields[0].name, out });
    const what = if (how == .interp) "`${…}`" else "`.format`";
    try c.report(at, "recursive-format", try c.print("{s} on {s}, a parameter of `{s}`, calls `{s}` itself, so it would recurse until the stack overflows", .{ what, try paramText(c, e, named), try c.named(sig), try c.named(sig) }), fix);
    return true;
}

/// Reports a known shift amount outside the width of `t`. A literal can be checked
/// before typing `rhs`, since `t` might not hold it. Returns whether it reported.
pub fn wideShift(c: *Checker, op: ast.BinOp, op_start: u32, l: *const ast.Expr, r: *const ast.Expr, t: Type, rhs: ?*const C.Expr, compound: bool) !bool {
    if (op != .shl and op != .shr) return false;
    // A type parameter under `std::Integer` shifts as the narrowest type it admits, as
    // a literal of it fits every one (design/expressions.md, Numeric constraints).
    const s = numeric.setOf(c.table.types(), t);
    const narrowest: ?Type = if (numeric.granted(s, .bits)) for (Type.integers) |n| {
        if (n.bits() == 8 and numeric.admits(s, n)) break n;
    } else unreachable else null;
    if (!t.isInt() and narrowest == null) return false;
    const literal = shiftLiteral(r);
    const amount: ShiftAmount = literal orelse blk: {
        const value = rhs orelse return false;
        // Declaration folding already checks shifts. In a body, the amount alone
        // can prove a failure, even if the shifted value isn't known.
        if (c.body_scratch == null or !t.isInt() or value.type != t) return false;
        const n = try exprs.knownInt(c, value) orelse return false;
        break :blk .{ .magnitude = @intCast(@abs(n)), .negative = n < 0 };
    };
    const width = (narrowest orelse t).bits();
    if (!amount.negative and amount.magnitude < width) return false;
    if (literal == null and try @import("floats.zig").scan(c, r, rhs.?)) return true;
    const x = c.source(l);
    const name = try c.tn(t);
    const symbol = if (literal == null and compound) (if (op == .shl) "<<=" else ">>=") else op.symbol();
    if (amount.negative) {
        const other = if (op == .shl) ">>" else "<<";
        const by = if (literal != null) try c.print("`{s}`", .{c.source(r)}) else try c.print("`{s}`, which is -{d}", .{ c.source(r), amount.magnitude });
        const fix = if (literal != null or amount.magnitude < width)
            try c.print("shift the other way, as in `{s} {s}{s} {d}`", .{ x, other, if (compound) "=" else "", amount.magnitude })
        else
            try c.print("use an amount from 0 to {d}", .{width - 1});
        try c.report(r.start, "shift-amount", try c.print("`{s}` shifts by {s}, and an amount can't be negative", .{ symbol, by }), fix);
        return true;
    }
    if (narrowest) |n| {
        try c.report(op_start, "shift-amount", try c.print("`{s}` shifts {f} by {d}, and {f}, which `{s}` admits, shifts by 0 to {d}, so it fails a check every time for one", .{ op.symbol(), diag.an(name), amount.magnitude, diag.an(try c.tn(n)), try numeric.spelled(c, s), width - 1 }), try c.print("shift by 0 to {d}, as every type `{s}` admits does; or by an amount the caller passes, as `{s} {s}{s} k` with `k: {s}`", .{ width - 1, try numeric.spelled(c, s), x, op.symbol(), if (compound) "=" else "", name }));
        return true;
    }
    // Only `<<` keeps bits in a wider copy: `>>` by the width shifts out every bit
    // whatever the type. The copy is a new `let`, as the result no longer fits `t`.
    const can_widen = if (literal != null) amount.magnitude < 64 else amount.magnitude <= 64 - @as(u64, width);
    const fix = if (op == .shl and can_widen) blk: {
        const first = if (literal != null)
            try c.print("{f} shifts by 0 to {d}; to keep the bits shifted out, shift a wider copy", .{ diag.an(name), width - 1 })
        else
            try c.print("use an amount from 0 to {d}, or shift a wider copy to keep the shifted bits", .{width - 1});
        break :blk try c.print("{s}, as in `let wide = {s}({s}) << {d}`", .{ first, if (t.isSigned()) "i64" else "u64", try c.text(l), amount.magnitude });
    } else if (literal != null)
        try c.print("{f} shifts by 0 to {d}: shift by less", .{ diag.an(name), width - 1 })
    else
        try c.print("use an amount from 0 to {d}", .{width - 1});
    try c.report(op_start, "shift-amount", try c.print("`{s}` shifts {f} by {d}, its width or more, which fails a check every time", .{ symbol, diag.an(name), amount.magnitude }), fix);
    return true;
}

/// `/` and `%` check a zero divisor regardless of the left operand's value. Only
/// integer operations have this check; floats use IEEE arithmetic.
pub fn zeroDivisor(c: *Checker, op: ast.BinOp, r: *const ast.Expr, rhs: *const C.Expr, symbol: []const u8) !bool {
    if (op != .div and op != .rem) return false;
    if (!numeric.isInt(c.table.types(), rhs.type) or c.table.consts.stack.items.len != 0) return false;
    if (rhs.type.isInt()) {
        if ((try exprs.knownInt(c, rhs) orelse return false) != 0) return false;
        if (try @import("floats.zig").scan(c, r, rhs)) return true;
    } else {
        // A literal expression in a parametric body must give zero in every
        // admitted type. Wrapping and shifts need the instance's width.
        const set = numeric.setOf(c.table.types(), rhs.type);
        for (Type.integers) |t| {
            if (!numeric.admits(set, t)) continue;
            var over: ?Step = null;
            if ((folded(r, .of(t), &over) orelse return false) != 0) return false;
        }
    }
    try c.report(r.start, "constant-range", try c.print("`{s}` is zero, so `{s}` always {s} by zero", .{ c.source(r), symbol, if (op == .div) "divides" else "takes the remainder" }), "use a nonzero divisor");
    return true;
}

const Bound = enum { lower, upper };

/// An integer endpoint named by `v`, not a limit borrowed from a generic instance.
/// A `const` already has its folded value. A generic `T.MIN` or `T.MAX` means the
/// endpoint in every instance, even when the numbers differ.
fn integerBound(c: *Checker, v: *const C.Expr) ?Bound {
    const t = v.type;
    if (t.isInt() and v.kind == .int) {
        const n = v.kind.int;
        return if (n == t.min()) .lower else if (n == t.max()) .upper else null;
    }
    if (v.kind != .type_const or !numeric.setOf(c.table.types(), t).contains(.integer)) return null;
    return switch (v.kind.type_const) {
        .min => .lower,
        .max => .upper,
        else => null,
    };
}

/// Whether `v` names a NaN. Float-to-float conversions preserve that property at either
/// width; don't evaluate a generic expression using one width as a stand-in for both.
fn namesNan(v: *const C.Expr) bool {
    return switch (v.kind) {
        .float => |f| std.math.isNan(f),
        .type_const => |k| k == .nan,
        .convert => |cv| v.type.isFloat() and namesNan(cv.operand),
        else => false,
    };
}

const OperandUse = enum { constant, binding, evaluation };

/// What replacing this operand would drop. A simple read is safe to drop, but its local
/// or import may then go unused, so don't make an edit. Everything else may change state,
/// pass up an error or panic when evaluated.
fn operandUse(e: *const ast.Expr, v: *const C.Expr) OperandUse {
    const x = stripParens(e);
    const literal = v.kind == .int or v.kind == .float;
    return switch (x.kind) {
        .int, .float, .char => .constant,
        .name => if (literal) .constant else if (v.kind == .local) .binding else .evaluation,
        .field => |f| if (f.object.kind == .name and (literal or v.kind == .type_const)) .constant else .evaluation,
        .path_call => |p| if (p.value and literal) .binding else .evaluation,
        .call => |call| if (literal and call.args.len == 1 and Type.fromName(call.callee.text) != null) operandUse(call.args[0], v) else .evaluation,
        else => .evaluation,
    };
}

/// Ordered scalar comparisons fixed by an integer type's bound or by an unordered
/// operand. Operand types are already checked, and the NaN-test fix has had first say.
fn fixedComparison(c: *Checker, e: *const ast.Expr, op: ast.BinOp, at: u32, l: *const ast.Expr, r: *const ast.Expr, lv: *const C.Expr, rv: *const C.Expr) !bool {
    if (op != .lt and op != .le and op != .gt and op != .ge) return false;
    const sides = [2]*const ast.Expr{ l, r };
    const values = [2]*const C.Expr{ lv, rv };
    const answer, const reason = for (sides, values, 0..) |side, v, i| {
        if (namesNan(v)) break .{ false, "NaN is neither less than, equal to, nor greater than any value" };
        const bound = integerBound(c, v) orelse continue;
        // With the bound on the left: MAX < x and MIN > x are false; MIN <= x and
        // MAX >= x are true. With it on the right, reverse the direction.
        const inclusive = op == .le or op == .ge;
        const bound_is_lesser = if (i == 0) op == .lt or op == .le else op == .gt or op == .ge;
        const fixed_bound: Bound = if (bound_is_lesser == inclusive) .lower else .upper;
        if (bound != fixed_bound) continue;
        const why = try c.print("`{s}` is the {s} value of `{s}`", .{ try c.text(side), if (bound == .lower) "least" else "greatest", try c.tn(v.type) });
        break .{ inclusive, why };
    } else return false;
    const result = if (answer) "true" else "false";
    const message = try c.print("`{s}` is always {s}, since {s}", .{ try c.text(e), result, reason });
    const left = operandUse(l, lv);
    const right = operandUse(r, rv);
    if (left == .evaluation or right == .evaluation) {
        try c.report(at, "fixed-comparison", message, try c.print("change what the test checks, or keep evaluating both operands in order and use `{s}` as the answer", .{result}));
    } else if (left == .binding or right == .binding) {
        try c.report(at, "fixed-comparison", message, try c.print("change what the test checks, or write `{s}` in its place; if a name goes unused, keep any calls or checks that gave it its value", .{result}));
    } else {
        try c.reportEdit(at, "fixed-comparison", message, .of(e, result));
    }
    return true;
}

pub fn binary(c: *Checker, e: *const ast.Expr, op: ast.BinOp, op_start: u32, l: *const ast.Expr, r: *const ast.Expr, want: ?Type) !*C.Expr {
    // A comparison uses a handle's pointer where it lies (see `pointers.inPlace`).
    if (op.isComparison()) {
        try c.enterInPlace(l);
        try c.enterInPlace(r);
    }
    defer if (op.isComparison()) {
        c.leaveInPlace();
        c.leaveInPlace();
    };
    if ((op == .eq or op == .ne) and (isNull(l) or isNull(r))) return nullTest(c, e, op, op_start, l, r);
    if (op == .@"and" or op == .@"or") {
        const saved = c.flow.test_root;
        c.flow.test_root = .{ .expr = e };
        defer c.flow.test_root = saved;
        return (try logic(c, op, op_start, l, r)).value;
    }
    if (op == .default) return c.coalesce(e, want, null);
    // Python's `"%d items" % n`: a format string and its value.
    if (op == .rem and formats.body(c, l) != null) {
        const values = [_]*const ast.Expr{ l, r };
        const types = [_]Type{ .string, try c.argAloneType(r) };
        try formats.reportText(c, e, op_start, "`%` doesn't fill in a format string", try formats.text(c, &values, &types, .percent, ""));
        return c.err_expr;
    }
    const mark = c.views.borrowed_log.items.len;
    const before_operands = c.diags.items.items.len;
    const prepared_at = c.call.prepared.items.len;
    defer c.call.prepared.shrinkRetainingCapacity(prepared_at);
    var lhs: ?*C.Expr = null;
    var rhs: ?*C.Expr = null;
    {
        // A whole `T!E` is reported here, with the fix that compares its error.
        const any = op == .eq or op == .ne;
        // An array literal of number literals alone takes its type from the other side
        // too, as in `out == [1, 1, 3]`.
        const l_ctx = try calls.scanLiteral(c, l) or (stripParens(l).kind == .array_lit and calls.literalOnly(l));
        const l_point = try pointLeft(c, op, r, want);
        if (!l_ctx and calls.scansCall(c, r)) lhs = try searchSide(c, e, op, l, r, true, l_point);
        const r_ctx = try calls.scanLiteral(c, r) or (stripParens(r).kind == .array_lit and calls.literalOnly(r));
        if (l_ctx and r_ctx) {
            // In arithmetic `want` is a number type here (see `expr`). A comparison asks
            // nothing of its operands, so the literals have no type.
            // A float literal nothing gives a type is an `f64`, and the other side takes it.
            const default = if (op.isComparison() and floatDefaultOf(&.{ l, r })) try c.literalDefault(l) orelse try c.literalDefault(r) else null;
            if (default) |d| {
                lhs = try c.expr(l, d);
                rhs = try c.expr(r, d);
            } else if (!op.isComparison()) {
                lhs = try c.expr(l, want);
                rhs = try c.expr(r, want);
            } else {
                // A call its literals type: the other side gets the type, or a `let` holds one.
                const typed = if (!c.literalCall(l)) l else if (!c.literalCall(r)) r else null;
                const fix = if (typed == null)
                    try c.print("give one side a type first, as in `let a: {s} = {s}`", .{ exampleType(l), try c.text(l) })
                else if (typed != l and (r.kind == .int or r.kind == .float))
                    try c.print("give one side its type, as in `{s} {s} {s}({s})`", .{ try c.text(l), op.symbol(), exampleType(l), try c.text(r) })
                else if (l.kind == .int or l.kind == .float)
                    try c.print("give one side its type, as in `{s}({s}) {s} {s}`", .{ exampleType(l), try c.text(l), op.symbol(), try c.text(r) })
                else if (stripParens(l).kind == .array_lit)
                    try c.print("give one side its type, as in `{s}({s}) {s} {s}`", .{ try arrayExample(c.arena, l), try c.text(l), op.symbol(), try c.text(r) })
                else
                    try c.print("give one side a type first, as in `let a: {s} = {s}`", .{ exampleType(l), try c.text(l) });
                if (typed != l) {
                    try c.report(e.start, "untyped-literal", try c.print("both sides of `{s}` take their type from where they go, as a number literal does, and a comparison gives them none", .{op.symbol()}), fix);
                } else try c.untyped(e, fix);
                return c.err_expr;
            }
        } else if (l_ctx) {
            // The scan checked `l`'s effects at its turn. Only its literal typing
            // waits for `r`, so there is no flow to replay against an earlier state.
            rhs = try searchSide(c, e, op, l, r, false, null);
            if (try indexTest(c, containers.searchTest(e, op, l, r), rhs.?)) return c.err_expr;
            if (try minusOneTest(c, containers.sideTest(e, op, l, r, false), rhs.?)) return c.err_expr;
            if (givesContext(c, op, rhs.?.type) and !rhs.?.type.isUnion())
                lhs = try c.expr(l, try contextFor(c, rhs.?.type, l))
            else if (timeLiteralContext(c, op, rhs.?.type, l, true) orelse try declared.scalarContext(c, op, rhs.?.type, true)) |t|
                lhs = try c.expr(l, t);
        } else if (r_ctx) {
            if (lhs == null) lhs = try searchSide(c, e, op, l, r, true, l_point);
            if (try indexTest(c, containers.searchTest(e, op, l, r), lhs.?)) return c.err_expr;
            if (try minusOneTest(c, containers.sideTest(e, op, l, r, true), lhs.?)) return c.err_expr;
            // A literal amount too wide is reported before it is given the type, which
            // may not hold it either.
            if (try wideShift(c, op, op_start, l, r, lhs.?.type, null, false)) return c.err_expr;
            if (givesContext(c, op, lhs.?.type) and !lhs.?.type.isUnion())
                rhs = try c.expr(r, try contextFor(c, lhs.?.type, r))
            else if (timeLiteralContext(c, op, lhs.?.type, r, false) orelse try declared.scalarContext(c, op, lhs.?.type, false)) |t|
                rhs = try c.expr(r, t);
        } else {
            if (lhs == null) lhs = if (any) try c.exprAny(l, l_point) else try c.expr(l, l_point);
            // `op == .Add` is reported with the enum of the other side.
            const hint = if (stripParens(r).kind == .dot_variant or pointRight(c, op, lhs.?.type)) lhs.?.type else null;
            rhs = if (any) try c.exprAny(r, hint) else try c.expr(r, hint);
        }
        for ([_]?*C.Expr{ lhs, rhs }, [_]*const ast.Expr{ l, r }) |v, side| {
            const t = (v orelse continue).type;
            if (!t.isUnion()) continue;
            const x = try c.text(side);
            const compare = try c.print("compare its error, as in `{s}.error {s} {s}`", .{ x, op.symbol(), try c.literalExample(t.unionError()) });
            // Only a path is narrowed by a test: anything else is bound first.
            const fix = if (t.unionValue() == .void)
                compare
            else if ((try c.pathOf(side)).local != null)
                try c.print("{s}; or test `{s}.error == null` first, after which `{s}` is the `{s}`", .{ compare, x, x, try c.tn(t.unionValue()) })
            else
                try c.print("{s}; or {s}", .{ compare, try c.resultGuard(side, t) });
            try c.report(side.start, "result-compare", try c.print("`{s}` can't compare a whole `{s}`, which holds a value or an error", .{ op.symbol(), try c.tn(t) }), fix);
            return c.err_expr;
        }
    }
    // `a + b` on strings, which interpolation does.
    if (op == .add) if (lhs) |lv| if (rhs) |rv| if (lv.type != .err and rv.type != .err and (lv.type.base() == .string or rv.type.base() == .string)) {
        const strings = @import("habits/strings.zig");
        if (lv.type == .string and try strings.assignJoin(c, e, l, r, rv.type)) return c.err_expr;
        try strings.reportJoin(c, op_start, e.start, e.end, "", l, r);
        return c.err_expr;
    };
    // `&`, `|` and `^` on two `bool`s: the fix names the operator for `bool`s.
    if (lhs != null and rhs != null and lhs.?.type == .bool and rhs.?.type == .bool) {
        const instead: ?[]const u8 = switch (op) {
            .bit_and => "&&",
            .bit_or => "||",
            .bit_xor => "!=",
            else => null,
        };
        if (instead) |o| {
            const what = if (op == .bit_xor) "tells whether two `bool`s differ" else "joins two `bool`s";
            try c.reportEdit(op_start, "operand-type", try c.print("`{s}` works on integers, and `{s}` {s}", .{ op.symbol(), o, what }), .of(e, try c.print("{s} {s} {s}", .{ c.source(l), o, c.source(r) })));
            return c.err_expr;
        }
    }
    if (lhs) |lv| if (rhs) |rv| {
        if (c.in_constant) if (try constSpanBinary(c, op, op_start, lv, rv)) |v| return v;
        if (try timeScaleError(c, op.symbol(), op, op_start, l, r, lv.type, rv.type)) return c.err_expr;
        if (!op.isComparison()) if (ast.Operator.fromBinary(op)) |kind| {
            if (try declared.expression(c, kind, op_start, &.{ l, r }, &.{ lv, rv }, null)) |v| return v;
        };
    };
    // Vectors and masks work lane by lane (`checker/vectors.zig`).
    if ((lhs != null and lhs.?.type.isLanes()) or (rhs != null and rhs.?.type.isLanes())) return c.lanesBinary(e, op, op_start, l, r, lhs, rhs);
    if (try timeBinaryError(c, op, op_start, l, r, lhs, rhs)) return c.err_expr;
    if (op == .div) if (rhs) |rv| {
        if (try declared.reversedDivision(c, op_start, l, r, if (lhs) |lv| lv.type else null, rv.type)) return c.err_expr;
    };
    // C's `p + i`: the address `i` items on is `ptr::add` (design/memory.md, Raw pointers).
    if (op == .add and lhs != null and c.table.list.pointee(lhs.?.type) != null and (if (rhs) |v| v.type.isInt() else stripParens(r).kind == .int)) {
        const x = c.source(l);
        try c.reportEdit(l.start, "operand-type", try c.print("`+` doesn't work on `{s}`, {f}, a raw pointer: the address `{s}` items on is `ptr::add({s}, {s})`, which marks its line", .{ x, diag.an(try c.tn(lhs.?.type)), c.source(r), x, c.source(r) }), .{ .start = e.start, .end = e.end, .text = try c.print("ptr::add({s}, {s})", .{ x, c.source(r) }), .import = "std::ptr" });
        return c.err_expr;
    }
    if (lhs) |lv| if (rhs) |rv| if (try containers.setOperator(c, op, op_start, l, r, lv.type, rv.type, false)) return c.err_expr;
    // One error per operator: the right side is judged only if the left is right.
    const l_ok = try operandOk(c, op, .left, l, lhs, rhs, r, want);
    const r_ok = l_ok and try operandOk(c, op, .right, r, rhs, lhs, l, want);
    if (!l_ok or !r_ok) return c.err_expr;
    // A `T` beside a `?T` is wrapped, on either side.
    if (lhs != null and rhs != null) {
        lhs = try c.coerce(lhs.?, rhs.?.type);
        rhs = try c.coerce(rhs.?, lhs.?.type);
    }
    // A list, an array or a slice beside an array or a slice: each is borrowed as a slice of
    // all its items, whose `==` compares them. Two lists compare by a list's own.
    // Of other items, the error names each side as it is.
    if ((op == .eq or op == .ne) and lhs != null and rhs != null) if (c.table.list.itemsOf(lhs.?.type)) |li| if (c.table.list.itemsOf(rhs.?.type)) |ri| if (li == ri) {
        const lists = c.table.list.listOf(lhs.?.type) != null and c.table.list.listOf(rhs.?.type) != null and !c.table.list.isSlice(lhs.?.type) and !c.table.list.isSlice(rhs.?.type);
        if (!lists) {
            const t = try c.table.list.slice(li);
            lhs = try c.asSlice(lhs.?, t);
            rhs = try c.asSlice(rhs.?, t);
        }
    };
    const lt = (lhs orelse return c.err_expr).type;
    const rt = (rhs orelse return c.err_expr).type;
    if (lt == .err or rt == .err) return c.err_expr;

    if (lt != rt and (op == .shl or op == .shr) and rt.isInt()) {
        // Provisional: the amount has the type of the value shifted, as both sides of
        // any other operator have one type.
        try c.report(op_start, "type-mismatch", try c.print("`{s}` takes its amount in the type of the value it shifts, {f}, and `{s}` is {f}", .{ op.symbol(), try written_types.valueType(c, lhs.?), try c.text(r), (try written_types.valueType(c, rhs.?)).withArticle() }), try c.print("convert the amount, as in `{s} {s} {s}({s})`", .{ c.source(l), op.symbol(), try c.tn(lt), try c.text(r) }));
        return c.err_expr;
    }
    if (lt != rt) {
        const message = try c.print("`{s}` needs both sides to have the same type, but they are {f} and {f}", .{ op.symbol(), try written_types.valueType(c, lhs.?), try written_types.valueType(c, rhs.?) });
        // A string is borrowed as a `[]u8` where one is taken, not beside one: its bytes are
        // compared (design/strings.md, What a `String` does).
        if ((op == .eq or op == .ne) and ((lt == .string and c.table.list.itemsOf(rt) == .u8) or (rt == .string and c.table.list.itemsOf(lt) == .u8))) {
            const side = if (lt == .string) l else r;
            const x = c.source(side);
            const bytes = switch (side.kind) {
                .string, .interp, .name, .field, .call, .method_call, .path_call, .index, .slice, .paren => try c.print("{s}.bytes()", .{x}),
                else => try c.print("({s}).bytes()", .{x}),
            };
            try c.reportFix(op_start, "type-mismatch", message, try c.fixOf(.{ .start = side.start, .end = side.end, .text = bytes, .lead = "compare the string's bytes: " }));
            return c.err_expr;
        }
        // A local a float literal made an `f64` beside an `f32`: its type goes on its `let`.
        if (try c.defaultedFix(l, rt) orelse try c.defaultedFix(r, lt)) |f| {
            try c.reportFix(op_start, "type-mismatch", message, f);
            return c.err_expr;
        }
        const fix = if (lt.isNumber() and rt.isNumber()) blk: {
            // Name the conversion that can't fail where there is one.
            const to, const side = if (holdsAll(rt, lt)) .{ rt, l } else .{ lt, r };
            break :blk try c.print("convert one side, as in `{s}({s})`", .{ try c.tn(to), try c.text(side) });
        } else if ((lt == .bool and rt.isNumber()) or (rt == .bool and lt.isNumber()))
            // Only `==` and `!=` take a `bool` and get here: they more likely test the number.
            try c.print("to test a number, compare it, as in `{s} != 0`", .{try c.text(if (lt.isNumber()) l else r)})
        else if (try quoteFix(c, l, r, lt, rt)) |fix|
            fix
        else
            try c.print("give both sides one type; there is no conversion between `{s}` and `{s}`", .{ try c.tn(lt), try c.tn(rt) });
        try c.report(op_start, "type-mismatch", message, fix);
        return c.err_expr;
    }
    if ((op == .eq or op == .ne) and !try equalOk(c, op, l, lt)) return c.err_expr;
    if ((op == .eq or op == .ne) and lt == .string and try prefixCompare(c, e, op, l, r)) return c.err_expr;
    if ((op == .eq or op == .ne) and try dottedExtension(c, e, op, l, r, lhs.?, rhs.?)) return c.err_expr;
    if ((op == .eq or op == .ne) and try tagCompare(c, e, op, op_start, l, r, lhs.?, rhs.?)) return c.err_expr;
    if (try wideShift(c, op, op_start, l, r, lt, rhs.?, false)) return c.err_expr;
    if (try zeroDivisor(c, op, r, rhs.?, op.symbol())) return c.err_expr;
    if (try selfCompare(c, op, op_start, l, r, lt)) return c.err_expr;
    if (op.isComparison() and try c.nanTest(e, op, op_start, l, r, lhs.?, rhs.?, lt)) return c.err_expr;
    if (op.isComparison() and c.diags.items.items.len == before_operands and
        try fixedComparison(c, e, op, op_start, l, r, lhs.?, rhs.?)) return c.err_expr;
    // As a call's argument: a primitive is copied as it is evaluated, before the right
    // side runs; anything else, plain data too, is read where it is, which the right
    // side may have changed or freed.
    if (!c.primitive(lt)) {
        if (try c.laterUse(e, .read(l, lt), mark, .{ .op = op })) return c.err_expr;
    } else if (op.isComparison() and c.table.export_facts and lhs.? != c.err_expr and try c.laterChanges(e, .read(l, lt), mark))
        // `testing::expect(a == b)` gives a comparison's sides to a generic helper
        // (`expect.zig`), whose formal reads the copy.
        lhs.?.intent.copied_at_turn = true;
    if (ast.Operator.comparison(op)) |form| {
        // Runs use the same element-wise plan as equality in fields and keys. This
        // also keeps the byte comparison for strings and runs of bytes.
        const run = form.base == .eq and c.table.list.itemsOf(lt) != null;
        const duration_constant = c.in_constant and c.isStdType(lt, "std::Duration");
        if (!run and !duration_constant) {
            if (try declared.expression(c, form.base, op_start, &.{ l, r }, &.{ lhs.?, rhs.? }, form)) |v| return v;
        }
    }
    const result: Type = if (op.isArithmetic()) lt else .bool;
    return written_types.newOperator(c, result, .{ .binary = .{ .op = op, .lhs = lhs.?, .rhs = rhs.?, .loc = c.loc(op_start) } });
}

/// What a spans-and-points side of a binary operator is: a `std::Duration`, a point (a
/// `std::Instant` or a `std::Timestamp`), an `i64` (a count), another number or a number
/// literal with no type yet, or anything else.
const TimeSide = enum { span, point, count, number, other };

pub fn timeSide(c: *Checker, of: ?Type) TimeSide {
    const t = of orelse return .number;
    if (c.isStdType(t, "std::Duration")) return .span;
    if (isPoint(c, t)) return .point;
    if (t == .i64) return .count;
    return if (t.isNumber()) .number else .other;
}

/// Whether `t` is a point in time: a reading of the monotonic clock, a `std::Instant`, or a
/// moment on the calendar, a `std::Timestamp`.
pub fn isPoint(c: *Checker, t: Type) bool {
    return c.isStdType(t, "std::Instant") or c.isStdType(t, "std::Timestamp");
}

/// The clock a point of type `t` is read from, for an error that names it.
fn clockOf(c: *Checker, t: Type) []const u8 {
    return if (c.isStdType(t, "std::Timestamp")) "calendar's" else "monotonic clock's";
}

/// Give a bare number the missing-unit fix of a call taking a span, or type a
/// float factor so its error can name `scaled`. Constants used as array lengths
/// are checked before operator signatures exist, so type their integer scalars here.
fn timeLiteralContext(c: *Checker, op: ast.BinOp, t: Type, literal: *const ast.Expr, left: bool) ?Type {
    const span = c.isStdType(t, "std::Duration");
    return switch (op) {
        .mul => if (!span) null else if (floatDefault(literal)) .f64 else if (c.in_constant) .i64 else null,
        .div => if (!span) null else if (left) spanType(c) else if (c.in_constant) .i64 else null,
        .add, .sub => if (span or isPoint(c, t)) spanType(c) else null,
        .eq, .ne, .lt, .le, .gt, .ge => if (span) spanType(c) else null,
        else => null,
    };
}

pub fn compoundOperandType(c: *Checker, op: ast.BinOp, t: Type, value: *const ast.Expr) !Type {
    return timeLiteralContext(c, op, t, value, false) orelse
        (try declared.scalarContext(c, op, t, false)) orelse
        if (c.isStdType(t, "std::Duration") or isPoint(c, t)) .i64 else t;
}

/// The nanoseconds of a span in a constant expression.
pub fn nanosOf(c: *Checker, x: *C.Expr) !*C.Expr {
    return c.new(.i64, .{ .field = .{ .object = x, .index = 0 } });
}

/// A span of `nanos`, an `i64`.
pub fn spanOf(c: *Checker, nanos: *C.Expr, where: C.Loc) !*C.Expr {
    const fields = try c.arena.alloc(*C.Expr, 1);
    fields[0] = nanos;
    return c.new(spanType(c), .{ .struct_lit = .{ .fields = fields, .loc = where } });
}

fn spanType(c: *Checker) Type {
    return Type.ofNamed(c.table.stdType("std::Duration").?);
}

/// A span literal, `e`: a `std::Duration`, wherever it stands.
pub fn spanLiteral(c: *Checker, e: *const ast.Expr) !*C.Expr {
    const lit = e.kind.span;
    const v: i128 = if (lit.negative) -@as(i128, lit.nanos) else lit.nanos;
    if (v < std.math.minInt(i64) or v > std.math.maxInt(i64)) {
        try c.report(e.start, "literal-range", try c.print("`{s}` is longer than any span of time: a `std::Duration` holds up to about 292 years", .{c.source(e)}), "a span that long is a mistake upstream, as a count in the wrong unit: write a shorter one");
        return c.err_expr;
    }
    return spanOf(c, try c.new(.i64, .{ .int = v }), c.loc(e.start));
}

/// The binary span operations that a constant may use without calling a function.
fn constSpanBinary(c: *Checker, op: ast.BinOp, at: u32, lhs: *C.Expr, rhs: *C.Expr) !?*C.Expr {
    const ls = c.isStdType(lhs.type, "std::Duration");
    const rs = c.isStdType(rhs.type, "std::Duration");
    const result = switch (op) {
        .add, .sub => if (ls and rs) spanType(c) else return null,
        .mul => if ((ls and rhs.type == .i64) or (rs and lhs.type == .i64)) spanType(c) else return null,
        .div => if (!ls) return null else if (rs) Type.i64 else if (rhs.type == .i64) spanType(c) else return null,
        else => return null,
    };
    const a = if (ls) try nanosOf(c, lhs) else lhs;
    const b = if (rs) try nanosOf(c, rhs) else rhs;
    const loc = c.loc(at);
    const nanos = try c.new(.i64, .{ .binary = .{ .op = op, .lhs = a, .rhs = b, .loc = loc } });
    if (result == .i64) return nanos;
    return try written_types.operatorAlias(c, try spanOf(c, nanos, loc), &.{ lhs, rhs });
}

/// Time-specific advice when ordinary operator lookup didn't find a match.
fn timeBinaryError(c: *Checker, op: ast.BinOp, at: u32, l: *const ast.Expr, r: *const ast.Expr, lhs: ?*C.Expr, rhs: ?*C.Expr) !bool {
    const ls = timeSide(c, if (lhs) |v| v.type else null);
    const rs = timeSide(c, if (rhs) |v| v.type else null);
    if (ls != .span and ls != .point and rs != .span and rs != .point) return false;
    const lt = if (lhs) |v| v.type else .err;
    const rt = if (rhs) |v| v.type else .err;
    if ((lhs != null and lt == .err) or (rhs != null and rt == .err)) return true;
    if (op.isComparison() and ls == rs and lt == rt) return false;
    // Equality wraps a span or point beside an optional, as for any other type.
    for ([2]Type{ lt, rt }, [2]*const ast.Expr{ l, r }) |t, x| {
        if (!t.isOptional()) continue;
        if (op == .eq or op == .ne) return false;
        try c.optionalUse(x, t, try c.print("it can't be an operand of `{s}`", .{op.symbol()}), .{ "write `", try c.print(" {s} …`", .{op.symbol()}) }, false);
        return true;
    }
    try timeError(c, op.symbol(), op, at, l, r, ls, rs, lt, rt);
    return true;
}

/// Scalar lookup can find a declaration even for a number of the wrong type.
/// Diagnose a span's scalar before the generic type-mismatch message.
pub fn timeScaleError(c: *Checker, symbol: []const u8, op: ast.BinOp, at: u32, l: *const ast.Expr, r: *const ast.Expr, lt: Type, rt: Type) !bool {
    if (op != .mul and op != .div) return false;
    const wrong_right = rt.isNumber() and rt != .i64 and c.isStdType(lt, "std::Duration");
    const wrong_left = op == .mul and lt.isNumber() and lt != .i64 and c.isStdType(rt, "std::Duration");
    if (!wrong_right and !wrong_left) return false;
    try timeError(c, symbol, op, at, l, r, if (wrong_right) .span else .number, if (wrong_right) .number else .span, lt, rt);
    return true;
}

/// The available operations, in a fix.
pub const time_operators = "spans and points of time take `D + D`, `D - D`, `-D`, `D * i64`, `i64 * D`, `D / i64`, `D / D` (an `i64`), `P - P` (a span), `P + D`, `P - D` for a point `P` of one clock, a `std::Instant` or a `std::Timestamp`, and `==` and `<` on two spans or two points of one clock";

/// Reports an unsupported `l symbol r`: `op` is the operator,
/// `symbol` as written (`*=` for an assignment), `ls`, `rs` what each side is, of types
/// `lt`, `rt` (`.err` for a literal with no type).
pub fn timeError(c: *Checker, symbol: []const u8, op: ast.BinOp, op_start: u32, l: *const ast.Expr, r: *const ast.Expr, ls: TimeSide, rs: TimeSide, lt: Type, rt: Type) !void {
    const x = c.source(l);
    const y = c.source(r);
    const message: []const u8, const fix: []const u8 = blk: {
        const arith = op == .add or op == .sub or op == .mul or op == .div;
        const time_side = if (ls == .span or ls == .point) ls else rs;
        const time_text = if (ls == .span or ls == .point) x else y;
        if (!arith and !op.isComparison()) {
            if (time_side == .span) break :blk .{
                try c.print("`{s}` doesn't work on a span of time, a `std::Duration`", .{symbol}),
                try c.print("work on its count in a unit, `{s} / 1ns`, an `i64`, and make it a span again by `* 1ns`; {s}", .{ time_text, time_operators }),
            };
            break :blk .{
                try c.print("`{s}` doesn't work on a point in time, {f}", .{ symbol, diag.an(try c.tn(if (ls == .point) lt else rt)) }),
                try c.print("work on the span since another point, as in `{s} - start`; {s}", .{ time_text, time_operators }),
            };
        }
        // `t += u`, `t -= u`: a point moves by a span, whatever clock the other point is of.
        const assign = !std.mem.eql(u8, symbol, op.symbol());
        if (assign and ls == .point and rs == .point) break :blk .{
            try c.print("`{s}` moves a point in time by a span, and `{s}` is a point, {f}", .{ symbol, y, diag.an(try c.tn(rt)) }),
            try c.print("write a span after it, as in `{s} {s} 5s`; two points of one clock give the span between them, `a - b`", .{ x, symbol }),
        };
        // Points of two clocks: a reading of the monotonic clock means nothing on the calendar.
        if (ls == .point and rs == .point and lt != rt and (op == .sub or op.isComparison())) break :blk .{
            try c.print("`{s}` doesn't take points of two clocks: `{s}` is {f}, the {s} point, and `{s}` {f}, the {s}", .{ symbol, x, diag.an(try c.tn(lt)), clockOf(c, lt), y, diag.an(try c.tn(rt)), clockOf(c, rt) }),
            "read both from one clock: `time::now(io)`, the calendar's, for a moment to keep, show or compare with another machine's, as a file's time; `time::monotonic(io)` to measure a span or set a deadline",
        };
        // A side that is a number with no unit, beside a span or a point.
        const other = if (time_side == ls) rs else ls;
        const num_text = if (time_side == ls) y else x;
        const num_type = if (time_side == ls) rt else lt;
        const num_what = if (num_type == .err) "a number" else try c.print("{f}", .{diag.an(try c.tn(num_type))});
        if (op == .mul and time_side == .span and num_type.isFloat()) {
            const msg = try c.print("`{s}` multiplies a span by an `i64`, not a float", .{symbol});
            if (c.in_constant) break :blk .{ msg, "write the span as a literal here; use `d.scaled(k)` with an `f64` factor when the program runs" };
            const scalar = if (num_type == .f64) num_text else try c.print("f64({s})", .{num_text});
            const span = stripParens(if (ls == .span) l else r);
            if (assign and span.kind != .name) break :blk .{ msg, "read the span, call `d.scaled(k)` with an `f64` factor, and store the result back; bind any index first so it is evaluated once" };
            const scaled = try c.print("{s}.scaled({s})", .{ try c.receiverText(span), scalar });
            if (assign or ls == .span or calls.literalOnly(l)) {
                const replacement = if (assign) try c.print("{s} = {s}", .{ x, scaled }) else scaled;
                return c.reportEdit(op_start, "operand-type", msg, .{ .start = l.start, .end = r.end, .text = replacement });
            }
            break :blk .{ msg, try c.print("use `scaled`, as in `{s}`; bind the factor first if it must be evaluated before the span", .{scaled}) };
        }
        if ((op == .mul or op == .div) and time_side == .span and other == .number and !(op == .div and time_side != ls)) break :blk .{
            try c.print("`{s}` takes a span and a count, an `i64`, and `{s}` is {s}", .{ symbol, num_text, num_what }),
            if (time_side == ls) try c.print("convert it: `{s} {s} i64({s})`", .{ x, symbol, y }) else try c.print("convert it: `i64({s}) {s} {s}`", .{ x, symbol, y }),
        };
        if ((other == .number or other == .count) and (op == .add or op == .sub or (op.isComparison() and time_side == .span))) {
            const with = if (time_side == ls) try c.print("`{s} {s} i64({s}) * 1s`", .{ x, symbol, y }) else try c.print("`i64({s}) * 1s {s} {s}`", .{ x, symbol, y });
            break :blk .{
                try c.print("`{s}` takes a span of time, and `{s}` is {s}, a number with no unit", .{ symbol, num_text, num_what }),
                try c.print("give it its unit: {s}, with the unit `{s}` counts", .{ with, num_text }),
            };
        }
        if (op == .mul and ls == .span and rs == .span) break :blk .{
            try c.print("`{s}` doesn't multiply two spans of time: a span is multiplied by a count, an `i64`", .{symbol}),
            try c.print("multiply by the count, as in `{s} {s} 2`; a span's count in a unit is the span divided by it, `{s} / 1ms`", .{ x, symbol, y }),
        };
        if (op == .add and ls == .point and rs == .point) break :blk .{
            "`+` doesn't add two points in time: two points give the span between them, `a - b`, and a point plus a span is a point",
            if (lt == rt)
                try c.print("write `{s} - {s}` for the span between them, or add a span to one, as in `{s} + 5s`", .{ x, y, x })
            else
                try c.print("add a span to one, as in `{s} + 5s`; points of two clocks give no span between them", .{x}),
        };
        // `d += t` stores a point in a span: no order of the sides fixes it.
        if (!assign and op == .add and ls == .span and rs == .point) break :blk .{
            "`+` adds a span to a point in time written first",
            try c.print("{s} + {s}", .{ y, x }),
        };
        if (!assign and op == .sub and ls == .span and rs == .point) break :blk .{
            "`-` doesn't take a point in time from a span: a span is taken from a point, which gives a point",
            try c.print("{s} - {s}", .{ y, x }),
        };
        break :blk .{
            try c.print("`{s}` doesn't take {s} and {s}", .{ symbol, if (lt == .err) "a number" else try c.print("{f}", .{diag.an(try c.tn(lt))}), if (rt == .err) "a number" else try c.print("{f}", .{diag.an(try c.tn(rt))}) }),
            try c.print("{s}", .{time_operators}),
        };
    };
    // The sides swapped, the two cases above: `fix` is the code.
    if (!std.mem.eql(u8, symbol, op.symbol()) or ls != .span or rs != .point or (op != .add and op != .sub)) {
        try c.report(op_start, "operand-type", message, fix);
    } else try c.reportEdit(op_start, "operand-type", message, .{ .start = l.start, .end = r.end, .text = fix });
}
