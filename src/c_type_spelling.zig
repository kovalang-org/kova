//! Type spellings for C declarations and entry diagnostics.
const std = @import("std");
const C = @import("checked.zig");

pub fn primitiveCType(t: C.Type) []const u8 {
    return switch (t) {
        .u8 => "uint8_t",
        .u16 => "uint16_t",
        .u32 => "uint32_t",
        .u64 => "uint64_t",
        .usize => "size_t",
        .i8 => "int8_t",
        .i16 => "int16_t",
        .i32 => "int32_t",
        .i64 => "int64_t",
        .isize => "ptrdiff_t",
        .f32 => "float",
        .f64 => "double",
        .bool => "bool",
        .string => "kova_string",
        // A vector or mask uses its own type name.
        else => if (t.isLanes()) lanes_c_types[@backingInt(t) - @backingInt(C.Type.f32x4)] else unreachable,
    };
}

/// The C type of each vector and mask, in `C.Type`'s order: `kova_f32x8`.
const lanes_c_types = names: {
    const all = C.Type.vectors ++ C.Type.masks;
    var names: [all.len][]const u8 = undefined;
    for (all, &names, 0..) |t, *n, k| {
        if (@backingInt(t) != @backingInt(C.Type.f32x4) + k) @compileError("C.Type.vectors and masks are not in the enum's order");
        n.* = "kova_" ++ @tagName(t);
    }
    break :names names;
};

/// The name of type `t` as an error at the entry says it, and the header: a number's, or a
/// struct's or an enum's own, without its module's.
pub fn typeName(types: C.Decls, t: C.Type) []const u8 {
    const i = t.base().namedIndex() orelse return @tagName(t);
    const name = C.declAt(types, i).name;
    return if (std.mem.lastIndexOf(u8, name, "::")) |k| name[k + 2 ..] else name;
}

/// The raw pointer type `t` as an error at the entry says it: `AnyPtr`, `Ptr<?Ptr<u8>>`, an
/// `export fn` type as written, a `c.h` function pointer type by its typedef's name, which may
/// be null with no `?`. Read from declarations alone: the signature an `export fn` type points
/// to is never compiled, so it has no layout.
pub fn rawTypeName(a: std.mem.Allocator, types: C.Decls, t: C.Type) ![]const u8 {
    const to = C.declAt(types, t.base().namedIndex().?).pointee.?;
    if (to.namedIndex()) |k| if (C.declAt(types, k).c_signature != null) return C.declAt(types, k).name;
    if (to == .void) return "AnyPtr";
    const pointer = if (to.base().namedIndex()) |k| C.declAt(types, k).pointee else null;
    const typedef = if (pointer) |p| if (p.namedIndex()) |k| C.declAt(types, k).c_signature != null and C.declAt(types, k).export_fn == null else false else false;
    const inner = if (pointer != null) try rawTypeName(a, types, to) else typeName(types, to);
    return std.fmt.allocPrint(a, "Ptr<{s}{s}>", .{ if (to.isOptional() and !typedef) "?" else "", inner });
}
