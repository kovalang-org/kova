//! C preprocessor check that the toolchain's widths and byte order match the target.
const std = @import("std");
const targets = @import("target.zig");

/// What the checker assumes of every target, asserted from the C compiler's own macros
/// ahead of every `#include`, so that a C compiler for another target fails the build
/// there, before a header of its target that the machine lacks can (design/modules.md,
/// Platform differences). Its message is `target_mismatch`.
pub const target_check = std.fmt.comptimePrint(
    \\// The checker's sizes are of a target with {[bits]d}-bit pointers, `size_t` and `ptrdiff_t`
    \\// included, and {[endian]s}-endian bytes (`target.zig`).
    \\#if !defined(__SIZEOF_POINTER__) || __SIZEOF_POINTER__ != {[bytes]d} || __SIZEOF_SIZE_T__ != {[bytes]d} || __SIZEOF_PTRDIFF_T__ != {[bytes]d} || !defined(__BYTE_ORDER__) || __BYTE_ORDER__ != __ORDER_{[ENDIAN]s}_ENDIAN__
    \\#error "{[message]s}"
    \\#endif
    \\
    \\
, .{
    .bits = targets.pointer_bits,
    .bytes = targets.pointer_bits / 8,
    .endian = if (targets.little_endian) "little" else "big",
    .ENDIAN = if (targets.little_endian) "LITTLE" else "BIG",
    .message = target_mismatch,
});

/// The `#error` of `target_check`, which `kova` finds in the C compiler's output.
pub const target_mismatch = std.fmt.comptimePrint("Kova builds for targets with {d}-bit pointers and {s}-endian bytes, and this C compiler's target is not one", .{ targets.pointer_bits, if (targets.little_endian) "little" else "big" });
