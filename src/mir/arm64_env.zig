//! The arm64 register environment and selection rules. Numbers 0–30 are `x0`–`x30` in
//! encoding order and 32–63 `v0`–`v31`; 31 (the stack pointer or the zero register, by
//! operand) names no register a value lives in. Allocation hands out `x0`–`x15`,
//! `x19`–`x28` and `v0`–`v29`; `x16` and `x17` are the emitter's scratch (and a linker's
//! veneers'), `v30` and `v31` its vector scratch, `x18` is never touched (the platform
//! register on Apple and Windows), `x29` is the frame pointer and `x30` the link register.
//!
//! The private convention is AAPCS64's placement: arguments in `x0`–`x7` and `v0`–`v7`,
//! the result in `x0` or `v0`, `x19`–`x28` preserved. Unlike C, it preserves no vector
//! register (as Go's internal convention): a C-entry adapter saves the low halves of
//! `v8`–`v15` that C expects preserved (`c_saved_low`). Every instruction is three-address,
//! and no instruction form pins a register but a C record's destination, which must survive
//! its call.
const R = @import("../core/regs.zig");
const M = @import("mir.zig");
const a64 = @import("../native/arm64/encode.zig");
const PReg = R.PReg;

pub fn x(n: u5) PReg {
    return .of(n);
}

pub fn v(n: u5) PReg {
    return .of(32 + @as(u6, n));
}

/// The general register a number names; it must name one.
pub fn gpr(r: PReg) a64.Reg {
    const n = @backingInt(r);
    if (n >= 31) @panic("arm64: a vector register where a general one belongs");
    return @fromBackingInt(@intCast(n));
}

/// The vector register a number names; it must name one.
pub fn vec(r: PReg) u5 {
    const n = @backingInt(r);
    if (n < 32) @panic("arm64: a general register where a vector one belongs");
    return @intCast(n - 32);
}

pub fn isVec(r: PReg) bool {
    return @backingInt(r) >= 32;
}

/// `lo`–`hi` inclusive.
fn span(lo: u6, hi: u6) R.RegSet {
    return (@as(R.RegSet, 2) << hi) -% (@as(R.RegSet, 1) << lo);
}

const gp_args = [_]PReg{ x(0), x(1), x(2), x(3), x(4), x(5), x(6), x(7) };
const vec_args = [_]PReg{ v(0), v(1), v(2), v(3), v(4), v(5), v(6), v(7) };
const aapcs64: R.Convention = .{ .args = .{ &gp_args, &vec_args }, .result = .{ x(0), v(0) } };
/// Private calls return a small value's lanes in caller-clobbered registers
/// (src/design/core-lowering.md, small values in registers).
const private_convention: R.Convention = .{ .args = .{ &gp_args, &vec_args }, .result = .{ x(0), v(0) }, .results = .{ &.{ x(0), x(1), x(2) }, &.{ v(0), v(1), v(2) } } };

pub const env: R.RegEnv = .{
    .classes = .{ span(0, 15) | span(19, 28), span(32, 61) },
    // A call writes x0–x18 (x16–x18 as veneers and C may), the link register, and every
    // vector register under the private convention.
    .call_clobbers = span(0, 18) | x(30).bit() | span(32, 63),
    .scratch = x(16).bit() | x(17).bit() | v(30).bit() | v(31).bit(),
    .private = private_convention,
    .c = aapcs64,
    .c_saved_low = span(40, 47),
    .two_address = false,
    .deferred_alu_preserves_flags = true,
    .vec_base = 32,
    .wide_constant = wideConstant,
    .preserve_across_calls = true,
};

fn wideConstant(value: u64) bool {
    return a64.immCount(value) > 1;
}

// Allocation never hands out the emitter's scratch, x18, the frame pointer, the link
// register or 31; the swap edit's third register and the vector scratch are scratch.
comptime {
    const never = env.scratch | x(18).bit() | x(29).bit() | x(30).bit() | R.PReg.of(31).bit();
    if (env.allocatable() & never != 0) @compileError("arm64: a reserved register is allocatable");
    if (env.scratch & R.PReg.of(@backingInt(scratch)).bit() == 0) @compileError("arm64: the swap's register is not scratch");
    for (vec_scratch) |n| if (env.scratch & v(n).bit() == 0) @compileError("arm64: a vector scratch register is not scratch");
}

pub const rules: M.Rules = .{
    .env = &env,
    .pins = pins: {
        var p: @FieldType(M.Rules, "pins") = .initFill(.{});
        // A C record's destination must survive the call that fills it.
        p.set(.record_call, .{ .uses = .{ x(19), null }, .def = x(19) });
        break :pins p;
    },
    .arith = .u12_or_negated,
    .logical = .bitmask,
    .mul = .shift_add,
    .compare = .u12_or_negated,
    .address = .{ .disp = .scaled_u12_or_s9, .index = .access_size, .lea_shift = 63, .lea_stride = true },
    .zero_register = true,
    .shifted_operands = true,
    .fill_inline = 256,
    .convention = .aapcs64,
};

/// The rules on macOS: C calls and entries are placed as Apple's arm64 convention places
/// them (`abi/apple_arm64.zig`); registers and selection are the same.
pub const apple_rules: M.Rules = r: {
    var r = rules;
    r.convention = .apple_arm64;
    break :r r;
};

/// The scratch register an edit's expansion uses (a swap's third register).
pub const scratch = a64.Reg.x16;
/// The vector scratch registers: a float swap's third register, a compared literal, a
/// conversion check's value and bound.
pub const vec_scratch = [2]u5{ 31, 30 };
