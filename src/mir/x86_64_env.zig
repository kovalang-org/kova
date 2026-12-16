//! The x86-64 register environment: numbers 0–15 are the general registers in encoding
//! order, 16–31 `xmm0`–`xmm15`, and 32 the x87 stack, which no value lives in but a call
//! may leave changed. The numbering matches `encode.zig`'s `Mask`, so a clobber set is the
//! encoder's write mask as it is.
const std = @import("std");
const R = @import("../core/regs.zig");
const M = @import("mir.zig");
const enc = @import("../native/x86_64/encode.zig");
const sysv = @import("../native/x86_64/sysv.zig");
const PReg = R.PReg;

pub fn gp(r: enc.Reg) PReg {
    return .of(@backingInt(r));
}

pub fn xm(x: enc.Xmm) PReg {
    return .of(16 + @as(u6, @backingInt(x)));
}

/// The general register a number names; it must name one.
pub fn gpr(r: PReg) enc.Reg {
    return @fromBackingInt(@intCast(@backingInt(r)));
}

pub fn isXmm(r: PReg) bool {
    return @backingInt(r) >= 16;
}

pub fn xmm(r: PReg) enc.Xmm {
    return @fromBackingInt(@intCast(@backingInt(r) - 16));
}

pub const rax = gp(.rax);
pub const rcx = gp(.rcx);
pub const rdx = gp(.rdx);
pub const rbx = gp(.rbx);
pub const rsp = gp(.rsp);
pub const rbp = gp(.rbp);
pub const rsi = gp(.rsi);
pub const rdi = gp(.rdi);
pub const r8 = gp(.r8);
pub const r9 = gp(.r9);
pub const r10 = gp(.r10);
pub const r11 = gp(.r11);
pub const r12 = gp(.r12);
pub const r13 = gp(.r13);
pub const r14 = gp(.r14);
pub const r15 = gp(.r15);
pub const xmm0 = xm(.x0);
pub const xmm1 = xm(.x1);

const gp_args = blk: {
    var out: [sysv.args.len]PReg = undefined;
    for (sysv.args, &out) |r, *p| p.* = gp(r);
    break :blk out;
};
const vec_args = blk: {
    var out: [8]PReg = undefined;
    for (&out, 0..) |*p, n| p.* = .of(16 + n);
    break :blk out;
};
/// SysV's placement, which Kova-to-Kova calls share.
const sysv_convention: R.Convention = .{ .args = .{ &gp_args, &vec_args }, .result = .{ rax, xmm0 } };
/// Private calls return a small value's lanes in caller-clobbered registers
/// (src/design/core-lowering.md, small values in registers).
const private_convention: R.Convention = .{ .args = .{ &gp_args, &vec_args }, .result = .{ rax, xmm0 }, .results = .{ &.{ rax, rdx, rcx }, &.{ xmm0, xmm1, xm(.x2) } } };

pub const env: R.RegEnv = .{
    .classes = .{ 0xffff & ~(rsp.bit() | rbp.bit()), 0xffff_0000 },
    .call_clobbers = enc.call_writes,
    .scratch = 0,
    .private = private_convention,
    .c = sysv_convention,
    .two_address = true,
    .vec_base = 16,
    .x87 = .of(32),
};

/// Only the ten-byte movabs: neither a zero- nor a sign-extended word.
fn wideConstant(value: u64) bool {
    const signed: i64 = @bitCast(value);
    return signed < std.math.minInt(i32) or signed > std.math.maxInt(u32);
}

/// The fixed registers of x86-64's instruction forms: `div` and `idiv` read rdx:rax and
/// write rdx; a shift count is cl; the conversions and the float compare go through rax,
/// rcx and the low xmm registers emission names.
pub const rules: M.Rules = .{
    .env = &env,
    .spare_constant = wideConstant,
    .fill_inline = 256,
    .pins = .init(.{
        .div = .{ .uses = .{ rax, rcx }, .def = rax, .clobbers = rdx.bit() },
        .shift = .{ .uses = .{ rax, rcx }, .def = rax },
        .overflow_mul = .{ .uses = .{ rax, rcx }, .def = rax, .clobbers = rax.bit() | rdx.bit() },
        .overflow_div = .{ .uses = .{ rax, rcx }, .def = rax, .clobbers = rax.bit() | rdx.bit() | rcx.bit() },
        .conversion = .{ .uses = .{ rax, null }, .clobbers = rcx.bit() },
        .conversion_to_f32 = .{ .uses = .{ rax, null }, .clobbers = rcx.bit() | rdx.bit() },
        .conversion_from_float = .{ .uses = .{ rax, null }, .clobbers = rcx.bit() | xmm0.bit() | xmm1.bit() },
        // Dispatch takes its key in any register (`Emit.dispatch`).
        .switch_wide = .{ .clobbers = r10.bit() | r11.bit() },
        .switch_table = .{ .clobbers = r10.bit() | r11.bit() },
        .limit_wide = .{ .uses = .{ rax, null }, .clobbers = rcx.bit() },
        .int_to_float = .{ .uses = .{ rax, null } },
        .int_to_float_wide = .{ .uses = .{ rax, null }, .clobbers = rax.bit() | rcx.bit() },
        .float_to_int = .{ .uses = .{ xmm0, null }, .def = rax },
        .float_to_int_wide = .{ .uses = .{ xmm0, null }, .def = rax, .clobbers = xmm0.bit() | xmm1.bit() | rcx.bit() },
        .float_compare = .{ .def = rax, .clobbers = rcx.bit() },
        // Callee-saved, so the destination survives the call.
        .record_call = .{ .uses = .{ rbx, null }, .def = rbx },
        .stack_copy = .{ .uses = .{ rsi, null }, .clobbers = rax.bit() },
        // Not an argument register, and free at the call.
        .call_target = .{ .uses = .{ r11, null } },
        .record_ret = .{ .uses = .{ r11, null } },
        .stack_site = .{ .def = rax },
    }),
    .arith = .i32,
    .logical = .i32,
    .mul = .i32,
    .compare = .i32,
    .address = .{ .disp = .i32, .index = .any, .lea_shift = 3 },
    .store_immediate = true,
    .memory_operands = true,
    .convention = .sysv,
};

/// The encoder's condition: the same numbering, as `M.Cond` documents.
pub fn cond(c: M.Cond) enc.Cond {
    return @fromBackingInt(@backingInt(c));
}

comptime {
    for (@typeInfo(M.Cond).@"enum".field_names) |name| {
        const x86_name = if (std.mem.eql(u8, name, "unordered")) "parity" else if (std.mem.eql(u8, name, "ordered")) "not_parity" else name;
        if (@backingInt(@field(M.Cond, name)) != @backingInt(@field(enc.Cond, x86_name))) @compileError("condition numbering: " ++ name);
    }
}

pub fn alu(op: M.Alu) enc.Alu {
    return switch (op) {
        inline else => |o| @field(enc.Alu, @tagName(o)),
    };
}

pub fn shift(op: M.Shift) enc.Shift {
    return switch (op) {
        inline else => |o| @field(enc.Shift, @tagName(o)),
    };
}

pub fn floatWidth(w: M.FloatWidth) enc.FloatWidth {
    return switch (w) {
        inline else => |o| @field(enc.FloatWidth, @tagName(o)),
    };
}

pub fn floatOp(op: M.FloatOp) enc.FloatAlu {
    return switch (op) {
        inline else => |o| @field(enc.FloatAlu, @tagName(o)),
    };
}
