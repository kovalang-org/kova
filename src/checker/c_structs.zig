//! C structs and unions (design/c-abi.md, C structs, unions and function pointers): a struct or union of a package's `c.h`, named `c::struct_timespec`,
//! `c::union_sigval` or by its typedef, `c::div_t`, is a type of the module, made the first
//! time it is named (see `recordType`), whose fields are C's, any word after the `.`, a
//! reserved word included. Native lowering uses the layout from the table (`C.CRecord`);
//! `representableLayout` checks that the offsets, size and alignment are representable. It is plain data, has no literal, `c::T.zero()` makes one, every byte
//! zero, has no `==`, and formats as its type's name. A `bool` C wrote reads as "not zero". A
//! pointer field is `?Ptr<T>`, as a pointer result is, a function pointer's too
//! (`c_callbacks.zig`). After `.` a name is found as C finds it (`field`): a field macro, a
//! field, a field of a member with no name (`CField`). A union is one place, and a field off
//! its alignment is borrowed as a copy (`union_mark`, `offAlign`). A bit-field and a field of no
//! form here are held, read in C (`c-field`).
//!
//! Not built: a struct `c.h` declares without its fields, known only behind a pointer.

const Infos = @import("tables.zig").Infos;
const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const c_header = @import("../c_header.zig");
const Type = C.Type;
const CType = c_header.CType;
const Checker = @import("../checker.zig").Checker;
const report = @import("../checker.zig").report;
const Types = @import("types.zig").Types;
const TypeInfo = @import("types.zig").TypeInfo;
const Method = @import("calls.zig").Method;
const typeOf = @import("c_names.zig").typeOf;
const pointerHere = @import("c_names.zig").pointerHere;

/// The record of `c.h` that `name`, after `c::`, names in `t`: `struct_x` for C's `struct
/// x`, `union_x` for `union x`, one with its fields or one a typedef names, or a typedef of
/// one, as `div_t` or `FILE`. Its spelling, `struct stat`; null when `name` names no record.
pub fn spellingOf(t: *const c_header.Table, name: []const u8) ?[]const u8 {
    if (t.typedefs.get(name)) |td| return if (td.type == .record) td.type.record else null;
    for ([_][]const u8{ "struct", "union" }) |keyword| if (name.len > keyword.len + 1 and std.mem.startsWith(u8, name, keyword) and name[keyword.len] == '_') {
        const rest = name[keyword.len + 1 ..];
        for (t.records.keys()) |k| if (spells(k, keyword, rest)) return k;
        for (t.typedefs.values()) |td| if (td.type == .record and spells(td.type.record, keyword, rest)) return td.type.record;
    };
    return null;
}

/// Whether `k` is `keyword rest`, as `struct stat`.
fn spells(k: []const u8, keyword: []const u8, rest: []const u8) bool {
    return k.len == keyword.len + 1 + rest.len and std.mem.startsWith(u8, k, keyword) and k[keyword.len] == ' ' and std.mem.endsWith(u8, k, rest);
}

/// The name the program shows record `spelling` of `t` by: a typedef that names it, the
/// first without a leading `_`, `c::FILE` for `struct _IO_FILE`; else `c::struct_stat`.
pub fn shownName(arena: std.mem.Allocator, t: *const c_header.Table, spelling: []const u8) ![]const u8 {
    for (t.typedefs.keys(), t.typedefs.values()) |name, td| {
        if (td.type == .record and std.mem.eql(u8, td.type.record, spelling) and name.len > 0 and name[0] != '_') return std.fmt.allocPrint(arena, "c::{s}", .{name});
    }
    return std.fmt.allocPrint(arena, "c::{s}", .{try std.mem.replaceOwned(u8, arena, spelling, " ", "_")});
}

/// The name the program shows a `?*` to record `spelling` of `t` by, where no typedef names
/// the record itself: a typedef of the pointer, the first without a leading `_`, `c::gzFile`
/// for `struct gzFile_s *`, as the source writes it; else null, and `?*` before the
/// record's name shows it.
fn pointerShown(arena: std.mem.Allocator, t: *const c_header.Table, spelling: []const u8) !?[]const u8 {
    for (t.typedefs.keys(), t.typedefs.values()) |name, td| {
        if (td.type == .record and std.mem.eql(u8, td.type.record, spelling) and name.len > 0 and name[0] != '_') return null;
    }
    for (t.typedefs.keys(), t.typedefs.values()) |name, td| {
        if (td.type != .pointer or name.len == 0 or name[0] == '_') continue;
        const to = td.type.pointer.to.*;
        if (to == .record and std.mem.eql(u8, to.record, spelling)) return try std.fmt.allocPrint(arena, "c::{s}", .{name});
    }
    return null;
}

/// Why C struct `t` isn't built yet, before "not built yet"; null for any other type, and
/// for one that is.
pub fn unbuilt(types: Infos, t: Type) ?[]const u8 {
    const i = t.namedIndex() orelse return null;
    const r = infoAt(types, i).c_record orelse return null;
    return r.unbuilt;
}

/// The type of the record `spelling` of header `h`, named in `src`, made the first time:
/// one restated member for member, or one not built yet, known only behind a pointer, whose
/// `C.CRecord.unbuilt` says why (see the file's header). Each record it holds by value is
/// made too, and each one built is added to `h.used`, for the side file.
pub fn recordType(ts: *Types, h: *c_header.Header, spelling: []const u8, src: *const diag.Source) error{OutOfMemory}!Type {
    const arena = ts.arena;
    const key: Types.Made.CSpelling = .{ .header = h.path, .spelling = spelling };
    if (ts.made.get(.{ .c_record = &key })) |i| return Type.ofNamed(i);
    const t = &h.table.?;
    const name = try shownName(arena, t, spelling);
    const record = try arena.create(C.CRecord);
    record.* = .{ .spelling = spelling, .header = h.path, .size = 0, .alignment = 0, .natural_alignment = 0, .members = &.{} };
    // Made before its fields, which may point back to it, as `struct node *next`.
    const i: u32 = @intCast(ts.typeSlice().len);
    try ts.appendType(.{ .name = name, .src = src, .public = true, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{}, .c_record = record, .identity_header = .{ .package = h.prefix, .name = if (std.mem.eql(u8, h.prefix, "std")) h.shown else "c.h", .table = t }, .seen = ts.spotSeen() });
    const owned = try arena.create(Types.Made.CSpelling);
    owned.* = key;
    try ts.made.put(arena, .{ .c_record = owned }, i);
    var fields: std.ArrayList(TypeInfo.Field) = .empty;
    if (try restated(ts, h, spelling, name, src, record, &fields)) |why| {
        record.* = .{ .spelling = spelling, .header = h.path, .size = 0, .alignment = 0, .natural_alignment = 0, .members = &.{}, .unbuilt = why };
        fields = .empty;
    } else try ts.useCName(h, try std.mem.replaceOwned(u8, arena, name["c::".len..], " ", "_"), true);
    record.pointer_shown = try pointerShown(arena, t, spelling);
    ts.typeAt(i).fields = fields.items;
    // A field macro adds a field later (`macroField`), but of a type a member of it holds
    // already, which changes nothing `Held` or `threadBound` reads.
    ts.typeAt(i).settled = true;
    return Type.ofNamed(i);
}

/// Where a field of a C struct or union is in it, beside its type here (see `TypeInfo.Field.c`).
pub const CField = struct {
    /// The place it is, for borrowing and narrowing (`flow.Path`): C's names from its holder,
    /// each field of a union marked (`union_mark`), so two fields of one union meet.
    place: []const []const u8,
    /// In bytes from its holder's start, and its type's size and alignment.
    offset: u64,
    size: u64,
    alignment: u64,
    /// A member with no name, which no body names.
    anonymous: bool = false,
    /// Reached through the `#define` of `c.h` on this line, as `st_mtime`.
    macro: ?[]const u8 = null,
};

/// Before a step of a place (`flow.Path`) that is a field of a C union: two such steps
/// after one holder are one place.
pub const union_mark = "|";

/// Fills `record`, the record `spelling` of `h`, shown as `name`, and `fields`, those a body
/// reaches, from the table; or why it can't be restated member for member.
fn restated(ts: *Types, h: *c_header.Header, spelling: []const u8, name: []const u8, src: *const diag.Source, record: *C.CRecord, fields: *std.ArrayList(TypeInfo.Field)) error{OutOfMemory}!?[]const u8 {
    const arena = ts.arena;
    const rec = h.table.?.records.get(spelling) orelse return try std.fmt.allocPrint(arena, "`{s}` is a C struct `c.h` declares without its fields, so it is reached only through a pointer C hands over, and its value is", .{name});
    const kind = if (rec.@"union") "union" else "struct";
    if (rec.fields.len == 0) return try std.fmt.allocPrint(arena, "`{s}` has no fields, and a C {s} with none is", .{ name, kind });
    if (!representableLayout(rec)) return try std.fmt.allocPrint(arena, "C lays `{s}` out as {d} bytes aligned to {d}, which its fields' types and C's attributes don't restate; such a C {s} is", .{ name, rec.size, rec.alignment, kind });
    var members: std.ArrayList(C.CRecord.Member) = .empty;
    var anon: u32 = 0;
    for (rec.fields, 0..) |f, k| {
        const last = k + 1 == rec.fields.len;
        var m: C.CRecord.Member = .{ .name = f.name, .offset = f.offset_bits / 8, .field = null, .c_type = f.c_type };
        // A flexible array member is no field, and adds nothing C's size doesn't (its
        // alignment the struct's attribute gives).
        if (last and f.size == 0 and f.type == .unsupported) continue;
        if (f.bits) |w| {
            m.bits = w;
            m.bit_shift = @truncate(f.offset_bits);
            _ = c_header.numberText(f.type) orelse return try std.fmt.allocPrint(arena, "`{s}` has a bit-field of a type with no form here, and a C {s} with one is", .{ name, kind });
            m.no_form = true;
            m.why = "a bit-field";
            try members.append(arena, m);
            continue;
        }
        // A member with no name: a field of its own, which no body names, whose fields
        // are this one's.
        if (f.name.len == 0) {
            anon += 1;
            m.name = try std.fmt.allocPrint(arena, "kova_anon{d}", .{anon});
            const t = try recordType(ts, h, f.type.record, src);
            if (unbuilt(ts.typeSlice(), t)) |why| return try std.fmt.allocPrint(arena, "`{s}` holds a C struct or union with no name, and {s}", .{ name, why });
            m.field = @intCast(fields.items.len);
            try fields.append(arena, .{ .name = m.name, .start = 0, .type = t, .public = true, .c = try placed(arena, rec.@"union", m.name, m.offset, f.size, f.alignment, true) });
            try members.append(arena, m);
            for (ts.typeAt(t.namedIndex().?).fields) |inner| {
                const x = inner.c orelse continue;
                if (x.anonymous) continue;
                const outer = try placed(arena, rec.@"union", m.name, m.offset, f.size, f.alignment, false);
                const through = try arena.create(CField);
                through.* = .{
                    .place = try std.mem.concat(arena, []const u8, &.{ outer.place, x.place }),
                    .offset = m.offset + x.offset,
                    .size = x.size,
                    .alignment = x.alignment,
                };
                try fields.append(arena, .{ .name = inner.name, .start = 0, .type = inner.type, .public = true, .c = through });
            }
            continue;
        }
        // No form here: held as C writes its type, read in C.
        const item = innermost(f.type);
        if (f.@"volatile" or item == .unsupported) {
            // CType identifies this even through a typedef; it has no Kova scalar form.
            if (item == .unsupported and std.mem.eql(u8, item.unsupported, "`long double`")) m.long_double = .{ .size = f.size, .item = h.table.?.target.cDataModel().long_double.bytes() };
            const held: ?[]const u8 = if (!f.@"volatile") f.plain else if (item == .pointer) "void *" else c_header.numberText(item);
            _ = held orelse
                return try std.fmt.allocPrint(arena, "`{s}` has a field `{s}` of {s}, which has no form here, and a C {s} with one is", .{ name, f.name, if (item == .unsupported) item.unsupported else "a `volatile` type", kind });
            m.no_form = true;
            m.why = if (f.@"volatile") "a `volatile` field" else try std.fmt.allocPrint(arena, "a field of {s}", .{item.unsupported});
            try members.append(arena, m);
            continue;
        }
        switch (try member(ts, h, src, f.type, &m)) {
            .type => |ft| {
                m.field = @intCast(fields.items.len);
                try fields.append(arena, .{ .name = f.name, .start = 0, .type = ft, .public = true, .c = try placed(arena, rec.@"union", f.name, m.offset, f.size, f.alignment, false) });
            },
            .unbuilt => |what| return try std.fmt.allocPrint(arena, "`{s}` has a field `{s}` of {s}, which has no form here, and a C {s} with one is", .{ name, f.name, what, kind }),
            .nested => |why| return try std.fmt.allocPrint(arena, "`{s}` holds a C struct in its field `{s}`, and {s}", .{ name, f.name, why }),
            .held => {},
        }
        try members.append(arena, m);
    }
    record.* = .{ .spelling = spelling, .header = h.path, .size = rec.size, .alignment = rec.alignment, .natural_alignment = rec.natural_alignment, .members = members.items, .@"union" = rec.@"union" };
    return null;
}

/// Where field `name` is, at `offset` of a struct or, `in_union`, a union (see `CField`).
fn placed(arena: std.mem.Allocator, in_union: bool, name: []const u8, offset: u64, size: u64, alignment: u64, anonymous: bool) !*const CField {
    const step = if (in_union) try std.mem.concat(arena, u8, &.{ union_mark, name }) else name;
    const out = try arena.create(CField);
    out.* = .{ .place = try arena.dupe([]const u8, &.{step}), .offset = offset, .size = size, .alignment = alignment, .anonymous = anonymous };
    return out;
}

/// The item type of `ct`, through each array.
fn innermost(ct: CType) CType {
    var t = ct;
    while (t == .array) t = t.array.item.*;
    return t;
}

/// Whether a packed or unpacked layout matches C's offsets, size and alignment.
/// Check each named bit-field too.
fn representableLayout(rec: c_header.Record) bool {
    for ([_]bool{ false, true }) |pack| {
        var end: u64 = 0;
        var most: u64 = 1;
        const fits = for (rec.fields) |f| {
            if (f.bits) |w| {
                const unit = @max(f.alignment, 1) * 8;
                const crosses = w == 0 or (!pack and end / unit != (end + w - 1) / unit);
                const at = if (rec.@"union") 0 else if (crosses) std.mem.alignForward(u64, end, unit) else end;
                // Match named fields; unnamed ones have no offset C can assert.
                if (f.name.len > 0 and at != f.offset_bits) break false;
                end = @max(end, at + w);
                if (!pack and w > 0 and f.name.len > 0) most = @max(most, f.alignment);
                continue;
            }
            const off = f.offset_bits / 8;
            const own: u64 = if (pack) 1 else @max(f.alignment, 1);
            const after = std.math.divCeil(u64, end, 8) catch unreachable;
            const at = if (rec.@"union") 0 else std.mem.alignForward(u64, after, own);
            var g = own;
            if (off != at) {
                if (off < at) break false;
                g = off & (~off +% 1);
                if (std.mem.alignForward(u64, after, g) != off) break false;
            }
            most = @max(most, g);
            end = @max(end, (off + f.size) * 8);
        } else true;
        if (!fits or rec.alignment < most) continue;
        const size = std.mem.alignForward(u64, std.math.divCeil(u64, end, 8) catch unreachable, rec.alignment);
        if (size != rec.size) continue;
        return true;
    }
    return false;
}

/// What a member of C type `ct` is: a field of a type here, held only (`m` says why),
/// of a record that isn't built (`nested`, why), or of a type with no form here
/// (`unbuilt`, which names it).
const Member = union(enum) { type: Type, held, nested: []const u8, unbuilt: []const u8 };

fn member(ts: *Types, h: *c_header.Header, src: *const diag.Source, ct: CType, m: *C.CRecord.Member) error{OutOfMemory}!Member {
    switch (ct) {
        // A pointer, `?Ptr<T>`, as a pointer result is (`c_names.pointerHere`), to a function too.
        .pointer => |p| {
            if (try pointerHere(ts, h, src, p)) |t| return .{ .type = t };
            m.why = "a C pointer to a type with no form here, which is held, and reading or assigning one is";
            return .held;
        },
        .bool => return .{ .type = .bool },
        .record => |spelling| {
            const t = try recordType(ts, h, spelling, src);
            return if (unbuilt(ts.typeSlice(), t)) |why| .{ .nested = why } else .{ .type = t };
        },
        .array => |a| {
            // C can leave any byte in a `bool`, which only a field reads as "not zero".
            if (a.item.* == .bool) {
                m.why = "an array of C `bool`s, and reading or assigning one is";
                return .held;
            }
            return switch (try member(ts, h, src, a.item.*, m)) {
                .type => |t| .{ .type = try ts.array(a.len, t) },
                else => |x| x,
            };
        },
        .unsupported => |what| return .{ .unbuilt = what },
        else => {
            const t = typeOf(ct) orelse return .{ .unbuilt = "a type the first version has no row for" };
            return if (t == .void) .{ .unbuilt = "`void`" } else .{ .type = t };
        },
    }
}

/// Whether `object` is `c::T`, a type of `c.h` written as a value, as `.zero()` is called on.
pub fn namesCType(c: *Checker, object: *const ast.Expr) bool {
    if (object.kind != .path_call) return false;
    const pc = object.kind.path_call;
    if (!pc.value or !std.mem.eql(u8, pc.module.text, "c")) return false;
    const h = c.file.c orelse return false;
    const t = &h.table.?;
    const name = pc.name.text;
    if (t.typedefs.contains(name)) return true;
    for ([_][]const u8{ "struct_", "union_", "enum_" }) |p| if (std.mem.startsWith(u8, name, p)) return true;
    return false;
}

/// `c::T.name(args)`, `e`, on a C type (see `namesCType`): `c::T.zero()`, the one function a C
/// type has, a value of every byte zero, a C struct's padding included (design/c-abi.md, C structs, unions and function pointers). Null after an error.
pub fn typeCall(c: *Checker, e: *const ast.Expr) !?Method {
    const call = e.kind.method_call;
    const pc = call.object.kind.path_call;
    const written = try c.print("c::{s}", .{pc.name.text});
    const t = try @import("c_names.zig").written(c.diags, c.src, c.file, c.table.list, .{ .text = written, .start = pc.module.start }, null);
    if (t == .err) {
        for (call.args) |a| try c.argAlone(a);
        return null;
    }
    if (!std.mem.eql(u8, call.name.text, "zero") or call.args.len > 0 or call.arrow) {
        for (call.args) |a| try c.argAlone(a);
        const fields = if (t.namedIndex()) |i| c.table.typeAt(i).fields else &.{};
        const v = try c.freshNamed("v");
        const fix = if (fields.len > 0) try c.print("write `var {s} = {s}.zero()`, then assign the fields that aren't zero, as `{s}.{s} = …`", .{ v, written, v, fields[0].name }) else try c.print("write `{s}.zero()`", .{written});
        try c.report(call.name.start, "unknown-function", try c.print("a type of `c.h` has one function, `zero()`, which gives a value of it with every byte zero, and `{s}{s}{s}(…)` is not it", .{ written, if (call.arrow) "->" else ".", call.name.text }), fix);
        return null;
    }
    if (unbuilt(c.table.types(), t)) |why| {
        try @import("c_names.zig").unbuiltRecord(c.diags, c.src, pc.name.start, why, written);
        return null;
    }
    if (t.namedIndex() != null) return .{ .value = try c.new(t, .c_zero) };
    // A typedef of a pointer, C's pointer under its name: every byte zero is `NULL`.
    if (t.isOptional()) return .{ .value = try c.new(t, .null) };
    if (t == .bool) return .{ .value = try c.new(t, .{ .bool = false }) };
    if (t.isFloat()) return .{ .value = try c.new(t, .{ .float = 0 }) };
    return .{ .value = try c.new(t, .{ .int = 0 }) };
}

/// The field `name` of C struct `s`, `r`, read from `object`, or assigned where `write`:
/// its index in the type's fields; null after the error of a member no body reaches, a
/// macro of `c.h` that names no field, or a name that is neither. After `.` a name is
/// found as C finds it: a `#define` with no parameters
/// whose text is names joined by `.`, expanded as the preprocessor does; then a field;
/// then a field of a member with no name.
pub fn field(c: *Checker, s: u32, r: *const C.CRecord, object: *const ast.Expr, name: ast.Name, write: bool) error{OutOfMemory}!?u32 {
    const x = c.source(object);
    if (c.file.c) |h| if (std.mem.eql(u8, h.path, r.header)) if (h.table.?.macros.get(name.text)) |mac| if (!mac.function_like) {
        if (mac.path.len > 0) return macroField(c, s, object, name, h, mac);
        try c.report(name.start, "c-macro", try c.print("`{s}` is a macro of `c.h`, `{s}`, and after `.` a macro is a field's name only where its text is names joined by `.`", .{ name.text, try oneSpace(c.arena, mac.at.text) }), try accessorFix(c, r, object, name.text, "T", write));
        return null;
    };
    const info = c.table.typeAt(s).*;
    if (info.field(name.text)) |k| if (!info.fields[k].c.?.anonymous) return k;
    if (heldMember(c.table.types(), s, name.text)) |m| {
        if (m.no_form) {
            const what = if (m.bits) |b| try c.print("a bit-field, `{s} {s} : {d}`,", .{ m.c_type, m.name, b }) else if (std.mem.indexOf(u8, m.why, "volatile") != null) try c.print("a `volatile` field, `volatile {s} {s}`,", .{ m.c_type, m.name }) else try c.print("a `{s}`,", .{m.c_type});
            // A type with no form here is read as one the language has.
            const ct = if (m.bits != null or std.mem.indexOf(u8, m.why, "volatile") != null) m.c_type else if (std.mem.startsWith(u8, m.c_type, "long double")) "double" else "T";
            try c.report(name.start, "c-field", try c.print("`{s}.{s}` is {s} which has no form here: the rest of `{s}` is reached, and this field is read and assigned in C", .{ x, name.text, what, try c.named(info) }), try accessorFix(c, r, object, name.text, ct, write));
            return null;
        }
        try c.report(name.start, "not-built", try c.print("`{s}.{s}` is {s} not built yet", .{ x, name.text, m.why }), "until it is, read and assign it in C: a function of the package's C sources, declared in `c.h`, that takes the struct");
        return null;
    }
    var near: @import("helpers.zig").Nearest = .{ .name = name.text };
    var list: std.ArrayList(u8) = .empty;
    var shown: usize = 0;
    for (info.fields) |f| if (!f.c.?.anonymous) {
        near.add(f.name, try c.print("{s}.{s}", .{ x, f.name }));
        shown += 1;
    };
    var k: usize = 0;
    for (info.fields) |f| if (!f.c.?.anonymous) {
        try list.print(c.arena, "{s}`{s}`", .{ if (k == 0) "" else if (k + 1 == shown) " and " else ", ", f.name });
        k += 1;
    };
    const fix = try near.fix(c.arena) orelse try c.print("the fields of `{s}` are {s}", .{ try c.named(info), list.items });
    try c.report(name.start, "unknown-field", try c.print("`{s}` has no field `{s}`", .{ try c.named(info), name.text }), fix);
    return null;
}

/// The member `name` of C struct `s`, or of a member with no name in it, that no body
/// reaches.
fn heldMember(types: Infos, s: u32, name: []const u8) ?C.CRecord.Member {
    const r = infoAt(types, s).c_record orelse return null;
    for (r.members) |m| {
        if (m.field == null and std.mem.eql(u8, m.name, name)) return m;
        const k = m.field orelse continue;
        if (!infoAt(types, s).fields[k].c.?.anonymous) continue;
        if (heldMember(types, infoAt(types, s).fields[k].type.namedIndex().?, name)) |inner| return inner;
    }
    return null;
}

/// The fix that reads, or where `write` assigns, field `name` of `object`, a value of C
/// struct `r`, in C: the `static inline` function to add to `c.h`, of C type `c_type` (`T`
/// where the writer gives it), and its call.
fn accessorFix(c: *Checker, r: *const C.CRecord, object: *const ast.Expr, name: []const u8, c_type: []const u8, write: bool) ![]const u8 {
    const x = c.source(object);
    // `struct bits` gives `bits_low`; one with no name of its own, its holder's.
    const tag = blk: {
        const sp = r.spelling;
        const word = if (std.mem.indexOfScalar(u8, sp, ' ')) |k| sp[k + 1 ..] else sp;
        break :blk try std.mem.replaceOwned(u8, c.arena, word, ".", "_");
    };
    const holder = if (std.mem.indexOfScalar(u8, r.spelling, '.') != null) "T" else r.spelling;
    const typed = if (std.mem.eql(u8, c_type, "T") or std.mem.eql(u8, holder, "T")) ", with a type the language has for `T`," else "";
    if (write) return c.print("add to `c.h` `static inline void {s}_set_{s}({s} *s, {s} v) {{ s->{s} = v; }}`{s} and write `c::{s}_set_{s}(mut {s}, …)`", .{ tag, name, holder, c_type, name, typed, tag, name, x });
    return c.print("add to `c.h` `static inline {s} {s}_{s}(const {s} *s) {{ return s->{s}; }}`{s} and write `c::{s}_{s}({s})`", .{ c_type, tag, name, holder, name, typed, tag, name, x });
}

/// The field macro `mac`, `name`, of `h`, names in C struct `s`, read from `object`: a
/// field of `s`'s type that reaches it, made the first time (see `CField.macro`); null
/// after the error of a path that reaches no field.
fn macroField(c: *Checker, s: u32, object: *const ast.Expr, name: ast.Name, h: *c_header.Header, mac: c_header.Macro) !?u32 {
    const text = try oneSpace(c.arena, mac.at.text);
    for (c.table.typeAt(s).fields, 0..) |f, k| if (f.c.?.macro != null and std.mem.eql(u8, f.name, name.text)) return @intCast(k);
    // The names, each macro among them expanded once, as the preprocessor rescans.
    var names: std.ArrayList([]const u8) = .empty;
    var hide: std.ArrayList([]const u8) = .empty;
    try expand(c, h.table.?, name.text, mac.path, &hide, &names);
    var cur = s;
    var place: std.ArrayList([]const u8) = .empty;
    var offset: u64 = 0;
    var last: TypeInfo.Field = undefined;
    for (names.items, 0..) |n, j| {
        const info = c.table.typeAt(cur).*;
        _ = info.c_record orelse {
            try c.report(name.start, "c-macro", try c.print("`{s}` is a macro of `c.h`, `{s}`, and `{s}` is {f}, which has no field `{s}`", .{ name.text, text, try std.mem.join(c.arena, ".", names.items[0..j]), diag.an(try c.named(info)), n }), try accessorFix(c, c.table.typeAt(s).c_record.?, object, name.text, "T", false));
            return null;
        };
        const k = info.field(n) orelse {
            const what = if (heldMember(c.table.types(), cur, n) != null) "a field no body reaches," else "no field";
            const message = try c.print("`{s}` is a macro of `c.h`, `{s}`, and `{s}` has {s} `{s}`", .{ name.text, text, try c.named(info), what, n });
            // A field of the macro's name, which C no longer names either.
            if (j == 0) if (c.table.typeAt(s).field(name.text)) |_| {
                try c.report(name.start, "c-macro", message, try c.print("C reads `{s}.{s}` as `{s}.{s}` too: in `c.h`, `#undef {s}` after the `#include` that defines it, or rename the field", .{ c.source(object), name.text, c.source(object), try std.mem.join(c.arena, ".", names.items), name.text }));
                return null;
            };
            try c.report(name.start, "c-macro", message, try accessorFix(c, c.table.typeAt(s).c_record.?, object, name.text, "T", false));
            return null;
        };
        last = info.fields[k];
        const cf = last.c.?;
        try place.appendSlice(c.arena, cf.place);
        offset += cf.offset;
        if (j + 1 < names.items.len) cur = last.type.namedIndex() orelse 0;
    }
    const cf = try c.arena.create(CField);
    cf.* = .{
        .place = place.items,
        .offset = offset,
        .size = last.c.?.size,
        .alignment = last.c.?.alignment,
        .macro = text,
    };
    const info = try c.table.list.edit(s);
    info.fields = try std.mem.concat(c.arena, TypeInfo.Field, &.{ info.fields, &.{.{ .name = name.text, .start = 0, .type = last.type, .public = true, .c = cf }} });
    const r = info.c_record.?;
    const holder = h.table.?.records.get(r.spelling).?.c_type orelse r.spelling;
    _ = try c.table.list.addC(h, .macro_fields, .{ .holder = holder, .name = name.text, .offset = offset, .size = cf.size, .at = mac.at });
    return @intCast(info.fields.len - 1);
}

/// Appends to `out` the names of field macro `name`, whose text is `path`, each name of it
/// that is a field macro not in `hide` expanded in turn, as the preprocessor rescans.
fn expand(c: *Checker, t: c_header.Table, name: []const u8, path: []const []const u8, hide: *std.ArrayList([]const u8), out: *std.ArrayList([]const u8)) !void {
    try hide.append(c.arena, name);
    defer _ = hide.pop();
    for (path) |n| {
        const hidden = for (hide.items) |x| {
            if (std.mem.eql(u8, x, n)) break true;
        } else false;
        if (!hidden) if (t.macros.get(n)) |m| if (!m.function_like and m.path.len > 0) {
            try expand(c, t, n, m.path, hide, out);
            continue;
        };
        try out.append(c.arena, n);
    }
}

/// Reports `e`, a literal of C struct `t`: a C struct gains fields between platforms and
/// versions, and a literal that names every field would break on each. The fix makes one
/// zero and assigns each field the literal gives.
pub fn literal(c: *Checker, e: *const ast.Expr, t: Type) !*C.Expr {
    const lit = e.kind.struct_lit;
    const name = try c.tn(t);
    const v = try c.freshNamed("v");
    var lines: std.ArrayList(u8) = .empty;
    try lines.print(c.arena, "`var {s} = {s}.zero()`", .{ v, name });
    for (lit.fields) |f| try lines.print(c.arena, ", `{s}.{s} = {s}`", .{ v, f.name.text, c.source(f.value) });
    try c.report(lit.type_name.start, "c-literal", try c.print("`{s}` is a C struct, which has no literal: C structs gain fields between platforms and versions, and a literal that names every field would break on each", .{name}), try c.print("make it zero and assign the fields that aren't: {s}", .{lines.items}));
    return c.err_expr;
}

/// A line of C as a message shows it: with no comment, each run of spaces one, none
/// after `#`.
pub fn oneSpace(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var code = line;
    for ([_][]const u8{ "/*", "//" }) |open| if (std.mem.indexOf(u8, code, open)) |k| {
        code = code[0..k];
    };
    var it = std.mem.tokenizeAny(u8, code, " \t\r");
    while (it.next()) |word| {
        if (out.items.len > 0 and !std.mem.eql(u8, out.items, "#")) try out.append(arena, ' ');
        try out.appendSlice(arena, word);
    }
    return out.items;
}

/// Whether `v`, the place `place` borrowed with `mut`, is a `bool` field of a C struct, which
/// the C holds as a byte (see `C.CRecord.Member`), so no `bool`'s address reaches it:
/// reported, with the fix that passes a copy and assigns it back.
pub fn borrowedBool(c: *Checker, place: *const ast.Expr, v: *const C.Expr) !bool {
    if (v.kind != .field) return false;
    const f = v.kind.field;
    if (f.arm != null) return false;
    const s = f.object.type.namedIndex() orelse return false;
    const fd = c.table.typeAt(s).fields[f.index];
    if (fd.c != null and fd.type == .bool) {
        const x = c.source(place);
        const y = try c.freshNamed(fd.name);
        try c.report(place.start, "not-built", try c.print("`{s}` is a `bool` of a C struct, which C may leave at any byte and is read as \"not zero\", and borrowing one with `mut` is not built yet", .{x}), try c.print("pass a copy and assign it back: `var {s} = {s}`, `mut {s}`, then `{s} = {s}`", .{ y, x, y, x, y }));
        return true;
    }
    return false;
}

/// Of a place C put off its alignment: the alignment its address is known to have, less
/// than `need`, its type's.
pub const OffAlign = struct { known: u64, need: u64 };

/// Whether the place local `i`, then `steps`, reach is a field C put off its alignment:
/// inside the outermost C struct that holds it, the
/// greatest power of two dividing its holder's alignment and each offset on the way is
/// less than its type's alignment, as for `struct epoll_event`'s `data`, packed on x86-64.
pub fn offAlign(c: *Checker, i: u32, steps: []const C.Step) ?OffAlign {
    return offAlignSteps(c, c.locals.items[i].type, steps);
}

fn offAlignSteps(c: *Checker, root: Type, steps: []const C.Step) ?OffAlign {
    var t = root;
    // Inside a C struct: what the address is known to be a multiple of.
    var known: ?u64 = null;
    var need: u64 = 1;
    var size: u64 = 0;
    for (steps) |step| switch (step) {
        .field => |k| {
            const info = c.table.typeAt(t.namedIndex() orelse return null).*;
            const f = info.fields[k];
            if (info.c_record) |r| {
                const x = f.c.?;
                known = gcd(known orelse r.alignment, x.offset);
                need = x.alignment;
                size = x.size;
            } else known = null;
            t = f.type;
        },
        .variant_field => |f| {
            known = null;
            t = c.table.typeAt(t.namedIndex() orelse return null).variantRecord(f.arm.index).fields[f.index].type;
        },
        .index => {
            // An item of an array of a C struct, at a multiple of the item's size.
            if (known) |a| if (c.table.list.arrayOf(t)) |arr| {
                size = if (arr.len == 0) size else size / arr.len;
                known = gcd(a, size);
            };
            t = c.table.list.indexed(t) orelse return null;
        },
        .payload => {
            known = null;
            t = @import("helpers.zig").narrowed(t) orelse return null;
        },
        .error_of => return null,
    };
    const a = known orelse return null;
    return if (a < need) .{ .known = a, .need = need } else null;
}

/// The greatest power of two dividing both `a`, a power of two, and `b`; `a` for `b` 0.
fn gcd(a: u64, b: u64) u64 {
    if (b == 0) return a;
    return @min(a, b & (~b +% 1));
}

/// `offAlign` of a checked projection or borrow. The root supplies its type even
/// when it is a call returning a place rather than a local.
pub fn offAlignOf(c: *Checker, v: *const C.Expr) !?OffAlign {
    var steps: std.ArrayList(C.Step) = .empty;
    defer steps.deinit(c.arena);
    var base = v;
    while (true) switch (base.kind) {
        .field => |f| {
            try steps.append(c.arena, f.step());
            base = f.object;
        },
        .list_index => |li| {
            try steps.append(c.arena, .{ .index = li.at });
            base = li.object;
        },
        .payload => |inner| {
            try steps.append(c.arena, .payload);
            base = inner;
        },
        .array_slice, .borrowed_slice => |inner| base = inner,
        .place_bound => |b| base = b.then,
        .ref => |r| return offAlign(c, r.local, r.path),
        else => {
            std.mem.reverse(C.Step, steps.items);
            return offAlignSteps(c, base.type, steps.items);
        },
    };
}

/// `offAlign` of place `p` (`flow.Path`), a local then fields and items by name; null for
/// any other.
pub fn offAlignPath(c: *Checker, p: @import("flow.zig").Path) !?OffAlign {
    const i = p.local orelse return null;
    var steps: std.ArrayList(C.Step) = .empty;
    var t = c.locals.items[i].type;
    for (p.fields) |name| {
        if (std.mem.eql(u8, name, @import("flow.zig").item_step)) {
            // `offAlign` reads no index.
            try steps.append(c.arena, .{ .index = undefined });
            t = c.table.list.indexed(t) orelse return null;
            continue;
        }
        // A field of a narrowed optional is a field of what it holds; of a C union, marked.
        while (t.isOptional()) {
            try steps.append(c.arena, .payload);
            t = @import("helpers.zig").narrowed(t) orelse return null;
        }
        const info = c.table.typeAt(t.namedIndex() orelse return null).*;
        if (info.isEnum()) return null;
        const k = info.field(std.mem.trimStart(u8, name, union_mark)) orelse return null;
        try steps.append(c.arena, .{ .field = @intCast(k) });
        t = info.fields[k].type;
    }
    return offAlign(c, i, steps.items);
}

/// Reports `place`, an array or a list borrowed with `mut` as its items, `v` the borrow's value,
/// where C put it off its alignment, and returns true: its items are borrowed where they lie,
/// with no copy (provisional). A place borrowed whole is copied instead.
pub fn itemsOff(c: *Checker, place: *const ast.Expr, v: *const C.Expr) !bool {
    const off = try offAlignOf(c, v) orelse return false;
    const x = c.source(place);
    const y = try c.freshNamed(if (std.mem.lastIndexOfScalar(u8, x, '.')) |k| x[k + 1 ..] else "items");
    try c.report(place.start, "off-alignment", try c.print("`{s}` is an array C put off its alignment: {s}, and its items are aligned to {d}, so they can't be borrowed where they lie", .{ x, try lies(c, off), off.need }), try c.print("copy it into a `var`, pass that, and assign it back: `var {s} = {s}`, `mut {s}`, then `{s} = {s}`", .{ y, x, y, x, y }));
    return true;
}

/// Where a place off its alignment lies, for a message: "it may lie at any byte".
pub fn lies(c: *Checker, off: OffAlign) ![]const u8 {
    return if (off.known == 1) "it may lie at any byte" else c.print("it lies at a multiple of {d} bytes", .{off.known});
}
