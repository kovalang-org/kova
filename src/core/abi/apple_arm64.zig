//! Apple's arm64 C convention: AAPCS64 (`aapcs64.zig`) with Apple's changes.
//! A named argument on the stack takes its own size and alignment, not an
//! eight-byte slot; every variadic extra goes on the stack in eight-byte
//! slots; the caller widens a sub-word integer argument to 32 bits and the
//! callee a sub-word integer result; a 16-byte aligned record takes the next
//! GPRs, even or odd; and `x18` is the platform's, never written.
const std = @import("std");
const abi = @import("placement.zig");
const aapcs64 = @import("aapcs64.zig");

pub const variant: aapcs64.Variant = .{
    .packed_stack = true,
    .variadic_on_stack = true,
    .extends = true,
    .even_pairs = false,
    .gcc = false,
    .clobbers = .{
        .gpr = aapcs64.linux.clobbers.gpr & ~abi.bit(18),
        .fpr = aapcs64.linux.clobbers.fpr,
        .fpr_upper = aapcs64.linux.clobbers.fpr_upper,
        .reserved = abi.bit(18),
    },
};

pub fn place(a: std.mem.Allocator, sig: abi.Signature) abi.Error!abi.Plan {
    return aapcs64.placeFor(variant, a, sig);
}
