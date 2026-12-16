//! The side file of a package's `c.h` (src/design/build.md, Implementation): `#include` of it,
//! then a `_Static_assert` for each `c::` name the program uses, that the C compiler reads it
//! as the table did: function types, including the size, sign and rank of integers and
//! of ones behind pointer parameters and results; constants; scalar typedefs and enums; and record
//! layout (size, alignment and each field's offset, size and kind). Aro's misreading, or
//! a header that says one thing to Aro and another to the C compiler (as glibc does through
//! `__GNUC__`), is then an error of the build. Then, for each function
//! the program calls that the header defines, as a `static inline` one, a wrapper out of
//! line that calls it under the symbol native code imports. Definitions from `c.h` with
//! external linkage are weak (`Table.symbols`). The side file is compiled and cached
//! separately (`objects.zig`) and linked when it holds a wrapper (`driver/c_build.zig`, `checkSides`).

const std = @import("std");
const Namespace = @import("c_namespace.zig").Namespace;
const Allocator = std.mem.Allocator;
const C = @import("checked.zig");
const c_header = @import("c_header_table.zig");

/// The side file of `h`, and its assertions, whose message a failed one shows in the C
/// compiler's errors; `wraps`: it defines a wrapper, which the program links.
pub const Side = struct { text: []const u8, asserts: []const Assertion, wraps: bool };

/// One assertion's message, and where the declaration it is about is.
pub const Assertion = struct { message: []const u8, at: c_header.Where };

/// The same prologue is preprocessed alone to find the C compiler's visible names.
pub fn prologue(w: *std.Io.Writer, h: C.CHeader) !void {
    try w.writeAll("/* What kova read of `c.h`, checked by the C compiler. */\n");
    // What `c.h` defines with a symbol, weak: a C source that includes it defines it too,
    // and the link keeps the source's, or this one where none does, so a variable is one
    // variable. Before the definitions, where Clang takes it.
    for (h.table.symbols) |name| try w.print("#pragma weak {s}\n", .{name});
    try w.print("#include \"{s}\"\n", .{h.path});
}

pub fn hasBridges(h: C.CHeader) bool {
    if (h.pointer_calls.len != 0) return true;
    for (h.externs) |x| if (x.wraps != null) return true;
    return false;
}

pub fn side(arena: Allocator, h: C.CHeader, ns: Namespace) !Side {
    var w: std.Io.Writer.Allocating = .init(arena);
    var messages: std.ArrayList(Assertion) = .empty;
    const t = h.table;
    try prologue(&w.writer, h);
    var sized: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (h.names) |name| {
        var said: std.ArrayList([]const u8) = .empty;
        var cond: std.ArrayList([]const u8) = .empty;
        var at: c_header.Where = undefined;
        if (t.functions.get(name)) |f| {
            at = f.at;
            try cond.append(arena, try std.fmt.allocPrint(arena, "_Generic(&{s}, {s}: 1, default: 0)", .{ name, f.c_type }));
            try said.append(arena, try std.fmt.allocPrint(arena, "`c::{s}` as `{s}`, and the C compiler reads another type", .{ name, f.c_type }));
            // The ABI of each C type it takes and gives: once each.
            for (f.params, f.c_params) |p, cp| try sizeOf(arena, &sized, &messages, &w.writer, cp, p, f.at);
            try sizeOf(arena, &sized, &messages, &w.writer, f.c_result, f.result, f.at);
        } else if (t.constants.get(name)) |k| {
            at = k.at;
            switch (k.value) {
                .int => |n| try cond.append(arena, try std.fmt.allocPrint(arena, "({s}) == {s} && (({s}) < 0) == {d}", .{ name, try intLiteral(arena, n), name, @intFromBool(n < 0) })),
                .float => |x| try cond.append(arena, try std.fmt.allocPrint(arena, "(double)({s}) == {x}", .{ name, x })),
                .string => |s| try cond.append(arena, try std.fmt.allocPrint(arena, "sizeof({s}) == {d}", .{ name, s.len + 1 })),
            }
            try said.append(arena, try std.fmt.allocPrint(arena, "`c::{s}` as {f}, and the C compiler reads another value", .{ name, Value{ .v = k.value } }));
        } else if (recordOf(arena, t, name)) |spelling| {
            try record(arena, &messages, &w.writer, t, spelling, t.records.get(spelling).?);
            continue;
        } else if (t.typedefs.get(name)) |td| {
            try sizeOf(arena, &sized, &messages, &w.writer, name, td.type, td.at);
            continue;
        } else if (std.mem.startsWith(u8, name, "enum_")) {
            // `c::enum_color`, C's `enum color`.
            const spelled = try std.fmt.allocPrint(arena, "enum {s}", .{name["enum_".len..]});
            if (t.enums.get(spelled)) |e| try sizeOf(arena, &sized, &messages, &w.writer, spelled, e.type, e.at);
            continue;
        } else continue;
        for (cond.items, said.items) |x, s| try assert(arena, &messages, &w.writer, x, s, at);
    }
    // A field a macro names, through the macro: `offsetof(struct stat, st_mtime)`.
    for (h.macro_fields) |m| {
        try assert(arena, &messages, &w.writer, try std.fmt.allocPrint(arena, "__builtin_offsetof({s}, {s}) == {d} && sizeof((({s} *)0)->{s}) == {d}", .{ m.holder, m.name, m.offset, m.holder, m.name, m.size }), try std.fmt.allocPrint(arena, "`{s}`'s `{s}` at offset {d}, {d} bytes, and the C compiler reads another", .{ m.holder, m.name, m.offset, m.size }), m.at);
    }
    var wraps = false;
    if (h.pointer_calls.len != 0) try w.writer.writeAll("#include <stdint.h>\n");
    for (h.pointer_calls) |call| {
        const ft = call.type;
        try w.writer.print("{s} {s}(", .{ indirectType(ft.result, ft.c_result), ns.private(call.symbol) });
        if (call.native == null) try w.writer.writeAll("void *f") else if (ft.params.len == 0) try w.writer.writeAll("void");
        for (ft.params, ft.c_params, 0..) |p, spelled, i| try w.writer.print("{s}{s} a{d}", .{ if (call.native == null or i != 0) ", " else "", indirectType(p, spelled), i });
        try w.writer.print(") {{ {s}", .{if (ft.result == .void) "" else "return "});
        if (call.native) |name| try w.writer.print("{s}(", .{name}) else try w.writer.print("(({s})f)(", .{ft.spelling});
        for (ft.params, 0..) |_, i| try w.writer.print("{s}a{d}", .{ if (i == 0) "" else ", ", i });
        try w.writer.writeAll("); }\n");
        wraps = true;
    }
    for (h.externs) |x| {
        const name = x.wraps orelse continue;
        const f = t.functions.get(name).?;
        // Define the wrapper under its generated symbol. The original function is
        // already declared by the included header.
        const decl = try std.mem.replaceOwned(u8, arena, f.type.declarator, "\x01", ns.private(x.symbol));
        try w.writer.print("{s} {{ {s}{s}(", .{ decl, if (f.result == .void) "" else "return ", name });
        for (0..f.params.len) |k| try w.writer.print("{s}a{d}", .{ if (k == 0) "" else ", ", k });
        try w.writer.writeAll("); }\n");
        wraps = true;
    }
    return .{ .text = w.written(), .asserts = messages.items, .wraps = wraps };
}

/// The bridge to a `ptr::call` compiled without `c.h` uses `ExternC`'s pointer ABI.
fn indirectType(ct: c_header.CType, spelled: []const u8) []const u8 {
    return switch (ct) {
        .pointer => |p| if (p.@"const") "const void *" else "void *",
        .int => |n| n.spelling(),
        else => spelled,
    };
}

/// The spelling of the C struct `name`, as the program names it, `struct_stat` or `div_t`,
/// for a checked C record; null for any other name.
fn recordOf(arena: Allocator, t: *const c_header.Table, name: []const u8) ?[]const u8 {
    if (t.typedefs.get(name)) |td| return if (td.type == .record and t.records.contains(td.type.record)) td.type.record else null;
    const k = std.mem.indexOfScalar(u8, name, '_') orelse return null;
    const spelled = std.fmt.allocPrint(arena, "{s} {s}", .{ name[0..k], name[k + 1 ..] }) catch return null;
    if (t.records.contains(spelled)) return spelled;
    // One with no name of its own, by its holder's spelling: `struct_in6_addr.__in6_u`.
    for (t.records.keys()) |key| if (std.mem.eql(u8, key, name)) return key;
    return null;
}

/// Check the C compiler's layout against the table: size and alignment, and each
/// field's offset, size and kind of type.
/// One with no name of its own C writes as `r.c_type`; a member with no name has its
/// fields asserted in its holder's.
fn record(arena: Allocator, messages: *std.ArrayList(Assertion), w: *std.Io.Writer, t: *const c_header.Table, spelling: []const u8, r: c_header.Record) !void {
    const ct = r.c_type orelse return;
    try assert(arena, messages, w, try std.fmt.allocPrint(arena, "sizeof({s}) == {d} && _Alignof({s}) == {d}", .{ ct, r.size, ct, r.alignment }), try std.fmt.allocPrint(arena, "`{s}` as {d} bytes, aligned to {d}, and the C compiler lays it out otherwise", .{ spelling, r.size, r.alignment }), r.at);
    try fieldsOf(arena, messages, w, t, spelling, ct, r, 0, r.at);
}

/// Asserts each field of `r`, at `base` bytes into `holder`, which C writes `ct`.
fn fieldsOf(arena: Allocator, messages: *std.ArrayList(Assertion), w: *std.Io.Writer, t: *const c_header.Table, holder: []const u8, ct: []const u8, r: c_header.Record, base: u64, at_: c_header.Where) !void {
    for (r.fields) |f| {
        // A bit-field has no offset `offsetof` reads; a flexible array member no size.
        if (f.bits != null or (f.size == 0 and f.type == .unsupported)) continue;
        if (f.name.len == 0) {
            const inner = t.records.get(f.type.record) orelse continue;
            try fieldsOf(arena, messages, w, t, holder, ct, inner, base + f.offset_bits / 8, at_);
            continue;
        }
        const place = try std.fmt.allocPrint(arena, "(({s} *)0)->{s}", .{ ct, f.name });
        var cond: std.ArrayList(u8) = .empty;
        try cond.print(arena, "__builtin_offsetof({s}, {s}) == {d} && sizeof({s}) == {d}", .{ ct, f.name, base + f.offset_bits / 8, place, f.size });
        // An array's kind is its items'.
        var item = f.type;
        var at = place;
        while (item == .array) : (item = item.array.item.*) at = try std.fmt.allocPrint(arena, "{s}[0]", .{at});
        switch (item) {
            .int => |i| if (!i.char and !f.@"volatile") try cond.print(arena, " && ((__typeof__({s}))-1 < 0) == {d}", .{ at, @intFromBool(i.signed) }),
            .float => |bits| if (!f.@"volatile") try cond.print(arena, " && _Generic({s}, {s}: 1, default: 0)", .{ at, if (bits == 32) "float" else "double" }),
            .bool => try cond.print(arena, " && _Generic({s}, _Bool: 1, default: 0)", .{at}),
            .record => |inner| if (recordC(t, inner)) |x| try cond.print(arena, " && __builtin_types_compatible_p(__typeof__({s}), {s})", .{ at, x }),
            // What a pointer field points to is read through it (`ptr::read`): a number's
            // size and sign, a record's type.
            .pointer => |p| switch (p.to.*) {
                .int => |i| {
                    try cond.print(arena, " && sizeof(*{s}) == {d}", .{ at, i.bits / 8 });
                    if (!i.char) try cond.print(arena, " && ((__typeof__(*{s}))-1 < 0) == {d}", .{ at, @intFromBool(i.signed) });
                },
                .float => |bits| try cond.print(arena, " && _Generic(*{s}, {s}: 1, default: 0)", .{ at, if (bits == 32) "float" else "double" }),
                .record => |inner| if (recordC(t, inner)) |x| try cond.print(arena, " && __builtin_types_compatible_p(__typeof__(*{s}), {s})", .{ at, x }),
                else => {},
            },
            else => {},
        }
        // A field named as a macro, as `sa_handler` is, is named here with the macro put away.
        const hidden = t.macros.contains(f.name);
        if (hidden) try w.print("#pragma push_macro(\"{s}\")\n#undef {s}\n", .{ f.name, f.name });
        try assert(arena, messages, w, cond.items, try std.fmt.allocPrint(arena, "`{s}`'s field `{s}` at offset {d}, {d} bytes, {s}, and the C compiler reads another", .{ holder, f.name, base + f.offset_bits / 8, f.size, try typeText(arena, item) }), at_);
        if (hidden) try w.print("#pragma pop_macro(\"{s}\")\n", .{f.name});
    }
}

/// Record `spelling` of `t` as C writes it, where it can (see `Record.c_type`).
fn recordC(t: *const c_header.Table, spelling: []const u8) ?[]const u8 {
    const r = t.records.get(spelling) orelse return spelling;
    return r.c_type;
}

/// A C type's kind, as an assertion's message names it: "a signed integer", "`struct timespec`".
fn typeText(arena: Allocator, ct: c_header.CType) ![]const u8 {
    return switch (ct) {
        .int => |i| if (i.char) "a `char`" else if (i.signed) "a signed integer" else "an unsigned integer",
        .float => |bits| if (bits == 32) "a `float`" else "a `double`",
        .bool => "a `bool`",
        .record => |r| std.fmt.allocPrint(arena, "a `{s}`", .{r}),
        .pointer => "a pointer",
        else => "of its type",
    };
}

/// Asserts the scalar type `c_type` against its underlying type as Aro read it, once.
fn sizeOf(arena: Allocator, sized: *std.StringArrayHashMapUnmanaged(void), messages: *std.ArrayList(Assertion), w: *std.Io.Writer, c_type: []const u8, ct: c_header.CType, at: c_header.Where) !void {
    if (std.mem.eql(u8, c_type, "void") or (try sized.getOrPut(arena, c_type)).found_existing) return;
    switch (ct) {
        .int => |i| try integerAbi(arena, messages, w, c_type, try std.fmt.allocPrint(arena, "`{s}`", .{c_type}), i, at),
        .pointer => |p| switch (p.to.*) {
            .int => |i| {
                // Inspect the C compiler's actual pointee: either the integer or
                // the pointer itself may have been named by a typedef.
                const actual = try std.fmt.allocPrint(arena, "__typeof__(*(({s})0))", .{c_type});
                const label = try std.fmt.allocPrint(arena, "the pointee of `{s}`", .{c_type});
                try integerAbi(arena, messages, w, actual, label, i, at);
            },
            .float, .bool => try sizeOf(arena, sized, messages, w, p.to_c, p.to.*, at),
            else => {},
        },
        .float => |bits| try assert(arena, messages, w, try std.fmt.allocPrint(arena, "sizeof({s}) == {d} && _Generic(({s})0, float: 1, double: 1, default: 0)", .{ c_type, bits / 8, c_type }), try std.fmt.allocPrint(arena, "`{s}` as a {d}-bit float, and the C compiler reads another type", .{ c_type, bits }), at),
        .bool => try assert(arena, messages, w, try std.fmt.allocPrint(arena, "_Generic(({s})0, _Bool: 1, default: 0)", .{c_type}), try std.fmt.allocPrint(arena, "`{s}` as a `_Bool`, and the C compiler reads another type", .{c_type}), at),
        else => {},
    }
}

/// A function-type assertion can pass when both sides spell a typedef alike but
/// mean different types of the same width. Compare with the native rank as well.
fn integerAbi(arena: Allocator, messages: *std.ArrayList(Assertion), w: *std.Io.Writer, actual: []const u8, label: []const u8, i: c_header.CType.Int, at: c_header.Where) !void {
    const spelled = i.spelling();
    try assert(arena, messages, w, try std.fmt.allocPrint(arena, "sizeof({s}) == {d} && __builtin_types_compatible_p({s}, {s})", .{ actual, i.bits / 8, actual, spelled }), try std.fmt.allocPrint(arena, "{s} as {d}-bit `{s}`, and the C compiler reads another integer type", .{ label, i.bits, spelled }), at);
}

/// One assertion, `cond`, whose message says kova read what `said` says.
fn assert(arena: Allocator, messages: *std.ArrayList(Assertion), w: *std.Io.Writer, cond: []const u8, said: []const u8, at: c_header.Where) !void {
    const message = try std.fmt.allocPrint(arena, "kova read {s}", .{said});
    try messages.append(arena, .{ .message = message, .at = at });
    try w.print("_Static_assert({s}, \"{f}\");\n", .{ cond, Quoted{ .s = message } });
}

/// An integer as a C literal of its value: `42`, `(-7LL)`, `18446744073709551615ULL`.
fn intLiteral(arena: Allocator, n: i128) ![]const u8 {
    if (n == std.math.minInt(i64)) return "(-9223372036854775807LL - 1)";
    if (n < 0) return std.fmt.allocPrint(arena, "({d}LL)", .{n});
    return std.fmt.allocPrint(arena, "{d}ULL", .{n});
}

/// A constant's value, as a message shows it: `1`, `1.5`, `"text"`.
const Value = struct {
    v: c_header.Value,

    pub fn format(x: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (x.v) {
            .int => |n| try w.print("{d}", .{n}),
            .float => |f| try w.print("{d}", .{f}),
            .string => |s| try w.print("a string of {d} bytes", .{s.len}),
        }
    }
};

/// Text inside a C string literal: `"`, `\` and `?` escaped, a byte outside printable ASCII
/// in octal.
const Quoted = struct {
    s: []const u8,

    pub fn format(q: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (q.s) |b| switch (b) {
            '"', '\\', '?' => try w.print("\\{c}", .{b}),
            0x20...0x21, 0x23...0x3e, 0x40...0x5b, 0x5d...0x7e => try w.writeByte(b),
            else => try w.print("\\{o:0>3}", .{b}),
        };
    }
};
