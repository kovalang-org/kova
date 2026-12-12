//! Text read as an integer in a named base, not a base argument or byte decoding.
const std = @import("std");
const ast = @import("../../ast.zig");
const diag = @import("../../diag.zig");
const Type = @import("../../checked.zig").Type;
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const helpers = @import("../helpers.zig");
const strip = helpers.stripParens;
const oneOf = helpers.isOneOf;

pub const call_rows = [_]habits.Row{
    .{ .qualifiers = &.{"*"}, .names = &.{"from_str_radix"}, .on_types = true, .handler = radixCall },
    .{ .qualifiers = &.{ "", "strconv" }, .names = &.{ "ParseUint", "ParseInt" }, .handler = radixCall },
    .{ .qualifiers = &.{""}, .names = &.{ "int", "parseInt", "strtoul" }, .handler = radixCall },
    .{ .qualifiers = &.{"std.fmt"}, .names = &.{"parseInt"}, .handler = radixCall },
};

fn literal(e: *const ast.Expr) ?u64 {
    const x = strip(e).kind;
    return if (x == .int and !x.int.negative and x.int.c == null) x.int.magnitude else null;
}

fn unsigned(t: Type) Type {
    return switch (t) {
        .i8 => .u8,
        .i16 => .u16,
        .i32 => .u32,
        .i64 => .u64,
        .isize => .usize,
        else => if (t.isInt()) t else .u64,
    };
}

fn radixCall(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    const written = s.name;
    const n = s.args.len;
    var t: Type = .u64;
    var first: usize = 0;
    var base_at: usize = 1;
    var endptr = false;
    var known_width = true;
    if (std.mem.eql(u8, written, "from_str_radix")) {
        if (s.module != null or n != 2) return false;
        t = Type.fromName(s.qualifier) orelse return false;
        if (!t.isInt()) return false;
    } else if (std.mem.eql(u8, s.qualifier, "std.fmt")) {
        if (n != 3) return false;
        const ty = strip(s.args[0]).kind;
        if (ty != .name) return false;
        t = Type.fromName(ty.name) orelse return false;
        if (!t.isInt()) return false;
        first = 1;
        base_at = 2;
    } else if (oneOf(written, &.{ "ParseUint", "ParseInt" })) {
        if (n != 3) return false;
        const signed = std.mem.eql(u8, written, "ParseInt");
        t = switch (literal(s.args[2]) orelse 255) {
            0 => if (signed) .isize else .usize,
            8 => if (signed) .i8 else .u8,
            16 => if (signed) .i16 else .u16,
            32 => if (signed) .i32 else .u32,
            64 => if (signed) .i64 else .u64,
            else => blk: {
                known_width = false;
                break :blk if (signed) .i64 else .u64;
            },
        };
    } else if (std.mem.eql(u8, written, "strtoul")) {
        if (n != 3) return false;
        base_at = 2;
        endptr = (literal(s.args[1]) orelse 1) != 0 and strip(s.args[1]).kind != .null;
    } else if (n != 2) return false;

    var text_ok = false;
    for (s.args, 0..) |arg, i| {
        if (i == 0 and first == 1) continue; // Zig's first argument names a type.
        const ty = try c.argAloneType(arg);
        if (i == first) text_ok = ty == .string and strip(arg).kind != .borrow_mut and strip(arg).kind != .give;
    }
    const arg = try c.text(s.args[first]);
    const base = literal(s.args[base_at]);
    const tried = if (c.statement.try_at) |at| at.e.kind == .@"try" and strip(at.e.kind.@"try") == s.e else false;
    const note = if (tried) "; remove `try` because the parser gives null, not an error" else "";
    const message = try c.print("{s}: an integer parser names its base, not a base argument{s}", .{ try s.missing(c), note });
    if (!known_width) {
        try c.report(s.missingAt(), "radix-habit", message, "choose an integer type for the input's width and use `T.parse(text)` for decimal, `T.parse_hex(text)` for hex or `T.parse_octal(text)` for octal; check any narrower range after the parse");
        return true;
    }
    switch (base orelse 255) {
        2 => try binaryFix(c, s.missingAt(), message, arg, t),
        0 => try c.report(s.missingAt(), "radix-habit", message, try c.print("if the input is hex, write `{s}.parse_hex({s}.trim_prefix(\"0x\"))`; for mixed bases, test the prefix and choose the parser", .{ @tagName(unsigned(t)), try c.defaultSide(s.args[first]) })),
        8, 10, 16 => {
            const b = base.?;
            const name = if (b == 16) "parse_hex" else if (b == 8) "parse_octal" else "parse";
            const result = if (b == 10) t else unsigned(t);
            const call = try c.print("{s}.{s}({s})", .{ @tagName(result), name, arg });
            if (endptr) {
                try c.report(s.missingAt(), "radix-habit", message, try c.print("scan for the end of the digits first, then pass only those digits to `{s}.{s}(text)` and test for null", .{ @tagName(result), name }));
            } else if (result != t) {
                try signedFix(c, s.missingAt(), "radix-habit", message, call, t);
            } else if (!tried and text_ok and fitsOptional(s.want, result)) {
                var edit = s.edit(call);
                edit.note = "; test the result for null before using it as an integer";
                try c.reportEdit(s.missingAt(), "radix-habit", message, edit);
            } else {
                try c.report(s.missingAt(), "radix-habit", message, try c.print("write `{s}` with the digits as a `String`, then test the result for null", .{call}));
            }
        },
        else => try c.report(s.missingAt(), "radix-habit", message, try c.print("choose the parser for the input: `{0s}.parse(text)` for decimal, `{0s}.parse_hex(text)` for hex or `{0s}.parse_octal(text)` for octal; for another base, check the digits in a loop and use checked arithmetic", .{@tagName(unsigned(t))})),
    }
    return true;
}

// Without a known result type, an edit can leave an inferred binding optional
// where a later use requires a plain integer.
fn fitsOptional(want: ?Type, item: Type) bool {
    const t = want orelse return false;
    const value = if (t.isUnion()) t.unionValue() else t;
    return value == item.optional();
}

fn signedFix(c: *Checker, at: u32, code: []const u8, message: []const u8, call: []const u8, t: Type) !void {
    const u = try c.freshNamed("u");
    try c.report(at, code, message, try c.print("write `let {0s} = {1s}`, test `{0s}` for null, then use `{2s}.wrap({0s})` for the signed bits", .{ u, call, @tagName(t) }));
}

/// Reports a binary parser or a hex/octal parser on a type other than an unsigned integer.
pub fn unsupportedTypeCall(c: *Checker, e: *const ast.Expr, t: Type, binary: bool) !void {
    const m = e.kind.method_call;
    const name = m.name.text;
    for (m.args) |arg| try c.argAlone(arg);
    const text = if (m.args.len == 1) try c.text(m.args[0]) else "text";
    const word = @tagName(t);
    if (binary) {
        try binaryFix(c, m.name.start, try c.print("`{s}` has no `parse_binary`: binary digits are read in a loop", .{word}), text, t);
    } else {
        const msg = try c.print("`{s}` has no `{s}`: only unsigned integer types parse digits in this base", .{ word, name });
        const call = try c.print("{s}.{s}({s})", .{ @tagName(unsigned(t)), name, text });
        if (t.isSigned()) try signedFix(c, m.name.start, "unknown-function", msg, call, t) else try c.report(m.name.start, "unknown-function", msg, try c.print("write `{s}` and test the result for null before using it", .{call}));
    }
}

fn binaryFix(c: *Checker, at: u32, message: []const u8, text: []const u8, t: Type) !void {
    const u = unsigned(t);
    const n = try c.freshNamed("n");
    const b = try c.freshNamed("b");
    try c.report(at, "radix-habit", message, try c.print("give null if `{s}` is empty or longer than {d} digits; start with `var {s}: {s} = 0`, then for each byte `{s}` give null unless it is `'0'` or `'1'`, and do `{s} = {s} * 2 + {s}({s} - '0')`", .{ text, u.bits(), n, @tagName(u), b, n, n, @tagName(u), b }));
}

/// A hex literal in a decimal parser names the base and explicitly strips the prefix.
pub fn prefix(c: *Checker, e: *const ast.Expr, arg: *const ast.Expr, t: Type) !bool {
    if (c.src.in_std or !t.isInt() or t.isSigned()) return false;
    const x = strip(arg).kind;
    if (x != .string or x.string.len < 3 or !oneOf(x.string[0..2], &.{ "0x", "0X" })) return false;
    for (x.string[2..]) |b| if (!std.ascii.isHex(b)) return false;
    const call = try c.print("{s}.parse_hex({s}.trim_prefix(\"{s}\"))", .{ @tagName(t), try c.defaultSide(arg), x.string[0..2] });
    try c.reportEdit(arg.start, "radix-habit", "`parse` reads decimal digits; `parse_hex` reads hex digits without a prefix", .of(e, call));
    return true;
}

/// A byte decoder in an integer context: leave the writer the null branch when needed.
pub fn hexDecode(c: *Checker, e: *const ast.Expr, want: ?Type, tried: bool) !bool {
    const w = want orelse return false;
    const value = if (w.isUnion()) w.unionValue() else w;
    const t = if (value.isOptional()) value.item() else value;
    if (c.src.in_std or !t.isInt() or e.kind != .path_call) return false;
    const pc = e.kind.path_call;
    if (pc.value or pc.args.len != 1 or !std.mem.eql(u8, pc.name.text, "decode")) return false;
    const m = c.file.lookup(pc.module.text) orelse return false;
    if (!std.mem.eql(u8, c.file.modules.path(m), "std::hex")) return false;
    // This call names the import even where its integer context makes it an error.
    try c.names.append(c.arena, m);
    const arg = pc.args[0];
    const ty = try c.argAloneType(arg);
    const ok = strip(arg).kind != .borrow_mut and strip(arg).kind != .give and (ty == .string or c.table.list.itemsOf(ty) == .u8);
    const text = if (!ok) "text" else if (ty == .string) try c.text(arg) else try c.print("String.over({s})", .{try c.text(arg)});
    const u = unsigned(t);
    const call = try c.print("{s}.parse_hex({s})", .{ @tagName(u), text });
    const msg = try c.print("`hex::decode` gives bytes, but this expects {f}: read hex digits as an integer instead", .{diag.an(try c.tn(value))});
    const note = if (tried) " (remove `try`: the parser gives null, not an error)" else "";
    if (t.isSigned()) {
        try signedFix(c, pc.name.start, "hex-integer", try c.print("{s}{s}", .{ msg, note }), call, t);
    } else if (!ok or !value.isOptional() or tried) {
        try c.report(pc.name.start, "hex-integer", msg, try c.print("write `{s}`{s} and test its result for null", .{ call, note }));
    } else {
        const replacement: diag.Piece = .{ .start = e.start, .end = e.end, .text = call };
        if (try c.file.leftUnused(c.arena, &.{replacement})) |gone| {
            try c.reportFix(pc.name.start, "hex-integer", msg, .{ .text = try c.print("write `{s}` and remove `{s}`, now unused", .{ call, gone.line }), .edit = try c.arena.dupe(diag.Piece, &.{ replacement, gone.piece }) });
        } else try c.reportEdit(pc.name.start, "hex-integer", msg, .of(e, call));
    }
    return true;
}
