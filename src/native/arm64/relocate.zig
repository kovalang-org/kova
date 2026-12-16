//! arm64 relocation vocabulary and its encoding in a written executable: the ELF
//! `R_AARCH64_*` fields generated code, its entry, musl, compiler-rt and the runtime's
//! archives use. Kinds are numbered apart from x86-64's.
const std = @import("std");
const image = @import("../../image/image.zig");
const FileBinding = @import("../x86_64/relocate.zig").FileBinding;

pub const Kind = enum(u16) {
    /// `bl`/`b` (`CALL26`, `JUMP26`): a word offset in ±128 MiB.
    call26 = 0x100,
    /// `adrp`: the distance between the target's 4 KiB page and the instruction's.
    adr_prel_pg_hi21,
    /// `add rd, rn, #lo12`: the target's offset in its page.
    add_abs_lo12_nc,
    abs64,
    /// `adrp` with no range check (`ADR_PREL_PG_HI21_NC`).
    adr_prel_pg_hi21_nc,
    /// `b.cond`, `cbz`, `cbnz`: a word offset in ±1 MiB.
    condbr19,
    /// `tbz`, `tbnz`: a word offset in ±32 KiB.
    tstbr14,
    /// A load or store's unsigned offset, the target's offset in its page scaled by the
    /// access size, 1 to 16 bytes: the offset must be a multiple of it.
    ldst8_abs_lo12_nc,
    ldst16_abs_lo12_nc,
    ldst32_abs_lo12_nc,
    ldst64_abs_lo12_nc,
    ldst128_abs_lo12_nc,
    /// A word holding an address that fits 32 bits, as signed or unsigned.
    abs32,
    /// A word or doubleword holding the target's distance from the field.
    prel32,
    prel64,
    /// `add rd, rn, #hi12, lsl #12` and `add rd, rn, #lo12` of a thread-local's offset from
    /// the thread pointer (local exec), which must fit 24 bits.
    tlsle_add_tprel_hi12,
    tlsle_add_tprel_lo12_nc,
    /// Mach-O's `adrp` and 64-bit `ldr` of a pointer the linker holds for a symbol: its GOT
    /// slot (`ARM64_RELOC_GOT_LOAD_*`), or for a thread-local, the slot of its descriptor's
    /// address (`ARM64_RELOC_TLVP_LOAD_*`). A writer encodes the pair as `adr_prel_pg_hi21`
    /// and `ldst64_abs_lo12_nc` of the slot, or computes the address instead (`relaxGotLoad`)
    /// where the image defines it; the in-memory loader never sees them.
    got_load_page21,
    got_load_pageoff12,
    tlvp_load_page21,
    tlvp_load_pageoff12,

    pub fn tag(k: Kind) image.Kind {
        return @fromBackingInt(@backingInt(k));
    }

    /// The kind of an ELF relocation type, `R_AARCH64_*`; null for `NONE`, and
    /// `error.Unsupported` for any type not listed. A GOT pair arrives relaxed (`relaxGotLoad`).
    pub fn ofElf(r_type: u32) error{Unsupported}!?Kind {
        const R = std.elf.R_AARCH64;
        return switch (@as(R, @fromBackingInt(r_type))) {
            .NONE => null,
            .ABS64 => .abs64,
            .ABS32 => .abs32,
            .PREL64 => .prel64,
            .PREL32 => .prel32,
            .CALL26, .JUMP26 => .call26,
            .CONDBR19 => .condbr19,
            .TSTBR14 => .tstbr14,
            .ADR_PREL_PG_HI21, .ADR_GOT_PAGE => .adr_prel_pg_hi21,
            .ADR_PREL_PG_HI21_NC => .adr_prel_pg_hi21_nc,
            .ADD_ABS_LO12_NC, .LD64_GOT_LO12_NC => .add_abs_lo12_nc,
            .LDST8_ABS_LO12_NC => .ldst8_abs_lo12_nc,
            .LDST16_ABS_LO12_NC => .ldst16_abs_lo12_nc,
            .LDST32_ABS_LO12_NC => .ldst32_abs_lo12_nc,
            .LDST64_ABS_LO12_NC => .ldst64_abs_lo12_nc,
            .LDST128_ABS_LO12_NC => .ldst128_abs_lo12_nc,
            .TLSLE_ADD_TPREL_HI12 => .tlsle_add_tprel_hi12,
            .TLSLE_ADD_TPREL_LO12_NC => .tlsle_add_tprel_lo12_nc,
            else => error.Unsupported,
        };
    }
};

/// A static image's symbols are its own, so a GOT load of one (`ldr xt, [xn, :got_lo12:s]`)
/// computes its address instead (`add xt, xn, :lo12:s`), and the `adrp` before it
/// (`ADR_GOT_PAGE`) names the symbol's page, not its slot's: no GOT. Null for an
/// instruction that isn't a 64-bit load with an unsigned offset into a general register.
pub fn relaxGotLoad(word: u32) ?u32 {
    if (word & 0xffc00000 != 0xf9400000 or word & 31 == 31) return null;
    return 0x91000000 | (word & 0x3ff);
}

/// The kind of a fixup of the low 12 bits of an address in `word`: an `add` of it, or a load
/// or store with an unsigned offset, scaled by the access's size (Mach-O's
/// `ARM64_RELOC_PAGEOFF12`, which leaves that to the instruction). Null for another instruction.
pub fn pageOffset(word: u32) ?Kind {
    if (word & 0x7f800000 == 0x11000000) return .add_abs_lo12_nc; // add (immediate), 32 or 64 bits
    if (word & 0x3b000000 != 0x39000000) return null;
    const size = word >> 30;
    // A vector register's 128-bit access has size 0 and the top bit of `opc` set.
    if (word >> 26 & 1 == 1 and size == 0 and word >> 23 & 1 == 1) return .ldst128_abs_lo12_nc;
    return @fromBackingInt(@backingInt(Kind.ldst8_abs_lo12_nc) + @as(u16, @intCast(size)));
}

pub fn fileWidth(kind: image.Kind) ?usize {
    const k = std.enums.fromInt(Kind, @backingInt(kind)) orelse return null;
    return switch (k) {
        .abs64, .prel64 => 8,
        else => 4,
    };
}

/// In memory, the same fields; an image loaded beside the runtime's shared objects binds
/// no thread-locals of its own.
pub fn apply(field: []u8, place: usize, binding: image.Binding, addend: i64, kind: image.Kind) image.Error!void {
    if (binding != .ordinary) return error.Unsupported;
    return applyFile(field, place, .{ .address = binding.ordinary }, addend, kind);
}

/// `ldr x16, .+8; br x16; .quad target`: a shared object is loaded wherever its loader
/// put it, never assumed within a branch's ±128 MiB or `adrp`'s ±4 GiB of the image, so
/// every fixup but a doubleword's reaches one of its functions through a trampoline
/// in the image's code. x16 is the scratch a call may clobber on its way (AAPCS64's IP0).
pub const trampoline: image.Trampoline = .{ .size = 16, .through = throughTrampoline, .write = writeTrampoline };

fn throughTrampoline(kind: image.Kind) bool {
    return @backingInt(kind) != @backingInt(Kind.abs64);
}

fn writeTrampoline(bytes: []u8, target: usize) void {
    std.mem.writeInt(u32, bytes[0..4], 0x58000050, .little); // ldr x16, .+8
    std.mem.writeInt(u32, bytes[4..8], 0xd61f0200, .little); // br x16
    std.mem.writeInt(u64, bytes[8..16], target, .little);
}

/// Makes code written as data at `start..end` what every core of this processor fetches,
/// as the Arm architecture prescribes: each data cache line cleaned to the point of
/// unification (`dc cvau`), `dsb ish`, each instruction cache line invalidated (`ic ivau`,
/// which reaches the inner shareable domain), `dsb ish` so the invalidations are complete,
/// `isb` on this core; `CTR_EL0`'s IDC and DIC bits skip a step the processor doesn't
/// need. The pinned Zig's compiler-rt `__clear_cache` leaves out the second `dsb ish`.
/// Another thread reaches the code only after a context-synchronizing event of its own,
/// such as a system call's return, so needs no `isb` here. Runs on arm64 only.
pub fn syncInstructions(start: usize, end: usize) void {
    const ctr = asm volatile ("mrs %[ctr], ctr_el0"
        : [ctr] "=r" (-> u64),
    );
    if (ctr >> 28 & 1 == 0) {
        const line = @as(usize, 4) << @intCast(ctr >> 16 & 15);
        var at = start & ~(line - 1);
        while (at < end) : (at += line) asm volatile ("dc cvau, %[at]"
            :
            : [at] "r" (at),
            : .{ .memory = true });
    }
    asm volatile ("dsb ish" ::: .{ .memory = true });
    if (ctr >> 29 & 1 == 0) {
        const line = @as(usize, 4) << @intCast(ctr & 15);
        var at = start & ~(line - 1);
        while (at < end) : (at += line) asm volatile ("ic ivau, %[at]"
            :
            : [at] "r" (at),
            : .{ .memory = true });
        asm volatile ("dsb ish" ::: .{ .memory = true });
    }
    asm volatile ("isb" ::: .{ .memory = true });
}

/// P is the field's address; the addend is the producer's, with no instruction bias.
pub fn applyFile(field: []u8, place: usize, value: FileBinding, addend: i64, kind: image.Kind) image.Error!void {
    const k = std.enums.fromInt(Kind, @backingInt(kind)) orelse return error.Unsupported;
    if (field.len < fileWidth(kind).?) return error.Unsupported;
    const tls = k == .tlsle_add_tprel_hi12 or k == .tlsle_add_tprel_lo12_nc;
    const base: i128 = switch (value) {
        .address => |addr| if (tls) return error.Unsupported else addr,
        .thread_offset => |offset| if (tls) offset else return error.Unsupported,
        .weak_zero => 0,
    };
    const x = base + addend;
    const p: i128 = place;
    switch (k) {
        .abs64 => return std.mem.writeInt(u64, field[0..8], @truncate(@as(u128, @bitCast(x))), .little),
        .prel64 => return std.mem.writeInt(u64, field[0..8], @truncate(@as(u128, @bitCast(x - p))), .little),
        .abs32, .prel32 => {
            const v = if (k == .prel32) x - p else x;
            if (v < std.math.minInt(i32) or v > std.math.maxInt(u32)) return error.Unsupported;
            return std.mem.writeInt(u32, field[0..4], @truncate(@as(u128, @bitCast(v))), .little);
        },
        else => {},
    }
    const word = std.mem.readInt(u32, field[0..4], .little);
    const out: u32 = switch (k) {
        .call26 => word & 0xfc000000 | try branch(26, x - p),
        .condbr19 => word & 0xff00001f | try branch(19, x - p) << 5,
        .tstbr14 => word & 0xfff8001f | try branch(14, x - p) << 5,
        .adr_prel_pg_hi21, .adr_prel_pg_hi21_nc => w: {
            const pages = (x >> 12) - (p >> 12);
            const bits: u21 = if (k == .adr_prel_pg_hi21_nc) @truncate(@as(u128, @bitCast(pages))) else @bitCast(std.math.cast(i21, pages) orelse return error.Unsupported);
            break :w word & 0x9f00001f | @as(u32, bits & 3) << 29 | @as(u32, bits >> 2) << 5;
        },
        .add_abs_lo12_nc => imm12(word, @intCast(x & 0xfff)),
        .ldst8_abs_lo12_nc, .ldst16_abs_lo12_nc, .ldst32_abs_lo12_nc, .ldst64_abs_lo12_nc, .ldst128_abs_lo12_nc => w: {
            const scale: u3 = @intCast(@backingInt(k) - @backingInt(Kind.ldst8_abs_lo12_nc));
            const lo: u12 = @intCast(x & 0xfff);
            if (lo & ((@as(u12, 1) << scale) - 1) != 0) return error.Unsupported;
            break :w imm12(word, lo >> scale);
        },
        .tlsle_add_tprel_hi12 => imm12(word, @intCast((std.math.cast(u24, x) orelse return error.Unsupported) >> 12)),
        .tlsle_add_tprel_lo12_nc => imm12(word, @intCast(x & 0xfff)),
        .got_load_page21, .got_load_pageoff12, .tlvp_load_page21, .tlvp_load_pageoff12 => return error.Unsupported,
        .abs64, .prel64, .abs32, .prel32 => unreachable,
    };
    std.mem.writeInt(u32, field[0..4], out, .little);
}

fn imm12(word: u32, value: u12) u32 {
    return word & 0xffc003ff | @as(u32, value) << 10;
}

/// A branch's word offset in `bits` signed bits, as an unsigned field.
fn branch(comptime bits: u16, delta: i128) image.Error!u32 {
    if (@rem(delta, 4) != 0) return error.Unsupported;
    const words = std.math.cast(@Int(.signed, bits), @divExact(delta, 4)) orelse return error.Unsupported;
    return @as(@Int(.unsigned, bits), @bitCast(words));
}

test "fields match the pinned Zig's linker" {
    // `zig cc -target aarch64-linux-musl -nostdlib -static` linked
    //   _start: bl f; b f; b.eq h+4; tbz x0, #3, h; adrp x0, d+5; adrp x0, :pg_hi21_nc:d+5
    //     add x0, x0, :lo12:d+5; ldrb w1, [x0, :lo12:d+1]; ldrh w1, [x0, :lo12:d+2]
    //     ldr w1, [x0, :lo12:d+4]; ldr x1, [x0, :lo12:d+8]; ldr q1, [x0, :lo12:d+16]
    //     add x0, x0, :tprel_hi12:t; add x0, x0, :tprel_lo12_nc:t
    //   .data: .quad d+1; .word d+1; .word d - .; .quad d - .
    // with f and d absolute at 0x400ff8 and 0x412340, h at 0x1010244 and t 40 bytes past the
    // thread pointer; it placed `_start` at 0x1010200 and the data at 0x1030250.
    const t = std.testing;
    const Case = struct { Kind, FileBinding, i64, u32, u32 };
    const d: FileBinding = .{ .address = 0x412340 };
    const cases = [_]Case{
        .{ .call26, .{ .address = 0x400ff8 }, 0, 0x94000000, 0x97cfc37e },
        .{ .call26, .{ .address = 0x400ff8 }, 0, 0x14000000, 0x17cfc37d },
        .{ .condbr19, .{ .address = 0x1010244 }, 4, 0x54000000, 0x54000200 },
        .{ .tstbr14, .{ .address = 0x1010244 }, 0, 0x36180000, 0x361801c0 },
        .{ .adr_prel_pg_hi21, d, 5, 0x90000000, 0xd0ffa000 },
        .{ .adr_prel_pg_hi21_nc, d, 5, 0x90000000, 0xd0ffa000 },
        .{ .add_abs_lo12_nc, d, 5, 0x91000000, 0x910d1400 },
        .{ .ldst8_abs_lo12_nc, d, 1, 0x39400001, 0x394d0401 },
        .{ .ldst16_abs_lo12_nc, d, 2, 0x79400001, 0x79468401 },
        .{ .ldst32_abs_lo12_nc, d, 4, 0xb9400001, 0xb9434401 },
        .{ .ldst64_abs_lo12_nc, d, 8, 0xf9400001, 0xf941a401 },
        .{ .ldst128_abs_lo12_nc, d, 16, 0x3dc00001, 0x3dc0d401 },
        .{ .tlsle_add_tprel_hi12, .{ .thread_offset = 40 }, 0, 0x91400000, 0x91400000 },
        .{ .tlsle_add_tprel_lo12_nc, .{ .thread_offset = 40 }, 0, 0x91000000, 0x9100a000 },
    };
    for (cases, 0..) |c, i| {
        var field: [4]u8 = undefined;
        std.mem.writeInt(u32, &field, c[3], .little);
        try applyFile(&field, 0x1010200 + 4 * i, c[1], c[2], c[0].tag());
        try t.expectEqual(c[4], std.mem.readInt(u32, &field, .little));
    }
    var data: [24]u8 = undefined;
    try applyFile(data[0..8], 0x1030250, d, 1, Kind.abs64.tag());
    try applyFile(data[8..12], 0x1030258, d, 1, Kind.abs32.tag());
    try applyFile(data[12..16], 0x103025c, d, 0, Kind.prel32.tag());
    try applyFile(data[16..24], 0x1030260, d, 0, Kind.prel64.tag());
    try t.expectEqualSlices(u8, &.{
        0x41, 0x23, 0x41, 0,    0,    0,    0,    0,    0x41, 0x23, 0x41, 0, 0xe4, 0x20, 0x3e, 0xff,
        0xe0, 0x20, 0x3e, 0xff, 0xff, 0xff, 0xff, 0xff,
    }, &data);

    // An earlier link placed `_start` at 0x1010158 and wrote 97cfc3a8 d0ffa000 910d1400.
    var code = [_]u8{ 0x00, 0x00, 0x00, 0x94, 0x00, 0x00, 0x00, 0x90, 0x00, 0x00, 0x00, 0x91 };
    try applyFile(code[0..4], 0x1010158, .{ .address = 0x400ff8 }, 0, Kind.call26.tag());
    try applyFile(code[4..8], 0x101015c, d, 5, Kind.adr_prel_pg_hi21.tag());
    try applyFile(code[8..12], 0x1010160, d, 5, Kind.add_abs_lo12_nc.tag());
    try t.expectEqualSlices(u8, &.{ 0xa8, 0xc3, 0xcf, 0x97, 0x00, 0xa0, 0xff, 0xd0, 0x00, 0x14, 0x0d, 0x91 }, &code);
}

test "a GOT load relaxes to the add the pinned Zig's linker writes for the address" {
    // `ldr x3, [x2, :got_lo12:e]`, as `add x3, x2, :lo12:e` with `_start: adrp x2, e` at
    // 0x1010158 and e at 0x102016c, which the linker wrote as 43b00591.
    const t = std.testing;
    var field: [4]u8 = undefined;
    std.mem.writeInt(u32, &field, relaxGotLoad(0xf9400043).?, .little);
    try applyFile(&field, 0x101015c, .{ .address = 0x102016c }, 0, Kind.add_abs_lo12_nc.tag());
    try t.expectEqualSlices(u8, &.{ 0x43, 0xb0, 0x05, 0x91 }, &field);
    try t.expectEqual(null, relaxGotLoad(0xb9400043)); // a 32-bit load
    try t.expectEqual(null, relaxGotLoad(0xf940005f)); // into xzr, which `add` reads as sp
}

test "fields out of range, misaligned or of the wrong binding are refused" {
    const t = std.testing;
    var field: [8]u8 = @splat(0);
    try t.expectError(error.Unsupported, applyFile(field[0..4], 0, .{ .address = 1 << 28 }, 0, Kind.call26.tag()));
    try t.expectError(error.Unsupported, applyFile(field[0..4], 0, .{ .address = 1 << 20 }, 0, Kind.condbr19.tag()));
    try t.expectError(error.Unsupported, applyFile(field[0..4], 0, .{ .address = 1 << 15 }, 0, Kind.tstbr14.tag()));
    try t.expectError(error.Unsupported, applyFile(field[0..4], 0, .{ .address = 2 }, 0, Kind.call26.tag()));
    try t.expectError(error.Unsupported, applyFile(field[0..4], 0, .{ .address = 0x1004 }, 0, Kind.ldst64_abs_lo12_nc.tag()));
    try t.expectError(error.Unsupported, applyFile(field[0..4], 0, .{ .address = 1 << 32 }, 0, Kind.abs32.tag()));
    try t.expectError(error.Unsupported, applyFile(field[0..4], 0, .{ .thread_offset = 1 << 24 }, 0, Kind.tlsle_add_tprel_hi12.tag()));
    try t.expectError(error.Unsupported, applyFile(field[0..4], 0, .{ .address = 0 }, 0, Kind.tlsle_add_tprel_lo12_nc.tag()));
    try t.expectError(error.Unsupported, applyFile(field[0..4], 0, .{ .thread_offset = 0 }, 0, Kind.add_abs_lo12_nc.tag()));
    try t.expectEqual(null, fileWidth(@fromBackingInt(0)));
    try t.expectEqual(null, try Kind.ofElf(0));
    try t.expectEqual(Kind.call26, (try Kind.ofElf(@backingInt(std.elf.R_AARCH64.JUMP26))).?);
    try t.expectError(error.Unsupported, Kind.ofElf(@backingInt(std.elf.R_AARCH64.TLSDESC_ADR_PAGE21)));
}

test "a trampoline is what the pinned Zig's assembler writes, and only a doubleword skips it" {
    // `zig cc -target aarch64-linux-musl -c` of `ldr x16, .+8; br x16; .quad 0x1122334455667788`.
    var bytes: [16]u8 = undefined;
    trampoline.write(&bytes, 0x1122334455667788);
    try std.testing.expectEqualSlices(u8, &.{ 0x50, 0, 0, 0x58, 0, 0x02, 0x1f, 0xd6, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11 }, &bytes);
    for (std.enums.values(Kind)) |k| try std.testing.expectEqual(k != .abs64, trampoline.through(k.tag()));
    // The memory binding of a thread-local is refused, as hosted code imports functions only.
    var field: [4]u8 = .{ 0, 0, 0, 0x94 };
    try std.testing.expectError(error.Unsupported, apply(&field, 0, .{ .thread_local = .{ .module = 1, .offset = 0 } }, 0, Kind.call26.tag()));
    try apply(&field, 0x1000, .{ .ordinary = 0x1008 }, 0, Kind.call26.tag());
    try std.testing.expectEqual(0x94000002, std.mem.readInt(u32, &field, .little));
}
