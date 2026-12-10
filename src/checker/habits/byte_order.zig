//! Byte-order names and the other-language spellings that lead to them.
const std = @import("std");
const diag = @import("../../diag.zig");
const binaryRangeBound = @import("../../format.zig").binaryRangeBound;
const ast = @import("../../ast.zig");
const C = @import("../../checked.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const strip = @import("../helpers.zig").stripParens;
const oneOf = @import("../helpers.zig").isOneOf;

pub const Op = enum {
    from_little_endian,
    to_little_endian,
    from_big_endian,
    to_big_endian,

    pub fn of(name: []const u8) ?Op {
        return std.meta.stringToEnum(Op, name);
    }

    pub fn from(op: Op) bool {
        return op == .from_little_endian or op == .from_big_endian;
    }

    fn make(read: bool, big: bool) Op {
        return if (big) (if (read) .from_big_endian else .to_big_endian) else (if (read) .from_little_endian else .to_little_endian);
    }
};

/// The unsigned storage type of a fixed-width byte-order field.
pub fn word(t: Type) ?Type {
    return switch (t) {
        .u16, .i16 => .u16,
        .u32, .i32, .f32 => .u32,
        .u64, .i64, .f64 => .u64,
        else => null,
    };
}

/// Lists the conversions a reader can call, without suggesting methods on values.
pub fn ways(c: *Checker, t: Type) habits.Error![]const u8 {
    if (word(t) == null) return "";
    return c.print("; byte order is `{0s}.from_little_endian(b)`, `{0s}.to_little_endian(n)`, `{0s}.from_big_endian(b)` or `{0s}.to_big_endian(n)`", .{@tagName(t)});
}

pub const TypeHabit = union(enum) {
    conversion: Op,
    order: bool,
    swap: bool,

    pub fn of(name: []const u8) ?TypeHabit {
        if (shortOp(name)) |op| return .{ .conversion = op };
        if (oneOf(name, &.{ "little_endian", "big_endian" })) return .{ .order = name[0] == 'b' };
        if (oneOf(name, &.{ "from_be", "from_le", "to_be", "to_le", "swap_bytes" })) return .{ .swap = std.mem.endsWith(u8, name, "le") };
        return null;
    }
};

pub fn typeCall(c: *Checker, e: *const ast.Expr, t: Type, habit: TypeHabit) habits.Error!bool {
    const call = e.kind.method_call;
    if (call.args.len != 1) return false;
    const arg = call.args[0];
    const got = try c.argAloneType(arg);
    if (got != .err) switch (habit) {
        .conversion => |op| try report(c, e, call.name.start, call.name.text, op, t, arg, got, null),
        .order => |big| try report(c, e, call.name.start, call.name.text, .make(!got.isNumber(), big), t, arg, got, null),
        .swap => |little| try swap(c, e, call.name.start, call.name.text, t, arg, got, little),
    };
    return true;
}

fn shortOp(n: []const u8) ?Op {
    if (oneOf(n, &.{ "from_le_bytes", "from_ne_bytes" })) return .from_little_endian;
    if (std.mem.eql(u8, n, "from_be_bytes")) return .from_big_endian;
    if (oneOf(n, &.{ "to_le_bytes", "le_bytes", "to_ne_bytes" })) return .to_little_endian;
    if (oneOf(n, &.{ "to_be_bytes", "be_bytes" })) return .to_big_endian;
    return null;
}

/// Report a type or habit spelling with the closest fixed-width conversion.
/// Carry an edit only when its replacement has the right input and output types.
pub fn report(c: *Checker, e: *const ast.Expr, at: u32, name: []const u8, op: Op, t: Type, arg: *const ast.Expr, got: Type, want: ?Type) habits.Error!void {
    const x = try c.text(arg);
    const message = try c.print("`{s}` is not a byte-order conversion here: the fixed-width type names the direction and the order", .{name});
    if (t == .bool) {
        const fix = if (op.from())
            try c.print("read the field's number type, as in `u16.{s}({s})`, then compare it with the value that means true", .{ @tagName(op), x })
        else
            try c.print("if the format uses 0 and 1, start with `var field: u16 = 0`, set it with `if {s} {{ field = 1 }}`, then write `u16.{s}(field)` (or use `u8` and push the byte for a one-byte field)", .{ x, @tagName(op) });
        return c.report(at, "byte-order-habit", message, fix);
    }
    if (t == .usize or t == .isize) {
        const fixed = if (t == .usize) "u64" else "i64";
        const target = @tagName(t);
        const replacement = if (op.from())
            try c.print("{s}({s}.{s}({s}))", .{ target, fixed, @tagName(op), x })
        else
            try c.print("{s}.{s}({s}({s}))", .{ fixed, @tagName(op), fixed, x });
        return c.report(at, "byte-order-habit", message, try c.print("name the field's width explicitly, as in `{s}` for an 8-byte field", .{replacement}));
    }
    if (t == .u8 or t == .i8) {
        const item = try c.print("{s}[0]", .{try c.defaultSide(arg)});
        const replacement = if (op.from())
            if (t == .i8) try c.print("i8.wrap({s})", .{item}) else item
        else if (t == .i8) try c.print("out->push(u8.wrap({s}))", .{x}) else try c.print("out->push({s})", .{x});
        return c.report(at, "byte-order-habit", message, try c.print("one byte has no byte order; write `{s}`", .{replacement}));
    }
    const n = word(t).?.bits() / 8;
    const replacement = try c.print("{s}.{s}({s})", .{ @tagName(t), @tagName(op), x });
    const result_array = if (want) |w| c.table.list.arrayOf(w) else null;
    if (!op.from() and got == t and (want == null or (result_array != null and result_array.?.len == n and result_array.?.item == .u8))) {
        return c.reportEdit(at, "byte-order-habit", message, .of(e, replacement));
    }
    // The exact length of a view is checked separately; an edit is safe for a
    // correctly sized byte array, without guessing how a longer run is bounded.
    if (op.from() and (want == null or want.? == t)) if (c.table.list.arrayOf(got)) |a| {
        if (a.len == n and a.item == .u8) return c.reportEdit(at, "byte-order-habit", message, .of(e, replacement));
    };
    // Go's `b[at:]`: the read takes the type's bytes from `at`, an offset that has no effect,
    // so it may be written twice.
    if (op.from()) if (try exactRun(c, arg, n)) |run| {
        const read = try c.print("{s}.{s}({s})", .{ @tagName(t), @tagName(op), run });
        if (want == null or want.? == t) return c.reportEdit(at, "byte-order-habit", message, .of(e, read));
        return c.report(at, "byte-order-habit", message, try c.print("write `{s}`", .{read}));
    };
    const fix = if (op.from())
        try c.print("write `{s}` with exactly {d} bytes, for example `data[at..<" ++ binaryRangeBound("at + {d}") ++ "]`", .{ replacement, n, n })
    else
        try c.print("write `{s}` with a `{s}`; append the array or assign it to a run of {d} bytes", .{ replacement, @tagName(t), n });
    return c.report(at, "byte-order-habit", message, fix);
}

/// Of `arg`, a slice open at its end from a name or a number, as `b[at..]` or Go's `b[at:]`,
/// the run of `n` bytes from there, `b[at..<(at + 4)]`; else null.
fn exactRun(c: *Checker, arg: *const ast.Expr, n: u64) habits.Error!?[]const u8 {
    const x = strip(arg);
    if (x.kind != .slice or x.kind.slice.end != null or x.kind.slice.inclusive) return null;
    const start = strip(x.kind.slice.start orelse return null);
    const object = try c.defaultSide(x.kind.slice.object);
    switch (start.kind) {
        .int => |i| if (!i.negative and i.magnitude <= std.math.maxInt(u64) - n) return try c.print("{s}[{d}..<{d}]", .{ object, i.magnitude, i.magnitude + n }),
        .name => |name| return try c.print("{s}[{s}..<" ++ binaryRangeBound("{s} + {d}") ++ "]", .{ object, name, name, n }),
        else => {},
    }
    return null;
}

fn swap(c: *Checker, e: *const ast.Expr, at: u32, name: []const u8, t: Type, arg: *const ast.Expr, got: Type, identity: bool) habits.Error!void {
    if (word(t) == null) return report(c, e, at, name, .to_big_endian, t, arg, got, null);
    const x = try c.text(arg);
    const ty = @tagName(t);
    const message = if (identity) "the target already uses little-endian byte order" else "a byte swap reads back the same bytes in the opposite order";
    const replacement = if (identity) try c.defaultSide(arg) else try c.print("{s}.from_big_endian({s}.to_little_endian({s}))", .{ ty, ty, x });
    if (got == t) return c.reportEdit(at, "byte-order-habit", message, .of(e, replacement));
    return c.report(at, "byte-order-habit", message, try c.print("with `{s}` of type `{s}`, write `{s}`", .{ x, ty, replacement }));
}

pub const value_rows: []const habits.ValueRow = &.{.{ .handler = valueCall }};

fn valueCall(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    const call = e.kind.method_call;
    if (!t.isNumber()) return false;
    if (call.args.len == 2 and std.mem.eql(u8, call.name.text, "to_bytes")) {
        const w = word(t) orelse return false;
        const big = order(c, call.args[1]) orelse return false;
        const n = @import("../loops.zig").literalValue(call.args[0]);
        const op = Op.make(false, big);
        if (n == w.bits() / 8) {
            try report(c, e, call.name.start, call.name.text, op, t, call.object, t, null);
        } else {
            try c.report(call.name.start, "byte-order-habit", "the field's type names its width, not a length argument", try c.print("convert to the field's type before writing, as in `u32.{s}(u32({s}))` for four bytes", .{ @tagName(op), try c.text(call.object) }));
        }
        return true;
    }
    if (call.args.len != 0) return false;
    if (std.mem.eql(u8, call.name.text, "swap_bytes")) {
        try swap(c, e, call.name.start, call.name.text, t, call.object, t, false);
        return true;
    }
    const op = shortOp(call.name.text) orelse Op.of(call.name.text) orelse return false;
    if (op.from()) return false;
    try report(c, e, call.name.start, call.name.text, op, t, call.object, t, null);
    return true;
}

pub const call_rows: []const habits.Row = &.{
    .{ .qualifiers = &.{ "u8", "u16", "u32", "u64", "i8", "i16", "i32", "i64", "usize", "isize", "f32", "f64" }, .names = &.{ "from_le_bytes", "to_le_bytes", "from_be_bytes", "to_be_bytes", "from_ne_bytes", "to_ne_bytes", "from_be", "to_be", "from_le", "to_le" }, .on_types = true, .handler = rustPath },
    .{ .qualifiers = &.{ "binary.LittleEndian", "binary.BigEndian", "binary.NativeEndian" }, .names = &.{ "Uint16", "Uint32", "Uint64", "PutUint16", "PutUint32", "PutUint64", "AppendUint16", "AppendUint32", "AppendUint64" }, .handler = goBinary },
    .{ .qualifiers = &.{"std.mem"}, .names = &.{ "readInt", "writeInt" }, .handler = zigMem },
    .{ .qualifiers = &.{"int"}, .names = &.{"from_bytes"}, .on_types = true, .handler = pythonInt },
    .{ .qualifiers = &.{"struct"}, .names = &.{ "pack", "unpack", "unpack_from" }, .handler = pythonStruct },
    .{ .qualifiers = &.{""}, .names = &.{ "bswap_16", "bswap_32", "bswap_64", "__builtin_bswap16", "__builtin_bswap32", "__builtin_bswap64", "htonl", "ntohl", "htons", "ntohs", "htole16", "htole32", "htole64", "le16toh", "le32toh", "le64toh", "htobe16", "htobe32", "htobe64", "be16toh", "be32toh", "be64toh" }, .handler = cSwap },
    .{ .qualifiers = &.{""}, .names = &.{"memcpy"}, .handler = memcpyHabit },
    .{ .qualifiers = &.{ "u24", "i24" }, .handler = threeBytes },
};

fn rustPath(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (s.form != .path or s.module != null or s.args.len != 1) return false;
    const t = Type.fromName(s.qualifier) orelse return false;
    const op = shortOp(s.name);
    const arg = s.args[0];
    const got = try c.argAloneType(arg);
    if (got == .err) return true;
    if (op) |o| try report(c, s.e, s.at, try s.what(c), o, t, arg, got, s.want) else try swap(c, s.e, s.at, try s.what(c), t, arg, got, std.mem.endsWith(u8, s.name, "le"));
    return true;
}

fn unsignedWidth(n: []const u8) ?Type {
    if (std.mem.eql(u8, n, "16")) return .u16;
    if (std.mem.eql(u8, n, "32")) return .u32;
    if (std.mem.eql(u8, n, "64")) return .u64;
    return null;
}

fn goBinary(c: *Checker, s: habits.Shape) habits.Error!bool {
    const n = s.name;
    const t = unsignedWidth(n[n.len - 2 ..]).?;
    const read = n[0] == 'U';
    if (s.args.len != (if (read) @as(usize, 1) else 2)) return false;
    const op: Op = .make(read, std.mem.eql(u8, s.qualifier, "binary.BigEndian"));
    if (read) {
        const got = try c.argAloneType(s.args[0]);
        if (got != .err) try report(c, s.e, s.at, try s.what(c), op, t, s.args[0], got, s.want);
    } else try store(c, s, t, op, s.args[0], s.args[1], n[0] == 'A');
    return true;
}

fn store(c: *Checker, s: habits.Shape, t: Type, op: Op, buf: *const ast.Expr, number: *const ast.Expr, append: bool) habits.Error!void {
    const place = unborrow(buf);
    try c.argAlone(buf);
    const got = try c.argAloneType(number);
    const x = try c.text(number);
    const v = if (got == t or got == .err) x else try c.print("{s}({s})", .{ @tagName(t), x });
    const call = try c.print("{s}.{s}({s})", .{ @tagName(t), @tagName(op), v });
    const b = try c.defaultSide(place);
    const fix = if (append)
        try c.print("append the bytes with `{s}->append({s})`", .{ b, call })
    else
        try c.print("assign the bytes to their exact run: `{s}[..<{d}] = {s}`", .{ b, word(t).?.bits() / 8, call });
    try c.report(s.missingAt(), "byte-order-habit", try c.print("{s}: byte order is a conversion on the number's type", .{try s.missing(c)}), fix);
}

fn order(c: *Checker, e: *const ast.Expr) ?bool {
    const kind = strip(e).kind;
    const text = if (kind == .string) kind.string else c.source(strip(e));
    if (oneOf(text, &.{ "big", ".big" })) return true;
    if (oneOf(text, &.{ "little", ".little", "native" })) return false;
    return null;
}

fn zigMem(c: *Checker, s: habits.Shape) habits.Error!bool {
    const read = std.mem.eql(u8, s.name, "readInt");
    if (s.args.len != (if (read) @as(usize, 3) else 4)) return false;
    const ty = strip(s.args[0]).kind;
    const t = if (ty == .name) Type.fromName(ty.name) orelse return false else return false;
    if (word(t) == null) return false;
    const big = order(c, s.args[s.args.len - 1]) orelse {
        try c.report(s.at, "byte-order-habit", "a byte-order conversion names the order, not an order argument", try c.print("choose `{0s}.{1s}_little_endian` or `{0s}.{1s}_big_endian` for the field's order", .{ @tagName(t), if (read) "from" else "to" }));
        return true;
    };
    const op: Op = .make(read, big);
    if (read) {
        const got = try c.argAloneType(s.args[1]);
        if (got != .err) try report(c, s.e, s.at, try s.what(c), op, t, s.args[1], got, s.want);
    } else try store(c, s, t, op, s.args[1], s.args[2], false);
    return true;
}

fn pythonInt(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (s.args.len != 2) return false;
    const big = order(c, s.args[1]) orelse return false;
    const arg = s.args[0];
    const got = try c.argAloneType(arg);
    if (got == .err) return true;
    const op: Op = .make(true, big);
    if (s.want) |t| if (word(t) != null) {
        try report(c, s.e, s.at, try s.what(c), op, t, arg, got, s.want);
        return true;
    };
    try c.report(s.at, "byte-order-habit", "a byte-order read needs the field's width and signedness", try c.print("choose a fixed-width type, as in `u32.{s}({s})` for four bytes", .{ @tagName(op), try c.text(arg) }));
    return true;
}

/// The number type of a format letter of Python's `struct`, as `I` for `u32`.
fn structLetter(ch: u8) ?Type {
    return switch (ch) {
        'B' => .u8,
        'b' => .i8,
        'H' => .u16,
        'h' => .i16,
        'I', 'L' => .u32,
        'i', 'l' => .i32,
        'Q' => .u64,
        'q' => .i64,
        'f' => .f32,
        'd' => .f64,
        else => null,
    };
}

/// Python's `struct.pack("<I", n)` and `struct.unpack("<I", b)`: of one field, the
/// conversion on its type, whose order the format's first character names.
fn pythonStruct(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (s.args.len < 2) return false;
    const format = strip(s.args[0]).kind;
    if (format != .string) return false;
    const f = format.string;
    const big: ?bool = if (f.len == 0) null else switch (f[0]) {
        '<' => false,
        '>', '!' => true,
        else => null,
    };
    const letters = if (big != null or (f.len > 0 and (f[0] == '=' or f[0] == '@'))) f[1..] else f;
    const read = !std.mem.eql(u8, s.name, "pack");
    const t = if (letters.len == 1) structLetter(letters[0]) else null;
    const what = try s.what(c);
    if (t == null or s.args.len != 2) {
        for (s.args) |a| try c.argAlone(a);
        try c.report(s.at, "byte-order-habit", try c.print("`{s}` is not a byte-order conversion here: each field's type names its width and the order", .{what}), try c.print("convert each field on its own type, as `u32.{s}(…)` for a 4-byte field", .{if (read) "from_little_endian" else "to_little_endian"}));
        return true;
    }
    const arg = s.args[1];
    const got = try c.argAloneType(arg);
    if (got == .err) return true;
    const big_endian = big orelse {
        try c.report(s.at, "byte-order-habit", try c.print("`{s}` is not a byte-order conversion here: the field's order is named, not the machine's", .{what}), try c.print("choose `{0s}.{1s}_little_endian({2s})` or `{0s}.{1s}_big_endian({2s})` for the field's order", .{ @tagName(t.?), if (read) "from" else "to", try c.text(arg) }));
        return true;
    };
    const op: Op = .make(read, big_endian);
    if (!read or word(t.?) == null) {
        try report(c, s.e, s.at, what, op, t.?, arg, got, s.want);
        return true;
    }
    // `unpack` gives a tuple, which the call's value is read from, as `[0]`: the read
    // gives the number itself.
    try c.report(s.at, "byte-order-habit", try c.print("`{s}` is not a byte-order conversion here: the fixed-width type names the direction and the order, and gives the number, not a tuple", .{what}), try c.print("write `{s}.{s}({s})` with exactly {d} bytes, in place of `{s}` and the `[0]` after it", .{ @tagName(t.?), @tagName(op), try c.text(arg), word(t.?).?.bits() / 8, c.source(s.e) }));
    return true;
}

fn cSwap(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (s.args.len != 1) return false;
    const n = s.name;
    const t = unsignedWidth(n[n.len - 2 ..]) orelse unsignedWidth(n[2..4]) orelse if (n[4] == 's') Type.u16 else Type.u32;
    const got = try c.argAloneType(s.args[0]);
    if (got != .err) try swap(c, s.e, s.at, n, t, s.args[0], got, std.mem.startsWith(u8, n, "le") or std.mem.startsWith(u8, n, "htole"));
    return true;
}

/// Unresolved C spelling; a function actually declared in c.h is a C ABI call.
fn memcpyHabit(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (s.args.len != 3) return false;
    const dst = memoryOperand(s.args[0]);
    const src = memoryOperand(s.args[1]);
    const to = try c.argAloneType(dst);
    const from = try c.argAloneType(src);
    // C's `memcpy(&bits, &x, sizeof bits)` between a float and the integer of its width:
    // its bits, which byte order doesn't change. A count of bytes written as a number is the
    // float's whole width.
    const float = if (to.isFloat()) to else from;
    const pair = to.isFloat() != from.isFloat() and float.bitsPair().? == (if (to.isFloat()) from else to);
    const whole = if (std.fmt.parseInt(u16, c.source(s.args[2]), 10)) |n| pair and n * 8 == float.bitsPair().?.bits() else |_| true;
    if (pair and whole) {
        try c.argAlone(s.args[2]);
        const call = try c.print("{s}.{s}({s})", .{ @tagName(float), if (to.isFloat()) "from_bits" else "to_bits", try c.text(src) });
        try c.reportEdit(s.at, "float-bits", try c.print("copying memory between {f} and {f} reads a float's bits, and here {s}", .{ diag.an(@tagName(from)), diag.an(@tagName(to)), if (to.isFloat()) try c.print("`{s}.from_bits(n)` makes the float of them", .{@tagName(float)}) else try c.print("`{s}.to_bits(x)` gives them", .{@tagName(float)}) }), s.edit(try c.print("{s} = {s}", .{ try c.text(dst), call })));
        return true;
    }
    const read = word(to) != null and word(from) == null;
    const t = if (read) to else from;
    const w = word(t) orelse return false;
    try c.argAlone(s.args[2]);
    const bytes = if (read) src else dst;
    const n = w.bits() / 8;
    const b = try c.defaultSide(bytes);
    const fix = if (read)
        try c.print("read the field's bytes explicitly, for example `{s} = {s}.from_little_endian({s}[..<{d}])` for a little-endian field", .{ try c.text(dst), @tagName(t), b, n })
    else
        try c.print("write the field's bytes explicitly, for example `{s}[..<{d}] = {s}.to_little_endian({s})` for a little-endian field", .{ b, n, @tagName(t), try c.text(src) });
    try c.report(s.at, "byte-order-habit", "copying a number's memory leaves the field's byte order implicit", fix);
    return true;
}

fn unborrow(e: *const ast.Expr) *const ast.Expr {
    const x = strip(e);
    return if (x.kind == .borrow_mut) x.kind.borrow_mut else e;
}

fn memoryOperand(e: *const ast.Expr) *const ast.Expr {
    const k = strip(e).kind;
    if (k != .path_call or k.path_call.args.len != 1 or !std.mem.eql(u8, k.path_call.module.text, "ptr") or !std.mem.eql(u8, k.path_call.name.text, "of")) return unborrow(e);
    return unborrow(k.path_call.args[0]);
}

pub fn isThreeBytes(n: []const u8) bool {
    return oneOf(n, &.{ "u24", "i24" });
}

pub const three_byte_fix = "for a three-byte field use `u32.to_big_endian(u32(n))[1..]` as an argument, or bind `let four = u32.to_big_endian(u32(n))` and use `four[1..]`; to read, prepend a zero byte (sign-extend a signed field) and use `u32.from_big_endian` (or `i32.from_big_endian`)";

fn threeBytes(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (s.module != null or c.namesType(s.qualifier)) return false;
    for (s.args) |a| try c.argAlone(a);
    try c.report(s.at, "byte-order-habit", "there is no three-byte number type", three_byte_fix);
    return true;
}

pub fn arrayTypeCall(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    const call = e.kind.method_call;
    if (call.args.len != 1 or !oneOf(call.name.text, &.{ "little_endian", "big_endian" })) return false;
    const a = c.table.list.arrayOf(t).?;
    if (a.item != .u8) return false;
    const got = try c.argAloneType(call.args[0]);
    if (got == .err) return true;
    const field: Type = switch (a.len) {
        2 => .u16,
        4 => .u32,
        8 => .u64,
        else => {
            try c.report(call.name.start, "byte-order-habit", "an array type has no byte-order conversion", if (a.len == 3) three_byte_fix else "choose a 2-, 4-, or 8-byte number type and call its `to_little_endian` or `to_big_endian`");
            return true;
        },
    };
    const number = if (word(got) == field) got else field;
    try report(c, e, call.name.start, call.name.text, .make(false, call.name.text[0] == 'b'), number, call.args[0], got, t);
    return true;
}

fn isBytes(c: *Checker, t: Type) bool {
    if (t == .string) return true;
    if (c.table.list.arrayOf(t)) |a| return a.item == .u8;
    if (c.table.list.listOf(t)) |l| return l.item == .u8;
    return false;
}

pub fn jsBuffer(c: *Checker, e: *const ast.Expr, receiver: Type, want: ?Type) habits.Error!bool {
    const call = e.kind.method_call;
    const n = call.name.text;
    if (n.len < 12 or !isBytes(c, receiver)) return false;
    const read = std.mem.startsWith(u8, n, "readUInt");
    if (!read and !std.mem.startsWith(u8, n, "writeUInt")) return false;
    const big = std.mem.eql(u8, n[n.len - 2 ..], "BE");
    if (!big and !std.mem.eql(u8, n[n.len - 2 ..], "LE")) return false;
    const t = unsignedWidth(n[(if (read) @as(usize, 8) else 9) .. n.len - 2]) orelse return false;
    if (call.args.len != (if (read) @as(usize, 1) else 2)) return false;
    const pos = call.args[call.args.len - 1];
    if (read) {
        try readAt(c, e, call.object, pos, t, big, receiver, want);
    } else {
        try c.argAlone(pos);
        try c.argAlone(call.args[0]);
        const buf = try c.defaultSide(call.object);
        const at = try c.boundText(pos);
        try c.report(call.name.start, "byte-order-habit", "a byte-order write makes a fixed-width array of bytes", try c.print("assign it to the run: `{s}[{s}..<" ++ binaryRangeBound("{s} + {d}") ++ "] = {s}.{s}({s})`", .{ buf, at, at, t.bits() / 8, @tagName(t), @tagName(Op.make(false, big)), try c.text(call.args[0]) }));
    }
    return true;
}

fn readAt(c: *Checker, e: *const ast.Expr, bytes: *const ast.Expr, pos: *const ast.Expr, t: Type, big: bool, buffer_type: Type, want: ?Type) habits.Error!void {
    const got = try c.expr(pos, .usize);
    const k = try c.boundText(pos);
    const buf = try c.defaultSide(bytes);
    const n = word(t).?.bits() / 8;
    const op = Op.make(true, big);
    const msg = "a byte-order read names the type and takes exactly the field's bytes";
    const at = e.kind.method_call.name.start;
    const replacement = try c.print("{s}.{s}({s}[{s}..<" ++ binaryRangeBound("{s} + {d}") ++ "])", .{ @tagName(t), @tagName(op), buf, k, k, n });
    if (got.type == .usize and (got.kind == .local or got.kind == .int)) {
        if (got.kind == .int) {
            const end = got.kind.int + n;
            const len = if (c.table.list.arrayOf(buffer_type)) |a| a.len else std.math.maxInt(u64);
            if (end > len) return c.report(at, "byte-order-habit", msg, try c.print("use `{s}.{s}` on a {d}-byte run; the written offset does not leave room for the field", .{ @tagName(t), @tagName(op), n }));
        }
        if (want == null or want.? == t) return c.reportEdit(at, "byte-order-habit", msg, .of(e, replacement));
        return c.report(at, "byte-order-habit", msg, try c.print("read with `{s}`, then convert the result explicitly if a `{s}` is needed", .{ replacement, try c.tn(want.?) }));
    }
    // Do not write a fix that evaluates a call or other effectful offset twice.
    return c.report(at, "byte-order-habit", msg, try c.print("bind the field's offset to a `usize` first, then write `{s}.{s}({s}[at..<" ++ binaryRangeBound("at + {d}") ++ "])`", .{ @tagName(t), @tagName(op), buf, n }));
}

/// `DataView(bytes).getUint32(at, true)` before checking the nonexistent receiver.
pub fn dataView(c: *Checker, e: *const ast.Expr, want: ?Type) habits.Error!bool {
    const call = e.kind.method_call;
    const obj = strip(call.object).kind;
    if (obj != .call or obj.call.args.len != 1 or !std.mem.eql(u8, obj.call.callee.text, "DataView")) return false;
    if (c.findFn("DataView") != null or c.findLocal("DataView") != null or c.namesType("DataView")) return false;
    if (call.args.len != 1 and call.args.len != 2) return false;
    const n = call.name.text;
    const t: Type = if (std.mem.startsWith(u8, n, "getUint")) unsignedWidth(n[7..]) orelse return false else if (std.mem.eql(u8, n, "getFloat32")) .f32 else if (std.mem.eql(u8, n, "getFloat64")) .f64 else return false;
    const bytes = obj.call.args[0];
    const bt = try c.argAloneType(bytes);
    if (bt == .err) return true;
    if (!isBytes(c, bt)) return false;
    const little = if (call.args.len == 1) false else blk: {
        const k = strip(call.args[1]).kind;
        if (k != .bool) {
            try c.argAlone(call.args[0]);
            try c.argAlone(call.args[1]);
            try c.report(call.name.start, "byte-order-habit", "a byte-order read names the order, not a flag", try c.print("test the flag and choose `{0s}.from_little_endian(run)` or `{0s}.from_big_endian(run)` on the exact byte run", .{@tagName(t)}));
            return true;
        }
        break :blk k.bool;
    };
    try readAt(c, e, bytes, call.args[0], t, !little, bt, want);
    return true;
}
