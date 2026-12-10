//! UTF-8 habits: text validation, code-point walks and stepping by byte offsets.

const std = @import("std");
const ast = @import("../../ast.zig");
const C = @import("../../checked.zig");
const Checker = @import("../../checker.zig").Checker;
const Signature = @import("../tables.zig").Signature;
const helpers = @import("../helpers.zig");
const isOneOf = helpers.isOneOf;
const strip = helpers.stripParens;
const habits = @import("../habits.zig");
const eq = std.mem.eql;
const path = "std::utf8";
const ImportRow = @import("types.zig").ImportRow;

pub const import_rows = [_]ImportRow{
    .{ .names = &.{"std::unicode"}, .fix = .{ .advice = "write `import std::utf8` to check text or read code points; Unicode properties and case are not in `std` yet" } },
};

const Binding = @import("../tables.zig").FixModule;

fn binding(c: *Checker) habits.Error!Binding {
    return c.file.fixModule(c.arena, c.file.modules.find(path).?);
}

fn edit(b: Binding, c: *Checker, e: *const ast.Expr, at: u32, code: []const u8, msg: []const u8, text: []const u8) habits.Error!void {
    return editSpan(b, c, e.start, e.end, at, code, msg, text);
}

/// `edit` of the source from `start` to `end`.
fn editSpan(b: Binding, c: *Checker, start: u32, end: u32, at: u32, code: []const u8, msg: []const u8, text: []const u8) habits.Error!void {
    const piece: @import("../../diag.zig").Piece = .{ .start = start, .end = end, .text = text };
    if (try b.importLine(c.arena)) |line| {
        if (try c.file.replaceUnusedImport(c.arena, piece, line)) |swap| {
            return c.reportFix(at, code, msg, .{
                .text = try c.print("write `{s}` and replace `{s}` with `{s}`", .{ text, swap.old_line, line }),
                .edit = swap.edit,
            });
        }
    } else if (try c.file.leftUnused(c.arena, &.{piece})) |gone| {
        return c.reportFix(at, code, msg, .{
            .text = try c.print("write `{s}` and remove `{s}`", .{ text, gone.line }),
            .edit = try c.arena.dupe(@TypeOf(piece), &.{ piece, gone.piece }),
        });
    }
    try c.reportEdit(at, code, msg, .{ .start = start, .end = end, .text = text, .import = path });
}

pub const call_rows = [_]habits.Row{
    .{ .module = path, .names = &.{ "valid", "validstring", "runecount", "runecountinstring", "len", "decoderune", "decoderuneinstring", "decodelastrune", "decodelastruneinstring", "at", "before", "decode", "first", "last", "appendrune", "encoderune", "append", "encode" }, .loose = true, .handler = call },
    .{ .qualifiers = &.{ "", "str", "std::str", "String", "char", "strings", "std.unicode" }, .names = &.{ "from_utf8", "from_utf8_lossy", "ToValidUTF8", "utf8ValidateSlice", "utf8CountCodepoints", "utf8Decode", "utf8Encode", "fromCodePoint", "from_u32" }, .on_types = true, .handler = call },
};

const Op = enum { is_valid, replace_invalid, count, get, get_before, first, last, push, from_utf8 };

fn operation(name: []const u8) Op {
    const loose = habits.eqlLoose;
    if (loose(name, "fromutf8")) return .from_utf8;
    if (isOneOf(name, &.{ "from_utf8_lossy", "ToValidUTF8" })) return .replace_invalid;
    if (loose(name, "valid") or loose(name, "validstring") or eq(u8, name, "utf8ValidateSlice")) return .is_valid;
    if (loose(name, "runecount") or loose(name, "runecountinstring") or loose(name, "len") or eq(u8, name, "utf8CountCodepoints")) return .count;
    if (loose(name, "at") or loose(name, "decoderune") or loose(name, "decoderuneinstring")) return .get;
    if (loose(name, "before") or loose(name, "decodelastrune") or loose(name, "decodelastruneinstring")) return .get_before;
    if (loose(name, "last")) return .last;
    if (loose(name, "first") or loose(name, "decode") or eq(u8, name, "utf8Decode")) return .first;
    return .push;
}

fn byteRun(c: *Checker, t: C.Type) bool {
    return t == .string or c.table.list.itemsOf(t) == .u8;
}

fn isByteList(c: *Checker, t: C.Type) bool {
    const list = c.table.list.listOf(t) orelse return false;
    return list.item == .u8;
}

fn plain(e: *const ast.Expr) bool {
    return strip(e).kind != .borrow_mut and strip(e).kind != .give;
}

fn isReplacement(e: *const ast.Expr) bool {
    return stringIs(e, "�");
}

fn call(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (c.src.in_std or (s.e.kind == .path_call and s.e.kind.path_call.value)) return false;
    const op = operation(s.name);
    const a = try c.argsAlone(s.args);
    const msg = try c.print("{s}: UTF-8 is read and written through `std::utf8`", .{try s.missing(c)});
    const b = try binding(c);
    const has_bytes = a.types.len >= 1 and plain(s.args[0]) and byteRun(c, a.types[0]);
    const bytes = if (has_bytes) a.texts[0] else "bytes";
    switch (op) {
        .from_utf8 => {
            if (s.want == .bool) {
                try unary(c, b, s.e, s.missingAt(), msg, .is_valid, bytes, has_bytes and a.types.len == 1);
            } else try fromUtf8(c, b, s.missingAt(), msg, bytes, false, if (a.types.len == 1 and has_bytes) a.types[0] else .err);
        },
        .is_valid, .count, .replace_invalid => {
            const right_arity = if (eq(u8, s.name, "ToValidUTF8")) s.args.len == 2 and isReplacement(s.args[1]) else s.args.len == 1;
            if (eq(u8, s.name, "ToValidUTF8") and !right_arity) {
                try c.report(s.missingAt(), "utf8-habit", msg, try c.print("write `{s}::replace_invalid({s})` to replace each broken sequence with U+FFFD{s}; it does not take a custom replacement", .{ b.name, bytes, try b.hint(c.arena) }));
            } else try unary(c, b, s.e, s.missingAt(), msg, op, bytes, has_bytes and right_arity);
        },
        .get, .get_before, .first, .last => {
            var text = bytes;
            var i: []const u8 = "i";
            if (s.args.len == 2 and plain(s.args[1]) and a.types[1].isInt()) i = a.texts[1];
            // Go's DecodeRune and DecodeLastRune take the whole byte run if
            // no slice is written. The two-argument at/before spellings don't.
            if (s.args.len == 1 and has_bytes) {
                if (op == .get and !habits.eqlLoose(s.name, "at")) i = "0";
                if (op == .get_before and !habits.eqlLoose(s.name, "before")) i = try c.print("{s}.len()", .{bytes});
            }
            if (s.args.len == 1 and strip(s.args[0]).kind == .slice) {
                const slice = strip(s.args[0]).kind.slice;
                const offset = if (op == .get and slice.end == null) slice.start else if (op == .get_before and slice.start == null and !slice.inclusive) slice.end else null;
                if (offset) |x| {
                    text = c.source(slice.object);
                    i = c.source(x);
                }
            }
            try step(c, b, s.missingAt(), msg, op, text, i);
        },
        .push => {
            const out = if (s.args.len == 2 and a.types[0] == .string) a.texts[0] else "out";
            const cp = if (s.args.len == 1 and plain(s.args[0])) a.texts[0] else if (s.args.len == 2 and plain(s.args[1])) a.texts[1] else "code_point";
            const text = try c.print("{s}::push(mut {s}, {s})", .{ b.name, out, cp });
            if (s.args.len == 2 and strip(s.args[0]).kind == .borrow_mut and a.types[0] == .string and plain(s.args[1]) and a.types[1] == .u32) {
                try edit(b, c, s.e, s.missingAt(), "utf8-habit", msg, text);
            } else try c.report(s.missingAt(), "utf8-habit", msg, try c.print("write `{s}`{s}; the output is a mutable `String` and the code point is a `u32`", .{ text, try b.hint(c.arena) }));
        },
    }
    return true;
}

fn unary(c: *Checker, b: Binding, e: *const ast.Expr, at: u32, msg: []const u8, op: Op, bytes: []const u8, exact: bool) habits.Error!void {
    const text = try c.print("{s}::{s}({s})", .{ b.name, @tagName(op), bytes });
    if (exact) return edit(b, c, e, at, "utf8-habit", msg, text);
    try c.report(at, "utf8-habit", msg, try c.print("write `{s}`{s}", .{ text, try b.hint(c.arena) }));
}

fn step(c: *Checker, b: Binding, at: u32, msg: []const u8, op: Op, bytes: []const u8, i: []const u8) habits.Error!void {
    const backwards = op == .get_before or op == .last;
    const d = try c.freshNamed("decoded");
    const offset = switch (op) {
        .first => "0",
        .last => try c.print("{s}.len()", .{bytes}),
        else => i,
    };
    try c.report(at, "utf8-habit", msg, try c.print("write `let {s} = {s}::{s}({s}, {s})`{s}; test for null before reading `{s}.code_point` and `{s}.encoded_length`", .{ d, b.name, if (backwards) "get_before" else "get", bytes, offset, try b.hint(c.arena), d, d }));
}

fn fromUtf8(c: *Checker, b: Binding, at: u32, msg: []const u8, bytes: []const u8, panics: bool, ty: C.Type) habits.Error!void {
    const make = if (ty == .string)
        "use the string directly"
    else blk: {
        const borrow = try @import("../operators.zig").stringOverAlternatives(c, bytes);
        break :blk if (isByteList(c, ty)) try c.print("write `String.from(own {s})` if you own the list and can give it up; otherwise {s}", .{ bytes, borrow }) else borrow;
    };
    const failure = if (panics) "panic there, as in `panic(\"invalid UTF-8\")`" else "supply the failing branch (for example, return your own error)";
    try c.report(at, "utf8-habit", msg, try c.print("test `if !{s}::is_valid({s}) {{`{s} and {s}; then {s}", .{ b.name, bytes, try b.hint(c.arena), failure, make }));
}

/// Chained Rust calls carry the use of the inner call: checked test, or panic on failure.
pub fn chain(c: *Checker, e: *const ast.Expr, want: ?C.Type) habits.Error!bool {
    if (c.src.in_std) return false;
    const m = e.kind.method_call;
    const inner = strip(m.object);
    if (m.arrow) return false;
    if (eq(u8, m.name.text, "count") and m.args.len == 0 and inner.kind == .method_call) {
        const chars = inner.kind.method_call;
        if (!chars.arrow and eq(u8, chars.name.text, "chars") and chars.args.len == 0) {
            const object = strip(chars.object);
            if (object.kind != .string) {
                if (object.kind != .name) return false;
                const i = c.findLocal(object.kind.name) orelse return false;
                if (c.locals.items[i].type != .string) return false;
            }
            _ = try c.argAloneType(chars.object);
            try unary(c, try binding(c), e, chars.name.start, "a `String` has no `chars()` value to count", .count, c.source(chars.object), true);
            return true;
        }
    }
    if (try textCodec(c, e, want)) return true;
    if (!isOneOf(m.name.text, &.{ "is_ok", "is_err", "unwrap", "expect" })) return false;
    const s = fromShape(c, inner) orelse return false;
    const testing = isOneOf(m.name.text, &.{ "is_ok", "is_err" }) and m.args.len == 0;
    const panics = (eq(u8, m.name.text, "unwrap") and m.args.len == 0) or (eq(u8, m.name.text, "expect") and m.args.len == 1);
    if (!panics and !testing) return false;
    const t = try c.argAloneType(s.args[0]);
    for (m.args) |a| try c.argAlone(a);
    const b = try binding(c);
    const bytes = if (plain(s.args[0]) and byteRun(c, t)) c.source(s.args[0]) else "bytes";
    const msg = "a UTF-8 check in Kova gives a `bool`, not a string or an error";
    if (testing and plain(s.args[0]) and byteRun(c, t)) {
        try edit(b, c, e, e.start, "utf8-habit", msg, try c.print("{s}{s}::is_valid({s})", .{ if (eq(u8, m.name.text, "is_err")) "!" else "", b.name, bytes }));
    } else if (testing) {
        try unary(c, b, e, e.start, msg, .is_valid, bytes, false);
    } else try fromUtf8(c, b, e.start, msg, bytes, true, if (plain(s.args[0])) t else .err);
    return true;
}

/// JavaScript's `new TextDecoder().decode(b)` and `new TextEncoder().encode(s)`, `e`, read
/// without the `new`: a `String` holds UTF-8, so the decoder is `utf8::replace_invalid`,
/// which as it does puts U+FFFD for each broken sequence, and the encoder `s.bytes()`, or
/// `s` itself where `want`, a `[]u8`, takes it.
fn textCodec(c: *Checker, e: *const ast.Expr, want: ?C.Type) habits.Error!bool {
    const m = e.kind.method_call;
    const inner = strip(m.object);
    if (inner.kind != .call or m.args.len != 1) return false;
    const made = inner.kind.call.callee.text;
    const decode = eq(u8, made, "TextDecoder") and eq(u8, m.name.text, "decode");
    if (!decode and !(eq(u8, made, "TextEncoder") and eq(u8, m.name.text, "encode"))) return false;
    if (c.findFn(made) != null or c.findLocal(made) != null or c.namesType(made)) return false;
    for (inner.kind.call.args) |a| try c.argAlone(a);
    const t = try c.argAloneType(m.args[0]);
    if (t == .err) return true;
    const x = try c.defaultSide(m.args[0]);
    const msg = try c.print("there is no `{s}`: a `String` holds UTF-8, and `std::utf8` reads and checks it", .{made});
    if (decode) {
        try unary(c, try binding(c), e, e.start, msg, .replace_invalid, x, plain(m.args[0]) and t != .string and byteRun(c, t));
    } else if (t == .string and plain(m.args[0])) {
        const whole = want != null and want.? == try c.table.list.slice(.u8);
        try c.reportEdit(e.start, "utf8-habit", msg, .of(e, if (whole) x else try c.print("{s}.bytes()", .{x})));
    } else try c.report(e.start, "utf8-habit", msg, try c.print("write `{s}.bytes()` of a `String`", .{x}));
    return true;
}

fn fromShape(c: *Checker, e: *const ast.Expr) ?habits.Shape {
    const s = switch (e.kind) {
        .path_call => habits.Shape.path(e, c.file.lookup(e.kind.path_call.module.text)),
        .method_call => habits.Shape.dot(c, e) orelse return null,
        .call => habits.Shape.bare(e),
        else => return null,
    };
    if (s.module != null or s.args.len != 1 or !eq(u8, s.name, "from_utf8") or !isOneOf(s.qualifier, &.{ "", "str", "std::str", "String" })) return null;
    if (s.form == .bare and (c.findFn(s.name) != null or c.findLocal(s.name) != null)) return null;
    if (s.qualifier.len > 0 and c.namesType(s.qualifier)) return null;
    return s;
}

pub const value_rows = [_]habits.ValueRow{.{ .handler = method }};

fn method(c: *Checker, e: *const ast.Expr, t: C.Type) habits.Error!bool {
    if (c.src.in_std or !byteRun(c, t)) return false;
    const m = e.kind.method_call;
    const n = m.name.text;
    if (m.arrow) return false;
    if (!isOneOf(n, &.{ "is_utf8", "char_count", "codePointAt", "decode", "chars", "code_points", "char_indices", "as_bytes", "encode" })) return false;
    const x = c.source(m.object);
    const msg = try c.print("`{s}` has no function `{s}()`", .{ x, n });
    if (eq(u8, n, "is_utf8") and m.args.len == 0) {
        try unary(c, try binding(c), e, m.name.start, msg, .is_valid, x, true);
    } else if (eq(u8, n, "char_count") and m.args.len == 0) {
        try unary(c, try binding(c), e, m.name.start, msg, .count, x, true);
    } else if (eq(u8, n, "codePointAt") and m.args.len == 1) {
        const i = if ((try c.argAloneType(m.args[0])).isInt()) c.source(m.args[0]) else "i";
        try step(c, try binding(c), m.name.start, msg, .get, x, i);
    } else if (eq(u8, n, "decode") and m.args.len == 2 and stringIs(m.args[0], "utf-8") and stringIs(m.args[1], "replace")) {
        try unary(c, try binding(c), e, m.name.start, msg, .replace_invalid, x, true);
    } else if (t == .string and ((eq(u8, n, "as_bytes") and m.args.len == 0) or
        (eq(u8, n, "encode") and m.args.len == 1 and stringIs(m.args[0], "utf-8"))))
    {
        try c.report(m.name.start, "utf8-habit", msg, try c.print("a `String` already holds UTF-8 bytes: write `{s}` where a read-only `[]u8` is taken, or `{s}.bytes()` where a slice must be named", .{ x, try c.text(m.object) }));
    } else if (m.args.len == 0 and isOneOf(n, &.{ "chars", "code_points", "char_indices" })) {
        const b = try binding(c);
        if (eq(u8, n, "char_indices")) {
            // Rust's pairs give byte offsets, which a `utf8::get` loop gives; a count from a
            // `code_points` loop would differ past the first multi-byte code point.
            const d = try c.freshAvoiding("decoded", &.{"i"});
            try c.report(m.name.start, "utf8-habit", msg, try c.print("for a byte offset, write `var i: usize = 0`, then `for let {s} = {s}::get({s}, i) {{`; use `{s}.code_point` and save the current offset before `i += {s}.encoded_length`, advancing before any `continue`{s}", .{ d, b.name, x, d, d, try b.hint(c.arena) }));
        } else {
            const text = try c.print("{s}::code_points({s})", .{ b.name, x });
            const why = try c.print("{s}: code points are given by an iterator, written after `in`", .{msg});
            if (c.loop.form) |form| {
                if (form.call == e and !form.mut) {
                    try edit(b, c, e, m.name.start, "utf8-habit", why, text);
                    return true;
                }
            }
            try c.report(m.name.start, "utf8-habit", why, try c.print("write `for cp in {s} {{`{s}; to count them, write `{s}::count({s})`", .{ text, try b.hint(c.arena), b.name, x }));
        }
    } else return false;
    return true;
}

fn stringIs(e: *const ast.Expr, text: []const u8) bool {
    const s = strip(e);
    return s.kind == .string and eq(u8, s.kind.string, text);
}

pub fn countFix(c: *Checker, text: []const u8) habits.Error![]const u8 {
    const b = try binding(c);
    return c.print("write `{s}.len()` for bytes or `{s}::count({s})` for code points{s}", .{ text, b.name, text, try b.hint(c.arena) });
}

pub fn stringLoopFix(c: *Checker, text: []const u8) habits.Error![]const u8 {
    const b = try binding(c);
    return c.print("loop over its bytes, `for b in {s}.bytes() {{`, or its pieces, as `for line in {s}.lines() {{`, `.split(sep)` or `.words()`; for code points write `for cp in {s}::code_points({s}) {{`{s}", .{ text, text, b.name, text, try b.hint(c.arena) });
}

/// Go's `for i, r := range s` over `text`, a string, the header from `start` to `end`: it
/// walks the code points, `i` (`index`) the byte offset each starts at, which a
/// `code_points` loop doesn't give, so with one the fix is words.
pub fn goRangeFix(c: *Checker, at: u32, msg: []const u8, start: u32, end: u32, text: []const u8, index: ?[]const u8, item: ?[]const u8) habits.Error!void {
    const b = try binding(c);
    const i = index orelse return editSpan(b, c, start, end, at, "not-iterable", msg, try c.print("for {s} in {s}::code_points({s})", .{ item orelse "_", b.name, text }));
    const next = try c.freshAvoiding("next", &.{ i, item orelse "_" });
    const u = try c.freshAvoiding("u", &.{ i, item orelse "_", next });
    const r = if (item) |r| try c.print(", and `{s}.code_point` for `{s}`", .{ u, r }) else "";
    try c.report(at, "not-iterable", msg, try c.print("for the byte offset each code point starts at, `{s}`, write `var {s}: usize = 0` and `for let {s} = {s}::get({s}, {s}) {{`, whose body starts `let {s} = {s}` and `{s} += {s}.encoded_length`{s}{s}", .{ i, next, u, b.name, text, next, i, next, next, u, r, try b.hint(c.arena) }));
}

pub const iterator_rows = [_]habits.IteratorRow{.{ .module = path, .function = "code_points", .value = iteratorValue }};

fn iteratorValue(c: *Checker, at: u32, sig: Signature, text: []const u8, args: []const *ast.Expr) habits.Error!void {
    const item = try c.freshNamed("cp");
    const b = try binding(c);
    const bytes = if (args.len == 1) c.source(args[0]) else "bytes";
    const loop_call = if (args.len == 1) text else try c.print("{s}::code_points(bytes)", .{b.name});
    try c.report(at, "form-value", try c.print("`{s}` is an iterator, not a value to keep or pass", .{try c.named(sig)}), try c.print("write `for {s} in {s} {{`; to count code points, write `{s}::count({s})`", .{ item, loop_call, b.name, bytes }));
}

pub fn indexTest(c: *Checker, t: @import("containers.zig").SearchTest, sig: Signature) habits.Error!bool {
    if (!isUtf8(sig, "index_of_invalid") or t.minus_one or t.call.kind != .path_call) return false;
    const b = try binding(c);
    const text = try c.print("{s}{s}::is_valid({s})", .{ if (t.holds) "!" else "", b.name, c.source(t.call.kind.path_call.args[0]) });
    try edit(b, c, t.e, t.e.start, "index-test", "this test only asks whether the bytes are valid UTF-8, not where the first broken unit starts", text);
    return true;
}

fn isUtf8(sig: Signature, name: []const u8) bool {
    return sig.src.in_std and eq(u8, sig.src.module, path) and sig.owner == null and eq(u8, sig.short, name);
}

pub fn constant(c: *Checker, e: *const ast.Expr, qualifier: []const u8, name: []const u8) habits.Error!bool {
    if (c.src.in_std or !isOneOf(name, &.{ "RuneError", "REPLACEMENT", "REPLACEMENT_CHARACTER" })) return false;
    const utf8_name = if (c.file.lookup(qualifier)) |m| eq(u8, c.file.modules.path(m), path) and c.moduleConst(m, name) == null else eq(u8, qualifier, "utf8");
    if (!(utf8_name and isOneOf(name, &.{ "RuneError", "REPLACEMENT" })) and !(eq(u8, qualifier, "char") and eq(u8, name, "REPLACEMENT_CHARACTER") and !c.namesType(qualifier) and c.file.lookup(qualifier) == null)) return false;
    const b = try binding(c);
    try edit(b, c, e, e.start, "utf8-habit", "the Unicode replacement character is a `u32` constant of `std::utf8`", try c.print("{s}::REPLACEMENT_CHARACTER", .{b.name}));
    return true;
}
