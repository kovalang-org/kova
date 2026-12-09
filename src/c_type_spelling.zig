//! C spellings of the checked primitive types used at the C boundary.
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
