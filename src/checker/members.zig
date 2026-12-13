//! Members: strings, slices and indexing, copies, attached functions, fields, array and struct
//! literals.

const containers = @import("habits/containers.zig");
const Habit = containers.Habit;
const std = @import("std");
const written_types = @import("written_types.zig");
const exprs = @import("exprs.zig");
const typed_locals = @import("typed_locals.zig");
const ast = @import("../ast.zig");
const rangeBoundText = @import("../format.zig").rangeBoundText;
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const twins = @import("twins.zig");
const Method = @import("calls.zig").Method;
const habits = @import("habits.zig");
const functions = @import("functions.zig");
const math_habits = @import("habits/math.zig");
const stringHabit = @import("habits/strings.zig").method;
const arrayExample = @import("helpers.zig").arrayExample;
const needsContext = @import("helpers.zig").needsContext;
const isOneOf = @import("helpers.zig").isOneOf;
const stripParens = @import("helpers.zig").stripParens;
const ownMark = @import("helpers.zig").ownMark;
const bytesAsString = @import("operators.zig").bytesAsString;
const viewCopiesIn = @import("helpers.zig").viewCopiesIn;
const handlePointer = @import("helpers.zig").handlePointer;
const cOwner = @import("helpers.zig").cOwner;
const classifyPlain = @import("helpers.zig").classifyPlain;
const plainWhy = @import("interfaces.zig").plainWhy;
const cOwnerWhy = @import("interfaces.zig").cOwnerWhy;
const takesType = @import("helpers.zig").takesType;
const typeLimit = @import("helpers.zig").typeLimit;
const valueName = @import("helpers.zig").valueName;
const hashFix = @import("interfaces.zig").hashFix;
const convertVerb = @import("operators.zig").convertVerb;
const converts = @import("operators.zig").converts;
const NameOnly = @import("tables.zig").NameOnly;
const Record = @import("tables.zig").Record;
const Signature = @import("tables.zig").Signature;
const Sink = @import("moves.zig").Sink;
const ofDep = @import("tables.zig").ofDep;
const TypeInfo = @import("types.zig").TypeInfo;
const Types = @import("types.zig").Types;
const namedIn = @import("types.zig").namedIn;
const LiteralLoop = @import("loops.zig").LiteralLoop;
const Reader = @import("views.zig").Reader;
const Within = @import("views.zig").Within;
const copiedView = @import("views.zig").copiedView;
const sameWithin = @import("views.zig").sameWithin;
const throughItem = @import("views.zig").throughItem;
const moduleName = @import("written_types.zig").moduleName;
const writeNames = @import("written_types.zig").writeNames;

/// Checks `object.name(args)` on `receiver`, a `String`, where `std` attaches no function
/// `name` to it: the fix can name `len()` for its byte length or point to another API for the operation.
pub fn stringMethod(c: *Checker, e: *const ast.Expr, receiver: *C.Expr) !?Method {
    const call = e.kind.method_call;
    const name = call.name.text;
    const x = c.source(call.object);
    for (call.args) |a| try c.argAlone(a);
    // A function declared on `String` has had its error.
    if (c.table.isRejected("String", name)) return null;
    if (std.mem.eql(u8, name, "len")) {
        if (call.arrow) {
            try c.report(call.name.start, "extra-arrow", "`len` only reads the `String` it is called on, so it is called with `.`: `->` marks a call that may change the value it is called on", try c.print("write `{s}.len()`", .{x}));
            return null;
        }
        if (call.args.len > 0) {
            try c.report(e.start, "argument-count", try c.print("`len` takes no values besides the `String` it is called on, but is given {d}", .{call.args.len}), try c.print("write `{s}.len()`", .{x}));
            return null;
        }
        return .{ .value = try c.new(.usize, .{ .str_len = receiver }) };
    }
    for ([_][]const u8{ "length", "size", "len_bytes", "byte_len" }) |habit| {
        if (!std.mem.eql(u8, name, habit)) continue;
        try c.reportFix(call.name.start, "unknown-function", try c.print("a `String` has no `{s}()`: its length in bytes is `len()`", .{name}), try c.fixIf(call.args.len == 0, .of(e, try c.print("{s}.len()", .{x}))));
        return null;
    }
    // Rust's `s.is_empty()`, and `s.empty()`, as an array's.
    if (isOneOf(name, &.{ "is_empty", "empty" })) {
        // `!s.is_empty()` is `s.len() != 0`.
        const before = std.mem.trimEnd(u8, c.src.text[0..e.start], " \t");
        const not = std.mem.endsWith(u8, before, "!");
        const edit: Checker.Edit = if (not) .{ .start = @intCast(before.len - 1), .end = e.end, .text = try c.print("{s}.len() != 0", .{x}) } else .of(e, try c.print("{s}.len() == 0", .{x}));
        try c.reportFix(call.name.start, "unknown-function", try c.print("a `String` has no `{s}()`: it is empty where its length, `len()`, is 0", .{name}), try c.fixIf(call.args.len == 0, edit));
        return null;
    }
    for ([_][]const u8{ "to_f64", "parse_float" }) |habit| {
        if (!std.mem.eql(u8, name, habit)) continue;
        try c.report(call.name.start, "unknown-function", try c.print("a `String` has no `{s}()`: text becomes an `f64` through `f64.parse(text)`, a function on the number type", .{name}), try c.print("write `f64.parse({s})`", .{x}));
        return null;
    }
    // Rust's `s.parse()`, and `s.to_u32()` or `s.parse_int()`, whose number type the
    // fix names where the name holds one.
    if (try @import("type_args.zig").parseHabit(c, e, call.object, true)) return null;
    if (std.mem.eql(u8, name, "parse") or std.mem.eql(u8, name, "parse_int") or std.mem.eql(u8, name, "to_int") or
        (std.mem.startsWith(u8, name, "to_") and Type.fromName(name[3..]) != null and Type.fromName(name[3..]).?.isInt()))
    {
        const fix = if (std.mem.startsWith(u8, name, "to_") and Type.fromName(name[3..]) != null)
            try c.print("write `{s}.parse({s})`", .{ name[3..], x })
        else
            try c.print("write `i64.parse({s})`, or `f64.parse({s})` for a number with a fraction", .{ x, x });
        try c.report(call.name.start, "unknown-function", try c.print("a `String` has no `{s}()`: text becomes a number through `T.parse(text)`, a function on the number type, as `i64.parse(text)`", .{name}), fix);
        return null;
    }
    for ([_][]const u8{ "to_string", "to_owned", "as_str" }) |habit| {
        if (!std.mem.eql(u8, name, habit)) continue;
        try c.report(call.name.start, "unknown-function", try c.print("a `String` has no `{s}()`: it is one already", .{name}), try c.print("write `{s}` to borrow it, or `{s}` for a copy of your own", .{ x, (try c.copyOf(x, .string)).? }));
        return null;
    }
    // `bytes()`, compiler-known as `fn (s: String).bytes() []u8 in s`.
    if (std.mem.eql(u8, name, "bytes")) {
        if (call.arrow) {
            try c.report(call.name.start, "extra-arrow", "`bytes` only reads the `String` it is called on, so it is called with `.`: `->` marks a call that may change the value it is called on", try c.print("write `{s}.bytes()`", .{x}));
            return null;
        }
        if (call.args.len > 0) {
            try c.report(e.start, "argument-count", try c.print("`bytes` takes no values besides the `String` it is called on, but is given {d}", .{call.args.len}), try c.print("write `{s}.bytes()`; a run of them is a slice of it, `{s}.bytes()[a..<b]`", .{ x, x }));
            return null;
        }
        try c.views.within.put(c.arena, e, try c.withinOf(call.object));
        return .{ .value = try c.new(try c.table.list.slice(.u8), .{ .str_bytes = receiver }) };
    }
    if (try stringHabit(c, e, name, call.name.start, x, call.args)) return null;
    try c.report(call.name.start, "unknown-function", try c.print("`String` has no function `{s}`", .{name}), try stringHas(c, x));
    return null;
}

/// What a `String` has, for the fix of a function or a field it hasn't: `x` as written.
fn stringHas(c: *Checker, x: []const u8) ![]const u8 {
    return c.print("a `String` has `len()`, `bytes()` and `clone()`; asks `count(part)`, `contains`, `starts_with`, `ends_with`, `index_of` and `last_index_of`; takes a part with `cut(sep)`, `cut_last`, `trim()`, `trim_start`, `trim_end`, `trim_prefix(part)` and `trim_suffix`; builds a new one with `replace_all(old, new)` and `repeat(n)`; `{s}[i]` reads a byte, `get(i)` and `get_last()` read an optional byte, and `{s}[a..<b]` is a slice; a `for` walks its pieces, as `for line in {s}.lines() {{`, `.split(sep)` or `.words()`", .{ x, x, x });
}

/// Checks `object.chunks(n)`, `e`, on `receiver`, a list, a slice or an array: a form a
/// `for` loops over, which `form` says `e` is the header of, and no value. Gives the
/// list, and sets the form's `n`.
pub fn chunksForm(c: *Checker, e: *const ast.Expr, receiver: *C.Expr, form: bool) !?Method {
    const call = e.kind.method_call;
    const x = c.source(stripParens(call.object));
    const n_text = if (call.args.len == 1) c.source(call.args[0]) else "n";
    if (!form) {
        for (call.args) |a| try c.argAlone(a);
        const bound = if (call.args.len == 1) try c.boundText(call.args[0]) else n_text;
        try c.report(e.start, "chunks-value", try c.print("`{s}.chunks({s})` is a form a `for` loops over, written after `in`, and no value: it can't be bound, passed or returned", .{ x, n_text }), try c.print("loop over the runs where they are used: `for part in {s}.chunks({s}) {{`; one run is a slice, as `{s}[0..<{s}]`", .{ x, n_text, x, bound }));
        return null;
    }
    // The loop is still over runs, which get no more errors.
    if (call.arrow) try c.report(call.name.start, "extra-arrow", try c.print("`chunks` only splits `{s}` into runs, so it is called with `.`: `mut` before it makes the runs writable", .{x}), try c.print("write `for part in mut {s}.chunks({s}) {{`", .{ x, n_text }));
    if (call.args.len != 1) {
        for (call.args) |a| try c.argAlone(a);
        try c.report(e.start, "argument-count", try c.print("`chunks` takes one value, the number of items in a run, but is given {d}", .{call.args.len}), try c.print("write `{s}.chunks(n)`, as in `{s}.chunks(64)`", .{ x, x }));
        return null;
    }
    const n = try c.expr(call.args[0], .usize);
    if (n.type == .err) return null;
    if (n.type != .usize) {
        try c.report(call.args[0].start, "type-mismatch", try c.print("`chunks` takes the number of items in a run as a `usize`, and `{s}` is {f}", .{ n_text, diag.an(try c.tn(n.type)) }), if (n.type.isInt()) try c.print("convert it: `{s}.chunks(usize({s}))`", .{ x, n_text }) else "give it the number of items in a run, a `usize`");
        return null;
    }
    c.loop.form.?.n = n;
    return .{ .value = receiver };
}

/// A reversed run has the same receiver and item places as a forward run, but no value.
pub fn reversedForm(c: *Checker, e: *const ast.Expr, receiver: *C.Expr, form: bool) !?Method {
    const call = e.kind.method_call;
    const x = c.source(call.object);
    if (call.args.len != 0) {
        for (call.args) |a| try c.argAlone(a);
        try c.report(call.name.start, "argument-count", "`.reversed()` takes no arguments", try c.print("walk the run with `{s}.reversed()` after `in`", .{x}));
        return null;
    }
    if (!form) {
        const array = if (c.table.list.arrayOf(receiver.type) != null) receiver.type else null;
        try c.reportFix(call.name.start, "form-value", "`.reversed()` is a loop form, not a value, and can't be chained", (try @import("habits/containers.zig").copyHabit(c, x, "reversed", e, array)).?);
        return null;
    }
    const canonical = std.mem.eql(u8, call.name.text, "reversed");
    if (call.arrow or !canonical) {
        try c.reportEdit(call.name.start, if (call.arrow and canonical) "extra-arrow" else "reverse-loop", "walk a run backwards with `.reversed()`; `mut` before the run makes its items writable", .{ .start = e.start, .end = e.end, .text = try c.print("{s}.reversed()", .{x}) });
    }
    c.loop.form.?.reversed = true;
    return .{ .value = receiver };
}

/// The one-byte string literal of `arg`, a character literal, as written: `','` gives
/// `","`, `'\n'` gives `"\n"`.
pub fn charString(c: *Checker, arg: *const ast.Expr) ![]const u8 {
    return quotedChar(c, c.source(arg));
}

fn quotedChar(c: *Checker, literal: []const u8) ![]const u8 {
    const inner = literal[1 .. literal.len - 1];
    const text = if (std.mem.eql(u8, inner, "\\'")) "'" else if (std.mem.eql(u8, inner, "\"")) "\\\"" else inner;
    return c.print("\"{s}\"", .{text});
}

/// `b` as a fix writes it: a character literal, as `','` or `'\n'`, or a number above
/// 127, which no character literal holds, as `0xC3`.
pub fn byteLiteral(c: *Checker, b: u8) ![]const u8 {
    return switch (b) {
        '\'' => "'\\''",
        '\\' => "'\\\\'",
        '\n' => "'\\n'",
        '\r' => "'\\r'",
        '\t' => "'\\t'",
        0 => "'\\0'",
        ' '...'&', '('...'[', ']'...'~' => c.print("'{c}'", .{b}),
        1...8, 11, 12, 14...31, 127 => c.print("'\\x{X:0>2}'", .{b}),
        128...255 => c.print("0x{X:0>2}", .{b}),
    };
}

/// A one-byte string literal, including a hex escape for a non-ASCII byte.
pub fn byteString(c: *Checker, b: u8) ![]const u8 {
    return if (b > 127) c.print("\"\\x{X:0>2}\"", .{b}) else quotedChar(c, try byteLiteral(c, b));
}

/// Checks a slice, `object[a..<b]` or `object[a..=b]`, with either bound left out as
/// in `object[..<b]` and `object[a..]`: a view of the bytes of a `String` from
/// `a`, whose bounds are `usize`s, checked when the program runs. Nothing else can be
/// sliced yet.
pub fn sliceRead(c: *Checker, e: *const ast.Expr) !*C.Expr {
    const mark = c.views.borrowed_log.items.len;
    return sliceOf(c, e, try c.expr(e.kind.slice.object, null), mark);
}

/// `sliceRead` of `e`, whose object is checked already as `object`. `mark` is the
/// length of `borrowed_log` before it was.
pub fn sliceOf(c: *Checker, e: *const ast.Expr, whole: *C.Expr, mark: usize) !*C.Expr {
    const x = e.kind.slice;
    if (try readPieceFix(c, e)) return c.err_expr;
    // An array is sliced as the slice of all its items.
    const object = try arraySlice(c, whole);
    const bounds = try sliceBounds(c, e, object.type, mark, false) orelse return c.err_expr;
    // Go's `b[:]`, which has its error, is read as the `b` its fix writes.
    if (x.colon != null and x.start == null and x.end == null) return whole;
    try c.views.within.put(c.arena, e, try @import("views.zig").withinOfValue(c, x.object, whole));
    if (object.type != .string) return c.new(try c.table.list.slice(c.table.list.listOf(object.type).?.item), .{ .list_slice = .{ .object = object, .start = bounds[0], .end = bounds[1], .inclusive = x.inclusive, .loc = c.loc(x.open) } });
    return c.new(.string, .{ .str_slice = .{ .object = object, .start = bounds[0], .end = bounds[1], .inclusive = x.inclusive, .loc = c.loc(x.open) } });
}

/// `e`, Go's and Python's `b[i:j]`, as this language writes it: `b[i..<j]`, `b[i..]`,
/// `b[..<j]`, or for `b[:]`, `b`, or left of `=` (`place`), `b[..]`, every item.
pub fn colonSliceText(c: *Checker, e: *const ast.Expr, place: bool) ![]const u8 {
    const x = e.kind.slice;
    const object = c.source(x.object);
    if (x.start == null and x.end == null) return if (place) c.print("{s}[..]", .{object}) else object;
    const start = if (x.start) |s| try rangeBoundText(c.arena, c.src.text, s) else "";
    const end = if (x.end) |s| try rangeBoundText(c.arena, c.src.text, s) else "";
    return c.print("{s}[{s}{s}{s}]", .{ object, start, if (x.end == null) ".." else "..<", end });
}

/// The old `buf[0..<n]` after `let n = try input->read(mut buf, io)`. Only edit a
/// prefix of the named buffer when the bound is the narrowed result of that Reader call.
fn readPieceFix(c: *Checker, e: *const ast.Expr) !bool {
    const x = e.kind.slice;
    if (x.inclusive) return false;
    if (x.start) |start| if (!std.mem.eql(u8, c.source(start), "0")) return false;
    const object = stripParens(x.object);
    const end = stripParens(x.end orelse return false);
    if (object.kind != .name or end.kind != .name) return false;
    const i = c.findLocal(end.kind.name) orelse return false;
    const local = c.locals.items[i];
    const bound = local.bound orelse return false;
    if (Checker.writable(local) or bound.value.kind != .@"try") return false;
    const lowered = bound.value.kind.@"try".operand;
    if (lowered.kind != .call or lowered.kind.call.through != null or !c.table.sigAt(lowered.kind.call.func).reader_read) return false;
    const written = stripParens(bound.decl.value orelse return false);
    if (written.kind != .@"try") return false;
    const call = stripParens(written.kind.@"try");
    if (call.kind != .method_call or call.kind.method_call.args.len != 2) return false;
    const arg = stripParens(call.kind.method_call.args[0]);
    if (arg.kind != .borrow_mut) return false;
    const buf = stripParens(arg.kind.borrow_mut);
    if (buf.kind != .name or !std.mem.eql(u8, buf.kind.name, object.kind.name)) return false;
    const piece = try c.expr(end, null);
    if (piece.type.isUnion() or piece.type.isOptional() or piece.type == .err) return false;
    try c.reportEdit(e.start, "read-piece", try c.print("`read` gives the filled piece of `{s}`, not a byte count", .{buf.kind.name}), .{
        .start = e.start,
        .end = e.end,
        .text = end.kind.name,
        .lead = "use the returned piece: ",
    });
    return true;
}

/// Checks that a value of type `t`, the object of the slice `e` (an array's as the slice of
/// all its items), can be sliced, and checks the bounds of `e`: each a `usize`, or null where
/// it is left out. A bound can't change the object, which the slice is taken of once the
/// bounds are evaluated; `mark` is the length of `borrowed_log` before the object was checked,
/// and `place`, that `e` is left of `=`. Null after an error, which is reported.
pub fn sliceBounds(c: *Checker, e: *const ast.Expr, t: Type, mark: usize, place: bool) !?[2]?*C.Expr {
    const x = e.kind.slice;
    // Go's and Python's `b[i:j]`, read as `b[i..<j]`: every slice, read or assigned, has
    // its bounds checked here.
    if (x.colon) |at| try c.reportEdit(at, "slice-colon", "there is no `:` in a slice: a range in brackets is written `a..<b`, with `a..` to the end and `..<b` from the start", .{ .start = e.start, .end = e.end, .text = try colonSliceText(c, e, place) });
    const text_ = try c.text(x.object);
    var ok = t != .err;
    if (ok and t.isOptional()) {
        try c.optionalUse(x.object, t, "it can't be sliced", .{ "slice `", "[…]`" }, true);
        ok = false;
    } else if (ok and t != .string and c.table.list.listOf(t) == null) {
        const fix = if (c.table.list.mapOf(t) != null)
            try c.print("a map has no order of positions to slice: read a value by its key, `{s}.at(k)`, or walk them all, `for e in {s}.entries() {{`", .{ text_, text_ })
        else if (c.table.list.handleMapOf(t) != null)
            try c.print("a handle map has no order of positions to slice: read a value by its handle, `{s}.at(h)`, or walk them all, `for e in {s}.entries() {{`", .{ text_, text_ })
        else if (c.table.list.setOf(t) != null)
            try c.print("a set has no order of positions to slice: loop over its items with `for x in {s}.items() {{`, or ask whether it holds one with `{s}.contains(x)`", .{ text_, text_ })
        else if (try sliceableField(c, t)) |f|
            try c.print("slice the field that holds them, as in `{s}.{s}[a..<b]`", .{ text_, f })
        else
            "slice a list, a slice or a string";
        try c.report(x.open, "not-sliceable", try c.print("`{s}` is {f}, and only a `String`, an array, a `List` and a slice can be sliced", .{ text_, diag.an(try c.tn(t)) }), fix);
        ok = false;
    }
    var bounds: [2]?*C.Expr = .{ null, null };
    for ([_]?*ast.Expr{ x.start, x.end }, &bounds) |written, *out| {
        const b = written orelse continue;
        const v = try c.expr(b, .usize);
        if (v.type == .err) {
            ok = false;
            continue;
        }
        if (v.type == .usize) {
            out.* = v;
            continue;
        }
        ok = false;
        if (v.type.isOptional() and v.type.item() == .usize) {
            try c.optionalUse(b, v.type, "it can't be a bound of a slice", .{ "write `", "`" }, false);
            continue;
        }
        const fix = if (v.type.isInt())
            try c.print("convert it: `usize({s})`", .{try c.text(b)})
        else
            try c.print("give a `usize`, as in `{s}[0..<1]`", .{text_});
        try c.report(b.start, "type-mismatch", try c.print("a bound of a slice is a `usize`, and `{s}` is {f}", .{ try c.text(b), diag.an(try c.tn(v.type)) }), fix);
    }
    if (!ok) return null;
    var later: std.ArrayList(*const ast.Expr) = .empty;
    for ([_]?*ast.Expr{ x.start, x.end }) |b| if (b) |v| try later.append(c.arena, v);
    const by: Reader = .{ .index = .{ .later = "a bound", .why = "a slice is taken only once its bounds have been evaluated", .operands = later.items } };
    if (try c.laterUse(e, .read(x.object, t), mark, by)) return null;
    return bounds;
}

/// `v` as a slice of all its items when it is an array (see `C.Expr.Kind.array_slice`);
/// any other value as it is.
pub fn arraySlice(c: *Checker, v: *C.Expr) !*C.Expr {
    const a = c.table.list.arrayOf(v.type) orelse return v;
    return c.new(try c.table.list.slice(a.item), .{ .array_slice = v });
}

/// The first field of a struct of type `t`, declared outside `std`, that can be sliced:
/// a `String`, a `List` or a slice. Null when there is none.
fn sliceableField(c: *Checker, t: Type) !?[]const u8 {
    const s = t.namedIndex() orelse return null;
    const info = c.table.typeAt(s).*;
    if (info.src.in_std or info.isEnum()) return null;
    for (info.fields) |f| if (f.type == .string or c.table.list.listOf(f.type) != null or c.table.list.arrayOf(f.type) != null) return f.name;
    return null;
}

/// Checks `object[index]`: an item of a list, slice or array, or a byte of a `String`,
/// with a `usize` index below its length, else the program panics.
pub fn indexRead(c: *Checker, e: *const ast.Expr) !*C.Expr {
    const x = e.kind.index;
    const mark = c.views.borrowed_log.items.len;
    const object = try c.expr(x.object, null);
    if (object.type == .err) {
        _ = try c.expr(x.index, if (needsContext(x.index)) .usize else null);
        return c.err_expr;
    }
    if (!try indexable(c, x.object, x.open, object.type, .{ .read = e })) return c.err_expr;
    if (object.type == .string) if (c.placeAround(e)) |place| if (place != c.views.read_address) {
        // This byte is a value, never a place that can be named, borrowed to change or
        // handed out; `ptr::of` without `mut` only reads it, as through a `[]u8` view.
        try c.report(x.open, "string-bytes", try c.print("the bytes of a `String` can't change, so `{s}` can't be used as a writable place", .{c.source(e)}), string_bytes_edit);
        return c.err_expr;
    };
    // Reuse the slice bounds check and byte load without exposing a writable slice.
    const indexed = if (object.type == .string)
        try c.new(try c.table.list.slice(.u8), .{ .str_bytes = object })
    else
        object;
    const at = try indexStep(c, x.object, x.index, x.open, indexed.type) orelse return c.err_expr;
    const value = try c.new(at.item, .{ .list_index = .{ .object = indexed, .at = at.step } });
    // An item of a place borrowed is found where it is borrowed, after its index, unless what
    // holds it is an item too, found before the index, as `xs[0]` in `mut xs[0][i]`.
    if (c.inBorrowedPlace(e) and !throughItem(x.object)) {
        // A read-only address takes `s[i]` itself, a byte of the string where it lies.
        if (c.views.read_address == c.views.borrowed_place and try @import("habits/strings.zig").byteRead(c, e, x.object, object)) return c.err_expr;
        return value;
    }
    if (try laterIndex(c, e, object.type, mark)) return c.err_expr;
    if (try @import("habits/strings.zig").byteRead(c, e, x.object, object)) return c.err_expr;
    return value;
}

pub const string_bytes_edit = "make in-place byte edits in a `List<u8>`; `String.from(own list)` makes a string of the edited bytes";

/// Reports the value `e`, an index of a value of type `t`, is applied to, if its index
/// moved it or borrowed it to change it (see `laterUse`). `mark` is the length of
/// `borrowed_log` before the value was evaluated. Returns whether it reported one.
pub fn laterIndex(c: *Checker, e: *const ast.Expr, t: Type, mark: usize) !bool {
    const x = e.kind.index;
    const by: Reader = .{ .index = .{ .later = "the index", .why = "an item is reached only once its index has been evaluated", .operands = &.{x.index} } };
    return c.laterUse(e, .read(x.object, t), mark, by);
}

/// What `object[…]` is to `indexable`: read, or the place assignment `assign` stores to, the
/// whole target, `m[h] = v`, or a part of it, `m[h].n = v`.
pub const Use = union(enum) { read: *const ast.Expr, store: struct { e: *const ast.Expr, whole: bool, assign: ast.Assign } };

/// Whether a value of type `t`, written `object`, can be indexed, at `open`: a
/// `List`, slice, array or `String`. Reports any other. `use` is
/// the indexing: read, or the place an assignment stores to, for the fix.
pub fn indexable(c: *Checker, object: *const ast.Expr, open: u32, t: Type, use: Use) !bool {
    if (t == .err) return false;
    const text_ = try c.text(object);
    if (t.isOptional()) {
        try c.optionalUse(object, t, "it can't be indexed", .{ "index `", "[…]`" }, true);
        return false;
    }
    if (t == .string or c.table.list.indexed(t) != null) return true;
    if (try keyIndex(c, object, open, t, use)) return false;
    if (c.table.list.pointee(t) != null) {
        const message = try c.print("`{s}` is {f}, a raw pointer, which has no items: item `i` of a C array is `ptr::read(ptr::add({s}, i))`, which marks its line", .{ text_, diag.an(try c.tn(t)), text_ });
        switch (use) {
            .read => |e| try c.reportEdit(open, "not-indexable", message, .{ .start = e.start, .end = e.end, .text = try c.print("ptr::read(ptr::add({s}, {s}))", .{ text_, c.source(e.kind.index.index) }), .import = "std::ptr" }),
            .store => |st| try c.report(open, "not-indexable", message, try c.print("store with `ptr::write(ptr::add({s}, {s}), x)`, `x` the value assigned{s}", .{ text_, c.source(st.e.kind.index.index), if (c.file.imported(c.file.modules.find("std::ptr").?)) "" else ", with `import std::ptr`" })),
        }
        return false;
    }
    // A vector's lanes are reached through a slice, as a whole vector is.
    if (t.isLanes()) {
        const message = try c.print("`{s}` is {f}, whose lanes are worked on all at once, and only an array, a `List`, a slice and a `String` can be indexed", .{ text_, diag.an(try c.tn(t)) });
        try c.report(open, "not-indexable", message, if (t.isVector())
            try c.print("store its lanes in an array and index that: `{s}.store(mut lanes)`, with `var lanes: [{d}]{s} = …`", .{ text_, t.laneCount(), @tagName(t.lane()) })
        else
            try c.print("read it with `{s}.any()`, `{s}.all()`, `{s}.count()` or `{s}.first()`", .{ text_, text_, text_, text_ }));
        return false;
    }
    const fix = if (c.table.list.setOf(t) != null)
        try c.print("a set is asked whether it holds an item with `{s}.contains(x)`", .{text_})
    else if (t.namedIndex()) |s| if (c.table.typeAt(s).fields.len > 0 and !c.table.typeAt(s).src.in_std)
        try c.print("a struct's fields are read with `.`, as in `{s}.{s}`", .{ text_, c.table.typeAt(s).fields[0].name })
    else
        null else "hold the items in an array or a `List`";
    try c.report(open, "not-indexable", try c.print("`{s}` is {f}, and only an array, a `List`, a slice and a `String` can be indexed", .{ text_, diag.an(try c.tn(t)) }), fix);
    return false;
}

/// Reports `object[k]` of type `t`, which `use` says, where `t` names its items with `at`, as a
/// `Map` and a `std::HandleMap` do: a key or a handle is never in brackets
/// (design/control-flow.md, Loops over items). The fix is `.at` where it is read, `->at`
/// where it is changed or borrowed with `mut` or `->`, with `.*` where it is the whole target
/// of an assignment; but a map's whole value assigned is a `put`, and changed by an operator,
/// as `m[k] += 1`, a count (`mapStore`). True where it reported.
fn keyIndex(c: *Checker, object: *const ast.Expr, open: u32, t: Type, use: Use) !bool {
    const s = t.namedIndex() orelse return false;
    if (c.table.list.listOf(t) != null or c.table.findAttached(s, "at") == null) return false;
    const e, const written, const whole = switch (use) {
        .read => |e| .{ e, c.placeAround(e) != null, false },
        .store => |st| .{ st.e, true, st.whole },
    };
    const x = e.kind.index;
    const handles = c.table.list.handleMapOf(t);
    const map = c.table.list.mapOf(t);
    const m = c.source(object);
    const k = c.source(x.index);
    const reason = try c.print("`{s}` is {f}, and `[]` takes a position in an array, a slice or a `List`, never a {s}", .{ try c.text(object), diag.an(try c.tn(t)), if (handles != null) "handle" else "key" });
    if (map != null and (c.diags.trial or !typed_locals.canCheckRepair(c))) {
        const advice = if (whole)
            if (use.store.assign.op != null) "use `->get` to update a writable entry, or `->put` to insert its first value" else "use `->put` with a writable map and the map's key and value types"
        else if (written)
            "use `->at` with a writable map and a key of the map's key type"
        else
            "use `.at` with a key of the map's key type to read a value in place";
        try c.report(open, "key-index", reason, advice);
        if (!c.diags.trial) try c.argAlone(x.index);
        return true;
    }
    const message = try c.print("{s}: `{s}.at({s})` reads the {s} of one, and `{s}->at({s})` changes it", .{ reason, m, k, if (handles != null or map != null) "value" else "item", m, k });
    if (map) |types| {
        if (whole) {
            try mapStore(c, e, open, types, reason, use.store.assign);
        } else {
            try mapAccess(c, e, open, types, reason, message, written);
        }
        try c.argAlone(x.index);
        return true;
    }
    try c.argAlone(x.index);
    const replacement = try c.print("{s}{s}at({s}){s}", .{ m, if (written) "->" else ".", k, if (whole) ".*" else "" });
    const edit = Checker.Edit.of(e, replacement);
    if (!written) if (handles) |ty| if (try mapBinding(c, e, ty, edit, false)) |binding| {
        try typed_locals.reportRepair(c, open, "key-index", message, try c.fixOf(binding));
        return true;
    };
    try c.reportEdit(open, "key-index", message, edit);
    return true;
}

/// Give a directly bound lookup the map's value type, keeping the bytes around the
/// local's name and initializer.
fn mapBinding(c: *Checker, e: *const ast.Expr, ty: Type, edit: Checker.Edit, written: bool) !?Checker.Edit {
    const stmt = c.statement.current orelse return null;
    if (stmt != .local) return null;
    const l = stmt.local;
    if (l.pull or l.type_name != null or std.mem.eql(u8, l.name.text, "_")) return null;
    const value = l.value orelse return null;
    const bound = if (written and value.kind == .borrow_mut) value.kind.borrow_mut else value;
    if (bound.stripParens() != e or (l.mutable and (written or c.moves(ty)))) return null;
    const s = (try typed_locals.spelling(c, ty, null, l.name.start, null)) orelse return null;
    return try (if (written) try s.asPlace(c, false) else s).forLocal(c, l, edit);
}

/// A built-in map's `.at` may supply a read-only view or a writable place. Check it
/// in the statement that uses it: a call that takes `own`, for example, can't take the view.
fn mapAccess(c: *Checker, e: *const ast.Expr, open: u32, types: Types.MapOf, reason: []const u8, message: []const u8, written: bool) !void {
    const x = e.kind.index;
    const m = c.source(x.object);
    const k = c.source(x.index);
    const method = if (written) "->at(" else ".at(";
    const call = try c.print("{s}{s}{s})", .{ m, method, k });
    var edit = Checker.Edit.of(e, call);
    edit = (try mapBinding(c, e, types.value, edit, written)) orelse edit;
    const span = mapStatement(c, edit) orelse return c.report(open, "key-index", reason, if (written) "use `->at` with a writable map and a key of the map's key type" else "use `.at` with a key of the map's key type to read a value in place");
    const src = c.src.text;
    const text = try c.print("{s}{s}{s}", .{ src[span[0]..edit.start], edit.text, src[edit.end..span[1]] });
    if (try typed_locals.checkRepair(c, text, edit)) |failure| {
        // An annotated `let` retains the original bytes after the lookup.
        const call_at = edit.start - span[0] + edit.text.len - (edit.end - e.end) - call.len;
        const advice = if (std.mem.eql(u8, failure.code, "type-too-big"))
            "the lookup replacement would use a type that takes 2^50 bytes (1 PiB) or more; reduce the size of that type before using the map entry"
        else if (written and notWritable(failure))
            "use a writable map (a `var` or a `mut` parameter) before taking a place with `->at`"
        else if (atKey(failure, call_at + m.len + method.len, k))
            try mapKeyAdvice(c, x.index, types.key, if (written) "use `->at` to change the entry" else "use `.at` to read the entry")
        else if (isOneOf(failure.code, &.{ "move-item", "view-return", "view-var" }))
            try c.print("`{s}` reads a value still held by the map; use a read-only view, or clone the value or remove the entry if you need to own it", .{call})
        else if (std.mem.eql(u8, failure.code, "untyped-local"))
            try c.print("use `{s}` and write the type of the local that holds the result", .{call})
        else if (std.mem.eql(u8, failure.code, "own-plain"))
            try c.print("read the plain value with `{s}`, without `own`", .{call})
        else if (isOneOf(failure.code, &.{ "same-value", "same-place" }))
            "use separate calls for places that would borrow the same map together"
        else
            try c.print("use `{s}` where the map's `{s}` value can be {s}", .{ call, try c.tn(types.value), if (written) "changed in place" else "read in place" });
        return c.report(open, "key-index", reason, advice);
    }
    try typed_locals.reportRepair(c, open, "key-index", message, try c.fixOf(edit));
}

/// The statement whose context checks a map lookup. Loop and block headers may need
/// control flow outside the replacement, so they get advice rather than a trial here.
fn mapStatement(c: *Checker, edit: Checker.Edit) ?[2]u32 {
    const s = c.statement.current orelse return null;
    const start = @import("match.zig").stmtStart(s);
    const end = switch (s) {
        .local => |l| if (l.value) |v| v.end else return null,
        .assign => |a| a.value.end,
        .ret => |r| if (r.value) |v| v.end else return null,
        .yield => |y| y.value.end,
        .expr => |v| v.end,
        .debug_print => |d| d.end,
        else => return null,
    };
    return if (start <= edit.start and edit.end <= end) .{ start, end } else null;
}

/// `=` inserts with `put`. An operator updates an entry found with `get` or inserts
/// its first value, if the operator gives one and neither operand needs another lookup.
fn mapStore(c: *Checker, e: *const ast.Expr, open: u32, types: Types.MapOf, reason: []const u8, a: ast.Assign) !void {
    const x = e.kind.index;
    const m = c.source(x.object);
    const k = c.source(x.index);
    const v = c.source(a.value);
    // `put` takes the key with `own`: clone a key in a place, unless it is plain data.
    const owned = if ((try c.pathOf(x.index)).local != null and ownMark(x.index) == null and c.moves(types.key)) try c.print("{s}.clone()", .{k}) else k;
    const put = try c.print("{s}->put({s}, {s})", .{ m, owned, v });
    var edit: Checker.Edit = .{ .start = a.target.start, .end = a.value.end, .text = put };
    const op = a.op orelse {
        if (try typed_locals.checkRepair(c, put, edit)) |failure|
            return mapStoreFailure(c, open, types, x.index, reason, failure, m.len + "->put(".len, owned, null);
        edit.note = try c.print(", which adds the key where it has no entry; or, where it must have one already, `{s}->at({s}).* = {s}`", .{ m, k, v });
        return c.reportEdit(open, "key-index", try c.print("{s}: `{s}` gives the key its value", .{ reason, put }), edit);
    };
    const line_start = c.src.line_starts[c.src.lineCol(a.target.start).line - 1];
    const indent = c.src.text[line_start..a.target.start];
    const lone = std.mem.trimStart(u8, indent, " \t").len == 0;
    const complete = switch (op) {
        .add, .bit_or, .bit_xor, .add_wrap => lone and repeatableLookup(x.index) and repeatableLookup(x.object),
        else => false,
    };
    const value_type = (try typed_locals.spelling(c, types.value, null, a.target.start, null)) orelse
        return c.report(open, "key-index", reason, "use `->get` to look up a writable entry, then insert a first value with `->put` if the key is absent or update the place if it is present");
    const s = try value_type.asPlace(c, true);
    const n = try c.freshNamed("n");
    const head = try c.print("let {s}: {s} = mut {s}->get(", .{ n, s.text, m });
    const binding = try c.print("{s}{s})", .{ head, k });
    const update = try c.print("{s}.* {s}= {s}", .{ n, op.symbol(), v });
    edit.text = if (complete)
        try c.print("{s}\n{s}if {s} == null {{\n{s}    {s}\n{s}}} else {{\n{s}    {s}\n{s}}}", .{ binding, indent, n, indent, put, indent, indent, update, indent })
    else
        try c.print("{s}\nif {s} != null {{\n    {s}\n}}", .{ binding, n, update });
    edit = s.forEdit(edit);
    if (try typed_locals.checkRepair(c, edit.text, edit)) |failure|
        return mapStoreFailure(c, open, types, x.index, reason, failure, head.len, k, op);
    const message = try c.print("{s}: a key that may have no entry yet is looked up once, with `{s}->get({s})`, and `put` where it has none", .{ reason, m, k });
    if (!complete) {
        return typed_locals.reportRepair(c, open, "key-index", message, .{ .text = try c.print("write `{s}`, then `{s}->put({s}, …)` where `{s} == null`, with the key's first value, and `{s}` where it isn't{s}", .{ binding, m, owned, n, update, try typed_locals.importAdvice(c.arena, s.imports) }) });
    }
    edit.lead = "count it in one lookup: write ";
    try typed_locals.reportRepair(c, open, "key-index", message, try c.fixOf(edit));
}

fn mapStoreFailure(c: *Checker, open: u32, types: Types.MapOf, key: *const ast.Expr, reason: []const u8, failure: typed_locals.RepairFailure, key_at: usize, key_text: []const u8, op: ?ast.BinOp) !void {
    const general = if (op != null) "look up the entry with `->get`, then update the place if present or insert the key's first value with `->put`" else "insert with `->put`, which needs a writable map and takes ownership of the key and value";
    const advice = if (std.mem.eql(u8, failure.code, "type-too-big"))
        "reduce the size of the key or value types used by the replacement before updating the map"
    else if (isOneOf(failure.code, &.{ "unchecked", "syntax" }))
        general
    else if (notWritable(failure))
        if (op != null) "use a writable map (a `var` or a `mut` parameter), then use `->get` to update an entry or `->put` to add one" else "use a writable map (a `var` or a `mut` parameter) before inserting with `->put`"
    else if (atKey(failure, key_at, key_text) and std.mem.eql(u8, failure.code, "no-clone"))
        "give `->put` an owned key: the key used here can't be cloned"
    else if (atKey(failure, key_at, key_text))
        try mapKeyAdvice(c, key, types.key, if (op != null) "use `->get` to update an entry or `->put` to add one" else "insert with `->put`")
    else if (isOneOf(failure.code, &.{ "same-value", "same-place" }))
        "work out the key and value before borrowing the map with `->`"
    else if ((failure.at orelse 0) < key_at)
        // Before the key: the map or the call, which no value changes.
        general
    else if (op) |sym| blk: {
        const sym_text = sym.symbol();
        const value = try c.tn(types.value);
        if (std.mem.eql(u8, failure.code, "operand-type"))
            break :blk try c.print("`{s}=` can't update a `{s}` entry here; use an operation the value supports, or compute the new value and store it with `->put`", .{ sym_text, value });
        if ((sym == .div or sym == .rem) and std.mem.eql(u8, failure.code, "constant-range"))
            break :blk try c.print("give `{s}=` a valid, nonzero divisor before updating the entry found by `->get`", .{sym_text});
        break :blk try c.print("use a right-hand value that works with `{s}=` on a `{s}` entry, or compute the new value and store it with `->put`", .{ sym_text, value });
    } else if (isOneOf(failure.code, &.{ "move-parameter", "move-item" }))
        "`->put` takes ownership of the value; pass a new value or clone the borrowed one if it can be copied"
    else if (c.moves(types.value))
        try c.print("give `->put` an owned `{s}` value; use `own` to move a local or pass a copy", .{try c.tn(types.value)})
    else
        try c.print("give `->put` a value of type `{s}`", .{try c.tn(types.value)});
    try c.report(open, "key-index", reason, advice);
}

fn mapKeyAdvice(c: *Checker, key: *const ast.Expr, ty: Type, then: []const u8) ![]const u8 {
    const need = if (stripParens(key).kind == .int and ty.isInt()) "that fits in" else "of type";
    return c.print("first use a key {s} `{s}`, then {s}", .{ need, try c.tn(ty), then });
}

fn atKey(failure: typed_locals.RepairFailure, start: usize, key: []const u8) bool {
    const at = failure.at orelse return false;
    return at >= start and at < start + key.len;
}

fn notWritable(failure: typed_locals.RepairFailure) bool {
    return std.mem.startsWith(u8, failure.code, "borrow-") or std.mem.eql(u8, failure.code, "lock-read");
}

/// Whether a lookup operand may appear in both `get` and `put` without repeating work.
fn repeatableLookup(e: *const ast.Expr) bool {
    return switch (e.kind) {
        .name, .int, .string, .char => true,
        .field => |f| repeatableLookup(f.object),
        .paren => |p| repeatableLookup(p),
        else => false,
    };
}

/// Checks `index_`, the index of `object`, which `indexable` accepts as of type `t`,
/// a list or an array, at `open`: the step to what `object[index_]` names, and
/// its type. Null after an error.
pub fn indexStep(c: *Checker, object: *const ast.Expr, index_: *const ast.Expr, open: u32, t: Type) !?struct { step: C.Index, item: Type } {
    const text_ = try c.text(object);
    if (c.table.list.arrayOf(t)) |a| {
        const index = try indexValue(c, index_, text_) orelse return null;
        // A constant index past the end can't be right.
        if (index.kind == .int and index.kind.int >= a.len) {
            try c.report(index_.start, "index-range", try c.print("`{s}` is {f}, whose last item is at {d}, and the index is {d}", .{ text_, diag.an(try c.tn(t)), @as(i128, a.len) - 1, index.kind.int }), if (a.len == 0) "an array of no items has no item to index" else try c.print("index from 0 to {d}", .{a.len - 1}));
            return null;
        }
        return .{ .step = .{ .index = index, .of = .array, .loc = c.loc(open) }, .item = a.item };
    }
    const l = c.table.list.listOf(t).?;
    const index = try indexValue(c, index_, text_) orelse return null;
    return .{ .step = .{ .index = index, .of = .{ .list = .{ .items = l.items, .count = l.count } }, .loc = c.loc(open) }, .item = l.item };
}

/// Checks `index`, the index of `object`, written `text_`: a `usize`. Null after an
/// error.
fn indexValue(c: *Checker, index_: *const ast.Expr, text_: []const u8) !?*C.Expr {
    const index = try c.expr(index_, .usize);
    if (index.type == .err) return null;
    if (index.type == .usize) return index;
    if (index.type.isOptional() and index.type.item() == .usize) {
        try c.optionalUse(index_, index.type, "it can't be an index", .{ try c.print("write `{s}[", .{text_}), "]`" }, false);
        return null;
    }
    const fix = if (@import("numeric.zig").isInt(c.table.types(), index.type))
        try c.print("convert it: `{s}[usize({s})]`", .{ text_, try c.text(index_) })
    else
        try c.print("index with a `usize`, as in `{s}[0]`", .{text_});
    try c.report(index_.start, "type-mismatch", try c.print("an index is a `usize`, and `{s}` is {f}", .{ try c.text(index_), diag.an(try c.tn(index.type)) }), fix);
    return null;
}

/// Checks `x.clone()`, which the compiler writes for every type that isn't plain data:
/// it borrows `x` and gives a deep copy, which may allocate. Plain data is copied
/// without a word, so it has no `clone`, and `x.copy()` is no function on any type (design/memory.md, Copies and moves): each gets the fix that deletes the word, or for `.copy()` of a
/// value that isn't plain data, `.clone()`. A value of a type parameter is never plain
/// data, so it has `.clone()`.
pub fn copyCall(c: *Checker, e: *const ast.Expr) !*C.Expr {
    const call = e.kind.method_call;
    const word = call.name.text;
    const copy = std.mem.eql(u8, word, "copy");
    const object = stripParens(call.object);
    for (call.args) |a| _ = try c.expr(a, if (needsContext(a)) .err else null);
    if (try c.typeNamed(object)) |ty| {
        if (ty == .err) return c.err_expr;
        const plain = classifyPlain(c.table.types(), ty);
        if (plain == .unknown) return c.err_expr;
        const type_name = try c.tn(ty);
        const value = if (call.args.len == 1) c.source(call.args[0]) else valueName("_", type_name);
        if (plain == .plain) {
            try c.reportFix(call.name.start, "copy-word", try c.print("`{s}` is plain data, copied without a word, so it has no `{s}`", .{ type_name, word }), try c.fixIf(call.args.len == 1, .{ .start = e.start, .end = e.end, .text = value, .note = " alone" }));
        } else if (copy) {
            const why = try plainWhy(c.diags, c.table.types(), ty, plain, c.src);
            try c.reportFix(call.name.start, "copy-word", try c.print("there is no `copy`: plain data is copied without a word, and `{s}` is not plain data, as {s}, so its copy is written `.clone()`, on the value", .{ type_name, why }), if (try c.copyOf(value, ty)) |cloned| try c.fixIf(call.args.len == 1, .of(e, cloned)) else .{ .text = (try c.noCopy(ty)).? });
        } else {
            try c.reportFix(call.name.start, "call-on-type", try c.print("`{s}` is called on the value it copies, not on the type", .{word}), try c.fixIf(call.args.len == 1, .of(e, try c.print("{s}.{s}()", .{ value, word }))));
        }
        return c.err_expr;
    }
    const v = try c.expr(call.object, null);
    if (v.type == .err) return c.err_expr;
    const object_text = c.source(call.object);
    if (c.table.list.iface(v.type) != null) {
        // Of `std::Format`, a type parameter named once would be told to be `std::Format`.
        const fix = if (c.table.list.iface(v.type).?.every)
            try c.print("pass `{s}` on itself where {f} is taken; for a copy of what it writes, `\"${{{s}}}\"`", .{ object_text, diag.an(try c.tn(v.type)), object_text })
        else
            try c.print("pass `{s}` on itself where {f} is taken; to keep a copy, take a type parameter, as `T` with `<T: {s} & std::Clone>`, and name it where the copy goes too, as in `fn keep<T: {s} & std::Clone>(x: T) T {{ return x.clone() }}`", .{ object_text, diag.an(try c.tn(v.type)), try c.tn(v.type), try c.tn(v.type) });
        try c.report(call.name.start, "copy-word", try c.print("`{s}` is {f}, an interface, which has only its functions: a copy of what it borrows would need its type, which is not known here", .{ object_text, diag.an(try c.tn(v.type)) }), fix);
        return c.err_expr;
    }
    const plain = classifyPlain(c.table.types(), v.type);
    if (plain == .unknown) return c.err_expr;
    if (plain == .plain) {
        try c.reportEdit(call.name.start, "copy-word", try c.print("`{s}` is {f}, which is plain data, copied without a word, so it has no `{s}`", .{ object_text, diag.an(try c.tn(v.type)), word }), .{ .start = e.start, .end = e.end, .text = object_text, .note = try c.print(" alone, without `.{s}()`", .{word}) });
        return c.err_expr;
    }
    // A type that implements `std::Cleanup` has `clone` only if it writes one: a file has
    // no meaningful copy (design/memory.md, Copies and moves), nor has a value that holds one.
    if (cloneBlocker(c, v.type)) |blocker| {
        const u = blocker.type;
        if (try cloneNeed(c, call.name.start, v.type, blocker, try c.print("`{s}.{s}()`", .{ object_text, word }), copy)) return c.err_expr;
        if (try @import("interfaces.zig").lackText(c.diags, c.table.list, v.type, .clone, c.src)) |why| {
            if (c.table.list.whyLacks(v.type, .clone) != null) {
                try c.report(call.name.start, "no-clone", try c.print("`{s}` has no `clone`: {s}", .{ object_text, why }), try c.print("borrow or move `{s}` where it is needed instead of copying it", .{object_text}));
                return c.err_expr;
            }
        }
        const s = u.namedIndex() orelse {
            try c.report(call.name.start, "no-clone", try c.print("`{s}` has no `clone` for this instance of {f}", .{ object_text, diag.an(try c.tn(v.type)) }), try c.print("borrow or move `{s}` where it is needed instead of copying it", .{object_text}));
            return c.err_expr;
        };
        if (c.table.list.mutexOf(u) != null) {
            const holds = if (u == v.type.base()) "" else try c.print(", which holds {f}", .{diag.an(try c.tn(u))});
            try c.report(call.name.start, "no-clone", try c.print("`{s}` is {f}{s}, which has no `{s}`: a copy of a lock is never wanted", .{ object_text, diag.an(try c.tn(v.type)), holds, word }), if (u == v.type.base())
                try c.print("pass `{s}` to each task that shares it; for a copy of the data, clone it inside `lock {s} {{ … }}`, where `{s}.clone()` copies the data", .{ object_text, object_text, object_text })
            else
                try c.print("pass `{s}` to each task that shares it; for a copy of the data, clone it inside a `lock` of the mutex, where the mutex as written is the data", .{object_text}));
            return c.err_expr;
        }
        if (handlePointer(c.table.types(), c.table.typeAt(s).*)) |f| {
            const holds = if (u == v.type.base()) "" else try c.print(", which holds {f}", .{diag.an(try c.tn(u))});
            try c.report(call.name.start, "no-clone", try c.print("`{s}` is {f}{s}, which has no `clone`: `{s}` holds a raw pointer, `{s}`, and a copy would be a second way into the C object it reaches", .{ object_text, diag.an(try c.tn(v.type)), holds, try c.tn(u), f.name }), try c.print("pass `{s}` where it is used, or move it; a copy of the C object is the library's to make, in a function declared on `{s}`", .{ object_text, try c.tn(u) }));
            return c.err_expr;
        }
        if (cOwner(c.table.types(), c.table.typeAt(s).*)) |o| {
            const holds = if (u == v.type.base()) "" else try c.print(", which holds {f}", .{diag.an(try c.tn(u))});
            try c.report(call.name.start, "no-clone", try c.print("`{s}` is {f}{s}, which has no `clone`: {s}", .{ object_text, diag.an(try c.tn(v.type)), holds, try cOwnerWhy(c.diags, c.table.types(), s, o, c.src) }), try c.print("pass `{s}` where it is used, or move it; a copy is the type's own to make, in a function declared on `{s}` that copies each field", .{ object_text, try c.tn(u) }));
            return c.err_expr;
        }
        const again = if (c.table.findAttached(s, "open") != null) try c.print("; for another `{s}`, open it again with `{s}.open`", .{ try c.tn(u), try c.tn(u) }) else "";
        const holds = if (u == v.type.base()) "" else try c.print(", which holds {f}", .{diag.an(try c.tn(u))});
        // There is no `copy` on any type, and `clone`, its fix elsewhere, isn't here.
        const lead = if (copy) "there is no `.copy()`, and " else "";
        try c.report(call.name.start, "no-clone", try c.print("{s}`{s}` is {f}{s}, which has no `clone`{s}: it implements `std::Cleanup`, and a resource has no meaningful copy", .{ lead, object_text, diag.an(try c.tn(v.type)), holds, if (copy) " either" else "" }), try c.print("pass `{s}` where it is used, or move it{s}", .{ object_text, again }));
        return c.err_expr;
    }
    // Plain data and a resource have had their errors, which drop the call.
    if (call.arrow) {
        try c.reportEdit(call.name.start, "extra-arrow", try c.print("`{s}` only reads the value it copies, so it is called with `.`: `->` marks a call that may change the value it is called on", .{word}), .of(e, (try c.copyOf(object_text, v.type)).?));
        return c.err_expr;
    }
    if (copy) {
        // A slice's clone is a `List` of a clone of each item.
        const why = if (c.table.list.isSlice(v.type))
            try c.print("a view of items it doesn't own, so its copy is the `List<{s}>` that `.clone()` makes", .{try c.tn(c.table.list.listOf(v.type).?.item)})
        else
            try c.print("which is not plain data, as {s}, so its copy is written `.clone()`", .{try plainWhy(c.diags, c.table.types(), v.type, plain, c.src)});
        try c.reportEdit(call.name.start, "copy-word", try c.print("there is no `.copy()`: plain data is copied without a word, and `{s}` is {f}, {s}", .{ object_text, diag.an(try c.tn(v.type)), why }), .of(e, (try c.copyOf(object_text, v.type)).?));
        return c.err_expr;
    }
    // A slice's clone is a `List` of a clone of each item, which `std` writes.
    if (c.table.list.isSlice(v.type)) {
        const i = try c.requiredMethod(v.type, call.name) orelse return c.err_expr;
        return c.callValue(e, try c.checkArgs(i, e, call.name.start, v, null, call.args, try c.boundBy(i, v.type, true)));
    }
    if (call.args.len > 0) {
        try c.report(e.start, "argument-count", try c.print("`{s}` takes no values besides the `{s}` it is called on, but is given {d}", .{ word, try c.tn(v.type), call.args.len }), try c.print("write `{s}.{s}()`", .{ object_text, word }));
        return c.err_expr;
    }
    return c.new(v.type, .{ .clone = .{ .operand = v, .loc = c.loc(call.name.start) } });
}

/// The blocker of the copy one can write for `t`, as checked for `.clone()` itself.
pub fn uncloned(c: *Checker, t: Type) ?Type {
    return if (cloneBlocker(c, t)) |b| b.type else null;
}

fn cloneBlocker(c: *Checker, t: Type) ?Types.CloneBlocker {
    const ts = c.table.list;
    return ts.cloneBlocker(ts.sliceItem(t) orelse t, &.{});
}

/// Put the constraint where a function declares the parameter, not on its owner type.
/// A named function value or a call has the same syntax after this edit.
pub fn cloneBoundFix(c: *Checker, blocker: Types.CloneBlocker) !?Checker.Fix {
    const param = blocker.type;
    const i = param.namedIndex() orelse return null;
    const p = c.table.typeAt(i).*;
    if (!p.param or p.src != c.src) return null;
    var enclosing: ?*Checker = c;
    while (enclosing) |body| : (enclosing = body.statement.enclosing) {
        const sig = body.sig orelse continue;
        if (std.mem.indexOfScalar(Type, sig.type_params, param) == null) continue;
        const from = p.name_start;
        const file = c.src.text;
        var end = from + @as(u32, @intCast(p.name.len));
        if (end > file.len or !std.mem.eql(u8, file[from..end], p.name)) return null;
        const next = std.mem.trimStart(u8, file[end..], " \t\n");
        const constrained = next.len != 0 and next[0] == ':';
        if (constrained) {
            const tail = std.mem.indexOfAny(u8, file[end..], ",>") orelse return null;
            end += @intCast(std.mem.trimEnd(u8, file[end..][0..tail], " \t\n").len);
        }
        return try c.fixOf(.{
            .start = from,
            .end = end,
            .text = try c.print("{s}{s}{s}", .{ file[from..end], if (constrained) " & " else ": ", try cloneBoundName(c, blocker) }),
            .import = if (blocker.bound == .std) "std" else null,
            .fragment = true,
            .note = " on this function's header",
        });
    }
    return null;
}

fn cloneBoundName(c: *Checker, blocker: Types.CloneBlocker) ![]const u8 {
    return switch (blocker.bound) {
        .std => |si| si.name(),
        .iface => |k| c.named(c.table.typeAt(k).*),
    };
}

/// Report an unbound parameter at a direct copy, including an array fill or a slice
/// materialization. The caller supplies what is copied for the first line of the error.
fn cloneNeed(c: *Checker, at: u32, t: Type, blocker: Types.CloneBlocker, operation: []const u8, copy: bool) !bool {
    const i = blocker.type.namedIndex() orelse return false;
    const p = c.table.typeAt(i).*;
    if (!p.param) return false;
    const bound = try cloneBoundName(c, blocker);
    const message = if (copy)
        try c.print("there is no `.copy()`; `.clone()` of {f} needs `{s}: {s}`", .{ diag.an(try c.tn(t)), p.name, bound })
    else
        try c.print("{s} copies {f}, which needs `{s}: {s}`", .{ operation, diag.an(try c.tn(t)), p.name, bound });
    var fix = (try cloneBoundFix(c, blocker)) orelse Checker.Fix{ .text = try c.print("write `{s}: {s}` where the function declares `{s}`", .{ p.name, bound, p.name }) };
    if (copy) {
        fix.text = try c.print("{s}, and write `.clone()` here", .{fix.text});
        if (fix.edit.len != 0) fix.edit = try std.mem.concat(c.arena, diag.Piece, &.{ fix.edit, &.{.{ .start = at, .end = at + @as(u32, "copy".len), .text = "clone" }} });
    }
    try c.reportFix(at, if (copy) "copy-word" else "unmet-constraint", message, fix);
    return true;
}

/// `first.name(rest)`, or `first->name(rest)` on a `mut` value, the call on a value
/// that `Type.name(first, rest)` of the function `sig` is written as, with `mut` before
/// each argument for a `mut` parameter, and the type arguments `written` after the name.
pub fn valueCall(c: *Checker, sig: Signature, written: []const u8, first_arg: *const ast.Expr, rest: []const *ast.Expr) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const first = if (first_arg.kind == .borrow_mut) first_arg.kind.borrow_mut else first_arg;
    const wrap = switch (first.kind) {
        .unary, .binary, .@"if", .match, .int, .float, .@"try" => true,
        else => false,
    };
    try out.print(c.arena, "{s}{s}{s}{s}{s}{s}(", .{ if (wrap) "(" else "", c.source(first), if (wrap) ")" else "", if (sig.arrow()) "->" else ".", sig.short, written });
    for (rest, 0..) |a, k| {
        const inner = if (a.kind == .borrow_mut) a.kind.borrow_mut else a;
        const with_mut = k + 1 < sig.params.len and sig.params[k + 1].mut;
        try out.print(c.arena, "{s}{s}{s}", .{ if (k > 0) ", " else "", if (with_mut) "mut " else "", c.source(inner) });
    }
    try out.append(c.arena, ')');
    return out.items;
}

/// The function `name` attached to struct `s`, called on `object`, the type when
/// `on_type`, in the call `e`. Reports one that doesn't exist, or a field called as a
/// function.
pub fn attached(c: *Checker, e: *const ast.Expr, s: u32, object: *const ast.Expr, name: ast.Name, args: []const *ast.Expr, on_type: bool) !?u32 {
    // One this body can't call is one the type lacks, to a habit's row, as Go's
    // `t.format(layout)` of a `std::Timestamp`, whose `format` is `std`'s own; else the call
    // reports it has no `pub`.
    if (c.table.findAttached(s, name.text)) |i| {
        if (on_type) if (functions.internalCapabilityMethod(c, c.table.sigAt(i).*)) |cap| {
            for (args) |a| try c.argAlone(a);
            try functions.reportInternalCapabilityMethod(c, name.start, try c.print("{s}.{s}", .{ c.source(object), name.text }), name.text, cap);
            return null;
        };
        if (!c.reaches(i) and try habits.method(c, .{ .e = e, .s = s, .object = object, .name = name, .args = args, .on_type = on_type })) return null;
        return i;
    }
    const info = c.table.typeAt(s).*;
    if (try requiredOfType(c, s, object, name, on_type)) return null;
    if (info.param and info.constraints.len > 0) {
        var list: std.ArrayList(u8) = .empty;
        try writeNames(c.arena, &list, try constraintNames(c, info));
        try c.report(name.start, "unknown-function", try c.print("`{s}` is {f}, and the functions of `{s}` are those its constraints grant, {s}: none is `{s}`", .{ c.source(object), diag.an(try c.named(info)), try c.named(info), list.items, name.text }), try attachedList(c, s, name.text, on_type));
        return null;
    }
    if (info.param) {
        const what = if (on_type) try c.print("`{s}`", .{try c.named(info)}) else try c.print("`{s}` is {f}, and `{s}`", .{ c.source(object), diag.an(try c.named(info)), try c.named(info) });
        try c.report(name.start, "type-parameter", try c.print("{s} is a type parameter, which has no functions: a body can move or drop a value of it, and needs `std::Clone` to copy it", .{what}), try c.print("constrain `{s}` by an interface that has `{s}`, as in `{s}: Shape` with `interface Shape {{ {s}{s}(…) … }}`; or call `{s}` where the type is known, in the caller, and pass the result in", .{ try c.named(info), name.text, try c.named(info), if (on_type) "fn Self." else "fn (x: Self).", name.text, name.text }));
        return null;
    }
    if (try habits.method(c, .{ .e = e, .s = s, .object = object, .name = name, .args = args, .on_type = on_type })) return null;
    if (info.field(name.text) != null and (!c.hidden(s) or info.fields[info.field(name.text).?].public)) {
        const fix = if (on_type)
            try c.print("a type has no field values: read it from {f}, as in `p.{s}`", .{ diag.an(try c.named(info)), name.text })
        else
            try c.print("read it without parentheses: `{s}.{s}`", .{ c.source(object), name.text });
        try c.report(name.start, "not-a-function", try c.print("`{s}` is a field of `{s}`, not a function", .{ name.text, try c.named(info) }), fix);
        return null;
    }
    if (!on_type and try twins.habit(c, e, s, name.text)) return null;
    if (std.mem.eql(u8, name.text, "hash") and !on_type and !info.src.in_std) {
        try c.report(name.start, "unknown-function", try c.print("`{s}` has no function `hash`: it doesn't implement `std::Hash`", .{try c.named(info)}), try hashFix(c.diags, c.table.types(), Type.ofNamed(s), c.src));
        return null;
    }
    try c.report(name.start, "unknown-function", try c.print("`{s}` has no function `{s}`", .{ try c.named(info), name.text }), try attachedList(c, s, name.text, on_type));
    return null;
}

/// Reports `name`, named on `object`, of interface `s` when it is a function the interface
/// requires of the type itself, `fn Self.new()`, and returns whether it is one: neither a
/// value of the interface (`on_type` false) nor the interface itself has it, as no table
/// holds it.
fn requiredOfType(c: *Checker, s: u32, object: *const ast.Expr, name: ast.Name, on_type: bool) !bool {
    const info = c.table.typeAt(s).*;
    const it = info.iface orelse return false;
    const slot = for (it.statics) |x| {
        if (std.mem.eql(u8, x.decl.name.text, name.text)) break x;
    } else return false;
    const iface = try c.named(info);
    const header = ast.FnHeader.of(slot.decl);
    if (on_type) {
        try c.report(name.start, "unknown-function", try c.print("`{s}` is an interface, and `{s}` a function it requires of each type that implements it, `{f}`: it is called on such a type, not on the interface", .{ iface, name.text, header }), try c.print("call it on a type parameter, `T.{s}` with `T: {s}`, or on the type itself where it is known", .{ name.text, iface }));
    } else {
        try c.report(name.start, "unknown-function", try c.print("`{s}` is {f}, an interface value, which has the functions `{s}` declares on a value: `{s}` is one it requires of the type itself, `{f}`", .{ try c.text(object), diag.an(iface), iface, name.text, header }), try c.print("take the value's type as a type parameter, `<T: {s}>` with `{s}: T`, and call `T.{s}`; or call it on the type itself where it is known", .{ iface, try c.text(object), name.text }));
    }
    return true;
}

/// The interfaces that constrain type parameter `info`, with their names, for a list.
fn constraintNames(c: *Checker, info: TypeInfo) ![]const NameOnly {
    const out = try c.arena.alloc(NameOnly, info.constraints.len);
    for (info.constraints, out) |k, *o| o.* = .{ .name = try c.named(c.table.typeAt(k).*) };
    return out;
}

/// The declarations whose functions a call on a struct reaches (see `ownersOf`).
pub const Owners = struct {
    own: u32,
    slice: ?u32,

    pub fn has(o: Owners, owner: ?u32) bool {
        return owner != null and (owner.? == o.own or owner == o.slice);
    }
};

/// The declarations whose functions a call on struct `s` reaches: its own, and of a list
/// called on as a value, its slice's, for those the list hasn't.
pub fn ownersOf(c: *Checker, s: u32, on_type: bool) !Owners {
    const info = c.table.typeAt(s).*;
    const slice: ?u32 = if (on_type) null else if (c.table.list.listOf(Type.ofNamed(s))) |l| if (c.table.list.isSlice(Type.ofNamed(s))) null else blk: {
        const t = try c.table.list.slice(l.item);
        break :blk c.table.typeAt(t.namedIndex().?).decl(t.namedIndex().?);
    } else null;
    return .{ .own = info.decl(s), .slice = slice };
}

/// The fix for a function a struct doesn't have: the functions it has, or how to
/// declare one, on the type or on a value as the call is written. Of an interface or a
/// type parameter, the functions it has.
pub fn attachedList(c: *Checker, s: u32, name: []const u8, on_type: bool) ![]const u8 {
    const info = c.table.typeAt(s).*;
    if (c.isStdType(Type.ofNamed(s), "std::Cpu"))
        return "derive a `std::Cpu` with `let cpu = io.cpu()`; on a value, call `cancelled()`, `timed_out()` or `until(stop)`";
    if (info.iface) |it| if (it.functions() == 0 and name.len > 0) {
        return c.print("call `{s}` where the value's type is known, in the caller, and pass the result in: `{s}` has only `format`, which every interface has", .{ name, try c.named(info) });
    };
    if (info.iface != null or info.param) {
        const Named = struct { name: []const u8 };
        var names: std.ArrayList(Named) = .empty;
        for (0..c.table.sigScanEnd()) |candidate| {
            const sig = c.table.sigAt(candidate).*;
            if (sig.owner == s and functions.internalCapabilityMethod(c, sig) == null) try names.append(c.arena, .{ .name = sig.short });
        }
        if (names.items.len == 0) return c.print("`{s}` has no functions", .{try c.named(info)});
        var list: std.ArrayList(u8) = .empty;
        try writeNames(c.arena, &list, names.items);
        return c.print("the functions of `{s}` are {s}", .{ try c.named(info), list.items });
    }
    // Each name once: a second function of one name has an error of its own. The
    // `cleanup` of `std::Cleanup` is the compiler's to call.
    const Named = struct { name: []const u8 };
    var names: std.ArrayList(Named) = .empty;
    const owners = try ownersOf(c, s, on_type);
    for (0..c.table.sigScanEnd()) |i| {
        const sig = c.table.sigAt(i).*;
        if (!owners.has(sig.owner) or !c.reaches(@intCast(i)) or sig.drops() or functions.internalCapabilityMethod(c, sig) != null) continue;
        for (names.items) |n| {
            if (std.mem.eql(u8, n.name, sig.short)) break;
        } else try names.append(c.arena, .{ .name = sig.short });
    }
    var list: std.ArrayList(u8) = .empty;
    try writeNames(c.arena, &list, names.items);
    // No other module can attach a function to a type of `std`. Only a handle map makes a
    // handle.
    if (c.isHandle(s)) return "a handle is made by its handle map's `add`, as in `let h = m->add(x)`, copied without a word, compared with `==`, and hashed with `.hash()`, so it can be a map's key";
    // Point missing span functions and instant functions to time arithmetic.
    if (c.isStdType(Type.ofNamed(s), "std::Duration")) return "a span takes `+` and `-` of two, `*` and `/` by an `i64`, `==` and `<`; its count in a unit is the span divided by one, as `d / 1ms`, and `d.scaled(k)` multiplies it by an `f64`";
    if (c.isStdType(Type.ofNamed(s), "std::Instant")) return "a point in time has no functions: two give the span between them, `a - b`, and a span added or taken away gives a point, `a + d`";
    // A program declares no function on a type of `std`: of an enum with none it can
    // call, as `http::Method`, its variants.
    if (info.src.in_std and names.items.len == 0) {
        if (info.variants != null) return c.print("`{s}` has no function a program calls: {s}, compared with `==` or told apart with `match`", .{ try c.named(info), try c.variantList(info) });
        return c.print("`{s}` has no function a program calls", .{try c.named(info)});
    }
    if (info.src.in_std) return c.print("the functions of `{s}` are {s}", .{ try c.named(info), list.items });
    // `c.h`'s: no function is attached to it, and a plain one takes it.
    if (info.c_record != null) return c.print("a C struct has no functions attached: declare a plain one that takes it, as `fn {s}(x: {s})`, and call `{s}(…)`", .{ name, try c.named(info), name });
    // A dependency's type is its author's, and with no function named there is none to
    // declare: what it has.
    if (ofDep(info.src) or name.len == 0) {
        const compares: []const u8 = if (c.table.list.unequal(Type.ofNamed(s)) == null) "; `==` compares two" else "";
        if (names.items.len == 0) return c.print("`{s}` has no functions{s}", .{ try c.named(info), compares });
        return c.print("the functions of `{s}` are {s}{s}", .{ try c.named(info), list.items, compares });
    }
    // The declaration as the type's own module writes it, where it goes.
    const own = try namedIn(c.arena, c.table.types(), info, info.src);
    const decl = if (on_type)
        try c.print("fn {s}.{s}(…)", .{ own, name })
    else
        try c.print("fn ({s}: {s}).{s}(…)", .{ valueName("_", own), own, name });
    if (names.items.len == 0) return c.print("declare it, as in `{s}`", .{decl});
    return c.print("the functions attached to `{s}` are {s}; or declare it, as in `{s}`", .{ try c.named(info), list.items, decl });
}

/// The struct a value of type `t`, written `object`, is, to read its field `name`.
/// Reports a value that is not a struct.
pub fn structOf(c: *Checker, object: *const ast.Expr, t: Type, name: ast.Name) !?u32 {
    if (t.namedIndex()) |s| {
        const info = c.table.typeAt(s).*;
        if (try requiredOfType(c, s, object, name, false)) return null;
        if (info.iface) |it| {
            // One with no functions of its own, as `std::Error`, has only `format`.
            const fix = if (it.functions() == 0)
                try c.print("read `{s}` where the value's type is known, in the caller, and pass it in: `{s}` has only `format`, which every interface has", .{ name.text, try c.named(info) })
            else
                try c.print("call a function that gives `{s}`; {s}", .{ name.text, try attachedList(c, s, name.text, false) });
            try c.report(name.start, "no-field", try c.print("`{s}` is {f}, an interface, which has functions and no fields", .{ try c.text(object), diag.an(try c.named(info)) }), fix);
            return null;
        }
        if (c.table.list.arrayOf(t) != null) {
            const x = try c.text(object);
            const fix = if (std.mem.eql(u8, name.text, "len") or std.mem.eql(u8, name.text, "length") or std.mem.eql(u8, name.text, "size") or std.mem.eql(u8, name.text, "count"))
                try c.print("the number of items is `{s}.len()`", .{x})
            else
                try c.print("an array has `len()`; `{s}[i]` reads an item, `{s}[a..<b]` is a slice, and `for x in {s}` reads each", .{ x, x, x });
            try c.report(name.start, "no-field", try c.print("`{s}` is {f}, an array, which has no fields", .{ x, diag.an(try c.named(info)) }), fix);
            return null;
        }
        if (!info.param) return s;
        try c.report(name.start, "type-parameter", try c.print("`{s}` is {f}, a type parameter, which has no fields: a body can move or drop a value of it, and needs `std::Clone` to copy it", .{ try c.text(object), diag.an(try c.named(info)) }), try c.print("read `{s}` where the type is known, in the caller, and pass it in as a parameter of its own", .{name.text}));
        return null;
    }
    if (t == .string) {
        const x = try c.text(object);
        for ([_][]const u8{ "len", "length", "size", "count" }) |habit| {
            if (!std.mem.eql(u8, name.text, habit)) continue;
            try c.reportEdit(name.start, "not-a-field", try c.print("a `String` has no field `{s}`: its length in bytes is the function `len()`", .{name.text}), .{ .start = object.start, .end = name.start + @as(u32, @intCast(name.text.len)), .text = try c.print("{s}.len()", .{x}) });
            return null;
        }
        try c.report(name.start, "no-field", try c.print("`{s}` is a `String`, which has no fields", .{x}), try stringHas(c, x));
        return null;
    }
    if (t.isOptional()) {
        try c.optionalUse(object, t, "its fields can't be read", .{ "read `", try c.print(".{s}`", .{name.text}) }, true);
        return null;
    }
    if (t.isVector()) {
        try c.report(name.start, "no-field", try c.print("`{s}` is {f}, whose lanes have no names: only a struct has fields", .{ try c.text(object), diag.an(try c.tn(t)) }), try c.print("store its lanes in an array and index that: `{s}.store(mut lanes)`, with `var lanes: [{d}]{s} = …`", .{ try c.text(object), t.laneCount(), @tagName(t.lane()) }));
        return null;
    }
    try c.report(name.start, "no-field", try c.print("`{s}` is {f}, and only a struct has fields", .{ try c.text(object), diag.an(try c.tn(t)) }), try c.print("remove `.{s}`", .{name.text}));
    return null;
}

/// Resolve a payload member without changing the type of the enum itself.
pub fn variantMember(c: *Checker, s: u32, object: *const ast.Expr, name: ast.Name, write: bool) !?C.VariantMember {
    const info = c.table.typeAt(s).*;
    if (!info.isEnum()) return null;
    const path = (try c.pathOf(object)).narrowable();
    const note = @import("flow.zig").lastVariant(c.flow.notes.items, path) orelse return null;
    const arm = note.variant.?;
    const record = info.variantRecord(arm.index);
    const k = record.field(name.text) orelse return null;
    if (note.ended) |end| {
        try c.report(name.start, "narrowing-ended", try c.print("`{s}` may no longer be `{s}`: {s} ended its narrowing", .{ path.text, try c.named(record), try c.endText(end) }), try c.print("match `{s}` again after the change, then use the field in the `{s}` arm", .{ path.text, try c.named(record) }));
        return null;
    }
    if (path.local == null) {
        const local = try c.freshName();
        const binding = if (write) try c.print("let {s}: mut {s} = mut {s}", .{ local, try c.tn(Type.ofNamed(s)), path.text }) else try c.print("let {s} = {s}", .{ local, path.text });
        try c.report(name.start, "not-a-path", try c.print("`{s}` is worked out again here; a match narrows only a local, a parameter or a field reached from one", .{path.text}), try c.print("bind it before this match: `{s}`, then write `match {s}` and use `{s}.{s}`", .{ binding, local, local, name.text }));
        return null;
    }
    return .{ .arm = arm, .index = k };
}

/// The index of the field `e` names on a struct `s`. Reports a field it doesn't have.
pub fn fieldOf(c: *Checker, s: u32, e: *const ast.Expr, write: bool) !?u32 {
    const f = e.kind.field;
    const object = f.object;
    const name = f.name;
    const info = c.table.typeAt(s).*;
    if (info.c_record) |r| return @import("c_structs.zig").field(c, s, r, object, name, write);
    if (try c.httpFieldHabit(s, object, name)) return null;
    if (try c.processFieldHabit(s, object, name)) return null;
    if (try c.ttyFieldHabit(s, object, name)) return null;
    // A field of `std`'s with `pub` is read beside hidden ones, as `http::Response`'s
    // `status`.
    const field = info.field(name.text);
    if (field == null and !write and try habits.math.geometryField(c, s, e, false)) return null;
    if (field == null and !write and !f.colons and f.arrow == null and missingMethodParens(c, s, name.text)) {
        const end = name.start + @as(u32, @intCast(name.text.len));
        try c.reportEdit(name.start, "method-parens", try c.print("`{s}` is a method of `{s}`, not a field: a method call needs parentheses", .{ name.text, try c.named(info) }), .{ .start = e.start, .end = end, .text = try c.print("{s}()", .{c.src.text[e.start..end]}) });
        return null;
    }
    const public = if (field) |k| info.fields[k].public else false;
    if (info.src.in_std and c.hidden(s) and !public) {
        if (c.table.list.mutexOf(Type.ofNamed(s)) != null) {
            try c.report(name.start, "private-field", try c.print("`{s}` is {f}, whose data is reached only by the `lock` statement, which unlocks as its block ends", .{ c.source(object), diag.an(try c.named(info)) }), try c.lockFix(object));
            return null;
        }
        const fix = if (c.isHandle(s)) "a handle names a value of its handle map, which `m.at(h)` reads in place and `m->at(h)` changes" else try attachedList(c, s, "", false);
        // One with fields that have `pub`, as `http::Response`'s `status`: those, then
        // its functions.
        var shown: std.ArrayList(u8) = .empty;
        for (info.fields) |member| if (member.public) try shown.print(c.arena, "{s}`{s}.{s}`", .{ if (shown.items.len == 0) "" else ", ", c.source(object), member.name });
        if (shown.items.len > 0) {
            const message = if (field == null)
                try c.print("`{s}` has no field `{s}`", .{ try c.named(info), name.text })
            else
                try c.print("`{s}` is a field of `{s}` with no `pub`, so only `std` sees it", .{ name.text, try c.named(info) });
            try c.report(name.start, if (field == null) "unknown-field" else "private-field", message, try c.print("read {s}, its field{s} with `pub`; {s}", .{ shown.items, if (std.mem.indexOfScalar(u8, shown.items, ',') == null) "" else "s", fix }));
            return null;
        }
        try c.report(name.start, "private-field", try c.print("`{s}` is {f}, a type of `std`, whose fields have no `pub`, so only `std` sees them", .{ c.source(object), diag.an(try c.named(info)) }), fix);
        return null;
    }
    if (field) |k| {
        if (c.seesField(s, k)) return k;
        if (ofDep(info.src)) {
            try c.report(name.start, "private-field", try c.print("`{s}` is a field of `{s}` with no `pub`, so only its own module, `{s}`, sees it", .{ name.text, try c.named(info), moduleName(info.src) }), try c.print("read what you need through a function of `{s}`: {s}", .{ try c.named(info), try attachedList(c, s, "", false) }));
            return null;
        }
        try c.report(name.start, "private-field", try c.print("`{s}` is a field of `{s}` with no `pub`, so only its own module, `{s}`, sees it", .{ name.text, try c.named(info), moduleName(info.src) }), try c.print("write `pub` before it, at {s}:{d}: `pub {s}: …`; or read it through a function of `{s}`", .{ info.src.name, info.src.lineCol(info.fields[k].start).line, name.text, try c.named(info) }));
        return null;
    }
    if (info.variantWithField(name.text)) |found| {
        const value = try c.text(object);
        try c.report(name.start, "enum-field", try c.print("`{s}` is {f}, an enum, and the fields of its variants are reached with a `match`", .{ value, diag.an(try c.named(info)) }), try c.print("read `{s}.{s}` in a `match {s}` arm whose sole pattern is `{s}`", .{ value, name.text, value, try c.named(info.variantRecord(found.variant)) }));
        return null;
    }
    if (c.table.findAttached(s, name.text)) |i| {
        const fix = if (c.table.sigAt(i).on_value)
            try c.print("call it: `{s}.{s}()`", .{ c.source(object), name.text })
        else
            try c.print("it is declared on the type, so call it there: `{s}(…)`", .{try c.named(c.table.sigAt(i).*)});
        try c.report(name.start, "not-a-field", try c.print("`{s}` is a function attached to `{s}`, not a field", .{ name.text, try c.named(info) }), fix);
    } else {
        const fix = if (info.isEnum())
            try c.print("no variant of `{s}` has a field `{s}`; {s}", .{ try c.named(info), name.text, try c.variantList(info) })
        else
            try fieldList(c, try seenRecord(c, s));
        try c.report(name.start, "unknown-field", try c.print("`{s}` has no field `{s}`", .{ try c.named(info), name.text }), fix);
    }
    return null;
}

/// The fields of struct `s` this body sees, as a record (see `seesField`).
fn seenRecord(c: *Checker, s: u32) !Record {
    const r = c.table.typeAt(s).record();
    if (!c.hidden(s)) return r;
    var seen: std.ArrayList(TypeInfo.Field) = .empty;
    for (r.fields, 0..) |f, k| if (c.seesField(s, @intCast(k))) try seen.append(c.arena, f);
    return .{ .of = r.of, .variant = r.variant, .fields = seen.items };
}

fn fieldList(c: *Checker, r: Record) ![]const u8 {
    if (r.fields.len == 0) return c.print("`{s}` has no fields", .{try c.named(r)});
    var list: std.ArrayList(u8) = .empty;
    try writeNames(c.arena, &list, r.fields);
    return c.print("the field{s} of `{s}` {s} {s}", .{ if (r.fields.len == 1) "" else "s", try c.named(r), if (r.fields.len == 1) "is" else "are", list.items });
}

/// `Name{ a: x, b: y }`, with `values[k]` after field `k`, or `Name{}` with no fields.
pub fn writeFields(c: *Checker, name: []const u8, fields: []const TypeInfo.Field, values: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(c.arena, "{s}{{", .{name});
    for (fields, values, 0..) |f, v, k| try out.print(c.arena, "{s}{s}: {s}", .{ if (k == 0) " " else ", ", f.name, v });
    try out.appendSlice(c.arena, if (fields.len == 0) "}" else " }");
    return out.items;
}

/// `writeFields`, with `..` for each field whose value is null, its default: `Name{ a: x, .. }`.
pub fn writeFieldsRest(c: *Checker, name: []const u8, fields: []const TypeInfo.Field, values: []const ?[]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(c.arena, "{s}{{", .{name});
    var any = false;
    var rest = false;
    for (fields, values) |f, value| {
        const v = value orelse {
            rest = true;
            continue;
        };
        try out.print(c.arena, "{s}{s}: {s}", .{ if (any) ", " else " ", f.name, v });
        any = true;
    }
    if (rest) try out.appendSlice(c.arena, if (any) ", .." else " ..");
    try out.appendSlice(c.arena, if (any or rest) " }" else "}");
    return out.items;
}

/// A constant of a number type, `e`, with its value: `T.MIN` and `T.MAX` of an integer
/// type `T`, and `INF`, `NAN`, `MAX` and `EPSILON` of `f64` and `f32` (design/expressions.md, Literals, operators and expressions), and a type parameter's under a numeric constraint (`numeric.constant`).
/// `u32.max`, the old spelling, Rust's `u32::MAX` and `f64::INFINITY` are reported,
/// with an edit to `u32.MAX` or `f64.INF`, and have its value: a constant is in capitals
/// wherever it lives (design/modules.md, Names, calls and modules). C's `u32->max` is left to
/// `arrowField`, whose edit is `typeConstantText`'s. `f64.MIN` and `f32.MIN`, never built,
/// are reported (`floatMin`). Null for any other expression.
pub fn typeConstant(c: *Checker, e: *const ast.Expr) !?*C.Expr {
    const k = stripParens(e);
    if (k.kind != .field) return null;
    const primitive = try @import("written_types.zig").primitiveNamed(c, k.kind.field.object);
    return typeConstantOf(c, k, primitive);
}

fn typeConstantOf(c: *Checker, e: *const ast.Expr, primitive: ?Type) !?*C.Expr {
    if (typeLimit(e)) |lim| return try c.new(lim.type, .{ .int = lim.value });
    const k = stripParens(e);
    if (try @import("numeric.zig").constant(c, k)) |x| return x;
    const t = primitive orelse return null;
    if (t == .err) return c.err_expr;
    if (try floatMin(c, k, t)) |x| return x;
    const written = try typeConstantSpelling(c, k, t) orelse return null;
    const f = k.kind.field;
    const name = written[std.mem.lastIndexOfScalar(u8, written, '.').? + 1 ..];
    const value: C.Expr.Kind = if (t.isFloat()) .{ .float = floatConstant(t, name).? } else .{ .int = if (name[1] == 'I') t.min() else t.max() };
    // `f64.INF`, as written.
    if (!f.colons and std.mem.eql(u8, name, f.name.text)) return try c.new(t, value);
    // `f64.infinity`: the name, not only its case.
    const renamed = f.name.text.len != name.len;
    const why = if (renamed)
        (if (f.colons) "follows `.`, and the infinity is `INF`, as `${x}` writes `inf`" else "is in capitals, and the infinity is `INF`, as `${x}` writes `inf`")
    else if (!f.colons) "is in capitals, as every constant is" else if (std.mem.eql(u8, name, f.name.text)) "follows `.`" else "follows `.`, and is in capitals, as every constant is";
    if (f.arrow == null) try c.reportEdit(k.start, "type-constant", try c.print("`{s}` is written `{s}`: a constant of a type {s}", .{ c.source(k), written, why }), .of(k, written));
    return try c.new(t, value);
}

/// The value of the float type `t`'s constant `name`, as `INF`: the infinity, the NaN
/// whose bits are `0x7FF8000000000000` (of an `f64`), the largest finite value, and the
/// gap above 1.0; null where it has none of that name.
fn floatConstant(t: Type, name: []const u8) ?f64 {
    const k = @import("numeric.zig").Grant.ofConstant(name) orelse return null;
    if (k[1] == .min) return null;
    return C.TypeConst.of(k[1], t).float;
}

/// `name` in capitals, as a constant of a float type would take it: `INFINITY` is `INF`.
fn floatConstantName(c: *Checker, name: []const u8) ![]const u8 {
    const upper = try std.ascii.allocUpperString(c.arena, name);
    return if (std.mem.eql(u8, upper, "INFINITY")) "INF" else upper;
}

/// `f64.INF` for `name`, the name of a constant of `f64`'s in any case, or `infinity`; null
/// for any other name.
pub fn f64ConstantText(c: *Checker, name: []const u8) !?[]const u8 {
    return floatConstantText(c, .f64, name);
}

/// `f64.INF` or `f32.INF` for `name` of the float type `t` (see `f64ConstantText`).
fn floatConstantText(c: *Checker, t: Type, name: []const u8) !?[]const u8 {
    const upper = try floatConstantName(c, name);
    if (floatConstant(t, upper) == null) return null;
    return try c.print("{s}.{s}", .{ @tagName(t), upper });
}

/// `f64.MIN` or `f32.MIN`, `e`, in any case, after `.`, `::` or `->`, reported, and an
/// error value: the smallest positive in C, Python and Zig, and the most negative in
/// Rust, so it is never built. Null for any other expression.
fn floatMin(c: *Checker, e: *const ast.Expr, t: Type) !?*C.Expr {
    if (e.kind != .field or e.kind.field.object.kind != .name) return null;
    const f = e.kind.field;
    if (!t.isFloat()) return null;
    if (!std.mem.eql(u8, try floatConstantName(c, f.name.text), "MIN")) return null;
    const at = if (f.arrow) |a| a else e.start;
    if (t == .f64) {
        try c.report(at, "type-constant", try c.print("`{s}` is not built: C, Python and Zig mean the smallest positive `f64`, `2.2250738585072014e-308`, and Rust the most negative, `-1.7976931348623157e308`", .{c.source(e)}), "write the value meant; for a running maximum's start, `-f64.INF`");
    } else {
        try c.report(at, "type-constant", try c.print("`{s}` is not built: C, Python and Zig mean the smallest positive `f32`, `1.1754943508222875e-38`, and Rust the most negative, `-3.4028234663852886e38`", .{c.source(e)}), "write the value meant; for a running maximum's start, `-f32.INF`");
    }
    return c.err_expr;
}

/// The constant `e`, `T.name`, `T::name` or `T->name`, means, as written: `u32.MAX` for an
/// integer type whose `name` is `min` or `max` in any case, and `f64.INF` for a float type
/// and one of its constants' names in any case, or `infinity`. Null for any other `e`.
pub fn typeConstantText(c: *Checker, e: *const ast.Expr) !?[]const u8 {
    if (e.kind != .field or e.kind.field.object.kind != .name) return null;
    const f = e.kind.field;
    const t = try @import("written_types.zig").primitiveNamed(c, f.object) orelse return null;
    return typeConstantSpelling(c, e, t);
}

fn typeConstantSpelling(c: *Checker, e: *const ast.Expr, t: Type) !?[]const u8 {
    const f = e.kind.field;
    if (f.object.kind != .name) return null;
    if (t.isFloat()) {
        const name = try floatConstantName(c, f.name.text);
        if (floatConstant(t, name) == null) return null;
        return try c.print("{s}.{s}", .{ f.object.kind.name, name });
    }
    if (!t.isInt()) return null;
    const upper = try std.ascii.allocUpperString(c.arena, f.name.text);
    if (!std.mem.eql(u8, upper, "MIN") and !std.mem.eql(u8, upper, "MAX")) return null;
    return try c.print("{s}.{s}", .{ f.object.kind.name, upper });
}

/// Checks `object.name`, a field read. C's `p->name` is reported as `arrow-field`, or as
/// `pointer-field` alone where `p` is a raw pointer, whose fix reads it.
pub fn fieldRead(c: *Checker, e: *const ast.Expr) !*C.Expr {
    var through_pointer = false;
    const r = try fieldReadIn(c, e, &through_pointer);
    if (!through_pointer) try c.arrowField(e);
    return r;
}

/// `fieldRead`; `through_pointer` set where `e` reads through a raw pointer, reported.
fn fieldReadIn(c: *Checker, e: *const ast.Expr, through_pointer: *bool) !*C.Expr {
    const f = e.kind.field;
    const object = stripParens(f.object);
    const primitive = try @import("written_types.zig").primitiveNamed(c, object);
    if (try typeConstantOf(c, e, primitive)) |k| return k;
    // JavaScript's `Math.PI` and `Number.EPSILON`, Go's `math.Pi`, Rust's `f64::NEG_INFINITY`.
    if (object.kind == .name and c.findLocal(object.kind.name) == null and c.findConst(object.kind.name) == null and !c.namesType(object.kind.name)) {
        if (try habits.utf8.constant(c, e, object.kind.name, f.name.text)) return c.err_expr;
        if (try @import("habits/checksum.zig").castagnoliHabit(c, e, object.kind.name, f.name.text)) return c.err_expr;
        const exact = std.mem.eql(u8, object.kind.name, "math") and std.mem.eql(u8, f.name.text, "PI");
        if (!exact and try math_habits.constantHabit(c, e.start, e.end, e.start, object.kind.name, f.name.text)) return c.err_expr;
    }
    const builtin_string = object.kind == .name and std.mem.eql(u8, object.kind.name, "String") and !c.namesType("String");
    const builtin = if (builtin_string) Type.string else primitive;
    if (!f.colons and f.arrow == null) if (builtin) |t| {
        if (@import("calls.zig").stdOnBuiltin(c, t, f.name.text)) |i| return c.funcValue(e, i, t);
    };
    // Compiler-provided functions have no address to hold. `#compiler` String headers
    // aren't in the table, while the vector and mask headers are.
    if (builtin) |t| if ((builtin_string and @import("helpers.zig").isOneOf(f.name.text, &.{ "from", "over", "len", "bytes", "clone" })) or (t.isLanes() and c.table.findBuiltin(t, f.name.text) != null)) {
        const fix = "declare a function that calls it, and pass that one";
        try c.report(f.name.start, "not-built", try c.print("`{s}` as a value is not built yet: the compiler provides it for calls only", .{c.source(e)}), fix);
        return c.err_expr;
    };
    // `f64.parse` and `u8.checked` without their parentheses.
    if (primitive) |t| if (t.isNumber()) {
        const parse = std.mem.eql(u8, f.name.text, "parse");
        const radix = t.isInt() and !t.isSigned() and @import("helpers.zig").isOneOf(f.name.text, &.{ "parse_hex", "parse_octal" });
        const wrap = std.mem.eql(u8, f.name.text, "wrap");
        const checked = std.mem.eql(u8, f.name.text, "checked") and (t.isInt() or t == .f32);
        if (parse or radix or checked or (wrap and t.isInt())) {
            const written = c.source(e);
            try c.report(e.start, "not-a-value", try c.print("`{s}` is a function of the type, which is called", .{written}), try c.print("call it, as in `{s}({s})`, with {s}", .{ written, if (parse or radix) "text" else "n", if (parse or radix) "the text a `String`" else if (wrap) "the integer to convert" else "the number to convert" }));
            return c.err_expr;
        }
        // `f64.to_bits` and `f64.from_bits`; and `u64.bits` and `f64.bits`, named by the type made.
        const to = std.mem.eql(u8, f.name.text, "to_bits");
        if (t.isFloat() and (to or std.mem.eql(u8, f.name.text, "from_bits"))) {
            const written = c.source(e);
            const x = if (to) "x" else "n";
            try c.report(e.start, "not-a-value", try c.print("`{s}` is a function of the type, which is called", .{written}), try c.print("call it, as in `{s}({s})`, with `{s}` the `{s}` whose bits it {s}", .{ written, x, x, @tagName(if (to) t else t.bitsPair().?), if (to) "gives" else "takes" }));
            return c.err_expr;
        }
        if (std.mem.eql(u8, f.name.text, "bits")) if (t.bitsPair()) |p| {
            const float = if (t.isFloat()) t else p;
            const call = try c.print("{s}.{s}", .{ @tagName(float), if (t.isFloat()) "from_bits(n)" else "to_bits(x)" });
            try c.report(f.name.start, "unknown-function", try c.print("`{s}` has no `bits`: a float's bits are read and made on its type, as `{s}.to_bits(x)` and `{s}.from_bits(n)`", .{ object.kind.name, @tagName(float), @tagName(float) }), try c.print("call `{s}`, with `{s}` {f}", .{ call, if (t.isFloat()) "n" else "x", diag.an(@tagName(p)) }));
            return c.err_expr;
        };
        // Rust's `u64::BITS`: the width is a number, and no constant.
        if (t.isInt() and std.mem.eql(u8, f.name.text, "BITS")) {
            const width = try c.print("{d}", .{t.bits()});
            try c.reportEdit(f.name.start, "type-constant", try c.print("`{s}` has no constant `BITS`: its width is the number `{s}`", .{ object.kind.name, width }), .of(e, width));
            return c.err_expr;
        }
    };
    if (try c.typeNamed(object)) |ty| {
        if (ty == .err) return c.err_expr;
        if (ty == .string and !f.colons and f.arrow == null) {
            if (@import("calls.zig").stdOnBuiltin(c, ty, f.name.text)) |i| return c.funcValue(e, i, ty);
        }
        const s = ty.namedIndex() orelse {
            try c.report(object.start, "not-a-value", try c.print("`{s}` is a type, and it has no `{s}` member", .{ try c.tn(ty), f.name.text }), "use a value of the type, or write the name of a member it has");
            return c.err_expr;
        };
        const info = c.table.typeAt(s).*;
        if (info.variant(f.name.text)) |v| {
            const r = info.variantRecord(v);
            if (r.fields.len == 0) return c.new(Type.ofNamed(s), .{ .variant = .{ .index = v } });
            try c.report(object.start, "variant-fields", try c.print("`{s}` has fields, so a value of it is a literal that gives each one", .{try c.named(r)}), try c.print("write `{s}`", .{try c.literalOf(r)}));
            return c.err_expr;
        }
        if (c.table.findAttached(s, f.name.text)) |i| {
            return c.funcValue(e, i, ty);
        } else if (try requiredOfType(c, s, object, f.name, true)) {
            return c.err_expr;
        } else if (try habits.math.geometryField(c, s, e, true)) {
            return c.err_expr;
        } else if (info.isEnum()) {
            _ = try c.variantOf(s, f.name, .bare);
        } else {
            try c.report(object.start, "not-a-value", try c.print("`{s}` is a type, and a type has no field values", .{try c.named(c.table.typeAt(s).*)}), try c.print("read `{s}` from a value of the type, as in `p.{s}`", .{ f.name.text, f.name.text }));
        }
        return c.err_expr;
    }
    if (try c.streamFieldHabit(e)) return c.err_expr;
    if (try c.environFieldHabit(e)) return c.err_expr;
    if (try c.moduleDotName(e)) return c.err_expr;
    // `x.error` is the error of a `T!E`, a `?E`.
    const is_error = std.mem.eql(u8, f.name.text, "error");
    // The outermost read of a field of a local uses only that part of it.
    const outermost = c.ownership.reading == null;
    defer if (outermost) {
        c.ownership.reading = null;
    };
    if (outermost) {
        var names: std.ArrayList([]const u8) = .empty;
        var root = e;
        while (root.kind == .field) {
            try names.append(c.arena, root.kind.field.name.text);
            root = stripParens(root.kind.field.object);
        }
        std.mem.reverse([]const u8, names.items);
        if (root.kind == .name) c.ownership.reading = names.items;
    }
    const value = try c.exprAny(f.object, null);
    if (value.type == .err) return c.err_expr;
    // Rust's `f(x).await`, a guard's `m.lock` and `cmd.spawn`, on a type with no field so
    // named.
    switch (try @import("habits/concurrency.zig").fieldWord(c, e, value.type)) {
        .none => {},
        .object => return value,
        .err => return c.err_expr,
    }
    // `testing::expect(r.error == e)` of a result drops a value nowhere where `e` isn't
    // null: the check fails on one. `check` of `std::testing`'s module tests `e` after.
    const passed = value.kind == .call and c.expect.error_tested == e and value.type.isUnion();
    if (passed) c.expect.passed = .{ .object = f.object, .value = value };
    // `testing::expect(r.error == null)` in a test file drops one held only for its drop at
    // once (`expect.probe`).
    const probed = c.expect.probe == e and value.type.isUnion() and c.heldOnly(value.type.unionValue());
    if (value.kind == .call and !passed and (try c.readUsedUp(f.object, value.type, f.name.text) or (!probed and try c.dropsMarked(f.object, value.kind.call, f.name.text)))) return c.err_expr;
    if (value.type.isUnion()) {
        if (is_error) return c.narrow(e, try c.new(value.type.unionError().optional(), .{ .error_of = value }));
        try c.resultUse(f.object, value.type);
        return c.err_expr;
    }
    if (value.type.namedIndex()) |s| {
        const before = c.diags.items.items.len;
        if (try variantMember(c, s, f.object, f.name, c.inBorrowedPlace(e))) |member| {
            const t = c.table.typeAt(s).variantRecord(member.arm.index).fields[member.index].type;
            return c.narrow(e, try c.new(t, .{ .field = .{ .object = value, .index = member.index, .arm = member.arm } }));
        }
        if (c.diags.items.items.len != before) return c.err_expr;
    }
    if (is_error) {
        try c.noError(f.object, value.type, f.name);
        return c.err_expr;
    }
    if (!f.colons and f.arrow == null and value.kind == .payload and std.mem.eql(u8, f.name.text, "value") and c.table.list.pointee(value.type) == null) {
        // Do not replace a real field of a narrowed value. Variant fields were checked
        // above; C field lookup also handles macros that aren't in the field table yet.
        const has_member = if (value.type.namedIndex()) |s| blk: {
            const info = c.table.typeAt(s).*;
            break :blk info.c_record != null or info.field(f.name.text) != null or
                c.table.findAttached(s, f.name.text) != null;
        } else false;
        if (!has_member) {
            const object_text = c.source(f.object);
            try c.reportEdit(f.name.start, "already-narrowed", try c.print("`{s}` is already narrowed to `{s}` here: no `.value` is needed to unwrap it", .{ object_text, try c.tn(value.type) }), .of(e, object_text));
            return c.err_expr;
        }
    }
    if (try c.pointerField(e, value.type, false)) {
        through_pointer.* = true;
        return c.err_expr;
    }
    const s = try structOf(c, f.object, value.type, f.name) orelse return c.err_expr;
    const k = try fieldOf(c, s, e, false) orelse return c.err_expr;
    const t = c.table.typeAt(s).fields[k].type;
    if (t == .err) return c.err_expr;
    return c.narrow(e, try c.new(t, .{ .field = .{ .object = value, .index = k } }));
}

/// A readable method that can be called with no arguments other than the receiver.
fn missingMethodParens(c: *Checker, s: u32, name: []const u8) bool {
    const i = c.table.findAttached(s, name) orelse return false;
    const sig = c.table.sigAt(i).*;
    if (!sig.on_value or sig.params.len != 1 or sig.params[0].mut or sig.params[0].own or
        sig.iterator or sig.ret == null or sig.ret == .err or sig.drops() or sig.type_params.len != sig.owner_type_params or
        functions.internalCapabilityMethod(c, sig) != null or !c.reaches(i)) return false;
    // Without trying the call, don't promise that parentheses satisfy a method's extra bounds.
    for (sig.type_params) |param| {
        const info = c.table.typeAt(param.namedIndex().?).*;
        if (info.constraints.len != 0 or info.std_ifaces.count() != 0 or info.numeric.count() != 0 or info.lanes != null or info.is_error) return false;
    }
    return true;
}

/// Checks `e`, an array literal, where `want` is the type the context asks for, if any.
/// An array, whose length the literal must have, a slice, or an optional of either,
/// gives the type of the items; else the first item whose own value gives one does, and
/// a number literal or `null` takes it, as an operand of an operator does, so these are
/// checked last. Each item goes into the array as a field's value goes into a struct
/// literal: an owner moves in, and a view doesn't compile.
pub fn arrayLit(c: *Checker, e: *const ast.Expr, want: ?Type) !*C.Expr {
    return arrayLitOf(c, e, want, .owned);
}

const Parts = union(enum) { owned, call, loop: LiteralLoop };

/// The array a read-only loop walks directly. Like a read-only call, it borrows
/// the parts, but keeps them borrowed until the loop ends.
pub fn loopArrayLiteral(c: *Checker, e: *const ast.Expr, loop: LiteralLoop) !*C.Expr {
    return arrayLitOf(c, e, try c.literalDefault(e), .{ .loop = loop });
}

/// `e`, a literal given where a read-only parameter takes it, or called on with `.`,
/// checked where `want` is taken, when the call borrows what it is made of: an array literal's items,
/// a struct's or a variant's literal's
/// fields, as it borrows a name. Nothing moves in, a view is a part as an owner is,
/// and the literal owns none of its parts: a place is read where it lies, and a new value
/// is dropped at the end of the statement, as a call's argument is. A literal that is a
/// part of it is borrowed so too. The literal of a type that implements `std::Cleanup`, whose
/// `cleanup` runs once, or that has an `indirect` field (see `fieldsBorrowable`) is checked as
/// anywhere, and owns its parts. Null for any other value. The caller doesn't give one
/// to a task (see `concurrency.CheckerState.call`), which outlives the statement.
pub fn borrowedLiteral(c: *Checker, e: *const ast.Expr, want: ?Type) error{OutOfMemory}!?*C.Expr {
    return literalWithParts(c, e, want, .call);
}

fn literalWithParts(c: *Checker, e: *const ast.Expr, want: ?Type, parts: Parts) error{OutOfMemory}!?*C.Expr {
    const inner = stripParens(e);
    const mark = c.views.borrowed_log.items.len;
    const v = switch (inner.kind) {
        .array_lit => try arrayLitOf(c, inner, want, parts),
        .struct_lit => try structLitOf(c, inner, parts),
        else => return null,
    };
    if (c.views.borrowed.getPtr(inner)) |l| l.mark = mark;
    return v;
}

/// For `e`, a literal whose `parts` the call borrows, checked to `values` (see `borrowedLiteral`): records
/// what it is a view of, which the call holds while it runs. That is each place a part
/// lies in, and where the literal holds something in place (`in_place`), as an array holds
/// its items, itself, a value nothing names, as a view of it lies in it. Else, as a
/// struct of `String`s, which C holds a view of as a copy, it is what its parts lie in:
/// a literal's bytes and a value nothing names too.
fn borrowedWithin(c: *Checker, e: *const ast.Expr, parts: []const *ast.Expr, values: []const *C.Expr, in_place: bool) !void {
    var ws: std.ArrayList(Within) = .empty;
    for (parts, values) |x, v| {
        if (copiedView(c, v.type)) continue;
        // A literal's bytes outlive the literal, and a value nothing names ends with it,
        // so only a place says more than the literal itself does.
        for (try c.withinOf(x)) |w| if (!in_place or w == .place) {
            for (ws.items) |o| {
                if (sameWithin(o, w)) break;
            } else try ws.append(c.arena, w);
        };
    }
    if (in_place) try ws.append(c.arena, .{ .temp = c.source(e) });
    if (ws.items.len > 0) try c.views.within.put(c.arena, e, ws.items);
    try c.views.borrowed.put(c.arena, e, .{ .parts = values, .mark = c.views.borrowed_log.items.len });
}

/// `x`, a part of a literal whose parts the call borrows (`borrowed`), or of one that owns
/// them, checked where `want` is taken: a borrowed part that is a literal borrows its own parts too, and any other value
/// is read as an argument for a parameter that borrows is, a `??` moving its sides into
/// its value, a new one, which the statement drops. Into one that owns them, it moves
/// to `sink`.
fn partOf(c: *Checker, x: *const ast.Expr, want: ?Type, sink: Sink, parts: Parts) !*C.Expr {
    var to = sink;
    if (parts != .owned) {
        if (ownMark(x)) |g| {
            const y = c.source(g.kind.give);
            try c.judge(g);
            try c.reportEdit(g.start, "own-param", try c.print("the {s} borrows this literal and what it is made of, so `{s}` is not given away: `own` stands only where a value is taken", .{ if (parts == .loop) "loop" else "call", y }), .{ .start = g.start, .end = g.end, .text = y, .lead = "remove `own`: " });
        }
        if (try literalWithParts(c, x, want, parts)) |v| return c.coerce(try c.wholeSlice(x, v, want), want);
        const inner = stripParens(x);
        if (inner.kind == .binary and inner.kind.binary.op == .default) return c.coalesce(inner, want, null);
        to.none = true;
    }
    const v = try c.moveValue(x, want, to);
    if (parts == .loop and v.type != .err and !copiedView(c, v.type)) try parts.loop.hold(c, x, v.type);
    return v;
}

fn arrayLitOf(c: *Checker, e: *const ast.Expr, want: ?Type, parts: Parts) !*C.Expr {
    const items = e.kind.array_lit;
    // The value of a `T!E`, or what an optional holds.
    const w: ?Type = if (want) |x| if (x.base().isUnion()) x.base().unionValue().base() else x.base() else null;
    if (w == .err) {
        for (items) |x| _ = try c.expr(x, .err);
        return c.err_expr;
    }
    var item: ?Type = null;
    var want_len: ?u64 = null;
    if (w) |x| if (c.table.list.arrayOf(x)) |a| {
        item = a.item;
        want_len = a.len;
    } else if (c.table.list.sliceItem(x)) |of| {
        item = of;
    } else if (x != .void and !c.isParam(x) and c.table.list.iface(x) == null) {
        // A type with no array in it: a type parameter or an interface takes any.
        const types = try c.arena.alloc(Type, items.len);
        for (items, types) |i, *t| t.* = (try c.expr(i, .err)).type;
        // A vector's lanes are loaded from an array, here the literal.
        if (x.isVector() and items.len == x.laneCount()) {
            try c.reportEdit(e.start, "type-mismatch", try c.print("expected {f}, found an array literal, `{s}`", .{ diag.an(try c.tn(x)), try c.text(e) }), .{ .start = e.start, .end = e.end, .text = try c.print("{s}.load({s})", .{ @tagName(x), c.source(e) }), .lead = "a vector of these lanes is loaded from the array: write " });
            return c.err_expr;
        }
        const ts = c.table.list;
        const container: ?[]const u8 = if (ts.listOf(x) != null) "list" else if (ts.mapOf(x) != null) "map" else if (ts.setOf(x) != null) "set" else null;
        if (items.len == 0) if (container) |kind| {
            try c.reportEdit(e.start, "type-mismatch", try c.print("expected {f}, found an array literal, `[]`", .{diag.an(try c.tn(x))}), .{ .start = e.start, .end = e.end, .text = try c.print("{s}.new()", .{try c.tn(x)}), .lead = try c.print("an empty {s} is made by `.new()`, which allocates nothing: write ", .{kind}) });
            return c.err_expr;
        };
        const fix = if (ts.listOf(x) != null)
            try c.print("a list of items is made by `from`: `{s}.from({s})`", .{ try c.tn(x), try takenItems(c, items, types) })
        else
            try c.print("write {f}, as in `{s}`", .{ diag.an(try c.tn(x)), try c.valueExample(x) });
        try c.report(e.start, "type-mismatch", try c.print("expected {f}, found an array literal, `{s}`", .{ diag.an(try c.tn(x)), try c.text(e) }), fix);
        return c.err_expr;
    };
    const values = try c.arena.alloc(*C.Expr, items.len);
    var ok = true;
    // The items whose own value gives a type, then those that take one.
    for ([_]bool{ false, true }) |last| for (items, values) |x, *v| {
        if (takesType(x) != last) continue;
        if (last and item == null) {
            v.* = c.err_expr;
            continue;
        }
        const before = c.diags.items.items.len;
        const value = try partOf(c, x, item, .{ .into = "into the array", .span = .{ x.start, x.end } }, parts);
        v.* = value;
        // A view has had its error, as `view-store`.
        if (value.type == .err or c.diags.items.items.len > before) {
            ok = false;
            continue;
        }
        const t = item orelse blk: {
            if (!try arrayItemOk(c, x, value.type)) {
                ok = false;
                item = .err;
                continue;
            }
            item = value.type;
            break :blk value.type;
        };
        if (t == .err) continue;
        const coerced = try c.coerce(value, t);
        v.* = coerced;
        if (coerced.type == t) continue;
        ok = false;
        const fix = if (converts(value.type, t))
            try c.print("{s}, as in `{s}`", .{ convertVerb(x, "it"), try c.converted(t, x) })
        else
            try c.print("give {f}; the items of an array are of one type", .{diag.an(try c.tn(t))});
        try c.report(x.start, "type-mismatch", try c.print("the items of `{s}` are {f}, but this is {f}", .{ try c.text(e), diag.an(try c.tn(t)), diag.an(try c.tn(value.type)) }), fix);
    };
    if (!ok) return c.err_expr;
    if (item == null) {
        // Every item is a number literal or `null`, or there are none.
        if (items.len == 0) {
            try c.report(e.start, "untyped-literal", "an empty array literal, `[]`, needs the type of its items from where it goes", "write the type where it goes, as in `let xs: [0]u32 = []`; an empty list is `List<u32>.new()`");
        } else {
            try c.report(e.start, "untyped-literal", try c.print("the items of `{s}` need a type here", .{try c.text(e)}), try c.print("give the literal its type: `{s}({s})`", .{ try arrayExample(c.arena, e), try c.text(e) }));
            if (parts == .loop) if (parts.loop.untyped) |u| {
                u.* = c.diags.items.items.len - 1;
            };
        }
        return c.err_expr;
    }
    if (item.? == .err) return c.err_expr;
    if (want_len) |n| if (n != items.len) {
        const t = try c.tn(try c.table.list.array(n, item.?));
        try c.report(e.start, "array-length", try c.print("{f} is wanted here, and this literal has {d} item{s}", .{ diag.an(t), items.len, if (items.len == 1) "" else "s" }), try c.print("give {d} item{s}; {d} of one value is `{s}.filled(x)`", .{ n, if (n == 1) "" else "s", n, t }));
        return c.err_expr;
    };
    const t = try c.table.list.array(items.len, item.?);
    if (parts == .owned) {
        const v = try c.new(t, .{ .array_lit = values });
        // `[]` is a constant, as `""` is: a view of it lies in static storage, never in
        // the frame, so a function returns one as it returns a literal (`withinOf`).
        v.constant_array = items.len == 0;
        return v;
    }
    try borrowedWithin(c, e, items, values, true);
    return c.new(t, .{ .borrowed_items = values });
}

/// Whether an array can hold items of type `t`, the type of `x`, its first item to give
/// one: not a slice, as for a field (provisional; design/memory.md, Arrays and slices), nor an interface
/// value, nor `void`. Reports any other.
fn arrayItemOk(c: *Checker, x: *const ast.Expr, t: Type) !bool {
    if (t == .void) {
        try c.report(x.start, "no-value", try c.print("`{s}` gives no value, so it can't be an item of an array", .{try c.text(x)}), "call it on a line of its own, before the literal");
        return false;
    }
    if (c.table.list.sliceIn(t)) |of| {
        try c.report(x.start, "view-place", try c.print("`{s}` is a slice, `{s}`, and an array can't hold slices: a slice is a view of items another value holds, and an array holds what it owns", .{ try c.text(x), try c.tn(t) }), try c.print("hold the items' owners: give each `.clone()`, a `List<{s}>`", .{try c.tn(of)}));
        return false;
    }
    if (c.table.list.iface(t) != null) {
        try c.report(x.start, "interface-place", try c.print("`{s}` is {f}, an interface value, which only a parameter holds, so it can't be an item of an array", .{ try c.text(x), diag.an(try c.tn(t)) }), "hold values of the type that implements it, or of an enum with a variant for each such type");
        return false;
    }
    return true;
}

/// Checks `T.name(args)` on an array type `t`, written `object`: `filled(x)`, which
/// borrows `x` and gives an array of its copies, a clone each for a type that isn't
/// plain data. Nothing else is called on the type.
pub fn arrayTypeCall(c: *Checker, e: *const ast.Expr, t: Type) !?Method {
    const call = e.kind.method_call;
    const x = c.source(call.object);
    const item = c.table.list.arrayOf(t).?.item;
    if (try @import("habits/byte_order.zig").arrayTypeCall(c, e, t)) return null;
    if (!std.mem.eql(u8, call.name.text, "filled")) {
        for (call.args) |a| try c.argAlone(a);
        try c.report(call.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: an array is made by a literal, as `[a, b]`, or of one value, by `{s}.filled(x)`", .{ x, call.name.text, x }), try c.print("write `{s}.filled({s})`", .{ x, try c.valueExample(item) }));
        return null;
    }
    if (call.arrow or call.args.len != 1) {
        for (call.args) |a| try c.argAlone(a);
        try c.reportFix(call.name.start, if (call.arrow) "extra-arrow" else "argument-count", try c.print("`{s}.filled` takes one value, the item, which it copies into each place", .{x}), try c.fixIf(call.args.len > 0, .of(e, try c.print("{s}.filled({s})", .{ x, if (call.args.len > 0) c.source(call.args[0]) else try c.valueExample(item) }))));
        return null;
    }
    const arg = call.args[0];
    const v = try c.coerce(try c.expr(arg, item), item);
    if (v.type == .err) return null;
    if (v.type != item) {
        try c.report(arg.start, "type-mismatch", try c.print("`{s}.filled` takes {f}, but `{s}` is {f}", .{ x, diag.an(try c.tn(item)), c.source(arg), diag.an(try c.tn(v.type)) }), try c.print("give {f}, as in `{s}.filled({s})`", .{ diag.an(try c.tn(item)), x, try c.valueExample(item) }));
        return null;
    }
    if (c.table.list.cloneBlocker(item, &.{})) |u| {
        const operation = try c.print("`{s}.filled`", .{x});
        if (try cloneNeed(c, call.name.start, item, u, operation, false)) return null;
        const why = if (try @import("interfaces.zig").lackText(c.diags, c.table.list, item, .clone, c.src)) |text| try c.print(": {s}", .{text}) else "";
        try c.report(call.name.start, "no-clone", try c.print("{s} copies {f}, which has no `clone`{s}", .{ operation, diag.an(try c.tn(item)), why }), "give a value that has `clone`, or build the array with a literal that moves a separate value into each place");
        return null;
    }
    return .{ .value = try c.new(t, .{ .array_filled = .{ .value = v, .loc = c.loc(call.name.start) } }) };
}

/// `receiver`, a `List`, as a slice of all its items, for `name`, a function a
/// slice has and a list hasn't: the functions that read are a slice's alone, so a list
/// reads as an array and a slice do (design/collections.md, The standard library). Null for any other value or
/// name.
pub fn listAsSlice(c: *Checker, receiver: *C.Expr, name: []const u8) !?*C.Expr {
    const t = receiver.type;
    const l = c.table.list.listOf(t) orelse return null;
    if (c.table.list.isSlice(t) or c.table.findAttached(t.namedIndex().?, name) != null) return null;
    const slice = try c.table.list.slice(l.item);
    if (c.table.findAttached(slice.namedIndex().?, name) == null) return null;
    return try c.new(slice, .{ .as_slice = receiver });
}

/// Checks `e`, a call of `name` on `receiver`, an array: one of a slice's, on the array borrowed
/// as a slice of all its items, so an array reads as a list does. Null after an error.
pub fn arrayReceiver(c: *Checker, e: *const ast.Expr, receiver: *C.Expr) !?*C.Expr {
    const call = e.kind.method_call;
    const name = call.name.text;
    const a = c.table.list.arrayOf(receiver.type).?;
    const slice = try c.table.list.slice(a.item);
    if (c.table.findAttached(slice.namedIndex().?, name) != null) return try c.new(slice, .{ .array_slice = receiver });
    if (try containers.copyFrom(c, e, receiver.type)) return null;
    const types = try c.arena.alloc(Type, call.args.len);
    for (call.args, types) |arg, *t| t.* = try c.argAloneType(arg);
    const x = c.source(call.object);
    const array_habits = [_]Habit{
        .{ .names = &.{ "length", "size", "count" }, .fix = "the number of items is `{s}.len()`" },
        .{ .names = &.{ "at", "item" }, .fix = "item `i` is `{s}[i]`, which panics past the end; `{s}.get(i)` gives an optional, null past the end" },
        .{ .names = &.{ "is_empty", "empty" }, .fix = "write `{s}.len() == 0`", .code = "{s}.len() == 0" },
        .{ .names = &.{ "push", "pop", "append", "add", "insert", "remove", "extend", "clear", "truncate", "insert_at", "remove_at", "keep_where", "retain" }, .fix = "an array holds a fixed number of items, so it can't grow or shrink: hold them in a `List`, or change an item in place, as `{s}[i] = x`" },
        .{ .names = &.{ "to_vec", "to_list", "to_owned", "collect" }, .fix = "a list of a clone of each item is `{s}[0..].clone()`" },
        .{ .names = &.{ "slice", "sub", "subslice", "range" }, .fix = "a part of it is `{s}[a..<b]`" },
    };
    const fix: Checker.Fix = if (std.mem.eql(u8, name, "fill") or std.mem.eql(u8, name, "filled"))
        .{ .text = try c.print("an array of one value is `{s}.filled(x)`, called on its type", .{try c.tn(receiver.type)}) }
    else if (containers.isSearch(name))
        try containers.searchFix(c, x, name, e, call.args, types, a.item)
    else
        try containers.sliceHabit(c, slice.namedIndex().?, x, name, e, receiver.type) orelse try c.habitFix(&array_habits, slice.namedIndex().?, x, name, e) orelse .{ .text = try c.print("an array is called on as a slice of all its items: {s}", .{try attachedList(c, slice.namedIndex().?, name, false)}) };
    try c.reportFix(call.name.start, "unknown-function", try c.print("`{s}` is {f}, an array, which has no function `{s}`", .{ x, diag.an(try c.tn(receiver.type)), name }), fix);
    return null;
}

/// What makes a value of struct `s`, whose fields this body can't see (`hidden`), so a
/// literal of it doesn't compile here: the fix of that literal and of a call of the type,
/// as `List<u32>{ … }` and `List<u32>()`.
pub fn madeByFix(c: *Checker, s: u32) ![]const u8 {
    const info = c.table.typeAt(s).*;
    const ty = Type.ofNamed(s);
    if (c.isHandle(s)) return "put the value in a handle map with `let h = m->add(x)`, which gives its handle";
    const has_new = if (c.table.findAttached(s, "new")) |i| c.reaches(i) else false;
    if (ofDep(info.src)) return if (has_new) c.print("make it with `{s}.new(…)`", .{try c.named(info)}) else attachedList(c, s, "", true);
    if (info.src.in_std) {
        return if (c.table.list.mutexOf(ty) != null) c.print("write `{s}.new(value)`, which moves the value in", .{try c.named(info)}) else if (has_new) c.print("write `{s}.new()`", .{try c.named(info)}) else if (c.isStdType(ty, "std::Instant")) "only a clock gives one: write `time::monotonic(io)`" else if (c.isStdType(ty, "std::Timestamp")) "the calendar's clock gives one, `time::now(io)`, and Unix seconds make one, `std::Timestamp.from_unix_seconds(n)`" else if (c.isStdType(ty, "std::Duration")) "write a span literal, as `5s` or `250ms`, or `i64(n) * 1ms` for a count in a variable" else attachedList(c, s, "", true);
    }
    const field = info.fields[firstHidden(info)];
    const pub_fix = try c.print("write `pub` before `{s}`, at {s}:{d}", .{ field.name, info.src.name, info.src.lineCol(field.start).line });
    return if (has_new) c.print("make it with `{s}.new(…)`; or {s}", .{ try c.named(info), pub_fix }) else c.print("{s}; or make it with a function of `{s}`", .{ pub_fix, try c.named(info) });
}

/// The index of the first field of `info` with no `pub`, of a struct that has one.
fn firstHidden(info: TypeInfo) usize {
    return for (info.fields, 0..) |f, k| {
        if (!f.public) break k;
    } else unreachable;
}

/// Checks `Name{ field: value, … }`, a struct's literal, or `Name.Variant{ … }`, a
/// variant's, which follows the same rules (see `literalFields`).
pub fn structLit(c: *Checker, e: *const ast.Expr) !*C.Expr {
    return structLitOf(c, e, .owned);
}

/// Whether a call may borrow the fields of a literal of `info`, whose fields are `r`'s (see
/// `borrowedLiteral`): not where the type implements `std::Cleanup`, whose `cleanup` must run
/// once, nor where a field is `indirect`, which the literal moves to the heap.
pub fn fieldsBorrowable(info: TypeInfo, r: Record) bool {
    if (info.drops) return false;
    for (r.fields) |f| if (f.indirect) return false;
    return true;
}

fn structLitOf(c: *Checker, e: *const ast.Expr, parts: Parts) !*C.Expr {
    const lit = e.kind.struct_lit;
    const ty = try c.resolveType(lit.type_name);
    if (ty.namedIndex()) |s| if (c.table.typeAt(s).c_record != null) {
        for (lit.fields) |f| _ = try c.expr(f.value, .err);
        return @import("c_structs.zig").literal(c, e, ty);
    };
    if (ty.namedIndex()) |s| if (c.table.typeAt(s).param) {
        for (lit.fields) |f| _ = try c.expr(f.value, .err);
        try c.report(lit.type_name.start, "type-parameter", try c.print("`{s}` is a type parameter, so it has no literal: it may be any type, and a body only gets a value of it from somewhere else", .{lit.type_name.text}), try c.print("take the value as a parameter, as in `x: own {s}`", .{lit.type_name.text}));
        return c.err_expr;
    };
    if (ty.namedIndex()) |s| if (c.hidden(s)) {
        for (lit.fields) |f| _ = try c.expr(f.value, .err);
        const info = c.table.typeAt(s).*;
        const fix = if (c.sig == null and c.table.consts.stack.items.len != 0)
            if (info.src.in_std or ofDep(info.src))
                try c.print("use a public constant of that type, or build the value in a function: {s}", .{try madeByFix(c, s)})
            else
                try c.print("declare the constant in `{s}`, where the literal can see the fields, and give the constant `pub` to use it here", .{moduleName(info.src)})
        else
            try madeByFix(c, s);
        const message = if (c.isHandle(s))
            try c.print("`{s}` is the handle of a value in a `std::HandleMap`, which only the handle map makes, so it has no literal here", .{try c.named(info)})
        else if (ofDep(info.src))
            try c.print("`{s}` has a field with no `pub`, which only its own module, `{s}`, sees, so a literal of it compiles only there: it is made by a function of its own", .{ try c.named(info), moduleName(info.src) })
        else if (info.src.in_std)
            try c.print("`{s}` is a type of `std`, whose fields have no `pub`, so only `std` sees them, and it has no {s}", .{ try c.named(info), if (c.isStdType(ty, "std::Duration")) "struct literal here: a span literal makes one" else "literal here: it is made by a function of its own" })
        else
            try c.print("`{s}` has a field with no `pub`, `{s}`, which only its own module, `{s}`, sees, so a literal of it compiles only there", .{ try c.named(info), info.fields[firstHidden(info)].name, moduleName(info.src) });
        try c.report(lit.type_name.start, "private-field", message, fix);
        return c.err_expr;
    };
    if (c.table.list.iface(ty) != null) {
        for (lit.fields) |f| _ = try c.expr(f.value, .err);
        try c.report(lit.type_name.start, "interface-literal", try c.print("`{s}` is an interface, which has no literal: a value of it is a value of a type that implements it, borrowed where `{s}` is taken", .{ lit.type_name.text, lit.type_name.text }), try c.print("write a literal of a struct that implements `{s}`, and pass it where `{s}` is taken", .{ lit.type_name.text, lit.type_name.text }));
        return c.err_expr;
    }
    if (ty.namedIndex()) |s| if (c.table.typeAt(s).isEnum() or lit.variant != null) {
        const info = c.table.typeAt(s).*;
        const name = lit.type_name.text;
        if (info.isEnum()) if (lit.variant) |v| if (info.variant(v.text)) |x| {
            const r = info.variantRecord(x);
            if (r.fields.len > 0) {
                const use = if (fieldsBorrowable(info, r)) parts else .owned;
                const values = try literalFields(c, e, lit, ty, r, "a variant's literal", false, use) orelse return c.err_expr;
                if (use != .owned) try borrowStructFields(c, e, r, values, !viewCopiesIn(c.table.types(), ty));
                return c.new(ty, .{ .variant = .{ .index = x, .fields = values, .loc = c.loc(e.start), .borrowed = use != .owned } });
            }
        };
        for (lit.fields) |f| _ = try c.expr(f.value, .err);
        if (!info.isEnum()) {
            try c.report(lit.variant.?.start, "not-a-struct", try c.print("`{s}` is a struct, which has no variants", .{name}), try c.print("write its literal, as in `{s}`", .{try c.literalExample(ty)}));
        } else if (lit.variant) |v| {
            if (try c.variantOf(s, v, .{ .literal = lit }) != null) try c.reportEdit(lit.type_name.start, "enum-literal", try c.print("`{s}.{s}` has no fields, so it is written without braces", .{ name, v.text }), .of(e, try c.print("{s}.{s}", .{ name, v.text })));
        } else {
            try c.report(lit.type_name.start, "enum-literal", try c.print("`{s}` is an enum, so a value of it is one of its variants, not a literal", .{name}), try c.print("write a variant, as in `{s}`", .{try c.literalExample(ty)}));
        }
        return c.err_expr;
    };
    const s = ty.namedIndex() orelse {
        for (lit.fields) |f| _ = try c.expr(f.value, .err);
        if (ty != .err) try c.report(lit.type_name.start, "not-a-struct", try c.print("`{s}` is not a struct, so it has no literal", .{lit.type_name.text}), "write a number literal");
        return c.err_expr;
    };
    const errors = c.diags.items.items.len;
    const r = c.table.typeAt(s).record();
    const use = if (fieldsBorrowable(c.table.typeAt(s).*, r)) parts else .owned;
    const copies = viewCopiesIn(c.table.types(), ty);
    const values = try literalFields(c, e, lit, ty, r, "a struct literal", copies, use) orelse return c.err_expr;
    if (use != .owned) {
        try borrowStructFields(c, e, r, values, !copies);
        return c.new(ty, .{ .struct_lit = .{ .fields = values, .loc = c.loc(e.start), .borrowed = true } });
    }
    const view = try c.literalView(e, ty, values, c.erredSince(errors));
    return c.new(ty, .{ .struct_lit = .{ .fields = values, .loc = c.loc(e.start), .view = view } });
}

/// Defaults have no source place to borrow from. Track only the explicit fields.
fn borrowStructFields(c: *Checker, e: *const ast.Expr, r: Record, values: []const *C.Expr, in_place: bool) !void {
    const fields = e.kind.struct_lit.fields;
    const parts = try c.arena.alloc(*ast.Expr, fields.len);
    for (fields, parts) |f, *o| o.* = f.value;
    if (fields.len == values.len) return borrowedWithin(c, e, parts, values, in_place);
    const written = try c.arena.alloc(*C.Expr, fields.len);
    for (fields, written) |f, *v| v.* = values[r.field(f.name.text).?];
    try borrowedWithin(c, e, parts, written, in_place);
}

fn removeRest(c: *Checker, e: *const ast.Expr, lit: ast.StructLit) !void {
    const at = lit.rest.?;
    const end = at + 2;
    const before = if (lit.fields.len == 0) lit.open + 1 else lit.fields[lit.fields.len - 1].value.end;
    const close = e.end - 1;
    const gap = c.src.text[before..at];
    const tail = c.src.text[end..close];
    var pieces: std.ArrayList(diag.Piece) = .empty;
    const plain = std.mem.trim(u8, gap, ", \r\n\t").len == 0 and std.mem.trim(u8, tail, ", \r\n\t").len == 0;
    if (plain and (lit.fields.len == 0 or std.mem.indexOfScalar(u8, gap, '\n') == null)) {
        try pieces.append(c.arena, .{ .start = before, .end = close, .text = if (lit.fields.len == 0) "" else " " });
    } else if (plain and std.mem.indexOfScalar(u8, tail, '\n') != null) {
        const start = before + @as(u32, @intCast(std.mem.lastIndexOfScalar(u8, gap, '\n').?));
        const finish = end + @as(u32, @intCast(std.mem.indexOfScalar(u8, tail, '\n').?));
        try pieces.append(c.arena, .{ .start = start, .end = finish, .text = "" });
    } else {
        // Don't drop a comment with the marker.
        try pieces.append(c.arena, .{ .start = at, .end = end, .text = "" });
        if (lit.rest_comma != 0) try pieces.append(c.arena, .{ .start = lit.rest_comma, .end = lit.rest_comma + 1, .text = "" });
    }
    try c.reportFix(at, "redundant-defaults", "`..` has no omitted field default to fill", .{ .text = "remove `..`", .edit = pieces.items });
}

fn addRest(c: *Checker, e: *const ast.Expr, lit: ast.StructLit) !void {
    const close = e.end - 1;
    const last = lit.fields.len;
    const before = if (last == 0) lit.open + 1 else lit.fields[last - 1].value.end;
    const gap = c.src.text[before..close];
    const edit: diag.Piece = if (std.mem.lastIndexOfScalar(u8, gap, '\n')) |line| blk: {
        // A formatted multiline literal already has a comma after its last field.
        const indent = gap[line + 1 ..];
        break :blk .{ .start = close, .end = close, .text = try c.print("    ..\n{s}", .{indent}) };
    } else .{ .start = before, .end = before, .text = if (last == 0) " .. " else ", .." };
    try c.reportFix(lit.type_name.start, "missing-defaults", "this literal omits fields with defaults; taking them must be explicit", .{
        .text = "add `..` at the end of the literal, or give the omitted fields explicitly",
        .edit = try c.arena.dupe(diag.Piece, &.{edit}),
    });
}

/// The explicit fields in declaration order, and the marker only if a default is omitted.
fn literalWithDefaults(c: *Checker, lit: ast.StructLit, r: Record, values: []const ?*C.Expr) ![]const u8 {
    const written = try literalName(c, lit);
    const texts = try c.arena.alloc(?[]const u8, r.fields.len);
    for (texts, r.fields, values) |*x, field, v| x.* = if (v == null and field.default != null) null else for (lit.fields) |f| {
        if (std.mem.eql(u8, field.name, f.name.text)) break c.source(f.value);
    } else "…";
    return writeFieldsRest(c, written, r.fields, texts);
}

/// The fix of `lit`, a literal of `r` written out of the order of its declaration, whose
/// values, checked, are `values`, by field. Written in that order, it evaluates its values
/// in another: an edit where that means what the order written does. Where a value moves
/// or changes a local one written before it reads, as `re: own re` after
/// `skip: re.group("skip")`, the values written first are bound to locals on the lines
/// before, in the order written, and the literal gives the locals: an edit where they are
/// plain data and the lines before run the literal once, before any other call of its
/// statement (`math_habits.lineBefore`); else that in words, or the declaration in the
/// order written. Where the rest of the statement names what those values move or change
/// (`Order.namedBeside`), the lines before would change what it reads: the declaration
/// alone. Else words that ask whether the values may be evaluated in the new order.
fn fieldOrderFix(c: *Checker, e: *const ast.Expr, lit: ast.StructLit, r: Record, values: []const ?*C.Expr) !Checker.Fix {
    const written = try c.arena.alloc(*const ast.Expr, lit.fields.len);
    for (written, lit.fields) |*w, x| w.* = x.value;
    const taken = try c.arena.alloc(?usize, r.fields.len);
    for (taken, r.fields) |*t, field| t.* = for (lit.fields, 0..) |x, j| {
        if (std.mem.eql(u8, x.name.text, field.name)) break j;
    } else null;
    const literal = try literalWithDefaults(c, lit, r, values);
    const order = try exprs.Order.of(c, written, taken);
    const texts = try c.arena.alloc(?[]const u8, r.fields.len);
    for (texts, taken) |*x, t| x.* = if (t) |i| c.source(written[i]) else null;
    const clash = order.clash() orelse return keepComments(c, e, lit, r, taken, texts, try exprs.orderedFix(c, e, literal, written, taken, "a literal evaluates its values in the order written"));
    const labels = try c.arena.alloc([]const u8, lit.fields.len);
    for (labels, lit.fields) |*l, x| l.* = c.src.text[x.name.start..x.value.end];
    const why = try order.clashWords(c, clash, labels);
    // Each value bound, by field: the local as the literal gives it, and its `let`.
    const names = try c.arena.alloc(?[]const u8, r.fields.len);
    @memset(names, null);
    var bound: std.ArrayList([]const u8) = .empty;
    var binds: std.ArrayList([]const u8) = .empty;
    var lets: std.ArrayList(u8) = .empty;
    var plain = true;
    const first = try order.bound(c);
    for (first, 0..) |i, n| {
        const k = std.mem.indexOfScalar(?usize, taken, i).?;
        const t = values[k].?.type;
        plain = plain and !c.moves(t);
        const name = try c.freshAvoiding(r.fields[k].name, bound.items);
        try bound.append(c.arena, name);
        names[k] = if (c.moves(t)) try c.print("own {s}", .{name}) else name;
        const value = c.source(written[i]);
        const bind = try c.print("let {s} = {s}", .{ try typed_locals.typedName(c, name, t, value, e.start), value });
        try binds.append(c.arena, bind);
        try lets.print(c.arena, "{s}`{s}`", .{ if (n == 0) "" else if (n + 1 == first.len) " and " else ", ", bind });
    }
    for (texts, names) |*x, n| if (n) |name| {
        x.* = name;
    };
    const new = try writeFieldsRest(c, try literalName(c, lit), r.fields, texts);
    if (order.namedBeside(c, first, e)) return .{ .text = try c.print("declare the fields of `{s}` in the order written here: {s}, and the rest of the statement reads what they change, so a `let` on the line before would change what it reads", .{ try c.named(r), why }) };
    if (plain) if (math_habits.lineBefore(c, e)) |at| {
        var lines: std.ArrayList(u8) = .empty;
        for (binds.items) |b| try lines.print(c.arena, "{s}{s}\n", .{ at.indent, b });
        var edit: Checker.Edit = .of(e, new);
        edit.typed = true;
        edit.also = try c.arena.dupe(diag.Piece, &.{.{ .start = at.start, .end = at.start, .text = lines.items }});
        edit.note = try c.print(", with {s} on the lines before, so the values run in the order written: {s}", .{ lets.items, why });
        return keepComments(c, e, lit, r, taken, texts, try c.fixOf(edit));
    };
    return .{ .text = try c.print("bind the values written first to locals, in the order written, {s}, then write `{s}`; or declare the fields of `{s}` in the order written here: {s}", .{ lets.items, new, try c.named(r), why }), .typed = true };
}

/// `fix`, whose edit writes `lit` again in the order of `r`'s declaration with the values
/// `texts` gives, by field (`taken`: the field of `lit` each comes from), with the edit
/// keeping the comments written in `lit` outside its values, where there are any: one
/// field a line, each below the comments written above it and before the one that ended
/// its line, and the comments after the last field before the `..` or the `}`. Its words
/// show the literal on one line, and say so.
fn keepComments(c: *Checker, e: *const ast.Expr, lit: ast.StructLit, r: Record, taken: []const ?usize, texts: []const ?[]const u8, fix: Checker.Fix) !Checker.Fix {
    if (fix.edit.len == 0 or lit.fields.len == 0) return fix;
    const src = c.src.text;
    const n = lit.fields.len;
    // Gap `j` is what comes before field `j`, from the end of the one before or the
    // `{`, and gap `n` what comes after the last, to the `}`: commas, `..` and comments.
    const gaps = try c.arena.alloc([]const u8, n + 1);
    var commented = false;
    for (gaps, 0..) |*g, j| {
        const start = if (j == 0) lit.open + 1 else lit.fields[j - 1].value.end;
        const end = if (j == n) e.end - 1 else lit.fields[j].name.start;
        g.* = src[start..end];
        commented = commented or std.mem.indexOf(u8, g.*, "//") != null;
    }
    if (!commented) return fix;
    const line_start = if (std.mem.lastIndexOfScalar(u8, src[0..e.start], '\n')) |k| k + 1 else 0;
    var indent_end = line_start;
    while (indent_end < e.start and (src[indent_end] == ' ' or src[indent_end] == '\t')) indent_end += 1;
    const indent = src[line_start..indent_end];
    var out: std.ArrayList(u8) = .empty;
    try out.print(c.arena, "{s}{{\n", .{try literalName(c, lit)});
    var rest = false;
    for (r.fields, taken, texts) |field, t, text| {
        const value = text orelse {
            rest = true;
            continue;
        };
        const j = t.?;
        // A comment after the `{` on its line goes with the field written first.
        try commentLines(c, &out, gaps[j], j == 0, indent);
        try out.print(c.arena, "{s}    {s}: {s},", .{ indent, field.name, value });
        if (lineComment(gaps[j + 1])) |trail| try out.print(c.arena, "  {s}", .{trail});
        try out.append(c.arena, '\n');
    }
    try commentLines(c, &out, gaps[n], false, indent);
    if (rest) try out.print(c.arena, "{s}    ..\n", .{indent});
    try out.print(c.arena, "{s}}}", .{indent});
    const edit = try c.arena.dupe(diag.Piece, fix.edit);
    for (edit) |*p| if (p.start == e.start and p.end == e.end) {
        p.text = out.items;
    };
    return .{ .text = try c.print("{s}, one field a line, each comment with its field", .{fix.text}), .edit = edit, .typed = fix.typed, .kept = fix.kept };
}

/// The comment that ends the first line of `gap`, a gap between a literal's fields.
fn lineComment(gap: []const u8) ?[]const u8 {
    const line = gap[0 .. std.mem.indexOfScalar(u8, gap, '\n') orelse return null];
    const at = std.mem.indexOf(u8, line, "//") orelse return null;
    return std.mem.trimEnd(u8, line[at..], " \t\r");
}

/// The comments on the lines of `gap` after its first, or on all of them with `all`, each
/// on a line of its own, a field's indent past `indent`.
fn commentLines(c: *Checker, out: *std.ArrayList(u8), gap: []const u8, all: bool, indent: []const u8) !void {
    const first = if (all) 0 else (std.mem.indexOfScalar(u8, gap, '\n') orelse return) + 1;
    var lines = std.mem.splitScalar(u8, gap[first..], '\n');
    while (lines.next()) |line| if (std.mem.indexOf(u8, line, "//")) |at| {
        try out.print(c.arena, "{s}    {s}\n", .{ indent, std.mem.trimEnd(u8, line[at..], " \t\r") });
    };
}

/// The type of `lit` as written, with its variant: `Shape.Rect`.
fn literalName(c: *Checker, lit: ast.StructLit) ![]const u8 {
    return if (lit.variant) |v| try c.print("{s}.{s}", .{ lit.type_name.text, v.text }) else lit.type_name.text;
}

/// Checks the fields of a literal of `r`, `what` in a message. Every field is given
/// once, in the order of the declaration, which is the order the values are evaluated
/// in. `view`: the literal is of a struct that can be a view (see `Checker.literalView`).
/// Returns the values in that order, or null after an error. With `borrowed`, the call
/// borrows the literal's fields (see `borrowedLiteral`).
fn literalFields(c: *Checker, e: *const ast.Expr, lit: ast.StructLit, ty: Type, r: Record, what: []const u8, view: bool, parts: Parts) !?[]*C.Expr {
    const values = try c.arena.alloc(?*C.Expr, r.fields.len);
    @memset(values, null);
    var ok = true;
    for (lit.fields) |f| {
        const k = r.field(f.name.text) orelse {
            ok = false;
            if (!try @import("habits/net.zig").cookieField(c, ty, f.name))
                try c.report(f.name.start, "unknown-field", try c.print("`{s}` has no field `{s}`", .{ try c.named(r), f.name.text }), try fieldList(c, r));
            _ = try c.expr(f.value, .err);
            continue;
        };
        if (values[k] != null) {
            ok = false;
            try c.report(f.name.start, "repeated-field", try c.print("`{s}` is given twice in this literal", .{f.name.text}), "give each field once: remove one");
            _ = try c.expr(f.value, .err);
            continue;
        }
        const field = r.fields[k];
        // A view given a struct's field makes the literal a view (see `literalView`).
        const v = try partOf(c, f.value, field.type, .{ .into = try c.print("into `{s}.{s}`", .{ try c.named(r), f.name.text }), .span = .{ f.name.start, f.value.end }, .to = if (lit.variant == null) .field else .owner, .view = view }, parts);
        values[k] = v;
        if (v.type == .err or field.type == .err or v.type == field.type) continue;
        ok = false;
        if (v.type.isOptional() and v.type.item() == field.type and try c.notNarrowed(f.value, v.type)) continue;
        if (try c.voidBack(f.value, v.type, field.type)) continue;
        const wanted = (try written_types.typeAt(c, field.type, r.of.src, field.start)).withArticle();
        const actual = (try written_types.valueType(c, v)).withArticle();
        const message = try c.print("`{s}.{s}` is {f}, but this is {f}", .{ try c.named(r), f.name.text, wanted, actual });
        if (try c.defaultedFix(f.value, field.type) orelse try bytesAsString(c, f.value, v.type, field.type, true)) |fix| {
            try c.reportFix(f.value.start, "type-mismatch", message, fix);
            continue;
        }
        const fix = if (converts(v.type, field.type))
            try c.print("{s}, as in `{s}: {s}`", .{ convertVerb(f.value, "it"), f.name.text, try c.converted(field.type, f.value) })
        else if (field.type == .bool and v.type.isNumber())
            try c.print("compare it, as in `{s}: {s} != 0`", .{ f.name.text, try c.text(f.value) })
        else
            try c.print("give {f}; there is no conversion from `{s}`", .{ diag.an(try c.tn(field.type)), try c.tn(v.type) });
        try c.report(f.value.start, "type-mismatch", message, fix);
    }
    if (!ok) return null;

    var missing: std.ArrayList([]const u8) = .empty;
    var defaults: usize = 0;
    for (r.fields, values) |field, v| if (v == null) {
        if (field.default != null) defaults += 1 else try missing.append(c.arena, field.name);
    };
    if (missing.items.len > 0) {
        var names: std.ArrayList(u8) = .empty;
        for (missing.items, 0..) |m, k| try names.print(c.arena, "{s}`{s}`", .{ if (k == 0) "" else if (k + 1 == missing.items.len) " and " else ", ", m });
        const why = if (lit.rest != null or defaults != 0) "`..` only fills fields with declared defaults" else "a literal gives every field";
        try c.report(lit.type_name.start, "missing-field", try c.print("this `{s}` has no value for {s}: {s}", .{ try c.named(r), names.items, why }), try c.print("write `{s}`", .{try literalWithDefaults(c, lit, r, values)}));
        return null;
    }
    if (defaults > 0 and lit.rest == null) {
        try addRest(c, e, lit);
        return null;
    }
    if (defaults == 0 and lit.rest != null) {
        try removeRest(c, e, lit);
        return null;
    }
    var next: u32 = 0;
    for (lit.fields, 0..) |f, idx| {
        const k = r.field(f.name.text).?;
        if (if (defaults == 0) k != idx else k < next) {
            try c.reportFix(f.name.start, "field-order", try c.print("the fields of {s} are written in the order of the declaration, because they are evaluated in the order written", .{what}), try fieldOrderFix(c, e, lit, r, values));
            return null;
        }
        next = k + 1;
    }
    const out = try c.arena.alloc(*C.Expr, values.len);
    for (values, r.fields, out, 0..) |v, field, *o, i| {
        if (v) |given| {
            o.* = given;
        } else {
            try @import("field_defaults.zig").use(c, ty, field, i, lit.rest.?, o);
            if (o.*.type == .err) ok = false;
        }
    }
    return if (ok) out else null;
}

/// An array literal of `items`, of types `types`, as a fix writes it where its items are
/// taken: `[own a, b.clone()]`.
fn takenItems(c: *Checker, items: []const *ast.Expr, types: []const Type) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(c.arena, '[');
    for (items, types, 0..) |i, t, k| try out.print(c.arena, "{s}{s}", .{ if (k > 0) ", " else "", try c.givenText(i, t) });
    try out.append(c.arena, ']');
    return out.items;
}
