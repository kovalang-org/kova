//! The private convention of Kova-to-Kova calls on x86-64
//! (src/design/core-lowering.md, private role order): scalar lanes only, an
//! integer or pointer in the next of SysV's six argument GPRs, a float in the
//! next of `xmm0`–`xmm7`, each bank on its own, and a lane whose bank is
//! spent in the next eight-byte stack slot. A result is in `rax` or `xmm0`;
//! an aggregate travels by the address of its home, a lane of its own.
const std = @import("std");
const abi = @import("placement.zig");
const enc = @import("../../native/x86_64/encode.zig");
const x86 = @import("../../native/x86_64/sysv.zig");

pub const fprs = 8;

/// What `encode.call_writes` says a call writes, but the stack pointer.
pub const clobbers: abi.Clobbers = .{
    .gpr = @as(u32, @truncate(enc.call_writes & 0xffff)) & ~abi.bit(@backingInt(enc.Reg.rsp)),
    .fpr = @truncate((enc.call_writes >> 16) & 0xffff),
    .x87 = enc.call_writes & enc.x87 != 0,
};

const Bank = enum { gpr, fpr };

fn bank(v: abi.Value) abi.Error!Bank {
    if (v.record or v.size == 0) return error.Unsupported;
    const l = v.leaf();
    return switch (l.kind) {
        .signed, .unsigned => if (l.size <= 8 and std.math.isPowerOfTwo(l.size)) .gpr else error.Unsupported,
        .float => if (l.size == 4 or l.size == 8) .fpr else error.Unsupported,
        .vector, .bits, .unnamed => error.Unsupported,
    };
}

pub fn place(a: std.mem.Allocator, sig: abi.Signature) abi.Error!abi.Plan {
    if (sig.named != null) return error.Unsupported;
    const ret: abi.Ret = if (sig.result) |r| .{ .direct = try a.dupe(abi.Part, &.{.{
        .offset = 0,
        .size = r.size,
        .loc = .{ .reg = switch (try bank(r)) {
            .gpr => .{ .gpr = @backingInt(enc.Reg.rax) },
            .fpr => .{ .fpr = 0 },
        } },
    }}) } else .none;
    var gp: usize = 0;
    var fp: u5 = 0;
    var stack: abi.Stack = .{};
    const args = try a.alloc(abi.Arg, sig.params.len);
    for (args, sig.params) |*arg, p| {
        const loc: abi.Loc = switch (try bank(p)) {
            .gpr => if (gp < x86.args.len) loc: {
                defer gp += 1;
                break :loc .{ .reg = .{ .gpr = @backingInt(x86.args[gp]) } };
            } else .{ .stack = stack.take(8, 8) },
            .fpr => if (fp < fprs) loc: {
                defer fp += 1;
                break :loc .{ .reg = .{ .fpr = fp } };
            } else .{ .stack = stack.take(8, 8) },
        };
        arg.* = .{ .direct = try a.dupe(abi.Part, &.{.{ .offset = 0, .size = p.size, .loc = loc }}) };
    }
    return .{
        .args = args,
        .ret = ret,
        .stack_bytes = stack.bytes(),
        .stack_align = 16,
        .clobbers = clobbers,
    };
}

test "private calls clobber what C calls do" {
    const sysv = @import("sysv.zig");
    try std.testing.expectEqual(sysv.clobbers, clobbers);
}
