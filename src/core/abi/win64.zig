//! The Windows x64 C convention: argument `i` of the first four takes the
//! slot's register, `rcx` `rdx` `r8` `r9` or, for a float, `xmm0`–`xmm3`;
//! each later one an eight-byte stack slot above the 32 bytes the callee owns
//! (its home for the four). A record of 1, 2, 4 or 8 bytes travels as an
//! integer; any other, and a vector, by reference. A variadic call passes a
//! float in its slot's GPR as well. A result that isn't a scalar, a vector or
//! such a record is written through a hidden first argument, returned in `rax`.
const std = @import("std");
const abi = @import("placement.zig");
const Allocator = std.mem.Allocator;

pub const gprs = [_]u5{ 1, 2, 8, 9 }; // rcx rdx r8 r9
const slots: u32 = gprs.len;
const rax = 0;
pub const shadow = 32;

/// rax rcx rdx r8–r11, xmm0–xmm5 and the x87 stack; xmm6–xmm15 survive whole.
pub const clobbers: abi.Clobbers = .{
    .gpr = abi.bits(&.{ 0, 1, 2, 8, 9, 10, 11 }),
    .fpr = 0x3f,
    .x87 = true,
};

const Shape = enum { integer, float, reference };

fn shape(v: abi.Value) abi.Error!Shape {
    if (v.size == 0) return error.Unsupported;
    for (v.leaves) |l| switch (l.kind) {
        .signed, .unsigned => if (l.size > 8 or !std.math.isPowerOfTwo(l.size)) return error.Unsupported,
        .float => if (l.size != 4 and l.size != 8) return error.Unsupported,
        .vector => if (l.size != 8 and l.size != 16) return error.Unsupported,
        .bits, .unnamed => if (!v.record) return error.Unsupported,
    };
    if (v.record) return if (v.size <= 8 and std.math.isPowerOfTwo(v.size)) .integer else .reference;
    return switch (v.leaf().kind) {
        .signed, .unsigned => .integer,
        .float => .float,
        .vector => .reference,
        .bits, .unnamed => unreachable,
    };
}

pub fn place(a: Allocator, sig: abi.Signature) abi.Error!abi.Plan {
    var slot: u32 = 0;
    const ret: abi.Ret = if (sig.result) |r| switch (try shape(r)) {
        .integer => .{ .direct = try one(a, r, .{ .reg = .{ .gpr = rax } }) },
        .float => .{ .direct = try one(a, r, .{ .reg = .{ .fpr = 0 } }) },
        // A vector result comes back in xmm0, though an argument travels by reference.
        .reference => if (!r.record and r.leaf().kind == .vector) .{ .direct = try one(a, r, .{ .reg = .{ .fpr = 0 } }) } else ret: {
            slot = 1;
            break :ret .{ .indirect = .{ .address = .{ .gpr = gprs[0] }, .echo = .{ .gpr = rax } } };
        },
    } else .none;
    const args = try a.alloc(abi.Arg, sig.params.len);
    for (args, sig.params) |*arg, p| {
        defer slot += 1;
        const in_register = slot < slots;
        const gpr: abi.Loc = if (in_register) .{ .reg = .{ .gpr = gprs[slot] } } else .{ .stack = shadow + 8 * (slot - slots) };
        arg.* = switch (try shape(p)) {
            .integer => .{ .direct = try one(a, p, gpr) },
            .reference => .{ .indirect = gpr },
            .float => if (!in_register)
                .{ .direct = try one(a, p, gpr) }
            else if (sig.named != null)
                .{ .direct = try a.dupe(abi.Part, &.{
                    .{ .offset = 0, .size = p.size, .loc = .{ .reg = .{ .fpr = @intCast(slot) } } },
                    .{ .offset = 0, .size = p.size, .loc = gpr },
                }) }
            else
                .{ .direct = try one(a, p, .{ .reg = .{ .fpr = @intCast(slot) } }) },
        };
    }
    return .{
        .args = args,
        .ret = ret,
        .stack_bytes = shadow + 8 * (@max(slot, slots) - slots),
        .stack_align = 16,
        .shadow = shadow,
        .clobbers = clobbers,
    };
}

fn one(a: Allocator, v: abi.Value, loc: abi.Loc) Allocator.Error![]const abi.Part {
    return a.dupe(abi.Part, &.{.{ .offset = 0, .size = v.size, .loc = loc }});
}
