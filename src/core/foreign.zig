//! C prototypes as core lanes, from declarations: scalars as their lanes,
//! records by value as the address of a home with their leaves (`abi.Value`),
//! which the target's convention places at selection (`abi.zig`).
const declAt = @import("../checked.zig").declAt;
const std = @import("std");
const abi = @import("abi.zig");
const H = @import("../c_header_table.zig");
const C = @import("../checked.zig");
const F = @import("../checked.zig").facts;
const G = @import("graph.zig");
const V = @import("values.zig");

fn lane(t: H.CType) ?G.Ty {
    return switch (t) {
        .bool => .bool_,
        // The target's data model, as its headers say: plain `char` is signed on
        // x86-64 Linux and unsigned on arm64 Linux.
        .int => |i| if (i.bits == 8 or i.bits == 16 or i.bits == 32 or i.bits == 64)
            .{ .int = .{ .bits = @intCast(i.bits), .signed = i.signed } }
        else
            null,
        .pointer, .function => .ptr,
        .float => |bits| switch (bits) {
            32 => .f32,
            64 => .f64,
            else => null,
        },
        else => null,
    };
}

/// One declared C operand: a lane, or a record by value classified from the
/// Kova type that holds it.
pub const Operand = union(enum) { lane: G.Ty, record: C.Type };

/// A C prototype's lanes, with its record parameters and result typed by
/// the Kova types that hold them: `params[i]` for a record parameter,
/// `result` for a record result. Null where a record has no Kova type here.
pub fn prototype(a: std.mem.Allocator, types: V.Types, convention: abi.Convention, f: *const H.FnType, result: ?C.Type, params: []const ?C.Type) !?G.Shape {
    if (f.convention) return null;
    const operands = try a.alloc(Operand, f.params.len);
    for (operands, f.params, 0..) |*o, t, i| o.* = if (t == .record)
        .{ .record = (if (i < params.len) params[i] else null) orelse return null }
    else
        .{ .lane = lane(t) orelse return null };
    const out: ?Operand = switch (f.result) {
        .void => null,
        .record => .{ .record = result orelse return null },
        else => .{ .lane = lane(f.result) orelse return null },
    };
    return cShape(a, types, convention, operands, out, f.variadic);
}

/// The C prototype `f` of a Kova function `func` C calls: its records are
/// the function's own parameter and result types.
pub fn entryPrototype(a: std.mem.Allocator, types: V.Types, convention: abi.Convention, f: *const H.FnType, func: C.Function) !?G.Shape {
    const decl = func.exported orelse return null;
    if (decl.params.len != func.params) return null;
    const formals = try a.alloc(C.Type, func.params);
    for (formals, func.body.locals[0..func.params]) |*t, local| t.* = local.type;
    return prototype(a, types, convention, f, func.ret, try operandTypes(a, decl.params, formals));
}

/// A lane as C passes it: one leaf, of its own signedness.
pub fn scalarValue(ty: G.Ty) abi.Value {
    const One = struct {
        fn of(comptime kind: abi.Kind, comptime size: u8) []const abi.Leaf {
            return &[_]abi.Leaf{.{ .offset = 0, .size = size, .kind = kind }};
        }
    };
    const leaves: []const abi.Leaf = switch (ty) {
        .bool_ => comptime One.of(.unsigned, 1),
        .ptr => comptime One.of(.unsigned, 8),
        .f32 => comptime One.of(.float, 4),
        .f64 => comptime One.of(.float, 8),
        .int => |i| switch (i.bits) {
            inline 8, 16, 32, 64 => |bits| if (i.signed) comptime One.of(.signed, bits / 8) else comptime One.of(.unsigned, bits / 8),
            else => unreachable,
        },
    };
    return .{ .leaves = leaves, .size = ty.bytes(), .alignment = ty.bytes() };
}

/// The lanes of C operands and a result: a scalar its own, a record by value
/// a `.ptr`, the address of its home, with its leaves in `records`. Where its
/// bytes travel is the target convention's (`abi.place`), at selection.
pub fn cShape(a: std.mem.Allocator, types: V.Types, convention: abi.Convention, operands: []const Operand, result: ?Operand, variadic: bool) !?G.Shape {
    const params = try a.alloc(G.Ty, operands.len);
    var records: ?[]?abi.Value = null;
    for (operands, params, 0..) |operand, *param, i| param.* = switch (operand) {
        .lane => |l| l,
        .record => |t| blk: {
            if (records == null) {
                records = try a.alloc(?abi.Value, operands.len);
                @memset(records.?, null);
            }
            records.?[i] = try recordValue(a, types, convention, t) orelse return null;
            break :blk .ptr;
        },
    };
    const record_result: ?abi.Value = if (result) |r| switch (r) {
        .lane => null,
        .record => |t| try recordValue(a, types, convention, t) orelse return null,
    } else null;
    const out: ?G.Ty = if (result) |r| switch (r) {
        .lane => |l| l,
        .record => .ptr,
    } else null;
    const shape_records: ?*const G.Records = if (records != null or record_result != null) blk: {
        const r = try a.create(G.Records);
        r.* = .{ .params = records orelse &.{}, .result = record_result };
        break :blk r;
    } else null;
    return .{ .params = params, .result = out, .foreign = true, .variadic = variadic, .records = shape_records };
}

/// A C record's leaves from its declared C layout: a `c.h` record's table
/// offsets, an `export struct`'s fields. Null when a member's kind is not
/// known here (an opaque member) or `convention` doesn't place the record,
/// as one GCC and Clang pass differently (`disputed`).
pub fn recordValue(a: std.mem.Allocator, types: V.Types, convention: abi.Convention, source: C.Type) !?abi.Value {
    const v = try leavesOf(a, types, source) orelse return null;
    // Admitted where the convention places it, so selection never meets a record it doesn't.
    _ = abi.place(convention, a, .{ .params = &.{v}, .result = v }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported, error.Disputed => return null,
    };
    return v;
}

/// The first of a call's or an entry's record types, its `result` then its
/// `params`, that the target's C compilers pass differently by value
/// (`error.Disputed`): no placement of it is right for both.
pub fn disputed(a: std.mem.Allocator, types: V.Types, convention: abi.Convention, result: ?C.Type, params: []const ?C.Type) !?C.Type {
    for ([_][]const ?C.Type{ &.{result}, params }) |list| for (list) |t| {
        const v = try leavesOf(a, types, t orelse continue) orelse continue;
        _ = abi.place(convention, a, .{ .params = &.{v}, .result = v }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Disputed => return t,
            error.Unsupported => {},
        };
    };
    return null;
}

/// A record's value before its convention places it; null where it has no leaves here.
fn leavesOf(a: std.mem.Allocator, types: V.Types, source: C.Type) !?abi.Value {
    const ty: F.ValueTypeId = .{ .source = source };
    const l = V.layout(types, ty) orelse return null;
    if (l != .object or l.object.size == 0) return null;
    const extent = l.bytes();
    var leaves: Leaves = .{ .a = a };
    if (!try leaves.walk(types, source, 0, 0)) return null;
    // An `export struct` has no alignment attribute: its alignment is its fields'.
    const record = if (source.namedIndex()) |i| declAt(types, i).c_record else null;
    const natural: u32 = if (record) |r| @intCast(r.natural_alignment) else extent.alignment;
    return .{
        .leaves = leaves.list.items,
        .size = extent.size,
        .alignment = extent.alignment,
        .record = true,
        .natural_alignment = if (natural != extent.alignment) natural else null,
    };
}

/// Leaves past this offset of an array add nothing a convention reads (`abi.Value`).
const leaf_window = 64;

const Leaves = struct {
    a: std.mem.Allocator,
    list: std.ArrayList(abi.Leaf) = .empty,

    fn add(l: *Leaves, offset: u64, size: u64, kind: abi.Kind) !void {
        try l.list.append(l.a, .{ .offset = @intCast(offset), .size = @intCast(size), .kind = kind });
    }

    fn walk(l: *Leaves, types: V.Types, t: @FieldType(F.ValueTypeId, "source"), offset: u64, depth: usize) !bool {
        if (depth > 64) return false;
        const ty: F.ValueTypeId = .{ .source = t };
        if (V.scalar(t)) |s| {
            try l.add(offset, s.bytes(), if (s.isFloat()) .float else if (s == .int and s.int.signed) .signed else .unsigned);
            return true;
        }
        // A pointer's optional, as C's `T *` is held (`?Ptr<T>`), is the bare
        // address with null for absence.
        const shape = F.layout(types, ty);
        const pointer = if (shape == .optional and shape.optional.niche == .null_ptr) F.layout(types, shape.optional.payload) else shape;
        switch (pointer) {
            .raw_pointer, .function => {
                try l.add(offset, 8, .unsigned);
                return true;
            },
            else => {},
        }
        if (t.isOptional()) return false;
        const d = declAt(types, t.namedIndex() orelse return false).*;
        if (d.c_record) |record| {
            for (record.members) |member| {
                const at = offset + member.offset;
                if (member.bits) |bits| {
                    // The bytes its bits occupy. A zero-width one only aligns, but a union's is a
                    // member to GCC, so it is an `unnamed` leaf of no bytes.
                    if (bits == 0) {
                        if (record.@"union") try l.add(at, 0, .unnamed);
                        continue;
                    }
                    const bytes = (member.bit_shift + bits - 1) / 8 + 1;
                    try l.add(at, bytes, if (member.name.len != 0) .bits else .unnamed);
                    continue;
                }
                if (member.long_double) |ld| {
                    // One `long double` or an array of them, each a float of the target's
                    // size: eight bytes where it is a `double` (arm64 macOS), sixteen on
                    // x86-64 and arm64 Linux.
                    if (ld.size == 0 or ld.size % ld.item != 0) return false;
                    var k: u64 = 0;
                    while (k < ld.size and (k == 0 or at + k < leaf_window)) : (k += ld.item) try l.add(at + k, ld.item, .float);
                    continue;
                }
                const field = member.field orelse return false;
                if (!try l.walk(types, d.fields[field].type, at, depth + 1)) return false;
            }
            return true;
        }
        if (d.array) |count| {
            const item = d.fields[0].type;
            const stride = (V.layout(types, .{ .source = item }) orelse return false).bytes().size;
            // Every item has the item's leaves; those past the window only need to be known.
            var i: u64 = 0;
            while (i < count) : (i += 1) {
                if (!try l.walk(types, item, offset + i * stride, depth + 1)) return false;
                if (offset + (i + 1) * stride >= leaf_window) break;
            }
            return true;
        }
        if (d.exported) {
            for (d.fields, 0..) |f, i| {
                if (f.indirect) return false;
                if (!try l.walk(types, f.type, offset + V.field(types, ty, @intCast(i)).offset, depth + 1)) return false;
            }
            return true;
        }
        return false;
    }
};

/// A Kova `export fn`'s C entry: the recipe's operands, after the hidden
/// destination of a MEMORY record result; a handle result is its box's
/// address. Null when the result is not admitted.
pub fn exportShape(a: std.mem.Allocator, types: V.Types, convention: abi.Convention, f: C.Function, private: G.Shape, result_home: bool, operands: []const Operand) !?G.Shape {
    const export_decl = f.exported orelse return null;
    // A handle result is its box's address.
    if (export_decl.ret != .value) return cShape(a, types, convention, operands, .{ .lane = .ptr }, false);
    const result: ?Operand = if (result_home) .{ .record = f.ret orelse return null } else if (private.result) |l| .{ .lane = l } else null;
    return cShape(a, types, convention, operands, result, false);
}

/// C's default argument promotions for an operand after a prototype's `...`,
/// with a 32-bit `int`: narrower integers and `bool` widen by their own
/// signedness to `int`, `float` to `double`; other lanes pass unchanged.
pub fn promoted(ty: G.Ty) G.Ty {
    return switch (ty) {
        .bool_ => .{ .int = .{ .bits = 32, .signed = true } },
        .int => |i| if (i.bits < 32) .{ .int = .{ .bits = 32, .signed = true } } else ty,
        .f32 => .f64,
        .ptr, .f64 => ty,
    };
}

/// C lanes for a Kova-declared function pointer's signature: a String or a
/// slice is its first item's address and its count, a record its value.
pub fn exportType(a: std.mem.Allocator, types: V.Types, convention: abi.Convention, sig: *const C.ExportFn) !?G.Shape {
    if (sig.ret_kind != .value) return null;
    var operands: std.ArrayList(Operand) = .empty;
    for (sig.params, sig.kinds) |param, kind| switch (kind.kind) {
        .value => try operands.append(a, try value(a, types, convention, param.type) orelse return null),
        .pointer, .handle, .raw => try operands.append(a, .{ .lane = .ptr }),
        .string, .slice, .mut_slice => try operands.appendSlice(a, &.{ .{ .lane = .ptr }, .{ .lane = G.word } }),
    };
    const result: ?Operand = if (sig.ret) |ty| try value(a, types, convention, ty) orelse return null else null;
    return cShape(a, types, convention, operands.items, result, false);
}

/// The Kova types of an `export fn` type's C operands.
pub fn signatureTypes(a: std.mem.Allocator, sig: *const C.ExportFn) ![]const ?C.Type {
    const formals = try a.alloc(C.Type, sig.params.len);
    for (formals, sig.params) |*t, param| t.* = param.type;
    return operandTypes(a, sig.kinds, formals);
}

/// The Kova types of a C entry's operands, by how C passes each declared
/// parameter of type `formals[i]`: a String or slice is two, neither a record.
fn operandTypes(a: std.mem.Allocator, kinds: []const C.Export.Param, formals: []const C.Type) ![]const ?C.Type {
    var params: std.ArrayList(?C.Type) = .empty;
    for (kinds, formals) |kind, ty| switch (kind.kind) {
        .string, .slice, .mut_slice => try params.appendSlice(a, &.{ null, null }),
        else => try params.append(a, ty),
    };
    return params.items;
}

/// A number, `bool`, function pointer or record C passes as it is.
pub fn value(a: std.mem.Allocator, types: V.Types, convention: abi.Convention, ty: C.Type) !?Operand {
    if (V.abiScalar(types, .{ .source = ty })) |l| return .{ .lane = l };
    return if (try recordValue(a, types, convention, ty) != null) .{ .record = ty } else null;
}

pub fn sameLanes(x: G.Shape, y: G.Shape) bool {
    if (!std.meta.eql(x.result, y.result) or x.params.len != y.params.len or x.variadic != y.variadic) return false;
    for (x.params, y.params, 0..) |sx, sy, i| if (!std.meta.eql(sx, sy) or !sameRecord(x.recordAt(i), y.recordAt(i))) return false;
    return sameRecord(x.recordResult(), y.recordResult());
}

pub fn sameRecord(x: ?abi.Value, y: ?abi.Value) bool {
    if (x == null or y == null) return x == null and y == null;
    return x.?.eql(y.?);
}

test "plain char's lane has the sign the target's headers give it" {
    const char: H.CType.Int = .{ .bits = 8, .signed = false, .rank = .byte, .char = true };
    try std.testing.expectEqual(G.Ty{ .int = .{ .bits = 8, .signed = false } }, lane(.{ .int = char }).?);
    var signed = char;
    signed.signed = true;
    try std.testing.expectEqual(G.Ty{ .int = .{ .bits = 8, .signed = true } }, lane(.{ .int = signed }).?);
}
