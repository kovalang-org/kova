//! kova: Aro's builtin headers (`include/`), inside the binary, so reading a `c.h` needs no file
//! beside `kova`. Each is given to Aro as the source at `dir ++ "/" ++ name`, a directory no
//! file system has, searched where the C compiler searches its own builtin headers.

pub const dir = "/<kova-builtin>/include";

pub const Header = struct { name: []const u8, text: []const u8 };

pub const headers = [_]Header{
    .{ .name = "float.h", .text = @embedFile("include/float.h") },
    .{ .name = "iso646.h", .text = @embedFile("include/iso646.h") },
    .{ .name = "limits.h", .text = @embedFile("include/limits.h") },
    .{ .name = "ptrcheck.h", .text = @embedFile("include/ptrcheck.h") },
    .{ .name = "stdalign.h", .text = @embedFile("include/stdalign.h") },
    .{ .name = "stdarg.h", .text = @embedFile("include/stdarg.h") },
    .{ .name = "stdatomic.h", .text = @embedFile("include/stdatomic.h") },
    .{ .name = "stdbool.h", .text = @embedFile("include/stdbool.h") },
    .{ .name = "stdckdint.h", .text = @embedFile("include/stdckdint.h") },
    .{ .name = "stddef.h", .text = @embedFile("include/stddef.h") },
    .{ .name = "stdint.h", .text = @embedFile("include/stdint.h") },
    .{ .name = "stdnoreturn.h", .text = @embedFile("include/stdnoreturn.h") },
    .{ .name = "varargs.h", .text = @embedFile("include/varargs.h") },
};
