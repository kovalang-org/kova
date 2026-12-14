//! x86-64 instruction bytes for native selection. No ABI or loader policy.
const std = @import("std");
const safety = switch (@import("builtin").mode) {
    .debug, .safe => true,
    else => false,
};
const Allocator = std.mem.Allocator;

pub const Reg = enum(u4) { rax, rcx, rdx, rbx, rsp, rbp, rsi, rdi, r8, r9, r10, r11, r12, r13, r14, r15 };
pub const Alu = enum(u8) { add = 0x01, bit_or = 0x09, bit_and = 0x21, sub = 0x29, adc = 0x11, bit_xor = 0x31, cmp = 0x39, test_ = 0x85 };
pub const Cond = enum(u4) { overflow = 0, not_overflow = 1, below = 2, above_equal = 3, equal = 4, not_equal = 5, below_equal = 6, above = 7, parity = 10, not_parity = 11, less = 12, greater_equal = 13, less_equal = 14, greater = 15 };

pub const Shift = enum(u4) { rotate_left = 0, rotate_right = 1, left = 4, right = 5, arithmetic_right = 7 };

pub const Xmm = enum(u4) { x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, x13, x14, x15 };
pub const FloatWidth = enum(u8) { single = 0xf3, double = 0xf2 };
pub const FloatAlu = enum(u8) { sqrt = 0x51, add = 0x58, sub = 0x5c, mul = 0x59, div = 0x5e };
fn xmm(x: Xmm) Reg {
    return @fromBackingInt(@backingInt(x));
}

// Register writes relevant to selection and the calling convention. The
// instruction pointer and flags are not allocation homes.
pub const Mask = u64;
pub const unrestricted: Mask = ~@as(Mask, 0);
pub const x87: Mask = 1 << 32;
pub fn gp(regs: []const Reg) Mask {
    var mask: Mask = 0;
    for (regs) |reg| mask |= @as(Mask, 1) << @backingInt(reg);
    return mask;
}

pub fn xm(reg: Xmm) Mask {
    return @as(Mask, 1) << (16 + @as(u6, @backingInt(reg)));
}

pub const call_writes = gp(&.{ .rax, .rcx, .rdx, .rdi, .rsi, .r8, .r9, .r10, .r11, .rsp }) | 0xffff_0000 | x87;

pub const Address = struct {
    base: Reg,
    index: ?Reg = null,
    shift: u2 = 0,
    disp: i32 = 0,
};

pub const Encoder = struct {
    a: Allocator,
    code: std.ArrayList(u8) = .empty,

    write_mask: Mask = unrestricted,

    fn require(e: *const Encoder, writes: Mask) void {
        if (safety and (writes & ~e.write_mask) != 0)
            std.debug.panic("x86-64 encoder write outside the declared clobber mask: 0x{x}", .{writes & ~e.write_mask});
    }

    pub fn bytes(e: *Encoder, data: []const u8) Allocator.Error!void {
        // Arbitrary instructions are not permitted inside a checked lowering op.
        if (safety) std.debug.assert(e.write_mask == unrestricted);
        try e.emit(data);
    }

    fn emit(e: *Encoder, data: []const u8) Allocator.Error!void {
        try e.code.appendSlice(e.a, data);
    }

    /// Pad executable code without changing registers, flags or memory.
    pub fn nops(out: []u8) void {
        // Generic x86-64: use at most 10 bytes per NOP for decoder throughput.
        const forms = [_][]const u8{
            "\x90",
            "\x66\x90",
            "\x0f\x1f\x00",
            "\x0f\x1f\x40\x00",
            "\x0f\x1f\x44\x00\x00",
            "\x66\x0f\x1f\x44\x00\x00",
            "\x0f\x1f\x80\x00\x00\x00\x00",
            "\x0f\x1f\x84\x00\x00\x00\x00\x00",
            "\x66\x0f\x1f\x84\x00\x00\x00\x00\x00",
            "\x66\x2e\x0f\x1f\x84\x00\x00\x00\x00\x00",
        };
        var at: usize = 0;
        while (at != out.len) {
            const n = @min(out.len - at, forms.len);
            @memcpy(out[at..][0..n], forms[n - 1]);
            at += n;
        }
    }

    pub fn trap(e: *Encoder) Allocator.Error!void {
        try e.emit(&.{ 0x0f, 0x0b });
    }

    fn word(e: *Encoder, value: anytype) Allocator.Error!void {
        const U = @Int(.unsigned, @bitSizeOf(@TypeOf(value)));
        var data: [@sizeOf(U)]u8 = undefined;
        std.mem.writeInt(U, &data, @bitCast(value), .little);
        try e.emit(&data);
    }

    fn rex(w: bool, r: Reg, b: Reg) u8 {
        return 0x40 | (@as(u8, @intFromBool(w)) << 3) | ((@as(u8, @backingInt(r)) >> 3) << 2) | (@as(u8, @backingInt(b)) >> 3);
    }

    /// Writes a REX prefix only where one is needed: a 64-bit width, an extended register,
    /// or `byte` (the low byte of rsp, rbp, rsi or rdi, which without one names a legacy
    /// high byte).
    fn rexPrefix(e: *Encoder, rex_byte: u8, byte: bool) Allocator.Error!void {
        if (rex_byte != 0x40 or byte) try e.emit(&.{rex_byte});
    }

    /// Whether `r`'s low byte needs a REX prefix to be named (`spl`, `bpl`, `sil`, `dil`).
    fn lowByte(r: Reg) bool {
        return @backingInt(r) >= 4 and @backingInt(r) < 8;
    }

    fn modrm(mode: u8, r: Reg, b: Reg) u8 {
        return (mode << 6) | ((@as(u8, @backingInt(r)) & 7) << 3) | (@as(u8, @backingInt(b)) & 7);
    }

    /// Materialize literal bits without modifying flags. Use address() for
    /// relocations, which must always leave a full-width patch field.
    pub fn imm(e: *Encoder, dst: Reg, value: u64) Allocator.Error!void {
        e.require(gp(&.{dst}));
        const opcode = 0xb8 | (@as(u8, @backingInt(dst)) & 7);
        if (std.math.cast(u32, value)) |low| {
            if (@backingInt(dst) >= 8) try e.emit(&.{0x41});
            try e.emit(&.{opcode});
            return e.word(low);
        }
        if (std.math.cast(i32, @as(i64, @bitCast(value)))) |signed| {
            try e.emit(&.{ rex(true, .rax, dst), 0xc7, modrm(3, .rax, dst) });
            return e.word(signed);
        }
        try e.emit(&.{ rex(true, .rax, dst), opcode });
        try e.word(value);
    }

    /// Use only where the flags are dead (XOR clears CF and OF).
    pub fn zeroReg(e: *Encoder, dst: Reg) Allocator.Error!void {
        e.require(gp(&.{dst}));
        if (@backingInt(dst) >= 8) try e.emit(&.{rex(false, dst, dst)});
        try e.emit(&.{ @backingInt(Alu.bit_xor), modrm(3, dst, dst) });
    }

    pub fn address(e: *Encoder, dst: Reg) Allocator.Error!usize {
        e.require(gp(&.{dst}));
        try e.emit(&.{ rex(true, .rax, dst), 0xb8 | (@as(u8, @backingInt(dst)) & 7) });
        const at = e.code.items.len;
        try e.word(@as(u64, 0));
        return at;
    }

    pub fn ripAddress(e: *Encoder, dst: Reg, got: bool) Allocator.Error!usize {
        e.require(gp(&.{dst}));
        return e.emitRelative(&.{ rex(true, dst, .rax), if (got) 0x8b else 0x8d, modrm(0, dst, .rbp) });
    }

    pub fn jumpRegister(e: *Encoder, reg: Reg) Allocator.Error!void {
        try e.rexPrefix(rex(false, .rax, reg), false);
        try e.emit(&.{ 0xff, modrm(3, .rsp, reg) });
    }

    /// The bit indexed by `index` (modulo 64) goes to carry.
    pub fn bitTest(e: *Encoder, bits: Reg, index: Reg) Allocator.Error!void {
        try e.emit(&.{ rex(true, index, bits), 0x0f, 0xa3, modrm(3, index, bits) });
    }

    pub fn callRegister(e: *Encoder, reg: Reg) Allocator.Error!void {
        e.require(call_writes);
        try e.rexPrefix(rex(false, .rax, reg), false);
        try e.emit(&.{ 0xff, modrm(3, .rdx, reg) });
    }

    pub fn mov(e: *Encoder, dst: Reg, src: Reg) Allocator.Error!void {
        if (dst != src) e.require(gp(&.{dst}));
        if (dst != src) try e.emit(&.{ rex(true, src, dst), 0x89, modrm(3, src, dst) });
    }

    /// XCHG of two registers; leaves the flags alone.
    pub fn exchange(e: *Encoder, x: Reg, y: Reg) Allocator.Error!void {
        e.require(gp(&.{ x, y }));
        try e.emit(&.{ rex(true, x, y), 0x87, modrm(3, x, y) });
    }

    pub fn frame(e: *Encoder, load: bool, reg: Reg, off: i32) Allocator.Error!void {
        try e.memory(load, reg, .rbp, off);
    }

    fn mem(e: *Encoder, opcode: u8, reg: Reg, base: Reg, off: i32) Allocator.Error!void {
        try e.addressed(true, &.{opcode}, reg, .{ .base = base, .disp = off }, false);
    }

    pub fn memory(e: *Encoder, load: bool, reg: Reg, base: Reg, off: i32) Allocator.Error!void {
        if (load) e.require(gp(&.{reg}));
        try e.mem(if (load) 0x8b else 0x89, reg, base, off);
    }

    /// FLD / FSTP m80fp: transfers the ten value bytes and pushes / pops ST(0).
    pub fn x87Frame(e: *Encoder, load: bool, off: i32) Allocator.Error!void {
        e.require(x87);
        try e.addressed(false, &.{0xdb}, if (load) .rbp else .rdi, .{ .base = .rbp, .disp = off }, false); // /5, /7
    }

    /// FLD / FSTP m80fp at `base + off`, as `x87Frame`; the caller checks the access.
    pub fn x87Memory(e: *Encoder, load: bool, base: Reg, off: i32) Allocator.Error!void {
        e.require(x87);
        try e.addressed(false, &.{0xdb}, if (load) .rbp else .rdi, .{ .base = base, .disp = off }, false); // /5, /7
    }

    /// Zero-extending narrow read or exact-width write, at any alignment.
    pub fn access(e: *Encoder, load: bool, reg: Reg, base: Reg, off: i32, width: u8) Allocator.Error!void {
        return e.laneAddress(load, reg, .{ .base = base, .disp = off }, width * 8, false);
    }

    /// `byte`: `reg` is an 8-bit operand, whose low byte some registers name only with REX.
    fn addressed(e: *Encoder, w: bool, op: []const u8, reg: Reg, a: Address, byte: bool) Allocator.Error!void {
        const sib = a.index != null or @backingInt(a.base) & 7 == 4;
        const index = a.index orelse .rsp;
        std.debug.assert(a.index != .rsp);
        const mode: u8 = if (a.disp == 0 and @backingInt(a.base) & 7 != 5) 0 else if (std.math.cast(i8, a.disp) != null) 1 else 2;
        const x = (@as(u8, @backingInt(index)) >> 3) << 1;
        // Gathered first, then written at once.
        var out: [16]u8 = undefined;
        var n: usize = 0;
        const prefix = rex(w, reg, a.base) | x;
        if (prefix != 0x40 or (byte and lowByte(reg))) {
            out[0] = prefix;
            n = 1;
        }
        @memcpy(out[n..][0..op.len], op);
        n += op.len;
        out[n] = modrm(mode, reg, if (sib) .rsp else a.base);
        n += 1;
        if (sib) {
            out[n] = (@as(u8, a.shift) << 6) | ((@as(u8, @backingInt(index)) & 7) << 3) | (@backingInt(a.base) & 7);
            n += 1;
        }
        switch (mode) {
            0 => {},
            1 => {
                out[n] = @bitCast(@as(i8, @intCast(a.disp)));
                n += 1;
            },
            else => {
                std.mem.writeInt(i32, out[n..][0..4], a.disp, .little);
                n += 4;
            },
        }
        try e.emit(out[0..n]);
    }

    pub fn leaAddress(e: *Encoder, reg: Reg, a: Address) Allocator.Error!void {
        e.require(gp(&.{reg}));
        try e.addressed(true, &.{0x8d}, reg, a, false);
    }

    pub fn shiftImm(e: *Encoder, op: Shift, dst: Reg, n: u8) Allocator.Error!void {
        e.require(gp(&.{dst}));
        try e.emit(&.{ rex(true, .rax, dst), 0xc1, 0xc0 | (@as(u8, @backingInt(op)) << 3) | (@as(u8, @backingInt(dst)) & 7), n });
    }

    pub fn lea(e: *Encoder, reg: Reg, base: Reg, off: i32) Allocator.Error!void {
        e.require(gp(&.{reg}));
        try e.mem(0x8d, reg, base, off);
    }

    pub fn threadWord(e: *Encoder, load: bool, reg: Reg) Allocator.Error!usize {
        if (load) e.require(gp(&.{reg}));
        // FS override and absolute disp32 via a SIB with no index/base.
        return e.emitRelative(&.{ 0x64, rex(true, reg, .rax), if (load) 0x8b else 0x89, modrm(0, reg, .rsp), 0x25 });
    }

    pub fn alu(e: *Encoder, op: Alu, dst: Reg, src: Reg) Allocator.Error!void {
        return e.aluLane(op, dst, src, 64);
    }

    pub fn aluLane(e: *Encoder, op: Alu, dst: Reg, src: Reg, bits: u8) Allocator.Error!void {
        if (op != .cmp and op != .test_) e.require(gp(&.{dst}));
        if (bits == 16) try e.emit(&.{0x66});
        // REX also selects the low bytes of rsp/rbp/rsi/rdi for 8-bit ALU.
        try e.rexPrefix(rex(bits == 64, src, dst), bits == 8 and (lowByte(src) or lowByte(dst)));
        try e.emit(&.{ @backingInt(op) - @intFromBool(bits == 8), modrm(3, src, dst) });
    }

    pub fn mul(e: *Encoder, dst: Reg, src: Reg) Allocator.Error!void {
        return e.mulLane(dst, src, 64);
    }

    pub fn mulLane(e: *Encoder, dst: Reg, src: Reg, bits: u8) Allocator.Error!void {
        e.require(gp(&.{dst}));
        std.debug.assert(bits != 8);
        if (bits == 16) try e.emit(&.{0x66});
        try e.rexPrefix(rex(bits == 64, dst, src), false);
        try e.emit(&.{ 0x0f, 0xaf, modrm(3, dst, src) });
    }

    pub fn aluImm(e: *Encoder, op: Alu, dst: Reg, value: i32) Allocator.Error!void {
        return e.aluImmLane(op, dst, value, 64);
    }

    pub fn aluImmLane(e: *Encoder, op: Alu, dst: Reg, value: i32, bits: u8) Allocator.Error!void {
        if (op != .cmp) e.require(gp(&.{dst}));
        // The group-1 extension is the operation's index in the opcode map.
        std.debug.assert(op != .test_);
        const ext: Reg = @fromBackingInt(@as(u4, @intCast(@backingInt(op) >> 3)));
        const small = std.math.cast(i8, value);
        const opcode: u8 = if (bits == 8) 0x80 else if (small != null) 0x83 else 0x81;
        if (bits == 16) try e.emit(&.{0x66});
        try e.rexPrefix(rex(bits == 64, .rax, dst), bits == 8 and lowByte(dst));
        try e.emit(&.{ opcode, modrm(3, ext, dst) });
        if (bits == 8) return e.word(@as(i8, @truncate(value)));
        if (small) |byte| return e.word(byte);
        if (bits == 16) return e.word(@as(i16, @truncate(value)));
        try e.word(value);
    }

    /// `op` of `reg` and the `bits`-wide memory at `a`, into `reg` (`cmp`: the flags alone).
    pub fn aluMem(e: *Encoder, op: Alu, reg: Reg, a: Address, bits: u8) Allocator.Error!void {
        if (op != .cmp) e.require(gp(&.{reg}));
        std.debug.assert(op != .test_);
        if (bits == 16) try e.emit(&.{0x66});
        // The `r, r/m` forms follow the `r/m, r` ones `Alu` names: 8-bit, then wider.
        try e.addressed(bits == 64, &.{@backingInt(op) + @as(u8, if (bits == 8) 1 else 2)}, reg, a, bits == 8);
    }

    /// `op` of the `bits`-wide memory at `a` and `reg`, into that memory (`add %rax,(%rdx)`).
    pub fn aluToMem(e: *Encoder, op: Alu, reg: Reg, a: Address, bits: u8) Allocator.Error!void {
        std.debug.assert(op != .test_ and op != .cmp);
        if (bits == 16) try e.emit(&.{0x66});
        try e.addressed(bits == 64, &.{@backingInt(op) - @intFromBool(bits == 8)}, reg, a, bits == 8);
    }

    /// `op $value, mem`: the `bits`-wide memory at `a` and `value`, sign-extended, into that
    /// memory, or for `cmp` the flags alone (`addq $1,8(%rdx)`, `cmpb $0,(%rsi)`).
    pub fn aluMemImm(e: *Encoder, op: Alu, a: Address, bits: u8, value: i32) Allocator.Error!void {
        std.debug.assert(op != .test_);
        // The group-1 extension is the operation's index in the opcode map.
        const ext: Reg = @fromBackingInt(@as(u4, @intCast(@backingInt(op) >> 3)));
        const small = std.math.cast(i8, value);
        if (bits == 16) try e.emit(&.{0x66});
        const opcode: u8 = if (bits == 8) 0x80 else if (small != null) 0x83 else 0x81;
        try e.addressed(bits == 64, &.{opcode}, ext, a, false);
        if (bits == 8) return e.word(@as(i8, @truncate(value)));
        if (small) |byte| return e.word(byte);
        if (bits == 16) return e.word(@as(i16, @truncate(value)));
        try e.word(value);
    }

    pub fn mulImm(e: *Encoder, dst: Reg, src: Reg, value: i32) Allocator.Error!void {
        e.require(gp(&.{dst}));
        const small = std.math.cast(i8, value);
        try e.emit(&.{ rex(true, dst, src), if (small != null) 0x6b else 0x69, modrm(3, dst, src) });
        if (small) |byte| return e.word(byte);
        try e.word(value);
    }

    pub fn mulWide(e: *Encoder, src: Reg, signed: bool) Allocator.Error!void {
        e.require(gp(&.{ .rdx, .rax }));
        // RDX:RAX = RAX * src (MUL, or IMUL signed). Unsigned: CF=OF=(RDX != 0).
        try e.emit(&.{ rex(true, .rax, src), 0xf7, modrm(3, if (signed) .rbp else .rsp, src) });
    }

    pub fn shrOne(e: *Encoder, reg: Reg) Allocator.Error!void {
        e.require(gp(&.{reg}));
        try e.emit(&.{ rex(true, .rax, reg), 0xd1, modrm(3, .rbp, reg) });
    }

    fn sse(e: *Encoder, prefix: ?u8, wide: bool, opcode: u8, r: Reg, b: Reg) Allocator.Error!void {
        if (prefix) |p| try e.emit(&.{p});
        const rex_byte = rex(wide, r, b);
        if (rex_byte != 0x40) try e.emit(&.{rex_byte});
        try e.emit(&.{ 0x0f, opcode, modrm(3, r, b) });
    }

    pub fn laneMem(e: *Encoder, load: bool, reg: Reg, base: Reg, off: i32, bits: u8, signed: bool) Allocator.Error!void {
        return e.laneAddress(load, reg, .{ .base = base, .disp = off }, bits, signed);
    }

    pub fn laneAddress(e: *Encoder, load: bool, reg: Reg, a: Address, bits: u8, signed: bool) Allocator.Error!void {
        if (load) e.require(gp(&.{reg}));
        if (load and bits < 32) {
            // A 32-bit zero extension clears the upper half too.
            const extend: u8 = if (signed) 0xbe else 0xb6;
            return e.addressed(signed, &.{ 0x0f, extend + @intFromBool(bits == 16) }, reg, a, false);
        }
        if (bits == 16) try e.emit(&.{0x66});
        const opcode: u8 = if (load)
            (if (bits == 32 and signed) 0x63 else 0x8b)
        else if (bits == 8) 0x88 else 0x89;
        try e.addressed(bits == 64 or (load and signed), &.{opcode}, reg, a, !load and bits == 8);
    }

    /// A store of `value`: its low `bits`, or for 64 sign-extended from 32.
    pub fn storeImm(e: *Encoder, a: Address, bits: u8, value: i32) Allocator.Error!void {
        if (bits == 16) try e.emit(&.{0x66});
        try e.addressed(bits == 64, &.{if (bits == 8) @as(u8, 0xc6) else 0xc7}, .rax, a, false);
        switch (bits) {
            8 => try e.word(@as(i8, @truncate(value))),
            16 => try e.word(@as(i16, @truncate(value))),
            else => try e.word(value),
        }
    }

    pub fn floatMove(e: *Encoder, w: FloatWidth, x: Xmm, g: Reg, direction: enum { into_xmm, out_of_xmm }) Allocator.Error!void {
        e.require(if (direction == .into_xmm) xm(x) else gp(&.{g}));
        try e.sse(0x66, w == .double, if (direction == .into_xmm) 0x6e else 0x7e, xmm(x), g);
    }

    /// Scalar MOV or UCOMI with a RIP-relative literal, awaiting a rel32 fixup.
    pub fn floatRip(e: *Encoder, w: FloatWidth, reg: Xmm, comptime load: bool) Allocator.Error!usize {
        if (load) e.require(xm(reg));
        if (load or w == .double) try e.emit(&.{if (load) @backingInt(w) else 0x66});
        if (@backingInt(reg) >= 8) try e.emit(&.{rex(false, xmm(reg), .rax)});
        return e.emitRelative(&.{ 0x0f, if (load) 0x10 else 0x2e, modrm(0, xmm(reg), .rbp) });
    }

    pub fn floatMem(e: *Encoder, load: bool, w: FloatWidth, dst: Xmm, base: Reg, off: i32) Allocator.Error!void {
        return e.floatAddress(load, w, dst, .{ .base = base, .disp = off });
    }

    pub fn floatAddress(e: *Encoder, load: bool, w: FloatWidth, dst: Xmm, a: Address) Allocator.Error!void {
        if (load) e.require(xm(dst));
        try e.emit(&.{@backingInt(w)});
        try e.addressed(false, &.{ 0x0f, if (load) 0x10 else 0x11 }, xmm(dst), a, false);
    }

    /// MOVUPS: 16 bytes between an XMM register and memory at any alignment.
    pub fn vectorMem(e: *Encoder, load: bool, x: Xmm, base: Reg, off: i32) Allocator.Error!void {
        if (load) e.require(xm(x));
        try e.addressed(false, &.{ 0x0f, if (load) 0x10 else 0x11 }, xmm(x), .{ .base = base, .disp = off }, false);
    }

    pub fn floatAlu(e: *Encoder, w: FloatWidth, op: FloatAlu, dst: Xmm, src: Xmm) Allocator.Error!void {
        e.require(xm(dst));
        try e.sse(@backingInt(w), false, @backingInt(op), xmm(dst), xmm(src));
    }

    /// MOVAPS: the whole register, either width.
    pub fn floatCopy(e: *Encoder, dst: Xmm, src: Xmm) Allocator.Error!void {
        if (dst == src) return;
        e.require(xm(dst));
        try e.sse(null, false, 0x28, xmm(dst), xmm(src));
    }

    /// XORPS; leaves the flags alone.
    pub fn floatXor(e: *Encoder, dst: Xmm, src: Xmm) Allocator.Error!void {
        e.require(xm(dst));
        try e.sse(null, false, 0x57, xmm(dst), xmm(src));
    }

    pub fn floatCmp(e: *Encoder, w: FloatWidth, lhs: Xmm, rhs: Xmm) Allocator.Error!void {
        try e.sse(if (w == .double) 0x66 else null, false, 0x2e, xmm(lhs), xmm(rhs));
    }

    pub fn floatConvert(e: *Encoder, from: FloatWidth, dst: Xmm, src: Xmm) Allocator.Error!void {
        e.require(xm(dst));
        try e.sse(@backingInt(from), false, 0x5a, xmm(dst), xmm(src));
    }

    pub fn intToFloat(e: *Encoder, w: FloatWidth, dst: Xmm, src: Reg) Allocator.Error!void {
        e.require(xm(dst));
        try e.sse(@backingInt(w), true, 0x2a, xmm(dst), src);
    }

    pub fn floatToInt(e: *Encoder, w: FloatWidth, dst: Reg, src: Xmm) Allocator.Error!void {
        e.require(gp(&.{dst}));
        try e.sse(@backingInt(w), true, 0x2c, dst, xmm(src));
    }

    pub fn divide(e: *Encoder, src: Reg, signed: bool) Allocator.Error!void {
        e.require(gp(&.{ .rdx, .rax }));
        if (signed) try e.emit(&.{ 0x48, 0x99 }) else try e.alu(.bit_xor, .rdx, .rdx);
        try e.emit(&.{ rex(true, .rax, src), 0xf7, modrm(3, if (signed) .rdi else .rsi, src) });
    }

    pub fn shift(e: *Encoder, op: Shift, dst: Reg) Allocator.Error!void {
        e.require(gp(&.{dst}));
        try e.emit(&.{ rex(true, .rax, dst), 0xd3, modrm(3, @fromBackingInt(@backingInt(op)), dst) });
    }

    /// `op` (a rotate) of the low `bits` of `dst`, by `cl` or by `count`; the bits above
    /// are left to the caller's extension. The 8-bit form of `rsi`, `rdi`, `rsp` and
    /// `rbp` needs a REX prefix to name `sil`, `dil`, `spl` and `bpl`, not `dh` and the rest.
    pub fn shiftWidth(e: *Encoder, op: Shift, dst: Reg, bits: u8, count: ?u8) Allocator.Error!void {
        e.require(gp(&.{dst}));
        if (bits == 16) try e.emit(&.{0x66});
        const prefix = rex(bits == 64, .rax, dst);
        if (prefix != 0x40 or (bits == 8 and @backingInt(dst) >= 4)) try e.emit(&.{prefix});
        const opcode: u8 = (if (count == null) @as(u8, 0xd2) else 0xc0) + @intFromBool(bits != 8);
        try e.emit(&.{ opcode, modrm(3, @fromBackingInt(@backingInt(op)), dst) });
        if (count) |n| try e.emit(&.{n});
    }

    /// BSWAP of the low 32 or all 64 bits; a 32-bit swap clears the upper half.
    pub fn byteSwap(e: *Encoder, dst: Reg, wide: bool) Allocator.Error!void {
        e.require(gp(&.{dst}));
        const low: u8 = 0xc8 | (@as(u8, @backingInt(dst)) & 7);
        if (wide or @backingInt(dst) >= 8) try e.emit(&.{rex(wide, .rax, dst)});
        try e.emit(&.{ 0x0f, low });
    }

    pub fn neg(e: *Encoder, dst: Reg) Allocator.Error!void {
        e.require(gp(&.{dst}));
        try e.emit(&.{ rex(true, .rax, dst), 0xf7, modrm(3, .rbx, dst) });
    }

    pub fn jcc(e: *Encoder, cond: Cond) Allocator.Error!usize {
        return e.emitRelative(&.{ 0x0f, 0x80 | @as(u8, @backingInt(cond)) });
    }

    pub fn cmov(e: *Encoder, cond: Cond, dst: Reg, src: Reg) Allocator.Error!void {
        e.require(gp(&.{dst}));
        try e.emit(&.{ rex(true, dst, src), 0x0f, 0x40 | @as(u8, @backingInt(cond)), modrm(3, dst, src) });
    }

    pub fn set(e: *Encoder, cond: Cond, dst: Reg) Allocator.Error!void {
        e.require(gp(&.{dst}));
        // A REX prefix selects sil/dil etc. instead of the legacy high bytes; the 32-bit
        // zero extension clears the upper half too.
        try e.rexPrefix(rex(false, .rax, dst), lowByte(dst));
        try e.emit(&.{ 0x0f, 0x90 | @as(u8, @backingInt(cond)), modrm(3, .rax, dst) });
        try e.rexPrefix(rex(false, dst, dst), lowByte(dst));
        try e.emit(&.{ 0x0f, 0xb6, modrm(3, dst, dst) });
    }

    pub fn canonical(e: *Encoder, dst: Reg, bits: u8, signed: bool) Allocator.Error!void {
        if (bits != 64) e.require(gp(&.{dst}));
        if (bits == 64) return;
        if (bits == 32 and !signed) {
            try e.rexPrefix(rex(false, dst, dst), false);
            try e.emit(&.{ 0x89, modrm(3, dst, dst) });
        } else if (bits == 32) {
            try e.emit(&.{ rex(true, dst, dst), 0x63, modrm(3, dst, dst) });
        } else {
            // A 32-bit zero extension clears the upper half too.
            try e.rexPrefix(rex(signed, dst, dst), bits == 8 and lowByte(dst));
            try e.emit(&.{ 0x0f, @as(u8, if (signed) 0xbe else 0xb6) + @intFromBool(bits == 16), modrm(3, dst, dst) });
        }
    }

    pub fn relative(e: *Encoder, opcode: []const u8) Allocator.Error!usize {
        // Direct calls and jumps are the only external relative instructions.
        if (std.mem.eql(u8, opcode, &.{0xe8})) e.require(call_writes) else if (safety and e.write_mask != unrestricted)
            std.debug.assert(std.mem.eql(u8, opcode, &.{0xe9}));
        return e.emitRelative(opcode);
    }

    fn emitRelative(e: *Encoder, opcode: []const u8) Allocator.Error!usize {
        try e.emit(opcode);
        const at = e.code.items.len;
        try e.word(@as(i32, 0));
        return at;
    }

    pub fn patch(e: *Encoder, at: usize) error{Unsupported}!void {
        return patchRelative(e.code.items, at, e.code.items.len);
    }

    pub fn patchRelative(code: []u8, at: usize, dest: i128) error{Unsupported}!void {
        const delta = dest - (@as(i128, at) + 4);
        std.mem.writeInt(i32, code[at..][0..4], std.math.cast(i32, delta) orelse return error.Unsupported, .little);
    }

    pub fn probeStack(e: *Encoder) Allocator.Error!void {
        // TEST BYTE PTR [rsp], 0: a faulting read without clobbering an argument.
        try e.emit(&.{ 0xf6, 0x04, 0x24, 0x00 });
    }

    pub fn reserveFrame(e: *Encoder, bytes_len: i32) Allocator.Error!void {
        if (bytes_len != 0) e.require(gp(&.{.rsp}));
        if (bytes_len != 0) {
            try e.emit(&.{ 0x48, 0x81, 0xec }); // sub rsp, imm32
            try e.word(bytes_len);
        }
    }
};

test "scalar instruction bytes (GNU as --64; objdump -d -Mintel)" {
    var e: Encoder = .{ .a = std.testing.allocator };
    defer e.code.deinit(e.a);
    try e.imm(.r10, 0x1122334455667788); // movabs r10, 0x1122334455667788
    try e.frame(false, .r12, -24); // mov [rbp-24], r12 (disp8)
    try e.mul(.r9, .r10); // imul r9, r10
    try e.set(.less, .r9); // setl r9b; movzx r9d, r9b
    try e.canonical(.r9, 16, true); // movsx r9, r9w
    try std.testing.expectEqualSlices(u8, &.{
        0x49, 0xba, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11,
        0x4c, 0x89, 0x65, 0xe8, 0x4d, 0x0f, 0xaf, 0xca, 0x41, 0x0f,
        0x9c, 0xc1, 0x45, 0x0f, 0xb6, 0xc9, 0x4d, 0x0f, 0xbf, 0xc9,
    }, e.code.items);
}

test "backward rel32 is measured from the end of the field" {
    var e: Encoder = .{ .a = std.testing.allocator };
    defer e.code.deinit(e.a);
    const at = try e.emitRelative(&.{ 0x0f, 0x85 });
    try Encoder.patchRelative(e.code.items, at, 0);
    try std.testing.expectEqualSlices(u8, &.{ 0x0f, 0x85, 0xfa, 0xff, 0xff, 0xff }, e.code.items);
}

test "checked integer instruction bytes (objdump -d -Mintel)" {
    var e: Encoder = .{ .a = std.testing.allocator };
    defer e.code.deinit(e.a);
    try e.aluImm(.cmp, .r9, -1);
    try e.mulWide(.r10, false);
    try e.mulWide(.rcx, true);
    try e.divide(.r11, true);
    try e.divide(.rcx, false);
    try e.shift(.left, .r8);
    try e.shift(.right, .r9);
    try e.shift(.arithmetic_right, .rax);
    try e.neg(.r12);
    _ = try e.jcc(.overflow); // near JO, +0
    _ = try e.jcc(.above_equal); // near JAE, +0
    try std.testing.expectEqualSlices(u8, &.{
        0x49, 0x83, 0xf9, 0xff, 0x49, 0xf7, 0xe2, 0x48, 0xf7, 0xe9,
        0x48, 0x99, 0x49, 0xf7, 0xfb, 0x48, 0x31, 0xd2, 0x48, 0xf7,
        0xf1, 0x49, 0xd3, 0xe0, 0x49, 0xd3, 0xe9, 0x48, 0xd3, 0xf8,
        0x49, 0xf7, 0xdc, 0x0f, 0x80, 0x00, 0x00, 0x00, 0x00, 0x0f,
        0x83, 0x00, 0x00, 0x00, 0x00,
    }, e.code.items);
}

test "rotate bytes at each width (GNU as --64; objdump -d -Mintel)" {
    var e: Encoder = .{ .a = std.testing.allocator };
    defer e.code.deinit(e.a);
    try e.shiftWidth(.rotate_left, .rax, 64, null); // rol rax, cl
    try e.shiftWidth(.rotate_right, .r9, 32, null); // ror r9d, cl
    try e.shiftWidth(.rotate_left, .rsi, 16, 3); // rol si, 3
    try e.shiftWidth(.rotate_right, .rdi, 8, null); // ror dil, cl
    try e.shiftWidth(.rotate_left, .r10, 8, 7); // rol r10b, 7
    try std.testing.expectEqualSlices(u8, &.{
        0x48, 0xd3, 0xc0, 0x41, 0xd3, 0xc9, 0x66, 0xc1, 0xc6, 0x03,
        0x40, 0xd2, 0xcf, 0x41, 0xc0, 0xc2, 0x07,
    }, e.code.items);
}

test "byte swap instruction bytes (objdump -d -Mintel)" {
    var e: Encoder = .{ .a = std.testing.allocator };
    defer e.code.deinit(e.a);
    try e.byteSwap(.rax, true); // bswap rax
    try e.byteSwap(.r9, true); // bswap r9
    try e.byteSwap(.rcx, false); // bswap ecx
    try e.byteSwap(.r10, false); // bswap r10d
    try std.testing.expectEqualSlices(u8, &.{ 0x48, 0x0f, 0xc8, 0x49, 0x0f, 0xc9, 0x0f, 0xc9, 0x41, 0x0f, 0xca }, e.code.items);
}

test "SSE2 moves, arithmetic, comparisons and conversions (objdump -d -Mintel)" {
    var e: Encoder = .{ .a = std.testing.allocator };
    defer e.code.deinit(e.a);
    try e.floatMove(.single, .x7, .r9, .into_xmm);
    try e.floatMove(.double, .x12, .r10, .out_of_xmm);
    try e.floatAlu(.single, .add, .x0, .x1);
    try e.floatAlu(.double, .sub, .x1, .x2);
    try e.floatAlu(.single, .mul, .x2, .x3);
    try e.floatAlu(.double, .div, .x3, .x4);
    try e.floatCmp(.single, .x5, .x6);
    try e.floatCmp(.double, .x11, .x9);
    try e.floatConvert(.single, .x5, .x0);
    try e.floatConvert(.double, .x1, .x2);
    try e.intToFloat(.single, .x1, .rax);
    try e.intToFloat(.double, .x8, .r9);
    try e.floatToInt(.single, .r10, .x7);
    try e.floatToInt(.double, .rcx, .x12);
    try e.aluImm(.bit_and, .rcx, 1);
    try e.shrOne(.rax);
    try e.set(.parity, .rcx);
    try e.set(.not_parity, .rax);
    try std.testing.expectEqualSlices(u8, &.{
        0x66, 0x41, 0x0f, 0x6e, 0xf9, 0x66, 0x4d, 0x0f, 0x7e, 0xe2,
        0xf3, 0x0f, 0x58, 0xc1, 0xf2, 0x0f, 0x5c, 0xca, 0xf3, 0x0f,
        0x59, 0xd3, 0xf2, 0x0f, 0x5e, 0xdc, 0x0f, 0x2e, 0xee, 0x66,
        0x45, 0x0f, 0x2e, 0xd9, 0xf3, 0x0f, 0x5a, 0xe8, 0xf2, 0x0f,
        0x5a, 0xca, 0xf3, 0x48, 0x0f, 0x2a, 0xc8, 0xf2, 0x4d, 0x0f,
        0x2a, 0xc1, 0xf3, 0x4c, 0x0f, 0x2c, 0xd7, 0xf2, 0x49, 0x0f,
        0x2c, 0xcc, 0x48, 0x83, 0xe1, 0x01, 0x48, 0xd1, 0xe8,
        // SETcc, then a 32-bit zero extension; no REX for the legacy low bytes.
        0x0f,
        0x9a, 0xc1, 0x0f, 0xb6, 0xc9, 0x0f, 0x9b, 0xc0, 0x0f, 0xb6,
        0xc0,
    }, e.code.items);
}

test "development trace frame and slot addressing (objdump -d -Mintel)" {
    var e: Encoder = .{ .a = std.testing.allocator };
    defer e.code.deinit(e.a);
    try e.memory(true, .r10, .r15, 0); // mov r10,[r15]
    try e.memory(false, .r11, .r10, 16); // mov [r10+16],r11
    try e.lea(.r10, .r12, -32); // lea r10,[r12-32], disp8 + SIB
    try e.set(.equal, .rsi); // sete sil; movzx esi, sil
    try std.testing.expectEqualSlices(u8, &.{
        0x4d, 0x8b, 0x17, 0x4d, 0x89, 0x5a, 0x10, 0x4d, 0x8d, 0x54,
        0x24, 0xe0, 0x40, 0x0f, 0x94, 0xc6, 0x40, 0x0f, 0xb6, 0xf6,
    }, e.code.items);
}

test "scaled and base-only address bytes (GNU as --64; objdump -d -Mintel)" {
    var e: Encoder = .{ .a = std.testing.allocator };
    defer e.code.deinit(e.a);
    try e.laneAddress(true, .r9, .{ .base = .r13, .index = .r12, .shift = 1 }, 16, true);
    try e.laneAddress(false, .rsi, .{ .base = .rsp, .index = .r15, .shift = 3, .disp = 128 }, 8, false);
    try e.laneAddress(true, .rax, .{ .base = .r12 }, 64, false);
    try e.leaAddress(.rdx, .{ .base = .rbp });
    try std.testing.expectEqualSlices(u8, &.{
        0x4f, 0x0f, 0xbf, 0x4c, 0x65, 0x00, // movsx r9, word [r13+r12*2+0], disp8
        0x42, 0x88, 0xb4, 0xfc, 0x80, 0x00, 0x00, 0x00, // mov byte [rsp+r15*8+128], sil, disp32
        0x49, 0x8b, 0x04, 0x24, // mov rax, [r12], no index (SIB index 100 without REX.X)
        0x48, 0x8d, 0x55, 0x00, // lea rdx, [rbp+0], disp8 without SIB
    }, e.code.items);
}

test "store immediate bytes at each width (GNU as --64; objdump -d -Mintel)" {
    var e: Encoder = .{ .a = std.testing.allocator };
    defer e.code.deinit(e.a);
    try e.storeImm(.{ .base = .r13 }, 8, -1);
    try e.storeImm(.{ .base = .rsp, .index = .r15, .shift = 3, .disp = 128 }, 16, 0x8000);
    try e.storeImm(.{ .base = .r12 }, 32, @bitCast(@as(u32, 0x8000_0000)));
    try e.storeImm(.{ .base = .rbp, .disp = -8 }, 64, std.math.minInt(i32));
    try std.testing.expectEqualSlices(u8, &.{
        0x41, 0xc6, 0x45, 0x00, 0xff, // mov byte [r13+0], 0xff
        0x66, 0x42, 0xc7, 0x84, 0xfc, 0x80, 0x00, 0x00, 0x00, 0x00, 0x80, // mov word [rsp+r15*8+128], 0x8000
        0x41, 0xc7, 0x04, 0x24, 0x00, 0x00, 0x00, 0x80, // mov dword [r12], 0x80000000
        0x48, 0xc7, 0x45, 0xf8, 0x00, 0x00, 0x00, 0x80, // mov qword [rbp-8], 0xffffffff80000000
    }, e.code.items);
}

test "materialize low-32, sign-extended and zero literals" {
    var e: Encoder = .{ .a = std.testing.allocator };
    defer e.code.deinit(e.a);
    try e.imm(.rax, 0);
    try e.imm(.r9, 0xffff_ffff);
    try e.imm(.r10, 0xffff_ffff_8000_0000);
    try e.zeroReg(.rax);
    try e.zeroReg(.r9);
    const at = try e.address(.rax);
    try std.testing.expectEqual(@as(usize, 25), at);
    try std.testing.expectEqualSlices(u8, &.{
        0xb8, 0,    0,    0,    0,
        0x41, 0xb9, 0xff, 0xff, 0xff,
        0xff, 0x49, 0xc7, 0xc2, 0,
        0,    0,    0x80, 0x31, 0xc0,
        0x45, 0x31, 0xc9, 0x48, 0xb8,
        0,    0,    0,    0,    0,
        0,    0,    0,
    }, e.code.items);
}
