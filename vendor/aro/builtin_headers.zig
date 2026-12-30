//! kova: Aro's builtin headers (`include/`), inside the binary, so reading a `c.h` needs no file
//! beside `kova`. Each is given to Aro as the source at `dir ++ "/" ++ name`, a directory no
//! file system has, searched where the C compiler searches its own builtin headers.

pub const dir = "/<kova-builtin>/include";

pub const Header = struct { name: []const u8, text: []const u8 };

/// The intrinsics of x86-64 are one header, by each of the names a program may include for some of them.
const intrinsics = @embedFile("include/immintrin.h");

pub const headers = [_]Header{
    .{ .name = "ammintrin.h", .text = intrinsics },
    .{ .name = "arm_neon.h", .text = @embedFile("include/arm_neon.h") },
    .{ .name = "cpuid.h", .text = @embedFile("include/cpuid.h") },
    .{ .name = "emmintrin.h", .text = intrinsics },
    .{ .name = "float.h", .text = @embedFile("include/float.h") },
    .{ .name = "immintrin.h", .text = intrinsics },
    .{ .name = "iso646.h", .text = @embedFile("include/iso646.h") },
    .{ .name = "limits.h", .text = @embedFile("include/limits.h") },
    .{ .name = "mm_malloc.h", .text = @embedFile("include/mm_malloc.h") },
    .{ .name = "mmintrin.h", .text = intrinsics },
    .{ .name = "nmmintrin.h", .text = intrinsics },
    .{ .name = "pmmintrin.h", .text = intrinsics },
    .{ .name = "ptrcheck.h", .text = @embedFile("include/ptrcheck.h") },
    .{ .name = "smmintrin.h", .text = intrinsics },
    .{ .name = "stdalign.h", .text = @embedFile("include/stdalign.h") },
    .{ .name = "stdarg.h", .text = @embedFile("include/stdarg.h") },
    .{ .name = "stdatomic.h", .text = @embedFile("include/stdatomic.h") },
    .{ .name = "stdbool.h", .text = @embedFile("include/stdbool.h") },
    .{ .name = "stdckdint.h", .text = @embedFile("include/stdckdint.h") },
    .{ .name = "stddef.h", .text = @embedFile("include/stddef.h") },
    .{ .name = "stdint.h", .text = @embedFile("include/stdint.h") },
    .{ .name = "stdnoreturn.h", .text = @embedFile("include/stdnoreturn.h") },
    .{ .name = "tmmintrin.h", .text = intrinsics },
    .{ .name = "varargs.h", .text = @embedFile("include/varargs.h") },
    .{ .name = "wmmintrin.h", .text = intrinsics },
    .{ .name = "x86intrin.h", .text = intrinsics },
    .{ .name = "xmmintrin.h", .text = intrinsics },
};
