//! Records Zig relocation test calls on stdout and instruction vectors on stderr.
//! Run from a scratch directory with the repository's src/ linked as src/.
const std = @import("std");
const x86 = @import("src/native/x86_64/relocate.zig");
const arm = @import("src/native/arm64/relocate.zig");
const a64 = @import("src/native/arm64/encode.zig");
const amd64 = @import("src/native/x86_64/encode.zig");
const image = @import("src/native/image.zig");

const max = std.math.maxInt(u64);
const min_signed = std.math.minInt(i64);
const max_signed = std.math.maxInt(i64);
const sentinel = 0xfeed_face_ccdd_aabb;

const Recorder = struct {
    out: *std.Io.Writer,

    fn file(r: Recorder, comptime isa: enum { x86, arm }, tag: image.Kind, place: u64, binding: x86.FileBinding, addend: i64, initial: u64, width: usize) !void {
        const apply = switch (isa) {
            .x86 => x86.applyFile,
            .arm => arm.applyFile,
        };
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, initial, .little);
        try r.out.print("    check_{t}_file(0x{x}, 0x{x}, ", .{ isa, @backingInt(tag), place });
        switch (binding) {
            .address => |addr| try r.out.print("FileBinding.Address{{ address: 0x{x} }}", .{addr}),
            .thread_offset => |off| try r.out.print("FileBinding.ThreadOffset{{ offset: {d} }}", .{off}),
            .weak_zero => try r.out.writeAll("FileBinding.WeakZero"),
        }
        try r.finish(apply(bytes[0..width], place, binding, addend, tag), addend, initial, width, bytes);
    }

    fn memory(r: Recorder, comptime isa: enum { x86, arm }, tag: image.Kind, place: u64, binding: image.Binding, addend: i64, initial: u64, width: usize) !void {
        const apply = switch (isa) {
            .x86 => x86.apply,
            .arm => arm.apply,
        };
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, initial, .little);
        try r.out.print("    check_{t}_hosted(0x{x}, 0x{x}, ", .{ isa, @backingInt(tag), place });
        switch (binding) {
            .ordinary => |addr| try r.out.print("Binding.Ordinary{{ address: 0x{x} }}", .{addr}),
            .thread_local => |tls| try r.out.print("Binding.ThreadLocal{{ module: 0x{x}, offset: 0x{x} }}", .{ tls.module, tls.offset }),
        }
        try r.finish(apply(bytes[0..width], place, binding, addend, tag), addend, initial, width, bytes);
    }

    fn finish(r: Recorder, result: image.Error!void, addend: i64, initial: u64, width: usize, bytes: [8]u8) !void {
        try r.out.print(", {d}, 0x{x}, {d}, ", .{ addend, initial, width });
        if (result) |_| {
            try r.out.print("0x{x})\n", .{std.mem.readInt(u64, &bytes, .little)});
        } else |err| switch (err) {
            error.Unsupported => try r.out.writeAll("null)\n"),
            else => return err,
        }
    }
};

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.Writer.initStreaming(.stdout(), init.io, &buffer);
    const r: Recorder = .{ .out = &out.interface };
    try r.out.writeAll("// Recorded by tools/selfhost/record_target_vectors.zig.\n\ntest \"relocation field vectors recorded from Zig\" {\n");
    try recordX86(r);
    try recordArm(r);
    try r.out.writeAll("}\n");
    try r.out.flush();
    try recordX86Instructions(init.gpa);
    try recordArmInstructions(init.gpa);
    std.debug.print("logical immediate digest: 0x{x}\n", .{logicalDigest()});
}

fn recordX86(r: Recorder) !void {
    const X = x86.Kind;
    try r.memory(.x86, X.rel32.tag(), 0x1001, .{ .ordinary = 0xff8 }, -4, sentinel, 4);
    try r.memory(.x86, X.abs64.tag(), 0x1007, .{ .ordinary = 0x1122334455667780 }, 8, sentinel, 8);
    // Exercise both carry and borrow, including cancellation after crossing 2^64.
    try r.memory(.x86, X.rel32.tag(), max, .{ .ordinary = max }, 0x7fff_ffff, sentinel, 4);
    try r.memory(.x86, X.rel32.tag(), max, .{ .ordinary = max }, 0x8000_0000, sentinel, 4);
    try r.memory(.x86, X.rel32.tag(), 0, .{ .ordinary = 0 }, -0x8000_0000, sentinel, 4);
    try r.memory(.x86, X.rel32.tag(), 0, .{ .ordinary = 0 }, -0x8000_0001, sentinel, 4);
    try r.memory(.x86, X.rel32.tag(), max, .{ .ordinary = 0 }, min_signed, sentinel, 4);
    try r.memory(.x86, X.rel32.tag(), 1, .{ .ordinary = 2 }, 0, sentinel, 3);
    try r.memory(.x86, X.abs64.tag(), 0, .{ .ordinary = 0 }, -1, sentinel, 8);
    try r.memory(.x86, X.abs64.tag(), 0, .{ .ordinary = max }, 1, sentinel, 8);
    try r.memory(.x86, X.abs64.tag(), 0, .{ .ordinary = max }, max_signed, sentinel, 8);
    try r.memory(.x86, X.abs64.tag(), 0, .{ .ordinary = 1 << 63 }, min_signed, sentinel, 8);
    try r.memory(.x86, X.abs64.tag(), 0, .{ .ordinary = max }, 0, sentinel, 8);
    try r.memory(.x86, X.abs64.tag(), 0, .{ .ordinary = max }, 0, sentinel, 7);
    const tls: image.Binding = .{ .thread_local = .{ .module = 0x1234, .offset = 88 } };
    try r.memory(.x86, X.tls_module64.tag(), 0, tls, 0, sentinel, 8);
    try r.memory(.x86, X.tls_module64.tag(), 0, tls, 1, sentinel, 8);
    try r.memory(.x86, X.tls_offset64.tag(), 0, tls, 3, sentinel, 8);
    try r.memory(.x86, X.tls_offset64.tag(), 0, tls, min_signed, sentinel, 8);
    for ([_]i64{ 1, 2 }) |addend|
        try r.memory(.x86, X.tls_offset64.tag(), 0, .{ .thread_local = .{ .module = 1, .offset = max - 1 } }, addend, sentinel, 8);
    try r.memory(.x86, X.tls_offset64.tag(), 0, .{ .ordinary = 0 }, 0, sentinel, 8);
    try r.file(.x86, X.abs32.tag(), 0, .{ .address = 0xffff_fffe }, 1, sentinel, 4);
    try r.file(.x86, X.abs32.tag(), 0, .{ .address = 0xffff_fffe }, 2, sentinel, 4);
    try r.file(.x86, X.abs32.tag(), 0, .weak_zero, -1, sentinel, 4);
    try r.file(.x86, X.abs32_signed.tag(), 0, .weak_zero, -4, sentinel, 4);
    try r.file(.x86, X.abs32_signed.tag(), 0, .{ .address = max }, 0, sentinel, 4);
    try r.file(.x86, X.abs32_signed.tag(), 0, .{ .address = max }, 1, sentinel, 4);
    try r.file(.x86, X.abs32_signed.tag(), 0, .{ .address = 0x7fff_ffff }, 1, sentinel, 4);
    try r.file(.x86, X.rel32.tag(), 0x1000, .{ .address = 0xffc }, -4, sentinel, 4);
    try r.file(.x86, X.rel32.tag(), 0, .{ .address = 0x8000_0000 }, 0, sentinel, 4);
    try r.file(.x86, X.rel32.tag(), 0x8000_0000, .weak_zero, -1, sentinel, 4);
    try r.file(.x86, X.rel32.tag(), 0, .{ .address = max }, 0, sentinel, 4);
    try r.file(.x86, X.abs64.tag(), 0, .weak_zero, min_signed, sentinel, 8);
    try r.file(.x86, X.abs64.tag(), 0, .{ .address = max }, max_signed, sentinel, 8);
    try r.file(.x86, X.thread_pointer32.tag(), 0x401234, .{ .thread_offset = -16 }, 3, sentinel, 4);
    try r.file(.x86, X.thread_pointer32.tag(), 0, .{ .address = 0 }, 0, sentinel, 4);
    try r.file(.x86, X.thread_pointer32.tag(), 0, .{ .thread_offset = -0x8000_0000 }, -1, sentinel, 4);
    try r.file(.x86, X.thread_pointer32.tag(), 0, .{ .thread_offset = min_signed }, min_signed, sentinel, 4);
    try r.file(.x86, X.thread_pointer32.tag(), 0, .{ .thread_offset = max_signed }, max_signed, sentinel, 4);
    for ([_]X{ .tls_module64, .tls_offset64, .plt32, .got_pc32 }) |k| try r.file(.x86, k.tag(), 0, .weak_zero, 0, sentinel, 8);
}

fn recordArm(r: Recorder) !void {
    const A = arm.Kind;
    const d: x86.FileBinding = .{ .address = 0x412340 };
    const cases = [_]struct { A, x86.FileBinding, i64, u32 }{
        .{ .call26, .{ .address = 0x400ff8 }, 0, 0x94000000 },
        .{ .call26, .{ .address = 0x400ff8 }, 0, 0x14000000 },
        .{ .condbr19, .{ .address = 0x1010244 }, 4, 0x54000000 },
        .{ .tstbr14, .{ .address = 0x1010244 }, 0, 0x36180000 },
        .{ .adr_prel_pg_hi21, d, 5, 0x90000000 },
        .{ .adr_prel_pg_hi21_nc, d, 5, 0x90000000 },
        .{ .add_abs_lo12_nc, d, 5, 0x91000000 },
        .{ .ldst8_abs_lo12_nc, d, 1, 0x39400001 },
        .{ .ldst16_abs_lo12_nc, d, 2, 0x79400001 },
        .{ .ldst32_abs_lo12_nc, d, 4, 0xb9400001 },
        .{ .ldst64_abs_lo12_nc, d, 8, 0xf9400001 },
        .{ .ldst128_abs_lo12_nc, d, 16, 0x3dc00001 },
        .{ .tlsle_add_tprel_hi12, .{ .thread_offset = 40 }, 0, 0x91400000 },
        .{ .tlsle_add_tprel_lo12_nc, .{ .thread_offset = 40 }, 0, 0x91000000 },
    };
    for (cases, 0..) |c, i| try r.file(.arm, c[0].tag(), 0x1010200 + 4 * i, c[1], c[2], c[3], 4);
    try r.file(.arm, A.abs64.tag(), 0x1030250, d, 1, sentinel, 8);
    try r.file(.arm, A.abs32.tag(), 0x1030258, d, 1, sentinel, 4);
    try r.file(.arm, A.prel32.tag(), 0x103025c, d, 0, sentinel, 4);
    try r.file(.arm, A.prel64.tag(), 0x1030260, d, 0, sentinel, 8);
    for ([_]struct { A, i64, u32 }{
        .{ .call26, 1 << 27, 0x94000000 },
        .{ .condbr19, 1 << 20, 0x54000001 },
        .{ .tstbr14, 1 << 15, 0x36180007 },
    }) |c| {
        const bound = c[1];
        for ([_]i64{ -bound - 4, -bound, bound - 4, bound, 2 }) |delta|
            try r.file(.arm, c[0].tag(), max, .{ .address = max }, delta, c[2], 4);
    }
    for ([_]A{ .adr_prel_pg_hi21, .adr_prel_pg_hi21_nc }) |k| {
        for ([_]i64{ -(1 << 32) - 1, -(1 << 32), (1 << 32) - 1, 1 << 32, max_signed, min_signed }) |delta|
            try r.file(.arm, k.tag(), 0, .weak_zero, delta, 0x90000001, 4);
        try r.file(.arm, k.tag(), max, .{ .address = max }, 1, 0x90000001, 4);
        try r.file(.arm, k.tag(), max, .weak_zero, min_signed, 0x90000001, 4);
    }
    for ([_]struct { A, u64, u32 }{
        .{ .ldst16_abs_lo12_nc, 1, 0x79400001 },
        .{ .ldst32_abs_lo12_nc, 2, 0xb9400001 },
        .{ .ldst64_abs_lo12_nc, 4, 0xf9400043 },
        .{ .ldst128_abs_lo12_nc, 8, 0x3dc00001 },
    }) |c| try r.file(.arm, c[0].tag(), 0, .{ .address = 0x1000 + c[1] }, 0, c[2], 4);
    try r.file(.arm, A.ldst128_abs_lo12_nc.tag(), 0, .weak_zero, -16, 0x3dc00001, 4);
    try r.file(.arm, A.add_abs_lo12_nc.tag(), 0x101015c, .{ .address = 0x102016c }, 0, arm.relaxGotLoad(0xf9400043).?, 4);
    try r.file(.arm, A.abs32.tag(), 0, .weak_zero, -0x8000_0000, sentinel, 4);
    try r.file(.arm, A.abs32.tag(), 0, .weak_zero, -0x8000_0001, sentinel, 4);
    try r.file(.arm, A.abs32.tag(), 0, .{ .address = 0xffff_ffff }, 0, sentinel, 4);
    try r.file(.arm, A.abs32.tag(), 0, .{ .address = 1 << 32 }, 0, sentinel, 4);
    try r.file(.arm, A.prel32.tag(), max, .weak_zero, min_signed, sentinel, 4);
    try r.file(.arm, A.prel32.tag(), max, .{ .address = max }, 7, sentinel, 4);
    // PREL32 accepts the union of the signed and unsigned 32-bit ranges.
    for ([_]i64{ -0x8000_0001, -0x8000_0000, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x1_0000_0000 }) |delta|
        try r.file(.arm, A.prel32.tag(), max, .{ .address = max }, delta, sentinel, 4);
    try r.file(.arm, A.prel64.tag(), max, .weak_zero, min_signed, sentinel, 8);
    try r.file(.arm, A.prel64.tag(), 0, .{ .address = max }, max_signed, sentinel, 8);
    try r.file(.arm, A.abs64.tag(), 0, .weak_zero, min_signed, sentinel, 8);
    try r.file(.arm, A.abs64.tag(), 0, .{ .address = max }, max_signed, sentinel, 8);
    try r.file(.arm, A.abs64.tag(), 0, .{ .address = max }, 0, sentinel, 7);
    try r.file(.arm, A.tlsle_add_tprel_hi12.tag(), 0, .{ .thread_offset = 1 << 24 }, 0, 0x91400000, 4);
    try r.file(.arm, A.tlsle_add_tprel_hi12.tag(), 0, .{ .thread_offset = (1 << 24) - 1 }, 0, 0x91400000, 4);
    try r.file(.arm, A.tlsle_add_tprel_hi12.tag(), 0, .{ .thread_offset = min_signed }, min_signed, 0x91400000, 4);
    try r.file(.arm, A.tlsle_add_tprel_lo12_nc.tag(), 0, .{ .thread_offset = min_signed }, min_signed + 1, 0x91000000, 4);
    try r.file(.arm, A.tlsle_add_tprel_lo12_nc.tag(), 0, .{ .address = 0 }, 0, 0x91000000, 4);
    try r.file(.arm, A.add_abs_lo12_nc.tag(), 0, .{ .thread_offset = 0 }, 0, 0x91000000, 4);
    for ([_]A{ .got_load_page21, .got_load_pageoff12, .tlvp_load_page21, .tlvp_load_pageoff12 }) |k| try r.file(.arm, k.tag(), 0, .weak_zero, 0, sentinel, 4);
    try r.memory(.arm, A.call26.tag(), 0, .{ .thread_local = .{ .module = 1, .offset = 0 } }, 0, 0x94000000, 4);
    try r.memory(.arm, A.call26.tag(), 0x1000, .{ .ordinary = 0x1008 }, 0, 0x94000000, 4);
}

fn x86Bytes(label: []const u8, bytes: []const u8) void {
    std.debug.print("{s}: \"", .{label});
    for (bytes) |byte| std.debug.print("\\x{X:0>2}", .{byte});
    std.debug.print("\"\n", .{});
}

fn finishX86(e: *amd64.Encoder, label: []const u8) void {
    x86Bytes(label, e.code.items);
    e.code.clearRetainingCapacity();
}

fn recordX86Instructions(gpa: std.mem.Allocator) !void {
    var e: amd64.Encoder = .{ .a = gpa };
    defer e.code.deinit(gpa);

    const lea = try e.ripAddress(.r10, false);
    const got = try e.ripAddress(.rax, true);
    const movss = try e.floatRip(.single, .x2, true);
    const movsd = try e.floatRip(.double, .x11, true);
    const ucomiss = try e.floatRip(.single, .x12, false);
    const ucomisd = try e.floatRip(.double, .x3, false);
    std.debug.print("RIP fields: {d}, {d}, {d}, {d}, {d}, {d}\n", .{ lea, got, movss, movsd, ucomiss, ucomisd });
    finishX86(&e, "RIP references");

    const call = try e.relative(&.{0xe8});
    const jump = try e.relative(&.{0xe9});
    try e.callRegister(.rax);
    try e.callRegister(.r11);
    try e.jumpRegister(.rdx);
    try e.jumpRegister(.r12);
    std.debug.print("direct fields: {d}, {d}\n", .{ call, jump });
    finishX86(&e, "direct and indirect transfers");

    try e.bitTest(.r12, .r9);
    try e.cmov(.below_equal, .r14, .rax);
    try e.exchange(.rax, .r12);
    try e.exchange(.r9, .r13);
    try e.mov(.r10, .r10);
    try e.mov(.r10, .r13);
    try e.trap();
    finishX86(&e, "register operations and trap");

    try e.aluMem(.sub, .rsi, .{ .base = .r13, .index = .r9, .shift = 2 }, 8);
    try e.aluMem(.cmp, .r11, .{ .base = .rbp, .disp = 128 }, 16);
    try e.aluToMem(.bit_xor, .r9, .{ .base = .r12, .disp = -128 }, 64);
    try e.aluToMem(.add, .rdi, .{ .base = .rbp }, 8);
    try e.aluMemImm(.cmp, .{ .base = .r12 }, 16, 0x8000);
    try e.aluMemImm(.add, .{ .base = .r13, .disp = -8 }, 64, -128);
    try e.aluMemImm(.sub, .{ .base = .rdi }, 8, 0x123);
    try e.mulImm(.r10, .r9, -128);
    try e.mulImm(.rcx, .r12, 128);
    finishX86(&e, "folded ALU and immediate IMUL");

    try e.memory(true, .r8, .r13, 0);
    try e.memory(false, .rax, .rsp, 24);
    try e.floatMem(true, .single, .x0, .rax, 0);
    try e.floatMem(false, .double, .x13, .r12, -8);
    try e.vectorMem(true, .x14, .r13, 0);
    try e.vectorMem(false, .x2, .rsp, 128);
    finishX86(&e, "scalar and vector memory moves");

    try e.floatCopy(.x8, .x8);
    try e.floatCopy(.x9, .x10);
    try e.floatXor(.x3, .x11);
    try e.floatAlu(.single, .sqrt, .x8, .x0);
    try e.floatAlu(.double, .sqrt, .x1, .x12);
    try e.x87Frame(true, -32);
    try e.x87Memory(false, .r12, 128);
    finishX86(&e, "SSE and x87");

    const tls_load = try e.threadWord(true, .r9);
    const tls_store = try e.threadWord(false, .rax);
    std.debug.print("TLS fields: {d}, {d}\n", .{ tls_load, tls_store });
    finishX86(&e, "TLS thread words");

    try e.reserveFrame(0);
    try e.reserveFrame(32);
    try e.probeStack();
    try e.reserveFrame(4096);
    finishX86(&e, "stack reservation and probe");

    var pad: [23]u8 = undefined;
    for (0..11) |n| {
        amd64.Encoder.nops(pad[0..n]);
        x86Bytes("NOP", pad[0..n]);
    }
    amd64.Encoder.nops(&pad);
    x86Bytes("NOP", &pad);

    // Translate both positions down by 2^31 - 4 so only the field needs storage.
    for ([_]i128{ -0x7fff_fffc, -0x7fff_fffd }) |target| {
        var field = [4]u8{ 0x78, 0x56, 0x34, 0x12 };
        const result = amd64.Encoder.patchRelative(&field, 0, target);
        std.debug.print("rel32 {any}: 0x{x}\n", .{ result, std.mem.readInt(u32, &field, .little) });
    }
}

fn finishArm(e: *a64.Encoder, label: []const u8) void {
    std.debug.print("{s}:", .{label});
    var at: usize = 0;
    while (at < e.at()) : (at += 4) {
        std.debug.print(" 0x{x:0>8}", .{std.mem.readInt(u32, e.code.items[at..][0..4], .little)});
    }
    std.debug.print("\n", .{});
    e.code.clearRetainingCapacity();
}

fn recordArmInstructions(gpa: std.mem.Allocator) !void {
    var e: a64.Encoder = .{ .a = gpa };
    defer e.code.deinit(gpa);

    try e.here(.x16);
    const at = try e.branchIf(.eq);
    try e.here(.x9);
    try e.patchHere(at);
    std.debug.print("patch_here field: {d}\n", .{at});
    finishArm(&e, "switch anchors and local patch");

    try e.memoryScaled(.load_signed, .b2, .x9, .sp, 4095);
    try e.memoryScaled(.store, .b8, .x3, .x5, 0);
    try e.memoryUnscaled(.load_signed, .b4, .x20, .x11, -256);
    try e.memoryUnscaled(.store, .b1, .x7, .sp, 255);
    finishArm(&e, "explicit scaled and unscaled memory");

    try e.vectorMemory(true, .q, 29, .sp, 65536);
    try e.vectorMemory(false, .d, 15, .x5, -257);
    finishArm(&e, "wide vector offsets through x17");

    try e.loadLiteral(.x16, -(1 << 20));
    try e.loadLiteral(.x28, (1 << 20) - 4);
    finishArm(&e, "literal load endpoints");

    // Patch only the word at `from`; the intervening pages carry no instructions.
    const limit = 1 << 27;
    const code = try std.heap.page_allocator.alloc(u8, limit + 8);
    defer std.heap.page_allocator.free(code);
    for ([_]u32{ 0x14000017, 0x94000017 }) |initial| {
        for ([_][2]usize{ .{ limit + 4, 0 }, .{ limit, 0 }, .{ 0, limit - 4 }, .{ 0, limit } }) |ends| {
            const field = code[ends[0]..][0..4];
            std.mem.writeInt(u32, field, initial, .little);
            const result = a64.Encoder.patch(code, ends[0], ends[1]);
            std.debug.print("0x{x} {d} -> {d} {any}: 0x{x}\n", .{ initial, ends[0], ends[1], result, std.mem.readInt(u32, field, .little) });
        }
    }
}

// Stable fold of the canonical fields (or all-ones for a refusal) for every
// encodable bitmask and its one-bit neighbours, in element/run/rotation order.
fn logicalDigest() u64 {
    var hash: u64 = 0xcbf29ce484222325;
    var size: u7 = 2;
    while (size <= 64) : (size *= 2) {
        const mask = @as(u64, max) >> @as(u6, @intCast(64 - size));
        for (1..size) |ones| for (0..size) |rotation| {
            const run = (@as(u64, 1) << @intCast(ones)) - 1;
            const element = if (rotation == 0) run else ((run >> @intCast(rotation)) | (run << @intCast(size - rotation))) & mask;
            var value: u64 = 0;
            var at: u7 = 0;
            while (at < 64) : (at += size) value |= element << @intCast(at);
            hash = foldMask(hash, value);
            for (0..64) |bit| hash = foldMask(hash, value ^ (@as(u64, 1) << @intCast(bit)));
        };
        if (size == 64) break;
    }
    return hash;
}

fn foldMask(hash: u64, value: u64) u64 {
    const field: u64 = if (a64.bitmask(value)) |v| v else max;
    return (hash ^ field) *% 0x100000001b3;
}
