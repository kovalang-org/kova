//! C calling conventions as data (src/design/core-lowering.md, foreign
//! bindings): one pure placement function per convention maps a signature,
//! each by-value record flattened to its scalar leaves, to a `Plan` that says
//! where every byte of every argument and of the result travels. The plan is
//! the whole contract between a convention and the code that lowers calls and
//! entries: no callbacks, no per-target branches past the choice of `place`.
//! The tables in `abi/tables/` hold what Clang does for each convention
//! (`tools/c_abi_tables.py`); `abi/table_test.zig` checks every plan against them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Target = @import("../target.zig").Target;

pub const sysv = @import("abi/sysv.zig");
pub const aapcs64 = @import("abi/aapcs64.zig");
pub const apple_arm64 = @import("abi/apple_arm64.zig");
pub const win64 = @import("abi/win64.zig");
pub const private = @import("abi/private.zig");

pub const Convention = enum { sysv, aapcs64, apple_arm64, win64, private };

/// The C convention of `target`; null for arm64 Windows, AAPCS64 but for a variadic
/// call's floats, which travel in integer registers: no placement here models that yet.
pub fn ofTarget(target: Target) ?Convention {
    return switch (target.arch) {
        .x86_64 => if (target.os == .windows) .win64 else .sysv,
        .arm64 => switch (target.os) {
            .linux => .aapcs64,
            .macos => .apple_arm64,
            .windows => null,
        },
    };
}

pub const Error = placement.Error;

/// The plan of `sig` under `convention`. `error.Unsupported` for a shape the
/// convention's placement doesn't admit yet: an integer wider than eight
/// bytes, a vector wider than sixteen, a sixteen-byte float under Win64 or
/// the private convention, an empty record. `error.Disputed` for a record the
/// platform's C compilers, GCC and Clang, pass differently: no placement is
/// right for both.
pub fn place(convention: Convention, a: Allocator, sig: Signature) Error!Plan {
    return switch (convention) {
        .sysv => sysv.place(a, sig),
        .aapcs64 => aapcs64.place(a, sig),
        .apple_arm64 => apple_arm64.place(a, sig),
        .win64 => win64.place(a, sig),
        .private => private.place(a, sig),
    };
}

const placement = @import("abi/placement.zig");
pub const Kind = placement.Kind;
pub const Leaf = placement.Leaf;
pub const Value = placement.Value;
pub const Signature = placement.Signature;
pub const Reg = placement.Reg;
pub const Loc = placement.Loc;
pub const Extend = placement.Extend;
pub const Part = placement.Part;
pub const Arg = placement.Arg;
pub const Ret = placement.Ret;
pub const Clobbers = placement.Clobbers;
pub const VectorCount = placement.VectorCount;
pub const Plan = placement.Plan;
pub const bit = placement.bit;
pub const bits = placement.bits;
pub const Stack = placement.Stack;

test ofTarget {
    try std.testing.expectEqual(Convention.sysv, ofTarget(.x86_64_linux));
    try std.testing.expectEqual(Convention.apple_arm64, ofTarget(Target.parse("macos-arm64").?));
    try std.testing.expectEqual(Convention.win64, ofTarget(Target.parse("windows-x86_64").?));
    try std.testing.expectEqual(null, ofTarget(Target.parse("windows-arm64").?));
}
