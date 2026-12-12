//! Formatting: interpolation, `format`, `debug_print`, format specs.
//!
//! Every type has `std::Format`: `${x}` and `x.format(mut out)` write any value, with the
//! compiler's `format` unless its type writes its own and names `std::Format` (see
//! `interpolation` and `formatCall`). A type's own gives its text; `${x:?}`, `debug_print`
//! and a value held in another write its literal form, always the compiler's. Each body lists the types it formats (`C.Body.formats`);
//! once every body is checked, `instantiate` follows them to the types they hold, and makes
//! the instance of each `format` a type writes, whose body may format more. Only those types
//! have a `format` compiled. As a parameter's type, `std::Format` is the interface
//! `std/format.kova` declares, which every type implements (`Iface.every`): a value of any type
//! is borrowed as it, and its table holds the `format` the C writes for the type. Every other
//! interface has that `format` too, after its own functions (`Iface.Slot.format`), so a value
//! of any interface is formatted, and borrowed as `std::Format`, through its table. Only a type
//! borrowed as an interface has its `format` compiled for that. `std::Error` is the interface
//! `std/error.kova` declares, with no functions of its own (`Iface.errors`): a value of any
//! error type is borrowed as it.

const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const formatter = @import("../format.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const Method = @import("calls.zig").Method;
const stripParens = @import("helpers.zig").stripParens;
const Signature = @import("tables.zig").Signature;
const Types = @import("types.zig").Types;
const formats = @import("habits/formats.zig");

/// How `use` writes the value `x`: `${x}`, `${x:?}`, `debug_print(x)` or
/// `x.format(mut out)`, in backticks.
fn formatUseText(arena: std.mem.Allocator, use: FormatUse, x: []const u8) ![]const u8 {
    return switch (use) {
        .interp => std.fmt.allocPrint(arena, "`${{{s}}}`", .{x}),
        .literal => std.fmt.allocPrint(arena, "`${{{s}:?}}`", .{x}),
        .debug_print => std.fmt.allocPrint(arena, "`debug_print({s})`", .{x}),
        .format_call => std.fmt.allocPrint(arena, "`{s}.format(mut out)`", .{x}),
    };
}

/// The name of the type `m` is: `std::Mutex` or `std::ReadWriteMutex`.
pub fn mutexName(m: Types.MutexOf) []const u8 {
    return if (m.rw) "std::ReadWriteMutex" else "std::Mutex";
}

/// Records that the body formats a value of type `t` (see `C.Body.formats`).
pub fn formatted(c: *Checker, t: Type) !void {
    if (std.mem.indexOfScalar(Type, c.formats.items, t) == null) try c.formats.append(c.arena, t);
}

/// What writes a value with the compiler's `format`: `${x}`, `${x:?}`, `debug_print(x)`,
/// or `x.format(mut out)`. The first and the last write its text, so a type's own
/// `format`; the others its literal form, which is the compiler's for every type.
const FormatUse = enum {
    interp,
    literal,
    debug_print,
    format_call,

    fn asText(use: FormatUse) bool {
        return use == .interp or use == .format_call;
    }
};

/// Reports `format-mutex` where `use` would write `e`, of type `t`, with the compiler's
/// `format`, and that writes a mutex: a mutex itself, or a value that holds one (see
/// `formattedMutex`). Inside the block of a `lock` the same text writes the data, so a
/// line moved past the `}` stops compiling instead of writing the lock. Whether it did.
fn formatMutex(c: *Checker, e: *const ast.Expr, t: Type, use: FormatUse) !bool {
    const x = c.source(stripParens(e));
    var seen: std.ArrayList(u32) = .empty;
    const at = try formattedMutex(c, t, x, false, use.asText(), &seen) orelse return false;
    const word = switch (use) {
        .interp => "`${…}`",
        .literal => "`${…:?}`",
        .debug_print => "`debug_print`",
        .format_call => "`format`",
    };
    const why = try c.print("the data of a `{s}` is reached only by the `lock` statement", .{mutexName(at.mutex)});
    if (at.path.len == x.len and !at.inside) {
        try c.report(e.start, "format-mutex", try c.print("`{s}` is {f}, which {s} can't write: {s}", .{ x, diag.an(try c.tn(t)), word, why }), try c.print("write it inside `lock {s} {{ … }}`, where {s} writes the data", .{ x, try formatUseText(c.arena, use, x) }));
        return true;
    }
    var fix: std.ArrayList(u8) = .empty;
    if (at.inside)
        try fix.print(c.arena, "write the data inside a `lock` of the mutex in `{s}`, where the mutex as written is the data", .{at.path})
    else
        try fix.print(c.arena, "write the data inside `lock {s} {{ … }}`, where {s} writes it", .{ at.path, try formatUseText(c.arena, use, at.path) });
    if (at.path.len > x.len and at.path[x.len] == '.') try fix.appendSlice(c.arena, ", and the other fields on their own");
    // A type of the program's own may write a `format` that leaves the mutex out: it
    // gives the text of a value of the type itself, never its literal form, nor what
    // another value holds.
    const top = t.base().namedIndex();
    if (use.asText()) {
        if (at.own) |s| if (top == s) {
            const info = c.table.typeAt(s).*;
            const name = try c.named(c.table.typeAt(info.decl(s)).*);
            try fix.print(c.arena, "; or give `{s}` a `format` of its own: `{s} {s} implements std::Format`, and write its `format`", .{ name, if (info.variants != null) "enum" else "struct", name });
        };
    } else if (top != null and ownFormat(c, t.base()) and !c.table.formatIsLiteral(top.?)) {
        const as_text = if (use == .debug_print) try c.print("debug_print(\"${{{s}}}\")", .{x}) else try c.print("${{{s}}}", .{x});
        try fix.print(c.arena, "; or write its text, `{s}`: the `format` of `{s}` gives its text, and {s} writes its literal form, each field as the compiler writes it", .{ as_text, try c.tn(t.base()), word });
    }
    const in = if (at.path.len == x.len) "" else try c.print(" in `{s}`", .{at.path});
    try c.report(e.start, "format-mutex", try c.print("`{s}` is {f}, which holds {f}{s}, so {s} can't write it: {s}", .{ x, diag.an(try c.tn(t)), diag.an(try c.tn(at.type)), in, word, why }), fix.items);
    return true;
}

/// `own`: the outermost struct or enum of the program's on the way to the mutex, which a
/// `format` of its own would keep from writing it.
const MutexAt = struct { type: Type, mutex: Types.MutexOf, path: []const u8, inside: bool, own: ?u32 = null };

/// The mutex the compiler's `format` of a value of type `t`, written `path`, would
/// write: the value itself, a field, an item of a list or
/// an array, or what an optional, a `T!E`, a variant or `std`'s `Map`, `Set` or `HandleMap`
/// holds (`inside`: `path` names what holds it, not the mutex, and grows no further, since
/// no field or item names what lies there). With `as_text`, the value is written as its
/// text, so a type of the program's with a `format` of its own writes what it chooses;
/// what a value holds is in its literal form, the compiler's whatever the type. `std`'s
/// whose `format` writes both forms writes what its type arguments are; a raw pointer,
/// an interface value, a function and a type parameter write none. Null for none.
fn formattedMutex(c: *Checker, t: Type, path: []const u8, inside: bool, as_text: bool, seen: *std.ArrayList(u32)) !?MutexAt {
    const b = t.base();
    const within = inside or b != t;
    if (b.isUnion()) return try formattedMutex(c, b.unionValue(), path, true, false, seen) orelse try formattedMutex(c, b.unionError(), path, true, false, seen);
    if (c.table.list.mutexOf(b)) |m| return .{ .type = b, .mutex = m, .path = path, .inside = within };
    const s = b.namedIndex() orelse return null;
    if (std.mem.indexOfScalar(u32, seen.items, s) != null) return null;
    try seen.append(c.arena, s);
    const info = c.table.typeAt(s).*;
    if (info.param or info.iface != null or info.pointer or info.func != null) return null;
    if (ownFormat(c, b)) {
        if (c.table.formatIsLiteral(s)) {
            for (info.args) |a| if (try formattedMutex(c, a, path, true, false, seen)) |at| return at;
            return null;
        }
        if (as_text) return null;
    }
    const item = if (within) path else try c.print("{s}[i]", .{path});
    if (c.table.list.listOf(b)) |l| return formattedMutex(c, l.item, item, within, false, seen);
    if (info.array != null) return formattedMutex(c, info.fields[0].type, item, within, false, seen);
    var found: ?MutexAt = null;
    for (info.fields) |f| {
        found = try formattedMutex(c, f.type, if (within) path else try c.print("{s}.{s}", .{ path, f.name }), within, false, seen);
        if (found != null) break;
    }
    for (info.variants orelse &.{}) |v| for (v.fields) |f| {
        if (found == null) found = try formattedMutex(c, f.type, path, true, false, seen);
    };
    var at = found orelse return null;
    if (!info.src.in_std) at.own = s;
    return at;
}

/// The byte list for operations that produce or consume owned bytes.
pub fn byteList(c: *Checker) !Type {
    return c.table.list.byteList();
}

/// Whether a value of type `t` has a `format` of its own type's, or of its interface,
/// which a call of `.format` calls as any function; any other type has the compiler's.
pub fn ownFormat(c: *Checker, t: Type) bool {
    const s = t.namedIndex() orelse return false;
    return c.table.findAttached(s, "format") != null;
}

/// Checks `debug_print(value)`: the line it writes is a string with `${…}` in it,
/// `file:line: <value's text> = <value>`, the value as a literal, so a string in quotes,
/// and its text on one line (see `formatter.oneLine`). A `T!E` is written as what it holds,
/// an error after `error `. A string literal is written as its text,
/// `file:line: text`, its `${…}` worked out, and an empty one as `file:line:`.
pub fn debugPrint(c: *Checker, d: ast.DebugPrint) !?C.Stmt {
    const prefix = try c.print("{s}:{d}:", .{ c.src.name, c.src.lineCol(d.start).line });
    const pieces: []const ast.Piece = switch (stripParens(d.value).kind) {
        .string => |bytes| &.{.{ .bytes = try c.print("{s}{s}{s}\n", .{ prefix, if (bytes.len > 0) " " else "", bytes }) }},
        .interp => |inner| try std.mem.concat(c.arena, ast.Piece, &.{ &.{.{ .bytes = try c.print("{s} ", .{prefix}) }}, inner, &.{.{ .bytes = "\n" }} }),
        else => &.{
            .{ .bytes = try c.print("{s} {s} = ", .{ prefix, try formatter.oneLine(c.arena, try c.text(d.value)) }) },
            .{ .value = .{ .expr = d.value, .spec = .{ .literal = true } } },
            .{ .bytes = "\n" },
        },
    };
    const line = try c.arena.create(ast.Expr);
    line.* = .{ .start = d.start, .end = d.end, .kind = .{ .interp = pieces } };
    const x = try interpolation(c, line, pieces, d.value);
    return if (x.type == .err) null else .{ .debug_print = x };
}

/// Checks `e`, a string literal with `${…}` in it, `pieces`: each value is read, in
/// order, and written as its options say (see `specOk`). The result is a new
/// `String`. As an operator's operands, provisionally: a primitive
/// is copied as it is worked out, and any other value is read where it is, so a later
/// value can't change, move or free it (see `laterUse`). Nor can a type's own `format`
/// write the value it is called on (see `recursiveFormat`). `whole`, the value of a
/// `debug_print`, may be a `T!E`, written as what it holds; any other value can't be,
/// nor an optional of one.
pub fn interpolation(c: *Checker, e: *const ast.Expr, pieces: []const ast.Piece, whole: ?*const ast.Expr) !*C.Expr {
    const mark = c.views.borrowed_log.items.len;
    const out = try c.arena.alloc(C.Piece, pieces.len);
    var values: std.ArrayList(*const ast.Expr) = .empty;
    var ok = true;
    for (pieces, out) |p, *o| switch (p) {
        .bytes => |b| o.* = .{ .bytes = b },
        .value => |v| {
            o.* = .{ .bytes = "" };
            try values.append(c.arena, v.expr);
            const x = if (whole == v.expr) try c.exprAny(v.expr, null) else try c.expr(v.expr, null);
            if (x.type == .err) {
                ok = false;
                continue;
            }
            if (try formatMutex(c, v.expr, x.type, if (whole == v.expr) .debug_print else if (v.spec.literal) .literal else .interp)) {
                ok = false;
                continue;
            }
            if (!try unionWritable(c, v.expr, x.type, whole == v.expr) or !try specOk(c, v.expr, x.type, v.spec, v.spec_start) or (!v.spec.literal and try c.recursiveFormat(v.expr, v.expr.start, .interp))) {
                ok = false;
                continue;
            }
            var width: ?*C.Expr = null;
            var places: ?*C.Expr = null;
            if (v.spec.width_name) |w| width = try formatCount(c, v.expr, w, "width", v.spec_start) orelse {
                ok = false;
                continue;
            };
            if (v.spec.places_name) |w| places = try formatCount(c, v.expr, w, "places", v.spec_start) orelse {
                ok = false;
                continue;
            };
            if (v.spec.form == .no_dot_zero and v.spec.hasPlaces()) {
                try noDotZeroPlaces(c, v.expr, v.spec, v.spec_start);
                ok = false;
                continue;
            }
            try formatted(c, x.type);
            o.* = .{ .value = .{ .expr = x, .spec = v.spec, .width = width, .places = places, .loc = c.loc(if (v.spec_start != 0) v.spec_start else v.expr.start) } };
        },
    };
    if (!ok) return c.err_expr;
    for (pieces, out) |p, o| if (p == .value and !c.primitive(o.value.expr.type)) {
        if (try c.laterUse(e, .read(p.value.expr, o.value.expr.type), mark, .{ .interp = values.items })) return c.err_expr;
    };
    return c.new(.string, .{ .interp = .{ .pieces = out } });
}

/// Whether `e`, a value of type `t` that `${…}` or, with `whole`, a `debug_print`
/// writes, can be written: `${…}` writes no `T!E`, which `expr` has reported, nor an
/// optional of one, which may hold an error; a `debug_print` writes either, but a
/// `!E` holds no value to write, nor an optional of one. Reports and returns false
/// if not.
fn unionWritable(c: *Checker, e: *const ast.Expr, t: Type, whole: bool) !bool {
    if (!t.base().isUnion()) return true;
    const no_value = t.base().unionValue() == .void;
    if (whole and !no_value) return true;
    const x = try c.text(e);
    const named = diag.an(try c.tn(t));
    const holds = if (t.isOptional()) "null, an error, or nothing" else "only an error, or nothing";
    if (!whole) {
        if (no_value) {
            try c.report(e.start, "result-value", try c.print("`{s}` is {f}, which holds no value: {s}, so `${{…}}` can't write it", .{ x, named, holds }), try c.guardFix(e, .{ "use it only to test its error, as in `if ", ".error != null { … }`" }));
        } else {
            try c.report(e.start, "result-value", try c.print("`{s}` is {f}, which may be null or hold an error, so `${{…}}` can't write it", .{ x, named }), try c.guardFix(e, .{ "test its error, as in `if ", try c.print(".error != null {{ {s} }}`, after which `${{…}}` writes the value", .{try c.guardLeave(x, .error_value)}) }));
        }
        return false;
    }
    const message = try c.print("`{s}` is {f}, which holds no value to write: {s}", .{ x, named, holds });
    const then: [2][]const u8 = .{ "write its error, `debug_print(", ".error)`, which writes `null` when there is none" };
    if (t.isOptional()) {
        try c.report(e.start, "result-value", message, try c.guardFix(e, then));
    } else {
        try c.report(e.start, "result-value", message, try c.print("{s}{s}{s}", .{ then[0], try c.receiverText(e), then[1] }));
    }
    return false;
}

/// Checks the options of `${e:spec}`, written at `at`, against `t`, the type of `e`.
/// See design/strings.md, Formatting values into a string: `x`, `X`, `o` and `b` are for an unsigned integer, `e` and `E`,
/// `+` and `0` for a number, `p` for a raw pointer, `no_dot_zero` for a float, and places
/// for a float, a `String`, or an integer with `e`. A fill, a side and a width go with any value.
/// Reports and returns false if one doesn't fit.
fn specOk(c: *Checker, e: *const ast.Expr, t: Type, spec: ast.Spec, at: u32) !bool {
    const x = c.source(stripParens(e));
    const what = try c.print("`{s}` is {f}", .{ x, diag.an(try c.tn(t)) });
    // The options as written, up to the `}`.
    const options = c.src.text[at .. std.mem.indexOfScalarPos(u8, c.src.text, at, '}') orelse at];
    if (!spec.literal and spec.form == .hex and try @import("habits.zig").encodings.formatHex(c, e, t, at, @intCast(at + options.len))) return false;
    const pointer = c.table.list.pointee(t) != null;
    // `x?` writes a signed integer held in a value as its bits, as Rust, and one alone
    // as `x` does (provisional).
    if (spec.literal) {
        if (spec.form == .plain or !t.isSigned()) return true;
        try c.report(at, "format-spec", try c.print("`{s}` writes the integers of a literal form in hex, and {s}, which may be negative: hex has no one way to write a sign", .{ options, what }), try c.print("convert it: `${{{s}({s}):{s}}}` where `{s}` is never negative, which checks that; or `${{{s}.wrap({s}):{s}}}` for its bits, where -1 is all ones", .{ unsignedOf(t), x, options, x, unsignedOf(t), x, options }));
        return false;
    }
    switch (spec.form) {
        .plain => {},
        .hex, .upper_hex, .octal, .bin => {
            const letter = options[options.len - 1 ..];
            const base = switch (spec.form) {
                .octal => "octal",
                .bin => "binary",
                else => "hex",
            };
            if (!t.isInt()) {
                const fix = if (t.isFloat())
                    try c.print("convert it, as in `${{u64({s}):{s}}}`, which drops the fraction; or remove `{s}`", .{ x, letter, letter })
                else
                    try c.print("remove `{s}`", .{letter});
                try c.report(at, "format-spec", try c.print("`{s}` writes an unsigned integer in {s}, and {s}", .{ letter, base, what }), try optionalFormatFix(c, e, t, fix));
                return false;
            }
            if (t.isSigned()) {
                const unsigned = unsignedOf(t);
                try c.report(at, "format-spec", try c.print("`{s}` writes an unsigned integer in {s}, and {s}, which may be negative: {s} has no one way to write a sign", .{ letter, base, what, base }), try c.print("convert it: `${{{s}({s}):{s}}}` where `{s}` is never negative, which checks that; or `${{{s}.wrap({s}):{s}}}` for its bits, where -1 is all ones", .{ unsigned, x, options, x, unsigned, x, options }));
                return false;
            }
        },
        .exp, .upper_exp => if (!t.isNumber()) {
            const letter = options[options.len - 1 ..];
            try c.report(at, "format-spec", try c.print("`{s}` writes a number with an exponent, and {s}", .{ letter, what }), try optionalFormatFix(c, e, t, try c.print("remove `{s}`", .{letter})));
            return false;
        },
        .pointer => if (!pointer) {
            try c.report(at, "format-spec", try c.print("`p` writes the address a raw pointer holds, and {s}", .{what}), "remove `p`");
            return false;
        },
        .no_dot_zero => {
            // Check places of a float after any named counts are checked, so dropping
            // `no_dot_zero` leaves usable places. No other type can use the option.
            if (t.isFloat()) return true;
            const end = at + @as(u32, @intCast(options.len));
            const suffix = end - @as(u32, "no_dot_zero".len);
            const message = try c.print("`no_dot_zero` is only for floats; {s}", .{what});
            if ((!t.isNumber() and (spec.plus or (spec.zero and !pointer))) or (spec.hasPlaces() and t != .string)) {
                const fix = try c.print("write `${{{s}}}` with no options; to pad it, write a side and width, as in `${{{s}:>6}}`", .{ x, x });
                const edit = if (spec.width_name != null or spec.places_name != null) &.{} else try c.arena.dupe(diag.Piece, &.{.{ .start = at - 1, .end = end, .text = "" }});
                try c.reportFix(suffix, "format-spec", message, .{ .text = fix, .edit = edit });
            } else {
                const fixed = if (suffix == at) try c.print("`${{{s}}}`", .{x}) else try c.print("`${{{s}:{s}}}`", .{ x, c.src.text[at..suffix] });
                try c.reportFix(suffix, "format-spec", message, .{
                    .text = try c.print("remove `no_dot_zero`: {s}", .{fixed}),
                    .edit = try c.arena.dupe(diag.Piece, &.{.{ .start = if (suffix == at) at - 1 else suffix, .end = end, .text = "" }}),
                });
            }
            return false;
        },
    }
    if (spec.plus and !t.isNumber()) {
        try c.report(at, "format-spec", try c.print("`+` writes a sign before a number that isn't negative, and {s}", .{what}), try optionalFormatFix(c, e, t, "remove `+`"));
        return false;
    }
    if (spec.zero and !t.isNumber() and !pointer) {
        const side = std.mem.indexOfScalar(u8, options, '0').?;
        const spaced = try std.mem.concat(c.arena, u8, &.{ options[0..side], options[side + 1 ..] });
        try c.report(at, "format-spec", try c.print("`0` pads a number with zeros after its sign, and {s}", .{what}), try optionalFormatFix(c, e, t, try c.print("write a side in place of the `0`, as in `${{{s}:<{s}}}` or `${{{s}:>{s}}}`: a width pads any other value with spaces", .{ x, spaced, x, spaced })));
        return false;
    }
    if (spec.hasPlaces()) {
        const places = if (spec.places) |n| try c.print(".{d}", .{n}) else try c.print(".{s}$", .{c.source(spec.places_name.?)});
        const exp = spec.form == .exp or spec.form == .upper_exp;
        const number = t.isFloat() or (t.isInt() and exp);
        if (!number and !(t == .string and spec.form == .plain)) {
            const fix = if (t.isInt())
                try c.print("convert it, as in `${{f64({s}):{s}}}`; an integer has no places after the point", .{ x, places })
            else
                try c.print("remove `{s}`", .{places});
            try c.report(at, "format-spec", try c.print("`{s}` sets the places after the point of a float, or the columns of a `String` to keep, and {s}", .{ places, what }), try optionalFormatFix(c, e, t, fix));
            return false;
        }
        if (number and (spec.places orelse 0) > 100) {
            try c.report(at, "format-spec", try c.print("`{s}` is more places after the point than a number holds", .{places}), "write at most 100; an `f64` holds about 17 significant digits");
            return false;
        }
    }
    return true;
}

/// A float cannot ask for both a number of decimal places and `no_dot_zero`.
fn noDotZeroPlaces(c: *Checker, e: *const ast.Expr, spec: ast.Spec, at: u32) !void {
    const end: u32 = @intCast(std.mem.indexOfScalarPos(u8, c.src.text, at, '}').?);
    const suffix = end - @as(u32, "no_dot_zero".len);
    const dot = at + @as(u32, @intCast(std.mem.lastIndexOfScalar(u8, c.src.text[at..suffix], '.').?));
    const x = c.source(stripParens(e));
    const places = c.src.text[dot..suffix];
    const message = try c.print("`{s}` sets the number of decimal places; `no_dot_zero` can't be used with it", .{places});
    // Keep a named count in use; otherwise removing the places always works,
    // including if the requested number of places was itself too large.
    const edit: diag.Piece = if (spec.places_name != null) .{ .start = suffix, .end = end, .text = "" } else .{ .start = dot, .end = suffix, .text = "" };
    const fix = if (spec.places_name != null)
        try c.print("remove `no_dot_zero`: `${{{s}:{s}}}` keeps the named places", .{ x, c.src.text[at..suffix] })
    else
        try c.print("remove `{s}`: `${{{s}:{s}no_dot_zero}}` drops only a whole float's `.0`", .{ places, x, c.src.text[at..dot] });
    try c.reportFix(suffix, "format-spec", message, .{ .text = fix, .edit = try c.arena.dupe(diag.Piece, &.{edit}) });
}

/// The unsigned integer type of the size of `t`, a signed one.
fn unsignedOf(t: Type) []const u8 {
    return switch (t) {
        .i8 => "u8",
        .i16 => "u16",
        .i32 => "u32",
        .i64 => "u64",
        .isize => "usize",
        else => unreachable,
    };
}

/// The `usize` that a width or places from a name, `w$` or `.p$` in the options of
/// `${x:…}` at `at`, reads, `name`; `what` is "width" or "places". Null after an error,
/// which is reported.
fn formatCount(c: *Checker, x: *const ast.Expr, name: *const ast.Expr, what: []const u8, at: u32) !?*C.Expr {
    const y = try c.expr(name, null);
    if (y.type == .err) return null;
    if (y.type == .usize) return y;
    const n = c.source(name);
    const value = c.source(stripParens(x));
    const options = c.src.text[at .. std.mem.indexOfScalarPos(u8, c.src.text, at, '}') orelse at];
    const message = try c.print("{s} from a name {s} a `usize`, and `{s}` is {f}", .{ if (what[0] == 'w') "a width" else "places", if (what[0] == 'w') "is" else "are", n, diag.an(try c.tn(y.type)) });
    if (what[0] == 'p' and std.mem.endsWith(u8, options, "no_dot_zero")) {
        const dot = std.mem.lastIndexOfScalar(u8, options, '.').?;
        const bad_count = try c.print("a name that sets places must be a `usize`; `{s}` is {f}", .{ n, diag.an(try c.tn(y.type)) });
        try c.report(name.start, "format-spec", bad_count, try c.print("for fixed places, omit `no_dot_zero` and use a `usize`; to omit `.0` instead, write `${{{s}:{s}no_dot_zero}}`", .{ value, options[0..dot] }));
        return null;
    }
    if (!y.type.isInt()) {
        const example = if (what[0] == 'w') "<6" else ".2";
        try c.report(name.start, "format-spec", message, try c.print("name a `usize` before the `$`, or write a number, as in `${{{s}:{s}}}`", .{ value, example }));
        return null;
    }
    const local = if (std.mem.eql(u8, n, what)) try c.print("{s}_usize", .{n}) else what;
    const named = try std.mem.replaceOwned(u8, c.arena, options, try c.print("{s}$", .{n}), try c.print("{s}$", .{local}));
    try c.report(name.start, "format-spec", message, try c.print("convert it in a `let` before the string, `let {s} = usize({s})`, and write `${{{s}:{s}}}`", .{ local, n, value, named }));
    return null;
}

/// The fix for options that need a number or a string, given `x`, the value `e` of type
/// `t`: for an optional of one, a test for null first, then `fix`.
fn optionalFormatFix(c: *Checker, e: *const ast.Expr, t: Type, fix: []const u8) ![]const u8 {
    if (!t.isOptional() or !(t.base().isNumber() or t.base() == .string)) return fix;
    const what = if (t.base() == .string) "string" else "number";
    return c.print("{s}: the options for a {s} take the {s}, not an optional", .{ try c.guardFix(e, .{ "use `", "`" }), what, what });
}

/// Checks `x.format(mut out)` on `receiver`, `x`, of a type that doesn't write its own
/// `format`: the compiler's, which writes `x` at the end of `out`, a `String`, as
/// `${x}` writes it. It is checked as a call of `fn (x: T).format(out: mut String)`,
/// so `out` can't be what `x` reads.
pub fn formatCall(c: *Checker, e: *const ast.Expr, receiver: *C.Expr) !?Method {
    const call = e.kind.method_call;
    const x = c.source(call.object);
    const t = receiver.type;
    const usage = try c.print("write `{s}.format(mut out)`, where `out` is a `String`", .{x});
    // Unlike a generic or interface value, a known `String` should be appended as bytes.
    if (t == .string) {
        const arg = if (call.args.len == 1) stripParens(call.args[0]) else null;
        // Python's `"{} items".format(n)`: a format string and its values.
        if (formats.body(c, call.object) != null and !(arg != null and arg.?.kind == .borrow_mut)) {
            const values = try c.arena.alloc(*ast.Expr, call.args.len + 1);
            values[0] = call.object;
            @memcpy(values[1..], call.args);
            const types = try c.arena.alloc(Type, values.len);
            types[0] = .string;
            @memcpy(types[1..], (try c.argsAlone(call.args)).types);
            try formats.reportText(c, e, call.name.start, "a `String` has no function `format` that fills in a format string", try formats.text(c, values, types, .python, ""));
            return null;
        }
        for (call.args) |a| try c.argAlone(a);
        const msg = "a `String` already holds text: append it directly; `.format` writes a value as text";
        if (arg != null and arg.?.kind == .borrow_mut) {
            try c.reportEdit(call.name.start, "string-format", msg, .of(e, try c.print("{s}->append({s})", .{ c.source(arg.?.kind.borrow_mut), x })));
        } else {
            const out = if (arg) |a| c.source(a) else "out";
            try c.report(call.name.start, "string-format", msg, try c.print("write `{s}->append({s})` on a `String` or byte list", .{ out, x }));
        }
        return null;
    }
    if (call.arrow) {
        for (call.args) |a| try c.argAlone(a);
        try c.report(call.name.start, "extra-arrow", try c.print("`format` only reads `{s}`, so it is called with `.`: `->` marks a call that may change the value it is called on", .{x}), usage);
        return null;
    }
    if (call.args.len != 1) {
        for (call.args) |a| try c.argAlone(a);
        try c.report(e.start, "argument-count", try c.print("`format` takes 1 value besides the `{s}` it is called on, the string it writes into, but is given {d}", .{ try c.tn(t), call.args.len }), usage);
        return null;
    }
    if (try formatMutex(c, call.object, t, .format_call)) {
        try c.argAlone(call.args[0]);
        return null;
    }
    const params = [_]Signature.Param{ .{ .name = "x", .type = t }, .{ .name = "out", .type = .string, .mut = true } };
    const sig: Signature = .{ .name = "format", .short = "format", .owner = null, .owner_text = null, .on_value = true, .src = c.src, .name_start = call.name.start, .line = 0, .in_test_file = false, .params = &params, .ret = null };
    const mark = c.views.borrowed_log.items.len;
    const given = try c.givenOf(e, sig, true, false, call.args);
    if (try c.givenTwice(e, sig, given)) {
        try c.argAlone(call.args[0]);
        return null;
    }
    const borrow = switch (try c.borrowArg(e, sig, call.args[0], params[1], "`out`", null)) {
        .borrow => |l| l,
        else => return null,
    };
    if (try c.borrowedNarrowed(e, null, call.args, borrow.borrowing, .call)) return null;
    c.endBorrowed(borrow.borrowing);
    try c.borrowedChange(borrow.borrowing);
    given[0].type = t;
    given[1].type = borrow.value.type;
    if (try c.givenTwice(e, sig, given)) return null;
    for (given) |g| if (g.hold == .write or (g.hold == .read and !c.primitive(g.type.?))) {
        if (try c.laterUse(e, g, mark, .call)) return null;
    };
    try formatted(c, t);
    return .{ .value = try c.new(.void, .{ .format = .{ .value = receiver, .out = borrow.value, .loc = c.loc(call.name.start) } }) };
}
