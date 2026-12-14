//! arm64 (A64) instruction words: each instruction is one little-endian 4-byte word. The
//! encoder writes the forms the arm64 emitter and entry code use; a form whose operand
//! doesn't fit its field is the caller's to split (`Encoder.memory` does it for loads and
//! stores through `x17`). The test table holds each form's word as the pinned Zig's
//! assembler gives it (`zig cc -target aarch64-linux -c`); `tools/arm64_encodings.py`
//! checks the table against that assembler.
const std = @import("std");
const Allocator = std.mem.Allocator;
const safety = switch (@import("builtin").mode) {
    .debug, .safe => true,
    else => false,
};

/// A general register by number. 31 is the stack pointer or the zero register, as the
/// operand decides: `sp` where an instruction reads it as the stack pointer (an add of an
/// immediate, a load's base), `zr` elsewhere.
pub const Reg = enum(u5) {
    x0,
    x1,
    x2,
    x3,
    x4,
    x5,
    x6,
    x7,
    x8,
    x9,
    x10,
    x11,
    x12,
    x13,
    x14,
    x15,
    x16,
    x17,
    x18,
    x19,
    x20,
    x21,
    x22,
    x23,
    x24,
    x25,
    x26,
    x27,
    x28,
    x29,
    x30,
    r31,

    pub const sp: Reg = .r31;
    pub const zr: Reg = .r31;
    pub const fp: Reg = .x29;
    pub const lr: Reg = .x30;

    fn n(r: Reg) u32 {
        return @backingInt(r);
    }
};

/// A condition on NZCV after a compare (`subs`). `hs` and `lo` are unsigned and carry
/// based: after `cmp a, b`, `lo` holds when a < b unsigned.
pub const Cond = enum(u4) {
    eq,
    ne,
    hs,
    lo,
    mi,
    pl,
    vs,
    vc,
    hi,
    ls,
    ge,
    lt,
    gt,
    le,
    al,

    pub fn invert(c: Cond) Cond {
        return @fromBackingInt(@backingInt(c) ^ 1);
    }
};

/// 64-bit (`x`) or 32-bit (`w`) registers; a 32-bit write clears the upper half.
pub const Width = enum(u1) { w, x };
pub const Logic = enum(u2) { bit_and, bit_or, bit_xor, ands };
/// `ror` only in `shiftReg`, `shiftImm` and the logical shifted-register forms.
pub const Shift = enum(u2) { lsl, lsr, asr, ror };
pub const Arith = enum(u2) { add, adds, sub, subs };

pub const Encoder = struct {
    a: Allocator,
    code: std.ArrayList(u8) = .empty,
    /// The general registers an instruction may write, bit `n` for `xn`: its results and
    /// clobbers while the emitter encodes one, every register otherwise. `x16`, `x17` (the
    /// emitter's scratch) and register 31 are always writable. Checked in safe builds.
    writes: u32 = unrestricted,

    pub const unrestricted: u32 = ~@as(u32, 0);
    const scratch: u32 = 1 << 16 | 1 << 17 | 1 << 31;

    fn dest(e: *const Encoder, rd: Reg) void {
        if (safety and (e.writes | scratch) & @as(u32, 1) << @backingInt(rd) == 0)
            std.debug.panic("internal compiler error: arm64 encoder: a write to {t} outside the instruction's results and clobbers", .{rd});
    }

    /// The offset of the next instruction.
    pub fn at(e: *const Encoder) usize {
        return e.code.items.len;
    }

    pub fn word(e: *Encoder, w: u32) Allocator.Error!void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, w, .little);
        try e.code.appendSlice(e.a, &b);
    }

    /// `add`/`adds`/`sub`/`subs` of a shifted register: `rd = rn op (rm shift amount)`.
    pub fn arith(e: *Encoder, op: Arith, width: Width, rd: Reg, rn: Reg, rm: Reg, shift: Shift, amount: u6) !void {
        e.dest(rd);
        require(shift != .ror, "an add or subtract of a rotated register");
        require(width == .x or amount < 32, "a 32-bit shift amount past 31");
        try e.word(0x0b000000 | sf(width) | @as(u32, @backingInt(op)) << 29 | @as(u32, @backingInt(shift)) << 22 | rm.n() << 16 | @as(u32, amount) << 10 | rn.n() << 5 | rd.n());
    }

    /// `add`/`adds`/`sub`/`subs` of a 12-bit immediate, shifted left 12 when `high`; 31
    /// is `sp` in `rd` (unless the flags are set) and in `rn`.
    pub fn arithImm(e: *Encoder, op: Arith, width: Width, rd: Reg, rn: Reg, value: u12, high: bool) !void {
        e.dest(rd);
        try e.word(0x11000000 | sf(width) | @as(u32, @backingInt(op)) << 29 | @as(u32, @intFromBool(high)) << 22 | @as(u32, value) << 10 | rn.n() << 5 | rd.n());
    }

    /// `and`/`orr`/`eor`/`ands` of a register.
    pub fn logic(e: *Encoder, op: Logic, width: Width, rd: Reg, rn: Reg, rm: Reg) !void {
        try e.logicShifted(op, width, rd, rn, rm, .lsl, 0, false);
    }

    /// `and`/`orr`/`eor`/`ands` of a shifted register, or where `invert` of its inverse
    /// (`bic`/`orn`/`eon`/`bics`): `rd = rn op ~(rm shift amount)`; 31 is `zr` in `rn`.
    pub fn logicShifted(e: *Encoder, op: Logic, width: Width, rd: Reg, rn: Reg, rm: Reg, shift: Shift, amount: u6, invert: bool) !void {
        e.dest(rd);
        require(width == .x or amount < 32, "a 32-bit shift amount past 31");
        try e.word(0x0a000000 | sf(width) | @as(u32, @backingInt(op)) << 29 | @as(u32, @backingInt(shift)) << 22 | @as(u32, @intFromBool(invert)) << 21 |
            rm.n() << 16 | @as(u32, amount) << 10 | rn.n() << 5 | rd.n());
    }

    /// `and`/`orr`/`eor`/`ands` of a bitmask immediate (`bitmask`), which must encode: of 64
    /// bits, or for `.w` of a 32-bit `value` repeated twice, the upper half then cleared;
    /// 31 is `sp` in `rd` (unless the flags are set) and `zr` in `rn`.
    pub fn logicImm(e: *Encoder, op: Logic, width: Width, rd: Reg, rn: Reg, value: u64) !void {
        e.dest(rd);
        require(width == .x or value >> 32 == 0, "a 32-bit logical immediate wider than 32 bits");
        const fields = bitmask(if (width == .w) value | value << 32 else value) orelse @panic("internal compiler error: arm64 encoder: a logical immediate that doesn't encode");
        try e.word(0x12000000 | sf(width) | @as(u32, @backingInt(op)) << 29 | @as(u32, fields) << 10 | rn.n() << 5 | rd.n());
    }

    /// `mvn rd, rm` (`orn rd, zr, rm`): every bit of `rm` inverted.
    pub fn not(e: *Encoder, rd: Reg, rm: Reg) !void {
        e.dest(rd);
        try e.word(0xaa200000 | rm.n() << 16 | Reg.zr.n() << 5 | rd.n());
    }

    /// `mov rd, rm` between general registers (`orr rd, zr, rm`); not to or from `sp`.
    pub fn mov(e: *Encoder, width: Width, rd: Reg, rm: Reg) !void {
        try e.logic(.bit_or, width, rd, .zr, rm);
    }

    /// `mov` to or from `sp` (`add rd, rn, #0`).
    pub fn movSp(e: *Encoder, rd: Reg, rn: Reg) !void {
        try e.arithImm(.add, .x, rd, rn, 0, false);
    }

    pub const Wide = enum(u2) { movn = 0, movz = 2, movk = 3 };

    /// `movz`/`movn`/`movk` of 16 bits at halfword `hw`.
    pub fn movWide(e: *Encoder, op: Wide, width: Width, rd: Reg, value: u16, hw: u2) !void {
        e.dest(rd);
        require(width == .x or hw < 2, "a 32-bit halfword past the second");
        try e.word(0x12800000 | sf(width) | @as(u32, @backingInt(op)) << 29 | @as(u32, hw) << 21 | @as(u32, value) << 5 | rd.n());
    }

    /// Any 64-bit constant in `rd`, in one to four instructions, none of them setting flags:
    /// `movz` or `movn` and a `movk` per other halfword, or one `orr` of a bitmask immediate
    /// when that takes fewer: of 64 bits, or of 32 when the upper half is zero (`orr wd`
    /// clears it), as `0x55555555` is.
    pub fn imm(e: *Encoder, rd: Reg, value: u64) !void {
        // Start from all ones when more halfwords are 0xffff than zero.
        var zeros: u8 = 0;
        var ones: u8 = 0;
        for (0..4) |k| {
            const h: u16 = @truncate(value >> @intCast(16 * k));
            zeros += @intFromBool(h == 0);
            ones += @intFromBool(h == 0xffff);
        }
        if (@max(zeros, ones) < 3) {
            if (bitmask(value) != null) return e.logicImm(.bit_or, .x, rd, .zr, value);
            if (value >> 32 == 0 and bitmask(value | value << 32) != null) return e.logicImm(.bit_or, .w, rd, .zr, value);
        }
        const inverted = ones > zeros;
        const skip: u16 = if (inverted) 0xffff else 0;
        var first = true;
        for (0..4) |k| {
            const h: u16 = @truncate(value >> @intCast(16 * k));
            if (h == skip) continue;
            if (first) {
                try e.movWide(if (inverted) .movn else .movz, .x, rd, if (inverted) ~h else h, @intCast(k));
                first = false;
            } else try e.movWide(.movk, .x, rd, h, @intCast(k));
        }
        if (first) try e.movWide(if (inverted) .movn else .movz, .x, rd, 0, 0);
    }

    /// `madd`/`msub`: `rd = ra ± rn * rm`; `mul` is `madd` with `zr`.
    pub fn multiplyAdd(e: *Encoder, width: Width, subtract: bool, rd: Reg, rn: Reg, rm: Reg, ra: Reg) !void {
        e.dest(rd);
        try e.word(0x1b000000 | sf(width) | rm.n() << 16 | @as(u32, @intFromBool(subtract)) << 15 | ra.n() << 10 | rn.n() << 5 | rd.n());
    }

    /// The high 64 bits of a 128-bit product: `smulh` or `umulh`.
    pub fn mulHigh(e: *Encoder, signed: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        e.dest(rd);
        try e.word(@as(u32, if (signed) 0x9b407c00 else 0x9bc07c00) | rm.n() << 16 | rn.n() << 5 | rd.n());
    }

    /// `sdiv`/`udiv`; dividing by zero gives zero, and the most negative value by -1 gives itself.
    pub fn divide(e: *Encoder, width: Width, signed: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        e.dest(rd);
        try e.word(@as(u32, if (signed) 0x1ac00c00 else 0x1ac00800) | sf(width) | rm.n() << 16 | rn.n() << 5 | rd.n());
    }

    /// `rev`: the bytes of `rn` in reverse order; a 32-bit one clears the upper half.
    pub fn byteSwap(e: *Encoder, width: Width, rd: Reg, rn: Reg) !void {
        e.dest(rd);
        try e.word(@as(u32, if (width == .x) 0xdac00c00 else 0x5ac00800) | rn.n() << 5 | rd.n());
    }

    /// `lslv`/`lsrv`/`asrv`/`rorv`: a shift or rotate by the low bits of `rm`.
    pub fn shiftReg(e: *Encoder, width: Width, op: Shift, rd: Reg, rn: Reg, rm: Reg) !void {
        e.dest(rd);
        try e.word(0x1ac02000 | sf(width) | rm.n() << 16 | @as(u32, @backingInt(op)) << 10 | rn.n() << 5 | rd.n());
    }

    /// `ubfm`/`sbfm`, which `lsl`, `lsr`, `asr` by an immediate and every extension are.
    pub fn bitfield(e: *Encoder, width: Width, signed: bool, rd: Reg, rn: Reg, immr: u6, imms: u6) !void {
        e.dest(rd);
        require(width == .x or (immr < 32 and imms < 32), "a 32-bit bit position past 31");
        const base: u32 = if (signed) 0x13000000 else 0x53000000;
        try e.word(base | sf(width) | @as(u32, @backingInt(width)) << 22 | @as(u32, immr) << 16 | @as(u32, imms) << 10 | rn.n() << 5 | rd.n());
    }

    pub fn shiftImm(e: *Encoder, op: Shift, rd: Reg, rn: Reg, count: u6) !void {
        switch (op) {
            .lsl => try e.bitfield(.x, false, rd, rn, @truncate(@as(u7, 64) - count), 63 - count),
            .lsr => try e.bitfield(.x, false, rd, rn, count, 63),
            .asr => try e.bitfield(.x, true, rd, rn, count, 63),
            .ror => try e.rotateImm(.x, rd, rn, count),
        }
    }

    /// `ror rd, rn, #count` (`extr rd, rn, rn, #count`), of the width's bits.
    pub fn rotateImm(e: *Encoder, width: Width, rd: Reg, rn: Reg, count: u6) !void {
        e.dest(rd);
        require(width == .x or count < 32, "a 32-bit rotate past 31");
        const base: u32 = if (width == .x) 0x93c00000 else 0x13800000;
        try e.word(base | rn.n() << 16 | @as(u32, count) << 10 | rn.n() << 5 | rd.n());
    }

    /// `lsl wd, wn, #count`: the low 32 bits of the shift, the upper half cleared.
    pub fn shiftLeft32(e: *Encoder, rd: Reg, rn: Reg, count: u5) !void {
        try e.bitfield(.w, false, rd, rn, @truncate(@as(u6, 32) - count), 31 - count);
    }

    /// The low `bits` of `rn` sign- or zero-extended to 64 bits in `rd`; a value of no
    /// bits (an empty type's) is copied as it is.
    pub fn extend(e: *Encoder, rd: Reg, rn: Reg, bits: u8, signed: bool) !void {
        if (bits == 0 or bits >= 64) return if (rd != rn) e.mov(.x, rd, rn);
        if (signed) return e.bitfield(.x, true, rd, rn, 0, @intCast(bits - 1));
        // A 32-bit write clears the upper half.
        if (bits == 32) return e.mov(.w, rd, rn);
        try e.bitfield(if (bits < 32) .w else .x, false, rd, rn, 0, @intCast(bits - 1));
    }

    /// `csel rd, rn, rm, cond`: `rn` when `cond` holds, else `rm`.
    pub fn select(e: *Encoder, rd: Reg, rn: Reg, rm: Reg, cond: Cond) !void {
        e.dest(rd);
        try e.word(0x9a800000 | rm.n() << 16 | @as(u32, @backingInt(cond)) << 12 | rn.n() << 5 | rd.n());
    }

    /// `cset rd, cond`: 1 when `cond` holds, else 0 (`csinc rd, zr, zr, !cond`).
    pub fn set(e: *Encoder, rd: Reg, cond: Cond) !void {
        e.dest(rd);
        require(cond != .al, "a `cset` that always holds");
        try e.word(0x9a800400 | Reg.zr.n() << 16 | @as(u32, @backingInt(cond.invert())) << 12 | Reg.zr.n() << 5 | rd.n());
    }

    /// `b` (or `bl` when `link`) to a word offset patched later; returns its offset.
    pub fn branch(e: *Encoder, link: bool) !usize {
        const at_ = e.at();
        try e.word(if (link) 0x94000000 else 0x14000000);
        return at_;
    }

    /// `b.cond` to a word offset patched later; returns its offset.
    pub fn branchIf(e: *Encoder, cond: Cond) !usize {
        const at_ = e.at();
        try e.word(0x54000000 | @as(u32, @backingInt(cond)));
        return at_;
    }

    /// `cbz`/`cbnz` of a 64-bit register to an offset patched later; returns its offset.
    pub fn branchZero(e: *Encoder, nonzero: bool, rt: Reg) !usize {
        const at_ = e.at();
        try e.word(@as(u32, if (nonzero) 0xb5000000 else 0xb4000000) | rt.n());
        return at_;
    }

    /// Points the branch at `from` to `to`, both offsets in this code.
    pub fn patch(code: []u8, from: usize, to: usize) error{OutOfRange}!void {
        const w = std.mem.readInt(u32, code[from..][0..4], .little);
        const delta = (@as(i64, @intCast(to)) - @as(i64, @intCast(from))) >> 2;
        const out = if (w & 0x7c000000 == 0x14000000)
            w & 0xfc000000 | try field(i26, delta, 0)
        else
            w & 0xff00001f | try field(i19, delta, 5);
        std.mem.writeInt(u32, code[from..][0..4], out, .little);
    }

    pub fn patchHere(e: *Encoder, from: usize) !void {
        try patch(e.code.items, from, e.at());
    }

    pub fn branchRegister(e: *Encoder, link: bool, rn: Reg) !void {
        try e.word(@as(u32, if (link) 0xd63f0000 else 0xd61f0000) | rn.n() << 5);
    }

    pub fn ret(e: *Encoder) !void {
        try e.word(0xd65f03c0);
    }

    /// Bytes of a load or store: 1, 2, 4 or 8.
    pub const Size = enum(u2) { b1, b2, b4, b8 };
    pub const Access = enum { store, load, load_signed };

    fn accessBits(size: Size, access: Access) u32 {
        const opc: u32 = switch (access) {
            .store => 0,
            .load => 1,
            // Sign-extend to 64 bits; a 64-bit load has nothing to extend.
            .load_signed => if (size == .b8) 1 else 2,
        };
        return @as(u32, @backingInt(size)) << 30 | opc << 22;
    }

    /// A load or store at `rn` plus an unsigned offset that is a multiple of the size.
    pub fn memoryScaled(e: *Encoder, access: Access, size: Size, rt: Reg, rn: Reg, offset: u12) !void {
        if (access != .store) e.dest(rt);
        try e.word(0x39000000 | accessBits(size, access) | @as(u32, offset) << 10 | rn.n() << 5 | rt.n());
    }

    /// A load or store at `rn` plus a byte offset in [-256, 256) (`ldur`/`stur`).
    pub fn memoryUnscaled(e: *Encoder, access: Access, size: Size, rt: Reg, rn: Reg, offset: i9) !void {
        if (access != .store) e.dest(rt);
        try e.word(0x38000000 | accessBits(size, access) | @as(u32, @as(u9, @bitCast(offset))) << 12 | rn.n() << 5 | rt.n());
    }

    /// A load or store at `rn + (rm << (scaled ? size : 0))`.
    pub fn memoryIndexed(e: *Encoder, access: Access, size: Size, rt: Reg, rn: Reg, rm: Reg, scaled: bool) !void {
        if (access != .store) e.dest(rt);
        try e.word(0x38206800 | accessBits(size, access) | rm.n() << 16 | @as(u32, @intFromBool(scaled)) << 12 | rn.n() << 5 | rt.n());
    }

    /// A load or store at `rn + offset`, any offset: past the immediate forms the address
    /// goes through `x17`, which no caller may pass as `rn` then.
    pub fn memory(e: *Encoder, access: Access, size: Size, rt: Reg, rn: Reg, offset: i64) !void {
        const bytes = @as(i64, 1) << @backingInt(size);
        if (offset >= 0 and @rem(offset, bytes) == 0 and @divExact(offset, bytes) < 4096)
            return e.memoryScaled(access, size, rt, rn, @intCast(@divExact(offset, bytes)));
        if (offset >= -256 and offset < 256) return e.memoryUnscaled(access, size, rt, rn, @intCast(offset));
        require(rn != .x17, "a wide offset from x17, its scratch");
        try e.imm(.x17, @bitCast(offset));
        try e.memoryIndexed(access, size, rt, rn, .x17, false);
    }

    /// Bytes of a SIMD&FP register's load or store: `s` 4, `d` 8, `q` 16.
    pub const VSize = enum { s, d, q };

    /// A SIMD&FP load or store of `vt` at `rn + offset`, any offset: past the immediate
    /// forms the offset goes through `x17`, which no caller may pass as `rn` then.
    pub fn vectorMemory(e: *Encoder, load: bool, size: VSize, vt: u5, rn: Reg, offset: i64) !void {
        const bytes: i64 = switch (size) {
            .s => 4,
            .d => 8,
            .q => 16,
        };
        // The size and opc fields: 10 or 11 and 0x for `s` and `d`, 00 and 1x for `q`.
        const sized: u32 = switch (size) {
            .s => 0x80000000,
            .d => 0xc0000000,
            .q => 0x00800000,
        };
        const base = sized | @as(u32, @intFromBool(load)) << 22 | rn.n() << 5 | vt;
        if (offset >= 0 and @rem(offset, bytes) == 0 and @divExact(offset, bytes) < 4096)
            return e.word(0x3d000000 | base | @as(u32, @intCast(@divExact(offset, bytes))) << 10);
        if (offset >= -256 and offset < 256) return e.word(0x3c000000 | base | @as(u32, @as(u9, @bitCast(@as(i9, @intCast(offset))))) << 12);
        require(rn != .x17, "a wide offset from x17, its scratch");
        try e.imm(.x17, @bitCast(offset));
        try e.word(0x3c206800 | base | Reg.x17.n() << 16);
    }

    /// A SIMD&FP load or store of `vt` at `rn + (rm << (scaled ? size : 0))`.
    pub fn vectorIndexed(e: *Encoder, load: bool, size: VSize, vt: u5, rn: Reg, rm: Reg, scaled: bool) !void {
        const sized: u32 = switch (size) {
            .s => 0x80000000,
            .d => 0xc0000000,
            .q => 0x00800000,
        };
        try e.word(0x3c206800 | sized | @as(u32, @intFromBool(load)) << 22 | rm.n() << 16 | @as(u32, @intFromBool(scaled)) << 12 | rn.n() << 5 | vt);
    }

    /// The precision of a scalar floating-point instruction (its `ftype`).
    pub const Float = enum(u2) { single = 0, double = 1 };
    pub const FloatOp = enum { add, sub, mul, div };

    fn ftype(width: Float) u32 {
        return @as(u32, @backingInt(width)) << 22;
    }

    /// `fadd`/`fsub`/`fmul`/`fdiv`: `vd = vn op vm`.
    pub fn floatArith(e: *Encoder, width: Float, op: FloatOp, vd: u5, vn: u5, vm: u5) !void {
        const opcode: u32 = switch (op) {
            .mul => 0x0800,
            .div => 0x1800,
            .add => 0x2800,
            .sub => 0x3800,
        };
        try e.word(0x1e200000 | opcode | ftype(width) | @as(u32, vm) << 16 | @as(u32, vn) << 5 | vd);
    }

    pub fn floatSqrt(e: *Encoder, width: Float, vd: u5, vn: u5) !void {
        try e.word(0x1e21c000 | ftype(width) | @as(u32, vn) << 5 | vd);
    }

    /// `fmov vd, vn` of one scalar.
    pub fn floatMove(e: *Encoder, width: Float, vd: u5, vn: u5) !void {
        try e.word(0x1e204000 | ftype(width) | @as(u32, vn) << 5 | vd);
    }

    /// `fmov vd, #imm8`: a scalar `floatImmediate` gives the eight bits of.
    pub fn floatMoveImm(e: *Encoder, width: Float, vd: u5, imm8: u8) !void {
        try e.word(0x1e201000 | ftype(width) | @as(u32, imm8) << 13 | vd);
    }

    /// `mov vd.16b, vn.16b`: all 128 bits.
    pub fn vectorMove(e: *Encoder, vd: u5, vn: u5) !void {
        try e.word(0x4ea01c00 | @as(u32, vn) << 16 | @as(u32, vn) << 5 | vd);
    }

    /// `fmov` of a scalar's bits from a general register (`wn` for single, `xn` for
    /// double) into `vd`, clearing the rest of it.
    pub fn floatFromBits(e: *Encoder, width: Float, vd: u5, rn: Reg) !void {
        try e.word(@as(u32, if (width == .double) 0x9e670000 else 0x1e270000) | rn.n() << 5 | vd);
    }

    /// `fmov` of a scalar's bits into a general register, zero-extended.
    pub fn floatToBits(e: *Encoder, width: Float, rd: Reg, vn: u5) !void {
        e.dest(rd);
        try e.word(@as(u32, if (width == .double) 0x9e660000 else 0x1e260000) | @as(u32, vn) << 5 | rd.n());
    }

    /// `fcmp vn, vm`: unordered sets C and V.
    pub fn floatCompare(e: *Encoder, width: Float, vn: u5, vm: u5) !void {
        try e.word(0x1e202000 | ftype(width) | @as(u32, vm) << 16 | @as(u32, vn) << 5);
    }

    /// `fcvt` from the precision `from` to the other.
    pub fn floatConvert(e: *Encoder, from: Float, vd: u5, vn: u5) !void {
        try e.word(@as(u32, if (from == .single) 0x1e22c000 else 0x1e624000) | @as(u32, vn) << 5 | vd);
    }

    /// `scvtf`/`ucvtf` of a 64-bit integer.
    pub fn intToFloat(e: *Encoder, width: Float, signed: bool, vd: u5, rn: Reg) !void {
        try e.word(@as(u32, if (signed) 0x9e220000 else 0x9e230000) | ftype(width) | rn.n() << 5 | vd);
    }

    /// `fcvtzs`/`fcvtzu` to a 64-bit integer, toward zero; out of range saturates and NaN
    /// gives 0, which a core guard rules out first.
    pub fn floatToInt(e: *Encoder, width: Float, signed: bool, rd: Reg, vn: u5) !void {
        e.dest(rd);
        try e.word(@as(u32, if (signed) 0x9e380000 else 0x9e390000) | ftype(width) | @as(u32, vn) << 5 | rd.n());
    }

    pub const Pair = enum { signed_offset, pre_index, post_index };

    /// `stp`/`ldp` of two 64-bit registers at `rn` plus `offset`, a multiple of 8 in
    /// [-512, 512); the indexed forms write the address back to `rn`.
    pub fn pair(e: *Encoder, load: bool, mode: Pair, rt: Reg, rt2: Reg, rn: Reg, offset: i10) !void {
        if (load) {
            e.dest(rt);
            e.dest(rt2);
        }
        require(@rem(offset, 8) == 0, "a pair offset not a multiple of 8");
        const scaled: u7 = @bitCast(@as(i7, @intCast(@divExact(offset, 8))));
        const base: u32 = switch (mode) {
            .signed_offset => 0xa9000000,
            .pre_index => 0xa9800000,
            .post_index => 0xa8800000,
        };
        try e.word(base | @as(u32, @intFromBool(load)) << 22 | @as(u32, scaled) << 15 | rt2.n() << 10 | rn.n() << 5 | rt.n());
    }

    /// Whether `ldp`/`stp` of two `size` registers (4 or 8 bytes) reaches `offset` from its
    /// base: a multiple of the size, -64 to 63 of them.
    pub fn pairReaches(size: Size, offset: i64) bool {
        const bytes = @as(i64, 1) << @backingInt(size);
        return (size == .b4 or size == .b8) and @rem(offset, bytes) == 0 and @divTrunc(offset, bytes) >= -64 and @divTrunc(offset, bytes) < 64;
    }

    /// `ldp`/`stp` of two general registers of `size` (4 or 8 bytes) at `rn + offset`,
    /// `rt` at the lower address; `ldpsw` for two sign-extended words (`load_signed`).
    pub fn pairOf(e: *Encoder, access: Access, size: Size, rt: Reg, rt2: Reg, rn: Reg, offset: i64) !void {
        require(pairReaches(size, offset), "a pair offset out of reach");
        if (access != .store) {
            e.dest(rt);
            e.dest(rt2);
            require(rt != rt2, "a load pair into one register");
        }
        const opc: u32 = if (access == .load_signed and size == .b4) 0x69400000 else if (size == .b8) 0xa9000000 else 0x29000000;
        const load: u32 = if (access == .store) 0 else 1 << 22;
        const scaled: u7 = @bitCast(@as(i7, @intCast(offset >> @backingInt(size))));
        try e.word(opc | load | @as(u32, scaled) << 15 | rt2.n() << 10 | rn.n() << 5 | rt.n());
    }

    /// The flags of `rn - extend(rm)`, `rm`'s low `bits` (8, 16 or 32) zero- or
    /// sign-extended to 64 (`cmp xn, wm, uxtb`).
    pub fn compareExtended(e: *Encoder, rn: Reg, rm: Reg, bits: u8, signed: bool) !void {
        const option: u32 = @as(u32, @intFromBool(signed)) << 2 | @as(u32, switch (bits) {
            8 => 0,
            16 => 1,
            32 => 2,
            else => unreachable,
        });
        try e.word(0xeb20001f | rm.n() << 16 | option << 13 | rn.n() << 5);
    }

    /// `adr rd, .`: the address of this instruction.
    pub fn here(e: *Encoder, rd: Reg) !void {
        e.dest(rd);
        try e.word(0x10000000 | rd.n());
    }

    /// `adrp rd, page`: the 4 KiB page of an address, PC-relative, from a fixup.
    pub fn adrp(e: *Encoder, rd: Reg) !usize {
        e.dest(rd);
        const at_ = e.at();
        try e.word(0x90000000 | rd.n());
        return at_;
    }

    /// `ldr xt, .+offset`: a doubleword from code, PC-relative, word-aligned within ±1 MiB.
    pub fn loadLiteral(e: *Encoder, rt: Reg, offset: i21) !void {
        require(offset & 3 == 0, "a literal off a word boundary");
        try e.word(0x58000000 | @as(u32, @as(u19, @bitCast(@as(i19, @intCast(offset >> 2))))) << 5 | rt.n());
    }

    pub fn svc(e: *Encoder) !void {
        try e.word(0xd4000001);
    }

    /// `brk #imm`: a breakpoint, after a call that doesn't return.
    pub fn brk(e: *Encoder, value: u16) !void {
        try e.word(0xd4200000 | @as(u32, value) << 5);
    }

    fn sf(width: Width) u32 {
        return @as(u32, @backingInt(width)) << 31;
    }
};

/// An operand outside its field is the compiler's bug: stop rather than write another
/// instruction, in every build mode.
fn require(ok: bool, comptime what: []const u8) void {
    if (!ok) @panic("internal compiler error: arm64 encoder: " ++ what);
}

fn field(comptime T: type, value: i64, comptime shift: u5) error{OutOfRange}!u32 {
    const v = std.math.cast(T, value) orelse return error.OutOfRange;
    return @as(u32, @as(@Int(.unsigned, @bitSizeOf(T)), @bitCast(v))) << shift;
}

/// A 64-bit logical instruction's immediate fields, `N:immr:imms`, for `value`: an element of
/// 2, 4, …, 64 bits repeated across the word, each a run of ones rotated right. Null for
/// any other value, 0 and all ones included.
/// How many instructions `Encoder.imm` writes `value` in: one to four.
pub fn immCount(value: u64) u3 {
    var zeros: u3 = 0;
    var ones: u3 = 0;
    for (0..4) |k| {
        const h: u16 = @truncate(value >> @intCast(16 * k));
        zeros += @intFromBool(h == 0);
        ones += @intFromBool(h == 0xffff);
    }
    if (@max(zeros, ones) < 3 and (bitmask(value) != null or (value >> 32 == 0 and bitmask(value | value << 32) != null))) return 1;
    return @max(1, 4 - @max(zeros, ones));
}

pub fn bitmask(value: u64) ?u13 {
    if (value == 0 or value == ~@as(u64, 0)) return null;
    // The smallest element the value repeats.
    var size: u7 = 64;
    while (size > 2) {
        const half: u6 = @intCast(size / 2);
        const mask = (@as(u64, 1) << half) - 1;
        if (value & mask != (value >> half) & mask) break;
        size = half;
    }
    const mask: u64 = if (size == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(size)) - 1;
    const element = value & mask;
    const ones: u7 = @popCount(element);
    const run = (@as(u64, 1) << @intCast(ones)) - 1;
    // `element` is the run rotated right by `immr`: rotating it left by as much gives the run.
    var immr: u7 = 0;
    while (immr < size) : (immr += 1) {
        const rotated = if (immr == 0) element else ((element << @intCast(immr)) | (element >> @intCast(size - immr))) & mask;
        if (rotated == run) break;
    } else return null;
    const imms: u6 = @truncate((~@as(u32, size - 1) << 1) | (ones - 1));
    return @as(u13, @intFromBool(size == 64)) << 12 | @as(u13, @intCast(immr)) << 6 | imms;
}

/// The eight bits `fmov vd, #imm8` encodes a scalar's `bits` in (`width`'s pattern, an f32's
/// in the low 32): ±(16 + m) / 16 × 2^e, m in 0–15, e in −3–4. Null for any other value, 0
/// included.
pub fn floatImmediate(width: Encoder.Float, bits: u64) ?u8 {
    const exponent_bits: u6, const fraction_bits: u6, const sign_bit: u6 = if (width == .double) .{ 11, 52, 63 } else .{ 8, 23, 31 };
    if (sign_bit == 31 and bits >> 32 != 0) return null;
    // The fraction's top 4 bits only.
    if (bits & ((@as(u64, 1) << (fraction_bits - 4)) - 1) != 0) return null;
    const exponent = (bits >> fraction_bits) & ((@as(u64, 1) << exponent_bits) - 1);
    // The exponent is `!b`, then `b` repeated, then two free bits `cd`.
    const b = (exponent >> (exponent_bits - 2)) & 1;
    const repeated = (exponent >> 2) & ((@as(u64, 1) << (exponent_bits - 3)) - 1);
    if (exponent >> (exponent_bits - 1) == b or repeated != if (b == 1) (@as(u64, 1) << (exponent_bits - 3)) - 1 else 0) return null;
    const sign = bits >> sign_bit;
    return @intCast(sign << 7 | b << 6 | (exponent & 3) << 4 | ((bits >> (fraction_bits - 4)) & 0xf));
}

/// The page and low-12-bit forms PC-relative addressing splits an address into.
pub fn pageDelta(target: u64, place: u64) i64 {
    return @as(i64, @bitCast(target & ~@as(u64, 0xfff))) - @as(i64, @bitCast(place & ~@as(u64, 0xfff)));
}

// Each word as `zig cc -target aarch64-linux -c` assembles the text beside it
// (`tools/arm64_encodings.py` checks them). Branches are to `.+8`.
pub const table = [_]struct { []const u8, u32 }{
    .{ "add x0, x1, x2", 0x8b020020 },
    .{ "adds w3, w4, w5", 0x2b050083 },
    .{ "sub x9, x10, x11, lsl #3", 0xcb0b0d49 },
    .{ "subs x16, x17, x19", 0xeb130230 },
    .{ "cmp x2, x3, asr #63", 0xeb83fc5f },
    .{ "add x0, sp, #16", 0x910043e0 },
    .{ "sub sp, sp, #4095", 0xd13fffff },
    .{ "sub sp, sp, #1, lsl #12", 0xd14007ff },
    .{ "subs w1, w2, #255", 0x7103fc41 },
    .{ "cmn x5, #1", 0xb10004bf },
    .{ "and x1, x2, x3", 0x8a030041 },
    .{ "mvn x3, x4", 0xaa2403e3 },
    .{ "lsl w5, w6, #13", 0x531348c5 },
    .{ "orr w4, w5, w6", 0x2a0600a4 },
    .{ "eor x7, x8, x9", 0xca090107 },
    .{ "eor x2, x1, x1, lsr #30", 0xca417822 },
    .{ "eor w2, w0, w0, lsl #13", 0x4a003402 },
    .{ "orr x1, x20, x3, lsl #3", 0xaa030e81 },
    .{ "and x4, x5, x6, asr #63", 0x8a86fca4 },
    .{ "bic x1, x0, x1", 0x8a210001 },
    .{ "orn w4, w5, w6, lsl #7", 0x2a261ca4 },
    .{ "eon x7, x8, x9, lsr #4", 0xca691107 },
    .{ "add w3, w4, w5, lsl #31", 0x0b057c83 },
    .{ "neg x20, x0", 0xcb0003f4 },
    .{ "neg w1, w2, lsl #2", 0x4b020be1 },
    .{ "csel x4, x0, xzr, ne", 0x9a9f1004 },
    .{ "tst x10, x10", 0xea0a015f },
    .{ "mov x21, #0x101010101010101", 0xb200c3f5 },
    .{ "mov x6, #0xff00ff00ff00ff", 0xb2009fe6 },
    .{ "and x1, x2, #0xff", 0x92401c41 },
    .{ "eor x3, x4, #0x8080808080808080", 0xd201c083 },
    .{ "mov w7, #0x55555555", 0x3200f3e7 },
    .{ "and w8, w9, #0xf000000f", 0x12041d28 },
    .{ "mov x19, x0", 0xaa0003f3 },
    .{ "mov w2, w2", 0x2a0203e2 },
    .{ "mov x29, sp", 0x910003fd },
    .{ "movz x0, #0x2a", 0xd2800540 },
    .{ "movz x1, #0x1234, lsl #48", 0xd2e24681 },
    .{ "movn x2, #0", 0x92800002 },
    .{ "movk x3, #0xbeef, lsl #16", 0xf2b7dde3 },
    .{ "mul x4, x5, x6", 0x9b067ca4 },
    .{ "msub x7, x8, x9, x10", 0x9b09a907 },
    .{ "smulh x11, x12, x13", 0x9b4d7d8b },
    .{ "umulh x14, x15, x16", 0x9bd07dee },
    .{ "sdiv x1, x2, x3", 0x9ac30c41 },
    .{ "udiv w4, w5, w6", 0x1ac608a4 },
    .{ "lsl x1, x2, x3", 0x9ac32041 },
    .{ "ror x0, x1, x2", 0x9ac22c20 },
    .{ "ror w3, w4, w5", 0x1ac52c83 },
    .{ "ror x6, x7, #13", 0x93c734e6 },
    .{ "ror w8, w9, #31", 0x13897d28 },
    .{ "lsr x4, x5, x6", 0x9ac624a4 },
    .{ "asr x7, x8, x9", 0x9ac92907 },
    .{ "lsl x0, x1, #3", 0xd37df020 },
    .{ "lsr x2, x3, #60", 0xd37cfc62 },
    .{ "asr x4, x5, #1", 0x9341fca4 },
    .{ "rev x0, x1", 0xdac00c20 },
    .{ "rev w2, w3", 0x5ac00862 },
    .{ "uxtb w0, w1", 0x53001c20 },
    .{ "uxth w2, w3", 0x53003c62 },
    .{ "sxtb x4, w5", 0x93401ca4 },
    .{ "sxth x6, w7", 0x93403ce6 },
    .{ "sxtw x8, w9", 0x93407d28 },
    .{ "ubfx x10, x11, #0, #48", 0xd340bd6a },
    .{ "csel x0, x1, x2, lt", 0x9a82b020 },
    .{ "cset x3, hi", 0x9a9f97e3 },
    .{ "b .+8", 0x14000002 },
    .{ "bl .+8", 0x94000002 },
    .{ "b.ne .+8", 0x54000041 },
    .{ "cbz x5, .+8", 0xb4000045 },
    .{ "cbnz x6, .+8", 0xb5000046 },
    .{ "blr x11", 0xd63f0160 },
    .{ "br x16", 0xd61f0200 },
    .{ "ret", 0xd65f03c0 },
    .{ "ldr x0, [x29, #24]", 0xf9400fa0 },
    .{ "str w1, [sp, #8]", 0xb9000be1 },
    .{ "ldrb w2, [x3, #4095]", 0x397ffc62 },
    .{ "ldrsb x4, [x5]", 0x398000a4 },
    .{ "ldrsh x6, [x7, #2]", 0x798004e6 },
    .{ "ldrsw x8, [x9, #4]", 0xb9800528 },
    .{ "strh w10, [x11, #6]", 0x79000d6a },
    .{ "ldur x12, [x13, #-8]", 0xf85f81ac },
    .{ "stur w14, [x15, #-256]", 0xb81001ee },
    .{ "ldr x16, [x17, x18, lsl #3]", 0xf8727a30 },
    .{ "strb w0, [x1, x2]", 0x38226820 },
    .{ "ldrh w3, [x4, x5, lsl #1]", 0x78657883 },
    .{ "stp x29, x30, [sp, #-16]!", 0xa9bf7bfd },
    .{ "ldp x29, x30, [sp], #16", 0xa8c17bfd },
    .{ "stp x19, x20, [sp, #32]", 0xa90253f3 },
    .{ "ldp x0, x1, [x16]", 0xa9400600 },
    .{ "ldp w2, w3, [x4, #-256]", 0x29600c82 },
    .{ "ldpsw x5, x6, [x7, #252]", 0x695f98e5 },
    .{ "stp w8, wzr, [x9, #4]", 0x2900fd28 },
    .{ "stp x10, x11, [x12, #504]", 0xa91fad8a },
    .{ "ldp x13, x14, [x29, #-512]", 0xa9603bad },
    .{ "cmp x1, w2, uxtb", 0xeb22003f },
    .{ "cmp x3, w4, sxth", 0xeb24a07f },
    .{ "cmp x5, w6, uxtw", 0xeb2640bf },
    .{ "ldr q3, [x4, #32]", 0x3dc00883 },
    .{ "str q30, [x5]", 0x3d8000be },
    .{ "ldr d1, [x29, #4088]", 0xfd47ffa1 },
    .{ "str s2, [sp, #4]", 0xbd0007e2 },
    .{ "ldur d3, [x6, #-8]", 0xfc5f80c3 },
    .{ "stur q4, [x7, #255]", 0x3c8ff0e4 },
    .{ "ldr d5, [x6, x7, lsl #3]", 0xfc6778c5 },
    .{ "str s8, [x9, x10]", 0xbc2a6928 },
    .{ "fadd d0, d1, d2", 0x1e622820 },
    .{ "fsub s3, s4, s5", 0x1e253883 },
    .{ "fmul d6, d7, d8", 0x1e6808e6 },
    .{ "fdiv s9, s10, s11", 0x1e2b1949 },
    .{ "fsqrt d12, d13", 0x1e61c1ac },
    .{ "fmov s14, s15", 0x1e2041ee },
    .{ "fmov d0, #1.0", 0x1e6e1000 },
    .{ "fmov s1, #-0.5", 0x1e3c1001 },
    .{ "fmov d2, #31.0", 0x1e67f002 },
    .{ "fmov s3, #0.125", 0x1e281003 },
    .{ "mov v16.16b, v17.16b", 0x4eb11e30 },
    .{ "fmov d18, x19", 0x9e670272 },
    .{ "fmov s20, w21", 0x1e2702b4 },
    .{ "fmov x22, d23", 0x9e6602f6 },
    .{ "fmov w24, s25", 0x1e260338 },
    .{ "fcmp d26, d27", 0x1e7b2340 },
    .{ "fcmp s28, s29", 0x1e3d2380 },
    .{ "fcvt d30, s31", 0x1e22c3fe },
    .{ "fcvt s0, d1", 0x1e624020 },
    .{ "scvtf d2, x3", 0x9e620062 },
    .{ "ucvtf s4, x5", 0x9e2300a4 },
    .{ "fcvtzs x6, d7", 0x9e7800e6 },
    .{ "fcvtzu x8, s9", 0x9e390128 },
    .{ "adrp x0, .", 0x90000000 },
    .{ "ldr x16, .+8", 0x58000050 },
    .{ "svc #0", 0xd4000001 },
    .{ "brk #1", 0xd4200020 },
};

/// Encodes the text of one `table` row with the encoder's functions.
fn encodeRow(e: *Encoder, text: []const u8) !void {
    const R = Reg;
    const eq = std.mem.eql;
    if (eq(u8, text, "add x0, x1, x2")) return e.arith(.add, .x, .x0, .x1, .x2, .lsl, 0);
    if (eq(u8, text, "adds w3, w4, w5")) return e.arith(.adds, .w, .x3, .x4, .x5, .lsl, 0);
    if (eq(u8, text, "sub x9, x10, x11, lsl #3")) return e.arith(.sub, .x, .x9, .x10, .x11, .lsl, 3);
    if (eq(u8, text, "subs x16, x17, x19")) return e.arith(.subs, .x, .x16, .x17, .x19, .lsl, 0);
    if (eq(u8, text, "cmp x2, x3, asr #63")) return e.arith(.subs, .x, R.zr, .x2, .x3, .asr, 63);
    if (eq(u8, text, "add x0, sp, #16")) return e.arithImm(.add, .x, .x0, R.sp, 16, false);
    if (eq(u8, text, "sub sp, sp, #4095")) return e.arithImm(.sub, .x, R.sp, R.sp, 4095, false);
    if (eq(u8, text, "sub sp, sp, #1, lsl #12")) return e.arithImm(.sub, .x, R.sp, R.sp, 1, true);
    if (eq(u8, text, "subs w1, w2, #255")) return e.arithImm(.subs, .w, .x1, .x2, 255, false);
    if (eq(u8, text, "cmn x5, #1")) return e.arithImm(.adds, .x, R.zr, .x5, 1, false);
    if (eq(u8, text, "and x1, x2, x3")) return e.logic(.bit_and, .x, .x1, .x2, .x3);
    if (eq(u8, text, "mvn x3, x4")) return e.not(.x3, .x4);
    if (eq(u8, text, "lsl w5, w6, #13")) return e.shiftLeft32(.x5, .x6, 13);
    if (eq(u8, text, "orr w4, w5, w6")) return e.logic(.bit_or, .w, .x4, .x5, .x6);
    if (eq(u8, text, "eor x7, x8, x9")) return e.logic(.bit_xor, .x, .x7, .x8, .x9);
    if (eq(u8, text, "eor x2, x1, x1, lsr #30")) return e.logicShifted(.bit_xor, .x, .x2, .x1, .x1, .lsr, 30, false);
    if (eq(u8, text, "eor w2, w0, w0, lsl #13")) return e.logicShifted(.bit_xor, .w, .x2, .x0, .x0, .lsl, 13, false);
    if (eq(u8, text, "orr x1, x20, x3, lsl #3")) return e.logicShifted(.bit_or, .x, .x1, .x20, .x3, .lsl, 3, false);
    if (eq(u8, text, "and x4, x5, x6, asr #63")) return e.logicShifted(.bit_and, .x, .x4, .x5, .x6, .asr, 63, false);
    if (eq(u8, text, "bic x1, x0, x1")) return e.logicShifted(.bit_and, .x, .x1, .x0, .x1, .lsl, 0, true);
    if (eq(u8, text, "orn w4, w5, w6, lsl #7")) return e.logicShifted(.bit_or, .w, .x4, .x5, .x6, .lsl, 7, true);
    if (eq(u8, text, "eon x7, x8, x9, lsr #4")) return e.logicShifted(.bit_xor, .x, .x7, .x8, .x9, .lsr, 4, true);
    if (eq(u8, text, "add w3, w4, w5, lsl #31")) return e.arith(.add, .w, .x3, .x4, .x5, .lsl, 31);
    if (eq(u8, text, "neg x20, x0")) return e.arith(.sub, .x, .x20, R.zr, .x0, .lsl, 0);
    if (eq(u8, text, "neg w1, w2, lsl #2")) return e.arith(.sub, .w, .x1, R.zr, .x2, .lsl, 2);
    if (eq(u8, text, "csel x4, x0, xzr, ne")) return e.select(.x4, .x0, R.zr, .ne);
    if (eq(u8, text, "tst x10, x10")) return e.logic(.ands, .x, R.zr, .x10, .x10);
    if (eq(u8, text, "mov x21, #0x101010101010101")) return e.imm(.x21, 0x0101_0101_0101_0101);
    if (eq(u8, text, "mov x6, #0xff00ff00ff00ff")) return e.imm(.x6, 0x00ff_00ff_00ff_00ff);
    if (eq(u8, text, "and x1, x2, #0xff")) return e.logicImm(.bit_and, .x, .x1, .x2, 0xff);
    if (eq(u8, text, "eor x3, x4, #0x8080808080808080")) return e.logicImm(.bit_xor, .x, .x3, .x4, 0x8080_8080_8080_8080);
    if (eq(u8, text, "mov w7, #0x55555555")) return e.imm(.x7, 0x5555_5555);
    if (eq(u8, text, "and w8, w9, #0xf000000f")) return e.logicImm(.bit_and, .w, .x8, .x9, 0xf000_000f);
    if (eq(u8, text, "mov x19, x0")) return e.mov(.x, .x19, .x0);
    if (eq(u8, text, "mov w2, w2")) return e.mov(.w, .x2, .x2);
    if (eq(u8, text, "mov x29, sp")) return e.movSp(.x29, R.sp);
    if (eq(u8, text, "movz x0, #0x2a")) return e.movWide(.movz, .x, .x0, 0x2a, 0);
    if (eq(u8, text, "movz x1, #0x1234, lsl #48")) return e.movWide(.movz, .x, .x1, 0x1234, 3);
    if (eq(u8, text, "movn x2, #0")) return e.movWide(.movn, .x, .x2, 0, 0);
    if (eq(u8, text, "movk x3, #0xbeef, lsl #16")) return e.movWide(.movk, .x, .x3, 0xbeef, 1);
    if (eq(u8, text, "mul x4, x5, x6")) return e.multiplyAdd(.x, false, .x4, .x5, .x6, R.zr);
    if (eq(u8, text, "msub x7, x8, x9, x10")) return e.multiplyAdd(.x, true, .x7, .x8, .x9, .x10);
    if (eq(u8, text, "smulh x11, x12, x13")) return e.mulHigh(true, .x11, .x12, .x13);
    if (eq(u8, text, "umulh x14, x15, x16")) return e.mulHigh(false, .x14, .x15, .x16);
    if (eq(u8, text, "sdiv x1, x2, x3")) return e.divide(.x, true, .x1, .x2, .x3);
    if (eq(u8, text, "udiv w4, w5, w6")) return e.divide(.w, false, .x4, .x5, .x6);
    if (eq(u8, text, "lsl x1, x2, x3")) return e.shiftReg(.x, .lsl, .x1, .x2, .x3);
    if (eq(u8, text, "ror x0, x1, x2")) return e.shiftReg(.x, .ror, .x0, .x1, .x2);
    if (eq(u8, text, "ror w3, w4, w5")) return e.shiftReg(.w, .ror, .x3, .x4, .x5);
    if (eq(u8, text, "ror x6, x7, #13")) return e.rotateImm(.x, .x6, .x7, 13);
    if (eq(u8, text, "ror w8, w9, #31")) return e.rotateImm(.w, .x8, .x9, 31);
    if (eq(u8, text, "lsr x4, x5, x6")) return e.shiftReg(.x, .lsr, .x4, .x5, .x6);
    if (eq(u8, text, "asr x7, x8, x9")) return e.shiftReg(.x, .asr, .x7, .x8, .x9);
    if (eq(u8, text, "lsl x0, x1, #3")) return e.shiftImm(.lsl, .x0, .x1, 3);
    if (eq(u8, text, "lsr x2, x3, #60")) return e.shiftImm(.lsr, .x2, .x3, 60);
    if (eq(u8, text, "asr x4, x5, #1")) return e.shiftImm(.asr, .x4, .x5, 1);
    if (eq(u8, text, "rev x0, x1")) return e.byteSwap(.x, .x0, .x1);
    if (eq(u8, text, "rev w2, w3")) return e.byteSwap(.w, .x2, .x3);
    if (eq(u8, text, "uxtb w0, w1")) return e.extend(.x0, .x1, 8, false);
    if (eq(u8, text, "uxth w2, w3")) return e.extend(.x2, .x3, 16, false);
    if (eq(u8, text, "sxtb x4, w5")) return e.extend(.x4, .x5, 8, true);
    if (eq(u8, text, "sxth x6, w7")) return e.extend(.x6, .x7, 16, true);
    if (eq(u8, text, "sxtw x8, w9")) return e.extend(.x8, .x9, 32, true);
    if (eq(u8, text, "ubfx x10, x11, #0, #48")) return e.extend(.x10, .x11, 48, false);
    if (eq(u8, text, "csel x0, x1, x2, lt")) return e.select(.x0, .x1, .x2, .lt);
    if (eq(u8, text, "cset x3, hi")) return e.set(.x3, .hi);
    if (eq(u8, text, "b .+8")) return patchedForward(e, try e.branch(false));
    if (eq(u8, text, "bl .+8")) return patchedForward(e, try e.branch(true));
    if (eq(u8, text, "b.ne .+8")) return patchedForward(e, try e.branchIf(.ne));
    if (eq(u8, text, "cbz x5, .+8")) return patchedForward(e, try e.branchZero(false, .x5));
    if (eq(u8, text, "cbnz x6, .+8")) return patchedForward(e, try e.branchZero(true, .x6));
    if (eq(u8, text, "blr x11")) return e.branchRegister(true, .x11);
    if (eq(u8, text, "br x16")) return e.branchRegister(false, .x16);
    if (eq(u8, text, "ret")) return e.ret();
    if (eq(u8, text, "ldr x0, [x29, #24]")) return e.memory(.load, .b8, .x0, .x29, 24);
    if (eq(u8, text, "str w1, [sp, #8]")) return e.memory(.store, .b4, .x1, R.sp, 8);
    if (eq(u8, text, "ldrb w2, [x3, #4095]")) return e.memory(.load, .b1, .x2, .x3, 4095);
    if (eq(u8, text, "ldrsb x4, [x5]")) return e.memory(.load_signed, .b1, .x4, .x5, 0);
    if (eq(u8, text, "ldrsh x6, [x7, #2]")) return e.memory(.load_signed, .b2, .x6, .x7, 2);
    if (eq(u8, text, "ldrsw x8, [x9, #4]")) return e.memory(.load_signed, .b4, .x8, .x9, 4);
    if (eq(u8, text, "strh w10, [x11, #6]")) return e.memory(.store, .b2, .x10, .x11, 6);
    if (eq(u8, text, "ldur x12, [x13, #-8]")) return e.memory(.load, .b8, .x12, .x13, -8);
    if (eq(u8, text, "stur w14, [x15, #-256]")) return e.memory(.store, .b4, .x14, .x15, -256);
    if (eq(u8, text, "ldr x16, [x17, x18, lsl #3]")) return e.memoryIndexed(.load, .b8, .x16, .x17, .x18, true);
    if (eq(u8, text, "strb w0, [x1, x2]")) return e.memoryIndexed(.store, .b1, .x0, .x1, .x2, false);
    if (eq(u8, text, "ldrh w3, [x4, x5, lsl #1]")) return e.memoryIndexed(.load, .b2, .x3, .x4, .x5, true);
    if (eq(u8, text, "stp x29, x30, [sp, #-16]!")) return e.pair(false, .pre_index, .x29, .x30, R.sp, -16);
    if (eq(u8, text, "ldp x29, x30, [sp], #16")) return e.pair(true, .post_index, .x29, .x30, R.sp, 16);
    if (eq(u8, text, "stp x19, x20, [sp, #32]")) return e.pair(false, .signed_offset, .x19, .x20, R.sp, 32);
    if (eq(u8, text, "ldp x0, x1, [x16]")) return e.pair(true, .signed_offset, .x0, .x1, .x16, 0);
    if (eq(u8, text, "ldp w2, w3, [x4, #-256]")) return e.pairOf(.load, .b4, .x2, .x3, .x4, -256);
    if (eq(u8, text, "ldpsw x5, x6, [x7, #252]")) return e.pairOf(.load_signed, .b4, .x5, .x6, .x7, 252);
    if (eq(u8, text, "stp w8, wzr, [x9, #4]")) return e.pairOf(.store, .b4, .x8, R.zr, .x9, 4);
    if (eq(u8, text, "stp x10, x11, [x12, #504]")) return e.pairOf(.store, .b8, .x10, .x11, .x12, 504);
    if (eq(u8, text, "ldp x13, x14, [x29, #-512]")) return e.pairOf(.load, .b8, .x13, .x14, .x29, -512);
    if (eq(u8, text, "cmp x1, w2, uxtb")) return e.compareExtended(.x1, .x2, 8, false);
    if (eq(u8, text, "cmp x3, w4, sxth")) return e.compareExtended(.x3, .x4, 16, true);
    if (eq(u8, text, "cmp x5, w6, uxtw")) return e.compareExtended(.x5, .x6, 32, false);
    if (eq(u8, text, "ldr q3, [x4, #32]")) return e.vectorMemory(true, .q, 3, .x4, 32);
    if (eq(u8, text, "str q30, [x5]")) return e.vectorMemory(false, .q, 30, .x5, 0);
    if (eq(u8, text, "ldr d1, [x29, #4088]")) return e.vectorMemory(true, .d, 1, .x29, 4088);
    if (eq(u8, text, "str s2, [sp, #4]")) return e.vectorMemory(false, .s, 2, R.sp, 4);
    if (eq(u8, text, "ldur d3, [x6, #-8]")) return e.vectorMemory(true, .d, 3, .x6, -8);
    if (eq(u8, text, "stur q4, [x7, #255]")) return e.vectorMemory(false, .q, 4, .x7, 255);
    if (eq(u8, text, "ldr d5, [x6, x7, lsl #3]")) return e.vectorIndexed(true, .d, 5, .x6, .x7, true);
    if (eq(u8, text, "str s8, [x9, x10]")) return e.vectorIndexed(false, .s, 8, .x9, .x10, false);
    if (eq(u8, text, "fadd d0, d1, d2")) return e.floatArith(.double, .add, 0, 1, 2);
    if (eq(u8, text, "fsub s3, s4, s5")) return e.floatArith(.single, .sub, 3, 4, 5);
    if (eq(u8, text, "fmul d6, d7, d8")) return e.floatArith(.double, .mul, 6, 7, 8);
    if (eq(u8, text, "fdiv s9, s10, s11")) return e.floatArith(.single, .div, 9, 10, 11);
    if (eq(u8, text, "fsqrt d12, d13")) return e.floatSqrt(.double, 12, 13);
    if (eq(u8, text, "fmov s14, s15")) return e.floatMove(.single, 14, 15);
    if (eq(u8, text, "fmov d0, #1.0")) return e.floatMoveImm(.double, 0, floatImmediate(.double, 0x3ff0_0000_0000_0000).?);
    if (eq(u8, text, "fmov s1, #-0.5")) return e.floatMoveImm(.single, 1, floatImmediate(.single, 0xbf00_0000).?);
    if (eq(u8, text, "fmov d2, #31.0")) return e.floatMoveImm(.double, 2, floatImmediate(.double, 0x403f_0000_0000_0000).?);
    if (eq(u8, text, "fmov s3, #0.125")) return e.floatMoveImm(.single, 3, floatImmediate(.single, 0x3e00_0000).?);
    if (eq(u8, text, "mov v16.16b, v17.16b")) return e.vectorMove(16, 17);
    if (eq(u8, text, "fmov d18, x19")) return e.floatFromBits(.double, 18, .x19);
    if (eq(u8, text, "fmov s20, w21")) return e.floatFromBits(.single, 20, .x21);
    if (eq(u8, text, "fmov x22, d23")) return e.floatToBits(.double, .x22, 23);
    if (eq(u8, text, "fmov w24, s25")) return e.floatToBits(.single, .x24, 25);
    if (eq(u8, text, "fcmp d26, d27")) return e.floatCompare(.double, 26, 27);
    if (eq(u8, text, "fcmp s28, s29")) return e.floatCompare(.single, 28, 29);
    if (eq(u8, text, "fcvt d30, s31")) return e.floatConvert(.single, 30, 31);
    if (eq(u8, text, "fcvt s0, d1")) return e.floatConvert(.double, 0, 1);
    if (eq(u8, text, "scvtf d2, x3")) return e.intToFloat(.double, true, 2, .x3);
    if (eq(u8, text, "ucvtf s4, x5")) return e.intToFloat(.single, false, 4, .x5);
    if (eq(u8, text, "fcvtzs x6, d7")) return e.floatToInt(.double, true, .x6, 7);
    if (eq(u8, text, "fcvtzu x8, s9")) return e.floatToInt(.single, false, .x8, 9);
    if (eq(u8, text, "adrp x0, .")) {
        _ = try e.adrp(.x0);
        return;
    }
    if (eq(u8, text, "ldr x16, .+8")) return e.loadLiteral(.x16, 8);
    if (eq(u8, text, "svc #0")) return e.svc();
    if (eq(u8, text, "brk #1")) return e.brk(1);
    return error.NoRow;
}

/// A branch at `from` pointed two words ahead, as `.+8`.
fn patchedForward(e: *Encoder, from: usize) !void {
    try Encoder.patch(e.code.items, from, from + 8);
}

test "each form encodes as the pinned assembler does" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (table) |row| {
        var e: Encoder = .{ .a = arena.allocator() };
        encodeRow(&e, row[0]) catch |err| {
            std.debug.print("{s}: {s}\n", .{ row[0], @errorName(err) });
            return err;
        };
        if (e.code.items.len != 4 or std.mem.readInt(u32, e.code.items[0..4], .little) != row[1]) {
            std.debug.print("{s}: want {x:0>8}, got {x}\n", .{ row[0], row[1], e.code.items });
            return error.TestUnexpectedResult;
        }
    }
}

test "constants, wide offsets and branch ranges" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var e: Encoder = .{ .a = arena.allocator() };
    try e.imm(.x0, 0);
    try e.imm(.x1, std.math.maxInt(u64));
    try e.imm(.x2, 0xffff_ffff_ffff_fffe);
    try e.imm(.x3, 0x1234_0000_5678_0000);
    const words = std.mem.bytesAsSlice(u32, e.code.items);
    // movz x0, #0; movn x1, #0; movn x2, #1; movz x3, #0x5678, lsl #16; movk x3, #0x1234, lsl #48
    try std.testing.expectEqualSlices(u32, &.{ 0xd2800000, 0x92800001, 0x92800022, 0xd2aacf03, 0xf2e24683 }, @alignCast(words));
    e.code.clearRetainingCapacity();
    // Past the immediate forms: movz x17, #0x2000; ldr x0, [x29, x17].
    try e.memory(.load, .b8, .x0, .x29, 0x8000);
    try std.testing.expectEqualSlices(u32, &.{ 0xd2900011, 0xf8716ba0 }, @alignCast(std.mem.bytesAsSlice(u32, e.code.items)));
    var code: [8]u8 = @splat(0);
    std.mem.writeInt(u32, code[0..4], 0x54000000, .little);
    try std.testing.expectError(error.OutOfRange, Encoder.patch(&code, 0, 1 << 20));
}

test "immCount is the number of instructions imm writes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var e: Encoder = .{ .a = arena.allocator() };
    var x: u64 = 0x9e37_79b9_7f4a_7c15;
    for ([_]u64{ 0, 1, 0xffff, 0x1_0000, 0x1e_8480, 0x5555_5555, 0x0101_0101_0101_0101, 0x8080_8080_8080_8080, 0x0001_0203_0405_0607, 0xbf58_476d_1ce4_e5b9, std.math.maxInt(u64), 0xffff_ffff_ffff_0000, 0xffff_1234_ffff_ffff }) |v| {
        e.code.clearRetainingCapacity();
        try e.imm(.x0, v);
        try std.testing.expectEqual(e.code.items.len / 4, immCount(v));
    }
    for (0..4096) |_| {
        x = x *% 0x5851_f42d_4c95_7f2d +% 1;
        // Halfwords of all zeros or all ones, as often as not.
        var v = x;
        for (0..4) |k| switch (@as(u2, @truncate(x >> @intCast(60 - 2 * k)))) {
            0 => v &= ~(@as(u64, 0xffff) << @intCast(16 * k)),
            1 => v |= @as(u64, 0xffff) << @intCast(16 * k),
            else => {},
        };
        e.code.clearRetainingCapacity();
        try e.imm(.x0, v);
        try std.testing.expectEqual(e.code.items.len / 4, immCount(v));
    }
}

/// A logical instruction's immediate as the architecture decodes `N:immr:imms` (DecodeBitMasks),
/// with the rotation reduced to the element; null for a reserved encoding.
fn decodeBitmask(fields: u13) ?struct { value: u64, canonical: u13 } {
    const n: u1 = @truncate(fields >> 12);
    const immr: u6 = @truncate(fields >> 6);
    const imms: u6 = @truncate(fields);
    const len = 6 - @as(i8, @clz(@as(u7, n) << 6 | ~imms));
    if (len < 1) return null;
    const levels: u6 = @intCast((@as(u7, 1) << @intCast(len)) - 1);
    if (imms & levels == levels) return null;
    const size: u7 = @as(u7, 1) << @intCast(len);
    const s = imms & levels;
    const r = immr & levels;
    var element: u64 = (@as(u64, 1) << s) << 1;
    element -%= 1;
    const mask: u64 = if (size == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(size)) - 1;
    if (r != 0) element = ((element >> r) | (element << @intCast(size - r))) & mask;
    var value: u64 = 0;
    var at: u7 = 0;
    while (at < 64) : (at += size) value |= element << @intCast(at);
    return .{ .value = value, .canonical = @as(u13, n) << 12 | @as(u13, r) << 6 | imms };
}

/// A scalar `fmov` immediate as the architecture expands it (VFPExpandImm).
fn expandFloat(width: Encoder.Float, imm8: u8) u64 {
    const a: u64 = imm8 >> 7;
    const b: u64 = (imm8 >> 6) & 1;
    const cd: u64 = (imm8 >> 4) & 3;
    const efgh: u64 = imm8 & 0xf;
    return switch (width) {
        .double => a << 63 | (b ^ 1) << 62 | (if (b == 1) @as(u64, 0xff) else 0) << 54 | cd << 52 | efgh << 48,
        .single => a << 31 | (b ^ 1) << 30 | (if (b == 1) @as(u64, 0x1f) else 0) << 25 | cd << 23 | efgh << 19,
    };
}

test "bitmask finds every encodable value, its own encoding, and nothing else" {
    var values: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer values.deinit(std.testing.allocator);
    for (0..1 << 13) |f| {
        const decoded = decodeBitmask(@intCast(f)) orelse continue;
        try std.testing.expectEqual(decoded.canonical, bitmask(decoded.value).?);
        try values.put(std.testing.allocator, decoded.value, {});
    }
    try std.testing.expectEqual(5334, values.count());
    // Every value one bit from an encodable one: found exactly when it is one of them.
    var it = values.keyIterator();
    while (it.next()) |v| for (0..64) |k| {
        const near = v.* ^ @as(u64, 1) << @intCast(k);
        if (bitmask(near)) |fields|
            try std.testing.expectEqual(near, decodeBitmask(fields).?.value)
        else
            try std.testing.expect(!values.contains(near));
    };
    for ([_]u64{ 0, ~@as(u64, 0), 0x0001_0203_0405_0607, 0xbf58_476d_1ce4_e5b9, 0x5, 0x00ff_00ff_00ff_00fe }) |v|
        try std.testing.expectEqual(null, bitmask(v));
}

test "floatImmediate finds every fmov immediate and nothing else" {
    for ([_]Encoder.Float{ .single, .double }) |width| {
        var set: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer set.deinit(std.testing.allocator);
        for (0..256) |k| {
            const bits = expandFloat(width, @intCast(k));
            try std.testing.expectEqual(@as(u8, @intCast(k)), floatImmediate(width, bits).?);
            // ±(16 + m) / 16 × 2^e, e in −3–4.
            const m: f64 = @floatFromInt(k & 0xf);
            const e: i32 = @as(i32, @intCast(((k >> 4) & 7) ^ 4)) - 3;
            const want = (if (k >= 128) @as(f64, -1) else 1) * (16 + m) / 16 * std.math.pow(f64, 2, @floatFromInt(e));
            try std.testing.expectEqual(want, if (width == .double) @as(f64, @bitCast(bits)) else @as(f32, @bitCast(@as(u32, @intCast(bits)))));
            try set.put(std.testing.allocator, bits, {});
        }
        var it = set.keyIterator();
        const top: u7 = if (width == .double) 64 else 32;
        while (it.next()) |v| for (0..top) |k| {
            const near = v.* ^ @as(u64, 1) << @intCast(k);
            if (floatImmediate(width, near)) |imm8|
                try std.testing.expectEqual(near, expandFloat(width, imm8))
            else
                try std.testing.expect(!set.contains(near));
        };
        const one: u64 = if (width == .double) 0x3ff0_0000_0000_0000 else 0x3f80_0000;
        const sign: u64 = if (width == .double) 1 << 63 else 1 << 31;
        const infinity: u64 = if (width == .double) 0x7ff0_0000_0000_0000 else 0x7f80_0000;
        // Zeros, infinities, a NaN, the smallest subnormal and 1.0 with high bits past an f32.
        for ([_]u64{ 0, sign, infinity, infinity | sign, infinity | 1 << 22, 1, one | 1 << 40 }) |v|
            try std.testing.expectEqual(null, floatImmediate(width, v));
    }
}
