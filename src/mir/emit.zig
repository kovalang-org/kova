//! Lay out x86-64 frames and encode machine instructions and allocation edits.
const std = @import("std");
const G = @import("../core/graph.zig");
const M = @import("mir.zig");
const abi = @import("../core/abi.zig");
const A = @import("allocate.zig");
const L = @import("liveness.zig");
const Policy = @import("../core/code_policy.zig");
const Frame = @import("frame.zig");
const JumpTables = @import("jump_table.zig");
const PcTable = @import("pc_table.zig");
const image = @import("../native/image.zig");
const enc = @import("../native/x86_64/encode.zig");
const X = @import("x86_64_env.zig");
const sysv = @import("../native/x86_64/sysv.zig");
const Kind = @import("../native/x86_64/relocate.zig").Kind;
const runtime = @import("../native/symbols.zig").runtime;
const Reg = enc.Reg;
const report = @import("spill_report.zig");
const code_alignment: std.mem.Alignment = .@"16";
const loop_alignment = code_alignment;
const max_larger_loop_padding = 7;
/// The instruction fetch line: a loop's straight run that fits one is kept
/// inside one, and its body starts on one.
const fetch_line: std.mem.Alignment = .@"64";

const Bindings = @import("../core/bindings.zig").Set;
const Constant = @import("../core/constant.zig");

pub fn fragment(out: std.mem.Allocator, m: *const M.Func, name: image.Name, bindings: Bindings, constants: *Constant.Pool, mode: A.Mode) !image.Fragment {
    const a = m.a;
    const slot_offsets = try a.alloc(i32, m.slots.len);
    const protected = for (m.slots) |s| {
        if (m.inSlab(s)) break true;
    } else false;
    const reserved = if (protected) X.r15.bit() else 0;
    const p = try A.allocate(m, reserved, mode);
    const tape = @import("../core/mir_tape.zig");
    if (comptime tape.enabled) if (tape.active) |trace| trace.body(m, reserved, mode, p);
    if (@import("builtin").mode == .debug or @import("build_options").verify_lowered) {
        // A retreat is full mode failing on its own assignment: a bug, which a
        // release compiler survives in fast mode and a checked one reports.
        if (p.outcome == .retreat) std.debug.panic("internal compiler error: core allocation in {s}:{s}: full mode retreated", .{ name.scope, name.spelling });
        A.check(m, p) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.debug.panic("internal compiler error: core allocation in {s}:{s}: {s}", .{ name.scope, name.spelling, @errorName(err) }),
        };
    }
    // Fixed area below the saved registers: ASan r15 in its reserved save slot, argument saves at -48..-88,
    // then floating argument saves below that area.
    var size: i32 = if (protected) 96 else 40;
    const sse_save_base = size;
    if (protected) size += @as(i32, m.sse_inputs) * 8;
    // SysV starts a frame at a multiple of 16. A slot or outgoing C record
    // aligned past that realigns the frame base; a word below the fixed area
    // keeps the caller's frame for stack parameters and the return. The
    // frame's size keeps the outgoing area aligned below the base.
    var alignment: u64 = m.outgoing_alignment;
    var slab_alignment: u64 = sysv.stack_alignment;
    for (m.slots) |s| {
        if (m.inSlab(s)) slab_alignment = @max(slab_alignment, s.alignment) else alignment = @max(alignment, s.alignment);
    }
    // A body C calls realigns at 16 too: some C callers only guarantee a word.
    const caller_frame: ?i32 = if (alignment > sysv.stack_alignment or m.c_entry) blk: {
        size += 8;
        break :blk -size;
    } else null;
    // Lay out in u64: each layout fits a disp32, but a frame or slab adds
    // them up. Past the encoding, stop before an offset can wrap.
    const layout = Frame.layout(m, p, @intCast(size), mode) catch |err| switch (err) {
        error.OutsideExtent => std.debug.panic("internal compiler error: core frame layout in {s}:{s}: a bounded home is used outside its extent", .{ name.scope, name.spelling }),
        else => |e| return e,
    };
    const slab = layout.slab;
    _ = try Frame.offset(slab);
    size = try Frame.offset(std.mem.alignForward(u64, layout.spill_base + @as(u64, layout.spill_count) * 8 + m.outgoing, m.outgoing_alignment));
    // A position is below rbp, at the area's top; a slab slot above r15, at the slab's base.
    for (m.slots, layout.positions, slot_offsets) |s, at, *off| off.* = if (m.inSlab(s)) try Frame.offset(at) else -(try Frame.offset(at));
    const desc: Frame.Desc = .{ .size = @intCast(size), .cfa = 16, .saves = try saves(a, p.written) };
    var e: Emit = .{ .e = .{ .a = a }, .m = m, .constants = constants, .slot_offsets = slot_offsets, .spill_base = @intCast(layout.spill_base), .pic = bindings.pic, .pc = .{ .on = m.trace == .linked } };
    // Loop depths weigh the report's blocks; fast mode computes none of its own.
    const depth: []const u8 = if (report.active == null) &.{} else if (p.depth.len != 0) p.depth else try L.depths(a, m);
    if (report.active != null) e.report_body = .{ .mode = @tagName(p.outcome) };
    try e.symbols.append(a, undefined);
    // A release body that touches no stack, saves nothing and calls nothing
    // but a panic needs no frame on its common path, as Go's and Clang's
    // non-leaf frame-pointer rules leave a leaf: a panic path makes the frame
    // before its call, so the chain a trace walks is the same.
    const frameless = mode == .full and !protected and caller_frame == null and m.sanitize == .none and m.trace == .none and
        m.slots.len == 0 and layout.spill_count == 0 and m.outgoing == 0 and desc.saves.len == 0 and m.leaf();
    if (frameless) {} else if (caller_frame) |off| try sysv.enterRealigned(&e.e, size, alignment, off) else try sysv.enter(&e.e, size);
    for (desc.saves) |save| try e.e.frame(false, X.gpr(save.reg), save.offset);
    // The frame setup leaves the caller's PC at [RBP+8], realigned or not.
    if (m.sanitize == .thread) try e.threadHook("kova_tsan_enter", true);
    if (protected) {
        try e.e.frame(false, .r15, -40);
        try e.saveInputs(false, sse_save_base, m.sse_inputs);
        try e.e.imm(.rdi, slab);
        try e.e.imm(.rsi, slab_alignment);
        try e.call(runtime("kova_asan_frame_enter"), e.pic);
        try e.e.mov(.r15, .rax);
        try e.saveInputs(true, sse_save_base, m.sse_inputs);
    }
    const addresses = try a.alloc(usize, m.insts.items.len);
    var report_start = e.e.code.items.len;
    var report_block = m.insts.items[0].block;
    for (m.insts.items, p.points, addresses, 0..) |i, point, *address, instruction_index| {
        const next_index: u32 = @intCast(instruction_index + 1);
        if (e.report_body != null and report_block != i.block) {
            try e.report_body.?.block(a, @backingInt(report_block), report_start, e.e.code.items.len, Policy.weight(depth[@backingInt(report_block)]));
            report_start = e.e.code.items.len;
            report_block = i.block;
        }
        address.* = e.e.code.items.len;
        if (!point.emits(i)) {
            try e.edits(layout.edits, point.after);
            continue;
        }
        try e.edits(layout.edits, point.before);
        // A jump's argument transfer is its own after-edits, emitted before it.
        if (i.op == .jump) try e.edits(layout.edits, point.after);
        e.e.write_mask = i.clobbers | if (point.def) |d| d.bit() else 0;
        const dst = point.def orelse X.rax;
        const src = p.uses[i.src.start..][0..i.src.len];
        switch (i.op) {
            // A stack parameter is read into a GPR, a float's bits too (selection
            // moves them across), at its own size and widened by its sign: the rest of
            // its slot is the caller's to leave undefined.
            .stack_parameter => |offset| {
                const ty = m.types.items[@backingInt(i.dst.?.value)];
                const base: enc.Reg = if (caller_frame) |off| base: {
                    try e.e.frame(true, X.gpr(dst), off);
                    break :base X.gpr(dst);
                } else .rbp;
                const disp = 16 + @as(i32, @intCast(offset));
                if (ty.bytes() == 8)
                    try e.e.memory(true, X.gpr(dst), base, disp)
                else
                    try e.e.laneMem(true, X.gpr(dst), base, disp, ty.bytes() * 8, signed(ty));
            },
            .stack_record => |offset| if (caller_frame) |off| {
                try e.e.frame(true, X.gpr(dst), off);
                try e.e.lea(X.gpr(dst), X.gpr(dst), 16 + @as(i32, @intCast(offset)));
            } else try e.e.lea(X.gpr(dst), .rbp, 16 + @as(i32, @intCast(offset))),
            .stack_arg => |arg| if (X.isXmm(src[0]))
                try e.e.floatMem(false, .double, X.xmm(src[0]), .rsp, @intCast(arg.offset))
            else
                try e.e.memory(false, X.gpr(src[0]), .rsp, @intCast(arg.offset)),
            .stack_copy => |copy| {
                // Exactly the record's bytes are read; the eightbyte's rest is padding.
                var off: u32 = 0;
                while (off < copy.bytes) {
                    const left = copy.bytes - off;
                    const width: u8 = if (left >= 8) 8 else if (left >= 4) 4 else if (left >= 2) 2 else 1;
                    try e.e.laneMem(true, .rax, X.gpr(src[0]), @intCast(off), width * 8, false);
                    try e.e.laneMem(false, .rax, .rsp, @intCast(copy.offset + off), width * 8, false);
                    off += width;
                }
            },
            .copy => |bytes| {
                std.debug.assert(bytes % 16 == 0);
                for (0..2) |pass| for (0..bytes / 16) |k| {
                    const off: i32 = @intCast(k * 16);
                    const x: enc.Xmm = @fromBackingInt(@intCast(k));
                    try e.e.vectorMem(pass == 0, x, if (pass == 0) X.gpr(src[1]) else X.gpr(src[0]), off);
                };
            },
            // One zeroed XMM register, stored 16 bytes at a time or, under 16, a word at a
            // time; a shorter last part by a store that ends at the last byte.
            .zero => |bytes| {
                const x0: enc.Xmm = @fromBackingInt(0);
                try e.e.floatXor(x0, x0);
                const width: u32 = if (bytes >= 16) 16 else 8;
                var off: u32 = 0;
                while (off < bytes) : (off += width) {
                    const at: i32 = @intCast(@min(off, bytes - width));
                    if (width == 16) try e.e.vectorMem(false, x0, X.gpr(src[0]), at) else try e.e.floatMem(false, .double, x0, X.gpr(src[0]), at);
                }
            },
            .div => |d| try e.divide(d),
            // A rotate is of its type's width: the bits above it would rotate in.
            .shift => |shift| if (shift.rotates())
                try e.e.shiftWidth(X.shift(shift), .rax, m.types.items[@backingInt(i.dst.?.value)].int.bits, null)
            else
                try e.e.shift(X.shift(shift), .rax),
            .shift_imm => |shift| {
                try e.e.mov(X.gpr(dst), X.gpr(src[0]));
                if (shift.op.rotates())
                    try e.e.shiftWidth(X.shift(shift.op), X.gpr(dst), m.types.items[@backingInt(i.dst.?.value)].int.bits, shift.count)
                else
                    try e.e.shiftImm(X.shift(shift.op), X.gpr(dst), shift.count);
            },
            .exit_nonzero => |f| {
                try e.e.alu(.test_, X.gpr(src[0]), X.gpr(src[0]));
                try e.jump(f, .equal);
            },
            .exit_conversion => |c| try e.conversionExit(c),
            .exit_limit => |f| {
                if (std.math.cast(i32, f.bound)) |bound| {
                    try e.e.aluImm(.cmp, X.gpr(src[0]), bound);
                } else {
                    try e.e.imm(.rcx, f.bound);
                    try e.e.alu(.cmp, .rax, .rcx);
                }
                try e.jump(f.failure, .above);
            },
            .parameter, .call_part => {},
            .imm, .address => try e.materialize(i.op, dst, m.types.items[@backingInt(i.dst.?.value)]),
            .lifetime => |life| if (!m.slots[@backingInt(life.slot)].bounded) {
                const s = m.slots[@backingInt(life.slot)];
                try e.e.lea(.rdi, .r15, slot_offsets[@backingInt(life.slot)]);
                try e.e.imm(.rsi, std.mem.alignForward(u32, @max(1, s.size), 8));
                try e.e.imm(.rdx, @intFromBool(life.live));
                try e.call(runtime("kova_asan_lifetime"), e.pic);
            },
            .sanitizer_access => |access| {
                if (access.size) |n| try e.e.imm(.rsi, n);
                const hook: [2][:0]const u8 = switch (m.sanitize) {
                    .none => unreachable,
                    .address => .{ "kova_asan_read", "kova_asan_write" },
                    .thread => .{ "kova_tsan_read", "kova_tsan_write" },
                };
                try e.call(runtime(hook[@intFromBool(access.write)]), e.pic);
            },
            // `Address.lea_shift` keeps x86-64's to a scale.
            .lea => |shift| try e.e.leaAddress(X.gpr(dst), .{ .base = X.gpr(src[0]), .index = X.gpr(src[1]), .shift = @intCast(shift) }),
            .lea_disp => |disp| if (disp == 0) try e.e.mov(X.gpr(dst), X.gpr(src[0])) else try e.e.lea(X.gpr(dst), X.gpr(src[0]), disp),
            .alu_shifted => unreachable, // `Rules.shifted_operands` is arm64's
            .load, .store => |mem| access: {
                const load = i.op == .load;
                const operands = M.memoryOperands(i.op, src);
                const addr = e.operandAddress(mem, operands.address);
                const reg = if (load) dst else if (operands.value) |v| v.* else
                    // A constant the instruction writes (`Rules.store_immediate`).
                    break :access try e.e.storeImm(addr, mem.ty.bytes() * 8, mem.imm);
                if (X.isXmm(reg)) try e.e.floatAddress(load, floatWidth(mem.ty), X.xmm(reg), addr) else try e.e.laneAddress(load, X.gpr(reg), addr, mem.ty.bytes() * 8, signed(mem.ty));
            },
            // A bitcast between banks moves the bits across.
            .canonical => |ty| if (X.isXmm(dst) and X.isXmm(src[0]))
                try e.e.floatCopy(X.xmm(dst), X.xmm(src[0]))
            else if (X.isXmm(dst))
                try e.e.floatMove(floatWidth(ty), X.xmm(dst), X.gpr(src[0]), .into_xmm)
            else if (X.isXmm(src[0]))
                try e.e.floatMove(floatWidth(m.types.items[@backingInt(m.uses(i)[0].value)]), X.xmm(src[0]), X.gpr(dst), .out_of_xmm)
            else
                try e.e.mov(X.gpr(dst), X.gpr(src[0])),
            .alu => |op| {
                try e.e.mov(X.gpr(dst), X.gpr(src[0]));
                try e.e.aluLane(X.alu(op), X.gpr(dst), X.gpr(src[1]), laneBits(m, i));
            },
            .alu_mem => |op| {
                try e.e.mov(X.gpr(dst), X.gpr(src[0]));
                const mem = m.memories.items[op.mem];
                try e.e.aluMem(X.alu(op.op), X.gpr(dst), e.operandAddress(mem, src[1..]), mem.ty.bytes() * 8);
            },
            .alu_rmw => |x| {
                const mem = m.memories.items[x.mem];
                const bits: u8 = @intCast(mem.ty.bytes() * 8);
                if (x.imm) |k|
                    try e.e.aluMemImm(X.alu(x.op), e.operandAddress(mem, src), bits, k)
                else
                    try e.e.aluToMem(X.alu(x.op), X.gpr(src[0]), e.operandAddress(mem, src[1..]), bits);
            },
            .alu_imm => |op| {
                try e.e.mov(X.gpr(dst), X.gpr(src[0]));
                // x86-64's rules give only a sign-extended imm32.
                try e.e.aluImmLane(X.alu(op.op), X.gpr(dst), @intCast(op.value), laneBits(m, i));
            },
            .mul => {
                try e.e.mov(X.gpr(dst), X.gpr(src[0]));
                try e.e.mulLane(X.gpr(dst), X.gpr(src[1]), laneBits(m, i));
            },
            // A power of two in the register it multiplies is a shift: a cycle, not three.
            .mul_imm => |imm| if (dst == src[0] and imm > 0 and std.math.isPowerOfTwo(imm))
                try e.e.shiftImm(.left, X.gpr(dst), @ctz(@as(u32, @intCast(imm))))
            else
                try e.e.mulImm(X.gpr(dst), X.gpr(src[0]), imm),
            .float_const => |bits| if (bits == 0)
                try e.e.floatXor(X.xmm(dst), X.xmm(dst))
            else {
                const width = floatWidth(m.types.items[@backingInt(i.dst.?.value)]);
                try e.floatLiteral(width, bits, X.xmm(dst), true);
            },
            .float_sqrt => |width| try e.e.floatAlu(X.floatWidth(width), .sqrt, X.xmm(dst), X.xmm(src[0])),
            .byte_swap => |bits| {
                try e.e.mov(X.gpr(dst), X.gpr(src[0]));
                try e.e.byteSwap(X.gpr(dst), bits == 64);
                if (bits == 16) try e.e.shiftImm(.right, X.gpr(dst), 16);
            },
            .float_alu => |op| {
                try e.e.floatCopy(X.xmm(dst), X.xmm(src[0]));
                try e.e.floatAlu(X.floatWidth(op.width), X.floatOp(op.op), X.xmm(dst), if (src.len == 1) X.xmm(dst) else X.xmm(src[1]));
            },
            .float_compare => |op| try e.floatCompare(op, src),
            .float_convert => |width| try e.e.floatConvert(X.floatWidth(width), X.xmm(dst), X.xmm(src[0])),
            .int_to_float => |op| try e.intToFloat(X.floatWidth(op.width), op.wide, X.xmm(dst)),
            .float_to_int => |op| try e.floatToInt(X.floatWidth(op.width), op.wide),
            .compare => |cmp| {
                if (!cmp.again) try e.compare(cmp, src);
                if (i.dst != null) try e.e.set(X.cond(cmp.cond), X.gpr(dst));
            },
            .set_site => |site| {
                const at = try e.location(X.gpr(dst), site.*);
                e.pc.note(site.*, at);
            },
            .note_site => |site| e.pc.note(site.*, try e.siteText(site.*)),
            .note_access => |site| try e.pc.access(e.e.a, e.e.code.items.len, try e.siteText(site.*)),
            .call => |code| try e.call(switch (code) {
                .entry => |id| bindings.private[@backingInt(id)],
                .closure => |id| bindings.closures[@backingInt(id)],
                .outline => |id| bindings.outlines[@backingInt(id)],
            }, false),
            .data_addr => |data| try e.text(X.gpr(dst), data),
            .static_addr => |data| try e.static(X.gpr(dst), data.*),
            .runtime_call => |rt| try e.call(@import("../core/runtime.zig").name(rt, bindings.hosted), e.pic),
            .hash_seed => try e.hashSeed(X.gpr(dst)),
            .foreign_call => |c| {
                const callee = bindings.imports[@backingInt(c.callee)];
                if (e.pic) {
                    try e.call(callee, true);
                } else {
                    // Shipped std C also runs in hosted images, where the DSO
                    // need not be within rel32 range and there is no system PLT.
                    try e.codeAddress(.r11, callee);
                    try e.e.callRegister(.r11);
                    try e.called();
                }
                if (c.record) |record| try e.storeRecord(record, X.gpr(src[0]));
            },
            .sym_addr => |id| try e.codeAddress(X.gpr(dst), bindings.callbacks[@backingInt(id)]),
            .import_addr => |id| try e.foreignAddress(X.gpr(dst), bindings.imports[@backingInt(id)]),
            .witness_addr => |id| try e.codeAddress(X.gpr(dst), bindings.witnesses[@backingInt(id)]),
            .closure_addr => |id| try e.codeAddress(X.gpr(dst), bindings.closures[@backingInt(id)]),
            .entry_addr => |id| try e.codeAddress(X.gpr(dst), bindings.private[@backingInt(id)]),
            .outline_addr => |id| try e.codeAddress(X.gpr(dst), bindings.outlines[@backingInt(id)]),
            .call_indirect => |c| {
                try e.e.callRegister(.r11);
                try e.called();
                if (c.record) |r| try e.storeRecord(r, X.gpr(src[0]));
            },
            // No zero register: both arms are operands.
            .scalar_select => |s| {
                const cond = s.cond;
                try e.e.mov(X.gpr(dst), X.gpr(src[0]));
                if (cond == null) try e.e.alu(.test_, X.gpr(src[2]), X.gpr(src[2]));
                try e.e.cmov(if (cond) |c| X.cond(c) else .not_equal, X.gpr(dst), X.gpr(src[1]));
            },
            .jump => |b_id| if (m.blocks[@backingInt(b_id)] != next_index) try e.jump(b_id, null),
            .branch => |br| {
                const flags: Emit.Condition = if (br.cmp) |cmp| switch (cmp) {
                    .int => |int| c: {
                        try e.compare(int, src);
                        break :c .{ .cond = X.cond(int.cond) };
                    },
                    .float => |float| try e.floatFlags(float, src),
                } else c: {
                    try e.e.alu(.test_, X.gpr(src[0]), X.gpr(src[0]));
                    break :c .{ .cond = .not_equal };
                };
                const inverted = m.blocks[@backingInt(br.yes)] == next_index;
                try e.jumpOn(if (inverted) br.no else br.yes, flags, inverted);
                if (!inverted and m.blocks[@backingInt(br.no)] != next_index) try e.jump(br.no, null);
            },
            .switch_ => |sw| try e.dispatch(sw, src, next_index),
            .exit_bounds => |b| {
                if (b.mem) |k| {
                    const mem = m.memories.items[k];
                    try e.e.aluMem(.cmp, X.gpr(src[0]), e.operandAddress(mem, src[1..]), @intCast(mem.ty.bytes() * 8));
                } else try e.e.alu(.cmp, X.gpr(src[0]), X.gpr(src[1]));
                try e.jump(b.failure, .above_equal);
            },
            .exit_byte_order => |f| {
                try e.e.aluImm(.cmp, X.gpr(src[0]), f.width);
                try e.jump(f.failure, .not_equal);
            },
            .exit_slice => |s| {
                var next: usize = 1;
                if (s.end) {
                    try e.e.alu(.cmp, X.gpr(src[next]), X.gpr(src[0]));
                    try e.jump(s.failure, if (s.inclusive) .above_equal else .above);
                    next += 1;
                }
                if (s.start) {
                    try e.e.alu(.cmp, X.gpr(src[next]), X.gpr(src[next + 1]));
                    try e.jump(s.failure, .above);
                }
            },
            .exit_alu => |fit| {
                try e.e.mov(X.gpr(dst), X.gpr(src[0]));
                if (fit.op == .mul) {
                    try e.e.mulLane(X.gpr(dst), X.gpr(src[1]), fit.int.bits);
                } else {
                    const op: enc.Alu = if (fit.op == .add) .add else .sub;
                    if (fit.imm) |imm| try e.e.aluImmLane(op, X.gpr(dst), imm, fit.int.bits) else try e.e.aluLane(op, X.gpr(dst), X.gpr(src[1]), fit.int.bits);
                }
                try e.jump(fit.failure, if (fit.int.signed) .overflow else .below);
                // A 32-bit ALU write already zero-extends to 64 bits.
                if (fit.int.bits != 32 or fit.int.signed) try e.e.canonical(X.gpr(dst), fit.int.bits, fit.int.signed);
            },
            .exit_overflow => |fit| try e.overflow(fit),
            .panic => |panic| {
                if (frameless) {
                    e.e.write_mask = enc.unrestricted;
                    try sysv.enter(&e.e, 0);
                }
                switch (panic.reason) {
                    .message => |message| {
                        try e.text(.rdi, message);
                        if (!panic.site.inherited) _ = try e.location(.rsi, panic.site);
                        try e.call(runtime("kova_panic"), e.pic);
                    },
                    .inline_message => |inlined| {
                        try e.text(.rdi, inlined.message);
                        _ = try e.location(.rsi, panic.site);
                        try e.text(.rdx, inlined.name);
                        // The suspended caller's line is that of the inlined call.
                        e.pc.next = try e.location(.rcx, inlined.caller);
                        try e.call(runtime("kova_inline_panic"), e.pic);
                    },
                    .dynamic => {
                        if (!panic.site.inherited) _ = try e.location(.rsi, panic.site);
                        try e.call(runtime("kova_panic"), e.pic);
                    },
                    .index => {
                        if (!panic.site.inherited) _ = try e.location(.rdx, panic.site);
                        try e.call(runtime("kova_index_fail"), e.pic);
                    },
                    .byte_order => |b| {
                        try e.e.imm(.rdi, b.width);
                        if (!panic.site.inherited) _ = try e.location(.rdx, panic.site);
                        try e.call(runtime("kova_endian_length"), e.pic);
                    },
                    .slice => |s| {
                        if (s.start == null) try e.e.imm(.rsi, 0);
                        if (s.end == null) try e.e.imm(.rdx, 0);
                        try e.e.imm(.rcx, s.flags());
                        if (!panic.site.inherited) _ = try e.location(.r8, panic.site);
                        try e.call(runtime("kova_native_slice_fail"), e.pic);
                    },
                }
                try e.e.trap();
            },
            .ret => |record| {
                e.e.write_mask = enc.unrestricted;
                const result: M.Reg = if (src.len == 0) X.rax else src[0];
                if (protected) {
                    try e.frame(false, result, -48);
                    try e.e.mov(.rdi, .r15);
                    try e.call(runtime("kova_asan_frame_leave"), e.pic);
                    try e.frame(true, result, -48);
                    try e.e.frame(true, .r15, -40);
                }
                if (m.sanitize == .thread) try e.threadHook("kova_tsan_exit", false);
                if (record) |r| try e.loadRecord(r, X.gpr(result));
                for (desc.saves) |save| try e.e.frame(true, X.gpr(save.reg), save.offset);
                if (frameless) try e.e.bytes(&.{0xc3}) else if (caller_frame) |off| try sysv.leaveRealigned(&e.e, off) else try sysv.leave(&e.e);
            },
        }
        if (i.dst) |d| if (!X.isXmm(dst) and !canonicalResult(m, i)) {
            const ty = m.types.items[@backingInt(d.value)];
            try e.e.canonical(X.gpr(dst), ty.bytes() * 8, signed(ty));
        };
        e.e.write_mask = enc.unrestricted;
        if (i.op != .jump) try e.edits(layout.edits, point.after);
    }
    if (e.report_body) |*body| try body.block(a, @backingInt(report_block), report_start, e.e.code.items.len, Policy.weight(depth[@backingInt(report_block)]));
    try e.shorten(p.inner_loops, addresses);
    const body_alignment = try e.padLoops(p.inner_loops, addresses);
    try e.tables.patch(e.data.items, m.blocks, addresses);
    for (e.jumps.items) |j| {
        const dest = switch (j.to) {
            .block => |b| addresses[m.blocks[@backingInt(b)].?],
            .offset => |off| off,
        };
        if (j.form == .gone) continue;
        if (j.form == .short) {
            const delta = std.math.cast(i8, @as(i64, @intCast(dest)) - @as(i64, @intCast(j.at + 1))) orelse @panic("core: short branch displacement");
            e.e.code.items[j.at] = @bitCast(delta);
        } else enc.Encoder.patchRelative(e.e.code.items, j.at, dest) catch @panic("core: branch displacement");
    }
    if (e.report_body) |*body| {
        for (0..layout.spill_count) |slot| try body.spill(a, e.spillOffset(@intCast(slot)), 8);
        try body.write(name, e.e.code.items);
    }
    e.symbols.items[0] = .{ .linkage = .{ .global = .{ .name = name, .range = .{ .section = 0, .size = e.e.code.items.len } } } };
    const code: image.Section = .{ .permissions = .code, .alignment = body_alignment, .bytes = try out.dupe(u8, e.e.code.items) };
    const table: ?[]const u8 = if (m.trace != .none) try PcTable.row(out, .{
        .a = a,
        .code_size = e.e.code.items.len,
        .data = &e.data,
        .data_alignment = &e.data_alignment,
        .symbols = &e.symbols,
        .fixups = &e.fixups,
        .rel32 = Kind.rel32.tag(),
    }, &e.pc, m.trace) else null;
    const data: image.Section = .{ .permissions = .read_only, .alignment = .fromByteUnits(e.data_alignment), .bytes = try out.dupe(u8, e.data.items) };
    return .{
        .sections = if (table) |bytes| try out.dupe(image.Section, &.{
            code, data, .{ .permissions = .read_only, .alignment = .@"4", .bytes = bytes, .pc_table = true },
        }) else try out.dupe(image.Section, &.{ code, data }),
        .symbols = try out.dupe(image.Symbol, e.symbols.items),
        .fixups = try out.dupe(image.Fixup, e.fixups.items),
    };
}

/// The width an integer operation writes: a `u32` result in the 32-bit form, which clears
/// the upper half as its canonical form needs (`canonicalResult`); any other in 64 bits.
fn laneBits(m: *const M.Func, i: M.Inst) u8 {
    const ty = m.types.items[@backingInt(i.dst.?.value)];
    return if (ty.bytes() == 4 and !signed(ty)) 32 else 64;
}

/// Whether instruction `i` leaves its result canonical already (`Selection` in machine.md,
/// known extension), so that no extension follows it.
fn canonicalResult(m: *const M.Func, i: M.Inst) bool {
    // The operation first: most say without the type.
    switch (i.op) {
        // Written extended, or read so.
        .imm, .set_site, .compare, .load, .stack_parameter, .exit_overflow, .exit_alu, .byte_swap => return true,
        // A private body's caller and callee keep their values canonical.
        .parameter => return !m.c_entry,
        .call, .call_part => return true,
        // Canonical in, canonical out.
        .scalar_select => return true,
        .alu => |op| if (op == .bit_and or op == .bit_or or op == .bit_xor) return true,
        .alu_imm, .mul, .alu_mem, .shift, .shift_imm, .canonical => {},
        else => return isWord(m, i),
    }
    const ty = m.types.items[@backingInt(i.dst.?.value)];
    const int = switch (ty) {
        .int => |int| int,
        else => return ty.bytes() == 8,
    };
    if (int.bits == 64) return true;
    const unsigned = !int.signed;
    const u32_form = unsigned and int.bits == 32;
    return switch (i.op) {
        .alu => u32_form,
        // An immediate is the literal's own bits, the canonical value of an unsigned one only.
        .alu_imm => |op| (unsigned and (op.op == .bit_and or op.op == .bit_or or op.op == .bit_xor)) or u32_form,
        .mul => u32_form,
        // At the type's width: the bits above an unsigned operand's stay clear; a signed
        // one's are its first operand's, whose sign isn't the result's.
        .alu_mem => unsigned,
        // Bits shifted in as the type's extension, or a 32-bit rotate's write.
        inline .shift, .shift_imm => |sh| switch (if (@TypeOf(sh) == M.Shift) sh else sh.op) {
            .right => unsigned,
            .arithmetic_right => !unsigned,
            .rotate_left, .rotate_right => u32_form,
            .left => false,
        },
        // A conversion that keeps the bits only copies a canonical value.
        .canonical => |to| M.sameBits(m.types.items[@backingInt(m.uses(i)[0].value)], to),
        else => unreachable,
    };
}

/// Whether `i`'s result is a word, which has nothing to extend.
fn isWord(m: *const M.Func, i: M.Inst) bool {
    return m.types.items[@backingInt(i.dst.?.value)].bytes() == 8;
}

fn floatWidth(t: G.Ty) enc.FloatWidth {
    return if (t == .f32) .single else .double;
}

fn signed(t: G.Ty) bool {
    return t == .int and t.int.signed;
}
/// The preserved registers a body writes, each in its fixed word below rbp.
fn saves(a: std.mem.Allocator, written: M.RegSet) ![]const Frame.Desc.Save {
    const preserved = [_]M.Reg{ X.rbx, X.r12, X.r13, X.r14, X.r15 };
    const out = try a.alloc(Frame.Desc.Save, preserved.len);
    var n: usize = 0;
    for (preserved, 1..) |reg, k| if (written & reg.bit() != 0) {
        out[n] = .{ .reg = reg, .offset = -8 * @as(i32, @intCast(k)) };
        n += 1;
    };
    return out[0..n];
}
/// A jump emission writes in its long form and `Emit.shorten` may shorten: to a block, or
/// to an offset in the body's code (a jump inside one instruction's sequence).
const Jump = struct {
    /// The displacement's offset: a rel32 field, or a rel8 one once shortened.
    at: usize,
    to: union(enum) { block: G.Block, offset: usize },
    form: enum { long, short, gone } = .long,
};

const Emit = struct {
    e: enc.Encoder,
    m: *const M.Func,
    constants: *Constant.Pool,
    slot_offsets: []const i32,
    spill_base: i32,
    pic: bool,
    pc: PcTable.Calls,
    report_body: ?report.Body = null,
    jumps: std.ArrayList(Jump) = .empty,
    tables: JumpTables = .{},
    data: std.ArrayList(u8) = .empty,
    data_alignment: u32 = 1,
    literals: std.AutoHashMapUnmanaged(struct { bits: u64, width: enc.FloatWidth }, usize) = .empty,
    symbols: std.ArrayList(image.Symbol) = .empty,
    fixups: std.ArrayList(image.Fixup) = .empty,

    /// ThreadSanitizer's frame thunks keep every register but R11 and take
    /// at most the caller's PC: the frame's own registers are still live.
    /// Two pushes keep the stack's 16-byte alignment for the call.
    fn threadHook(w: *Emit, name: [:0]const u8, caller: bool) !void {
        try w.e.bytes(&.{ 0x57, 0x41, 0x53 }); // push rdi; push r11
        if (caller) try w.e.frame(true, .rdi, 8);
        try w.call(runtime(name), w.pic);
        try w.e.bytes(&.{ 0x41, 0x5b, 0x5f }); // pop r11; pop rdi
    }

    fn edits(w: *Emit, all: []const A.Edit, range: G.Range) !void {
        for (all[range.start..][0..range.len]) |move| try w.edit(move);
    }

    fn edit(w: *Emit, move: A.Edit) !void {
        if (w.report_body) |*body| {
            // A recomputed value is an immediate or an address, not traffic.
            if (move != .remat and (move != .move or move.move.from != move.move.to)) try body.edits.append(w.e.a, .{
                .offset = w.e.code.items.len,
                .kind = switch (move) {
                    .move, .swap => .move,
                    .reload => .reload,
                    .spill, .save, .argument => .spill,
                    .remat => unreachable,
                },
            });
        }
        switch (move) {
            .move => |v| if (X.isXmm(v.to) and X.isXmm(v.from))
                try w.e.floatCopy(X.xmm(v.to), X.xmm(v.from))
            else if (X.isXmm(v.to))
                try w.e.floatMove(.double, X.xmm(v.to), X.gpr(v.from), .into_xmm)
            else if (X.isXmm(v.from))
                try w.e.floatMove(.double, X.xmm(v.from), X.gpr(v.to), .out_of_xmm)
            else
                try w.e.mov(X.gpr(v.to), X.gpr(v.from)),
            .reload => |v| try w.frame(true, v.to, w.spillOffset(v.spill)),
            .spill, .save, .argument => |v| try w.frame(false, v.from, w.spillOffset(v.spill)),
            .swap => |v| if (X.isXmm(v.a)) {
                try w.e.floatXor(X.xmm(v.a), X.xmm(v.b));
                try w.e.floatXor(X.xmm(v.b), X.xmm(v.a));
                try w.e.floatXor(X.xmm(v.a), X.xmm(v.b));
            } else try w.e.exchange(X.gpr(v.a), X.gpr(v.b)),
            .remat => |v| {
                const i = w.m.insts.items[v.inst];
                try w.materialize(i.op, v.to, w.m.types.items[@backingInt(i.dst.?.value)]);
            },
        }
    }
    /// A constant, already extended to its type `ty`, or a slot address, at its
    /// instruction or recomputed at a use.
    fn materialize(w: *Emit, op: M.Op, to: M.Reg, ty: G.Ty) !void {
        switch (op) {
            .imm => |bits| try w.e.imm(X.gpr(to), ty.extend(bits)),
            .address => |slot| try w.e.lea(X.gpr(to), if (w.m.inSlab(w.m.slots[@backingInt(slot)])) .r15 else .rbp, w.slot_offsets[@backingInt(slot)]),
            else => unreachable,
        }
    }
    /// A C record's parts stored from their registers to the record's home, in whole
    /// words (`M.Parts`); x87's `long double` its ten bytes.
    fn storeRecord(w: *Emit, parts: M.Parts, base: Reg) !void {
        for (parts) |part| try w.recordPart(false, part, base);
    }

    /// A C record's parts loaded into their registers from its home.
    fn loadRecord(w: *Emit, parts: M.Parts, base: Reg) !void {
        for (parts) |part| try w.recordPart(true, part, base);
    }

    fn recordPart(w: *Emit, load: bool, part: abi.Part, base: Reg) !void {
        const off: i32 = @intCast(part.offset);
        switch (part.loc.reg) {
            .x87 => try w.e.x87Memory(load, base, off),
            .gpr => |n| try w.e.memory(load, @fromBackingInt(@intCast(n)), base, off),
            .fpr => |n| try w.e.floatMem(load, if (part.size <= 4) .single else .double, @fromBackingInt(@intCast(n)), base, off),
        }
    }

    fn frame(w: *Emit, load: bool, reg: M.Reg, off: i32) !void {
        if (X.isXmm(reg)) try w.e.floatMem(load, .double, X.xmm(reg), .rbp, off) else try w.e.frame(load, X.gpr(reg), off);
    }
    fn saveInputs(w: *Emit, load: bool, sse_base: i32, sse_count: u8) !void {
        for (sysv.args, 0..) |reg, i| try w.e.frame(load, reg, -48 - 8 * @as(i32, @intCast(i)));
        for (0..sse_count) |i| try w.e.floatMem(load, .double, @fromBackingInt(@intCast(i)), .rbp, -sse_base - 8 - 8 * @as(i32, @intCast(i)));
    }
    fn spillOffset(w: *const Emit, slot: u32) i32 {
        return -w.spill_base - (@as(i32, @intCast(slot)) + 1) * 8;
    }
    /// Pads the loops' tops once the body is encoded, so that each straight
    /// run's length is known: a top is aligned to 16 bytes within its skip,
    /// and a run that fits a fetch line but would cross one starts the next.
    /// Moves every code offset taken so far past the padding before it, and
    /// returns the body's alignment: a fetch line if it holds such a run, so
    /// that the lines it counts are the machine's.
    fn padLoops(w: *Emit, loops: []const L.LoopAlign, addresses: []usize) !std.mem.Alignment {
        const Pad = struct { first: u32, at: usize, bytes: usize };
        const line = fetch_line.toByteUnits();
        var pads: std.ArrayList(Pad) = .empty;
        var fits = false;
        var shift: usize = 0;
        for (loops) |l| {
            const at = addresses[l.first];
            const top = at + shift;
            var pad: usize = 0;
            if (l.skip != .none) {
                const skip = loop_alignment.forward(top) - top;
                if (l.skip == .full or skip <= max_larger_loop_padding) pad = skip;
            }
            if (l.run_end != L.none) {
                const end = if (l.run_end < addresses.len) addresses[l.run_end] else w.e.code.items.len;
                if (end - at <= line) {
                    fits = true;
                    if ((top + pad) % line + (end - at) > line) pad = fetch_line.forward(top) - top;
                }
            }
            if (pad == 0) continue;
            try pads.append(w.e.a, .{ .first = l.first, .at = at, .bytes = pad });
            shift += pad;
        }
        if (shift == 0) return if (fits) fetch_line else code_alignment;

        const code = &w.e.code;
        var from = code.items.len;
        try code.resize(w.e.a, from + shift);
        var to = code.items.len;
        var k = pads.items.len;
        while (k != 0) {
            k -= 1;
            const pad = pads.items[k];
            const tail = from - pad.at;
            @memmove(code.items[to - tail .. to], code.items[pad.at..from]);
            to -= tail;
            enc.Encoder.nops(code.items[to - pad.bytes .. to]);
            to -= pad.bytes;
            from = pad.at;
        }

        // An instruction at a top moves past its padding; one that encodes
        // nothing before it stays.
        var next: usize = 0;
        shift = 0;
        for (addresses, 0..) |*address, i| {
            while (next < pads.items.len and pads.items[next].first <= i) : (next += 1) shift += pads.items[next].bytes;
            address.* += shift;
        }
        // An offset at a top is past the padding when it starts something
        // there, before it when it ends something there.
        const moved = struct {
            fn moved(ps: []const Pad, off: usize, starts: bool) usize {
                var by: usize = 0;
                for (ps) |pad| {
                    if (pad.at > off or (pad.at == off and !starts)) break;
                    by += pad.bytes;
                }
                return off + by;
            }
        }.moved;
        for (w.jumps.items) |*j| {
            j.at = moved(pads.items, j.at, true);
            if (j.to == .offset) j.to.offset = moved(pads.items, j.to.offset, true);
        }
        for (w.tables.list.items) |*t| t.anchor = moved(pads.items, t.anchor, true);
        for (w.fixups.items) |*f| if (f.section == 0) {
            f.offset = moved(pads.items, f.offset, true);
        };
        for (w.pc.list.items) |*ret| ret[0] = @intCast(moved(pads.items, ret[0], false));
        for (w.pc.accesses.items) |*access| access[0] = @intCast(moved(pads.items, access[0], true));
        if (w.report_body) |*body| {
            for (body.blocks.items) |*b| {
                b.start = moved(pads.items, b.start, true);
                b.end = moved(pads.items, b.end, false);
            }
            for (body.edits.items) |*e| e.offset = moved(pads.items, e.offset, true);
        }
        return if (fits) fetch_line else code_alignment;
    }

    fn jump(w: *Emit, to: G.Block, cond: ?enc.Cond) !void {
        try w.jumps.append(w.e.a, .{ .at = if (cond) |c| try w.e.jcc(c) else try w.e.relative(&.{0xe9}), .to = .{ .block = to } });
    }

    /// A conditional jump forward inside one instruction's sequence, to where `land` is
    /// called with what this returns.
    fn local(w: *Emit, cond: enc.Cond) !usize {
        try w.jumps.append(w.e.a, .{ .at = try w.e.jcc(cond), .to = .{ .offset = undefined } });
        return w.jumps.items.len - 1;
    }

    fn land(w: *Emit, jump_: usize) void {
        w.jumps.items[jump_].to = .{ .offset = w.e.code.items.len };
    }

    /// Writes in two bytes each jump whose target a signed 8-bit displacement reaches, as
    /// assemblers relax branches. Every jump starts short; one out of reach grows, and the
    /// layout is measured again until none grows, so the loop ends. Loop padding comes
    /// later (`padLoops`) and only moves targets apart: a jump counts the most padding each
    /// loop top between it and its target may take, so it stays in reach. A jump to its own
    /// end goes, as blocks that write no code put it there, and a branch's `jcc L; jmp M;
    /// L:` is `j!cc M`. Moves every code offset taken so far.
    fn shorten(w: *Emit, loops: []const L.LoopAlign, addresses: []usize) !void {
        const jumps = w.jumps.items;
        if (jumps.len == 0) return;
        const a = w.e.a;
        const code = w.e.code.items;
        // A jump's instruction: `0f 8x rel32` or `e9 rel32`, to `0x7x rel8` or `eb rel8`.
        const Rel = struct { start: usize, end: usize, target: usize, long: usize };
        const rels = try a.alloc(Rel, jumps.len);
        for (jumps, rels) |*j, *r| {
            const long: usize = if (code[j.at - 1] == 0xe9) 5 else 6;
            const start = j.at + 4 - long;
            r.* = .{ .start = start, .end = j.at + 4, .target = switch (j.to) {
                .block => |b| addresses[w.m.blocks[@backingInt(b)].?],
                .offset => |off| off,
            }, .long = long };
            j.form = .short;
        }
        // A jump to a jump goes where that one goes, through at most a few.
        for (jumps, rels) |*j, *r| {
            var hops: usize = 0;
            while (hops < 4) : (hops += 1) {
                const k = startsAt(rels, r.target) orelse break;
                if (code[rels[k].start] != 0xe9 or rels[k].target == rels[k].start) break;
                r.target = rels[k].target;
                j.to = jumps[k].to;
            }
        }
        // A jump something else reaches stays: one a table dispatches to (the table doesn't
        // follow it), or one a jump still targets.
        const reached = try a.alloc(bool, jumps.len);
        @memset(reached, false);
        for (w.tables.list.items) |t| for (t.targets) |b| if (startsAt(rels, addresses[w.m.blocks[@backingInt(b)].?])) |k| {
            reached[k] = true;
        };
        for (rels) |r| if (startsAt(rels, r.target)) |k| {
            reached[k] = true;
        };
        for (jumps, rels, 0..) |*j, r, k| {
            if (r.target == r.end) {
                j.form = .gone;
            } else if (k != 0 and r.long == 5 and !reached[k] and jumps[k - 1].form != .gone and rels[k - 1].long == 6 and
                rels[k - 1].end == r.start and rels[k - 1].target == r.end)
            {
                const first = &rels[k - 1];
                code[first.start + 1] ^= 1;
                first.target = r.target;
                jumps[k - 1].to = j.to;
                j.form = .gone;
            }
        }
        // The most padding a loop top may take, summed in code order.
        const tops = try a.alloc(usize, loops.len);
        const most = try a.alloc(usize, loops.len + 1);
        most[0] = 0;
        for (loops, tops, 0..) |l, *top, k| {
            top.* = addresses[l.first];
            const pad: usize = if (l.run_end != L.none) fetch_line.toByteUnits() - 1 else switch (l.skip) {
                .none => 0,
                .short => max_larger_loop_padding,
                .full => loop_alignment.toByteUnits() - 1,
            };
            most[k + 1] = most[k] + pad;
        }
        // Fixed by the layout before: how many jumps end at or before each target, and the
        // most padding between each jump and its target.
        const before = try a.alloc(usize, jumps.len);
        const pads = try a.alloc(usize, jumps.len);
        for (rels, before, pads) |r, *b, *pad| {
            b.* = endsBefore(rels, r.target);
            // Padding at the nearer end moves the jump and its target alike.
            pad.* = most[topsBefore(tops, @max(r.start, r.target) + 1)] - most[topsBefore(tops, @min(r.start, r.target) + 1)];
        }
        // Bytes saved by the short jumps ending at or before each jump's end.
        const saved = try a.alloc(usize, jumps.len + 1);
        while (true) {
            saved[0] = 0;
            for (rels, jumps, 0..) |r, j, k| saved[k + 1] = saved[k] + switch (j.form) {
                .long => 0,
                .short => r.long - 2,
                .gone => r.long,
            };
            var grew = false;
            for (rels, jumps, 0..) |r, *j, k| {
                if (j.form != .short) continue;
                // The jumps before this one end at or before its start.
                const start = r.start - saved[k];
                const target = r.target - saved[before[k]];
                const delta = @as(i64, @intCast(target)) - @as(i64, @intCast(start + 2));
                const far = if (delta >= 0) delta + @as(i64, @intCast(pads[k])) else delta - @as(i64, @intCast(pads[k]));
                if (far < -128 or far > 127) {
                    j.form = .long;
                    grew = true;
                }
            }
            if (!grew) break;
        }
        if (saved[jumps.len] == 0) return;

        // In place: every byte moves down, never past one not yet moved.
        var to: usize = 0;
        var from: usize = 0;
        for (jumps, rels) |*j, r| {
            if (j.form == .long) {
                j.at -= saved[endsBefore(rels, j.at)];
                continue;
            }
            @memmove(code[to..][0 .. r.start - from], code[from..r.start]);
            to += r.start - from;
            from = r.end;
            if (j.form == .gone) continue;
            code[to] = if (r.long == 5) 0xeb else 0x70 | (code[r.start + 1] & 0x0f);
            j.at = to + 1;
            to += 2;
        }
        @memmove(code[to..][0 .. code.len - from], code[from..]);
        w.e.code.items.len = to + code.len - from;

        // Offsets in code order move by a cursor over the jumps; the rest by a search.
        const Moved = struct {
            rels: []const Rel,
            cut: []const usize,
            k: usize = 0,
            fn of(m: *@This(), off: usize) usize {
                if (m.k != 0 and m.rels[m.k - 1].end > off) m.k = 0;
                while (m.k < m.rels.len and m.rels[m.k].end <= off) m.k += 1;
                return off - m.cut[m.k];
            }
        };
        var moved: Moved = .{ .rels = rels, .cut = saved };
        for (jumps) |*j| if (j.to == .offset) {
            j.to.offset -= saved[endsBefore(rels, j.to.offset)];
        };
        for (addresses) |*address| address.* = moved.of(address.*);
        moved.k = 0;
        for (w.tables.list.items) |*t| t.anchor = moved.of(t.anchor);
        moved.k = 0;
        for (w.fixups.items) |*f| if (f.section == 0) {
            f.offset = moved.of(f.offset);
        };
        moved.k = 0;
        for (w.pc.list.items) |*ret| ret[0] = @intCast(moved.of(ret[0]));
        moved.k = 0;
        for (w.pc.accesses.items) |*access| access[0] = @intCast(moved.of(access[0]));
        if (w.report_body) |*body| {
            moved.k = 0;
            for (body.blocks.items) |*b| {
                b.start = moved.of(b.start);
                b.end = moved.of(b.end);
            }
            moved.k = 0;
            for (body.edits.items) |*e| e.offset = moved.of(e.offset);
        }
    }

    /// How many of `rels`, in code order, end at or before `off`.
    fn endsBefore(rels: anytype, off: usize) usize {
        var lo: usize = 0;
        var hi = rels.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (rels[mid].end <= off) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// The jump of `rels`, in code order, that starts at `off`, if one does.
    fn startsAt(rels: anytype, off: usize) ?usize {
        var lo: usize = 0;
        var hi = rels.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (rels[mid].start < off) lo = mid + 1 else hi = mid;
        }
        return if (lo < rels.len and rels[lo].start == off) lo else null;
    }

    /// How many of `tops`, in code order, are before `off`.
    fn topsBefore(tops: []const usize, off: usize) usize {
        var lo: usize = 0;
        var hi = tops.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (tops[mid] < off) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
    fn dispatch(w: *Emit, sw: *const M.Switch, src: []const M.Reg, next: u32) !void {
        const fallthrough = w.m.blocks[@backingInt(sw.default)] == next;
        const index = X.gpr(src[0]);
        if (sw.dispatch == .search) {
            // A wide key compares through r11, so the key moves out of it.
            const key: Reg = if (index == .r11) .r10 else index;
            if (index == .r11) try w.e.mov(.r10, .r11);
            return w.search(sw, key, sw.cases, fallthrough);
        }
        // Range-check the index (the key less `origin()`) unsigned.
        try w.e.aluImm(.cmp, index, @intCast(sw.bound()));
        try w.jump(sw.default, .above);
        switch (sw.dispatch) {
            .search => unreachable,
            .bits => |masks| {
                var k: usize = 1;
                for (masks) |mask| {
                    // One key is one compare.
                    if (@popCount(mask.bits) == 1) {
                        try w.e.aluImm(.cmp, index, @ctz(mask.bits));
                        try w.jump(mask.to, .equal);
                        continue;
                    }
                    try w.e.bitTest(X.gpr(src[k]), index);
                    try w.jump(mask.to, .below);
                    k += 1;
                }
                if (!fallthrough) try w.jump(sw.default, null);
            },
            .table => |targets| {
                // The table's address and the entry take the two scratch
                // registers the index isn't in.
                const at: Reg = if (index == .r11) .r10 else .r11;
                const entry: Reg = if (index == .r11) .r11 else .r10;
                const offset = try JumpTables.reserve(w.e.a, &w.data, &w.data_alignment, targets.len);
                try w.dataAddress(at, try w.dataSymbol(offset, targets.len * 4));
                try w.e.laneAddress(true, entry, .{ .base = at, .index = index, .shift = 2 }, 32, true);
                const anchor = w.e.code.items.len;
                const lea = try w.e.ripAddress(at, false);
                try enc.Encoder.patchRelative(w.e.code.items, lea, anchor);
                try w.e.alu(.add, entry, at);
                try w.e.jumpRegister(entry);
                try w.tables.add(w.e.a, offset, anchor, targets);
            },
        }
    }

    fn switchCompare(w: *Emit, lhs: Reg, bits: u64) !void {
        if (std.math.cast(i32, @as(i64, @bitCast(bits)))) |imm| return w.e.aluImm(.cmp, lhs, imm);
        try w.e.imm(.r11, bits);
        try w.e.alu(.cmp, lhs, .r11);
    }

    fn search(w: *Emit, sw: *const M.Switch, lhs: Reg, cases: []const M.Switch.Case, fallthrough: bool) error{OutOfMemory}!void {
        if (cases.len <= 3) {
            for (cases) |c| {
                try w.switchCompare(lhs, c.bits);
                try w.jump(c.to, .equal);
            }
            if (!fallthrough) try w.jump(sw.default, null);
            return;
        }
        const mid = cases.len / 2;
        try w.switchCompare(lhs, cases[mid].bits);
        try w.jump(cases[mid].to, .equal);
        const right = try w.local(if (sw.signed) .greater else .above);
        try w.search(sw, lhs, cases[0..mid], false);
        w.land(right);
        try w.search(sw, lhs, cases[mid + 1 ..], fallthrough);
    }

    fn jumpOn(w: *Emit, to: G.Block, flags: Condition, inverted: bool) !void {
        // x86 condition codes come in complement pairs.
        const cond: enc.Cond = @fromBackingInt(@backingInt(flags.cond) ^ @intFromBool(inverted));
        const skip = if (flags.unordered) |truth| p: {
            if (truth == inverted) break :p try w.local(.parity);
            try w.jump(to, .parity);
            break :p null;
        } else null;
        try w.jump(to, cond);
        if (skip) |at| w.land(at);
    }
    /// The address of a memory operand `mem` whose registers are `regs`: its base, unless
    /// it is a slot, then its index.
    fn operandAddress(w: *const Emit, mem: M.Memory, regs: []const M.Reg) enc.Address {
        return if (mem.slot) |slot|
            .{ .base = .rbp, .disp = mem.offset + w.slot_offsets[@backingInt(slot)] }
        else
            .{
                .base = X.gpr(regs[0]),
                .disp = mem.offset,
                .index = if (mem.index_shift != null) X.gpr(regs[1]) else null,
                .shift = mem.index_shift orelse 0,
            };
    }

    fn compare(w: *Emit, cmp: M.Compare, src: []const M.Reg) !void {
        if (cmp.mem) |k| {
            // At the operands' own width: both sides are canonical, so it orders as theirs.
            const mem = w.m.memories.items[k];
            const bits: u8 = @intCast(mem.ty.bytes() * 8);
            if (cmp.imm) |rhs| return w.e.aluMemImm(.cmp, w.operandAddress(mem, src), bits, rhs);
            return w.e.aluMem(.cmp, X.gpr(src[0]), w.operandAddress(mem, src[1..]), bits);
        }
        const lhs = X.gpr(src[0]);
        if (cmp.imm) |rhs| {
            if (rhs == 0 and (cmp.cond == .equal or cmp.cond == .not_equal))
                try w.e.alu(.test_, lhs, lhs)
            else
                try w.e.aluImm(.cmp, lhs, rhs);
        } else try w.e.alu(.cmp, lhs, X.gpr(src[1]));
    }
    fn call(w: *Emit, name: image.Name, plt: bool) !void {
        const n = w.symbols.items.len;
        try w.symbols.append(w.e.a, .{ .linkage = .{ .imported = name } });
        try w.fixups.append(w.e.a, .{ .section = 0, .offset = try w.e.relative(&.{0xe8}), .symbol = n, .kind = (if (plt) Kind.plt32 else Kind.rel32).tag(), .addend = -4 });
        try w.called();
    }
    /// The call just encoded returns to the code's end: its line in the table.
    fn called(w: *Emit) !void {
        try w.pc.called(w.e.a, w.e.code.items.len);
    }
    /// Writes a site's text to the data, at the offset it returns.
    fn location(w: *Emit, reg: Reg, site: G.Site) !u32 {
        const at = try w.siteText(site);
        try w.dataAddress(reg, try w.dataSymbol(at, w.data.items.len - at));
        return at;
    }
    fn siteText(w: *Emit, site: G.Site) !u32 {
        const at: u32 = @intCast(w.data.items.len);
        if (site.line == 0) try w.data.appendSlice(w.e.a, site.file) else try w.data.print(w.e.a, "{s}:{d}:{d}", .{ site.file, site.line, site.col });
        try w.data.append(w.e.a, 0);
        return at;
    }
    fn dataSymbol(w: *Emit, offset: usize, size: usize) !usize {
        const n = w.symbols.items.len;
        try w.symbols.append(w.e.a, .{ .linkage = .{ .local = .{ .section = 1, .offset = offset, .size = size } } });
        return n;
    }
    fn text(w: *Emit, reg: Reg, s: []const u8) !void {
        const n = try w.dataSymbol(w.data.items.len, s.len + 1);
        try w.data.appendSlice(w.e.a, s);
        try w.data.append(w.e.a, 0);
        try w.dataAddress(reg, n);
    }
    fn alignedData(w: *Emit, bytes: []const u8, alignment: u32) !struct { symbol: usize, offset: usize } {
        w.data_alignment = @max(w.data_alignment, alignment);
        const offset = std.mem.alignForward(usize, w.data.items.len, alignment);
        try w.data.appendNTimes(w.e.a, 0, offset - w.data.items.len);
        try w.data.appendSlice(w.e.a, bytes);
        const symbol = w.symbols.items.len;
        try w.symbols.append(w.e.a, .{ .linkage = .{ .local = .{ .section = 1, .offset = offset, .size = bytes.len } } });
        return .{ .symbol = symbol, .offset = offset };
    }
    /// A constant's storage is the image's, laid out once whatever reads it.
    fn static(w: *Emit, reg: Reg, s: G.Static) !void {
        try w.codeAddress(reg, try w.constants.name(s));
    }
    fn codeAddress(w: *Emit, reg: Reg, name: image.Name) !void {
        const n = w.symbols.items.len;
        try w.symbols.append(w.e.a, .{ .linkage = .{ .imported = name } });
        try w.symbolAddress(reg, n);
    }
    /// The runtime's hash seed, a load of its word: the runtime is linked into a written
    /// program, and an image in memory reaches its shared object by rel32, as its calls do.
    fn hashSeed(w: *Emit, reg: Reg) !void {
        try w.symbols.append(w.e.a, .{ .linkage = .{ .imported = @import("../core/runtime.zig").seed } });
        try w.fixups.append(w.e.a, .{
            .section = 0,
            .offset = try w.e.ripAddress(reg, true),
            .symbol = w.symbols.items.len - 1,
            .kind = Kind.rel32.tag(),
            .addend = -4,
        });
    }
    /// Position-independent code reads another module's function address from the GOT.
    fn foreignAddress(w: *Emit, reg: Reg, name: image.Name) !void {
        if (!w.pic) return w.codeAddress(reg, name);
        try w.symbols.append(w.e.a, .{ .linkage = .{ .imported = name } });
        try w.fixups.append(w.e.a, .{
            .section = 0,
            .offset = try w.e.ripAddress(reg, true),
            .symbol = w.symbols.items.len - 1,
            .kind = Kind.got_pc32.tag(),
            .addend = -4,
        });
    }
    /// The address of the body's own data, which is in its image wherever it is loaded:
    /// seven bytes relative to the instruction, as its pooled float literals are read.
    fn dataAddress(w: *Emit, reg: Reg, n: usize) !void {
        try w.fixups.append(w.e.a, .{ .section = 0, .offset = try w.e.ripAddress(reg, false), .symbol = n, .kind = Kind.rel32.tag(), .addend = -4 });
    }
    fn symbolAddress(w: *Emit, reg: Reg, n: usize) !void {
        try w.fixups.append(w.e.a, .{
            .section = 0,
            .offset = if (w.pic) try w.e.ripAddress(reg, false) else try w.e.address(reg),
            .symbol = n,
            .kind = (if (w.pic) Kind.rel32 else Kind.abs64).tag(),
            .addend = if (w.pic) -4 else 0,
        });
    }
    fn divide(w: *Emit, d: @FieldType(M.Op, "div")) !void {
        // MIN % -1 is zero, not a fault; IDIV would trap at the full width.
        // An unchecked MIN / -1 wraps: the quotient by -1 is the negation.
        if (d.signed and (d.remainder or d.wraps)) {
            try w.e.aluImm(.cmp, .rcx, -1);
            const regular = try w.e.jcc(.not_equal);
            if (d.remainder) try w.e.alu(.bit_xor, .rax, .rax) else try w.e.neg(.rax);
            const end = try w.e.relative(&.{0xe9});
            try w.e.patch(regular);
            try w.e.divide(.rcx, true);
            if (d.remainder) try w.e.mov(.rax, .rdx);
            try w.e.patch(end);
        } else {
            try w.e.divide(.rcx, d.signed);
            if (d.remainder) try w.e.mov(.rax, .rdx);
        }
    }

    const Condition = struct {
        cond: enc.Cond,
        /// Override the condition code when PF is set.
        unordered: ?bool = null,
    };

    fn floatLiteral(w: *Emit, width: enc.FloatWidth, bits: u64, reg: enc.Xmm, comptime load: bool) !void {
        const entry = try w.literals.getOrPut(w.e.a, .{ .bits = bits, .width = width });
        if (!entry.found_existing) {
            const size: u32 = if (width == .single) 4 else 8;
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, &bytes, bits, .little);
            entry.value_ptr.* = (try w.alignedData(bytes[0..size], size)).symbol;
        }
        try w.fixups.append(w.e.a, .{ .section = 0, .offset = try w.e.floatRip(width, reg, load), .symbol = entry.value_ptr.*, .kind = Kind.rel32.tag(), .addend = -4 });
    }

    fn floatCompare(w: *Emit, cmp: M.FloatCompare, src: []const M.Reg) !void {
        const flags = try w.floatFlags(cmp, src);
        try w.e.set(flags.cond, .rax);
        if (flags.unordered) |truth| {
            try w.e.set(if (truth) .parity else .not_parity, .rcx);
            try w.e.alu(if (truth) .bit_or else .bit_and, .rax, .rcx);
        }
    }

    fn floatFlags(w: *Emit, cmp: M.FloatCompare, src: []const M.Reg) !Condition {
        if (cmp.literal) |k| {
            try w.floatLiteral(X.floatWidth(cmp.width), w.m.compare_literals.items[k], X.xmm(src[0]), false);
        } else {
            const lhs: usize = @intFromBool(cmp.reversed());
            try w.e.floatCmp(X.floatWidth(cmp.width), X.xmm(src[lhs]), X.xmm(src[1 - lhs]));
        }
        // Unordered sets CF, ZF and PF. Above and above-equal already reject
        // it (CF=1); equality and inequality need the parity flag as well.
        return switch (cmp.op) {
            .eq => .{ .cond = .equal, .unordered = false },
            .ne => .{ .cond = .not_equal, .unordered = true },
            .lt, .gt => .{ .cond = .above },
            .le, .ge => .{ .cond = .above_equal },
        };
    }

    fn double(w: *Emit, value: f64) !void {
        try w.e.imm(.rcx, @bitCast(value));
        try w.e.floatMove(.double, .x1, .rcx, .into_xmm);
    }

    fn intToFloat(w: *Emit, width: enc.FloatWidth, wide: bool, dst: enc.Xmm) !void {
        if (!wide) {
            // Legacy SSE preserves the high lanes; break the false
            // dependency on the previous scalar value of this register.
            try w.e.floatXor(dst, dst);
            return w.e.intToFloat(width, dst, .rax);
        }
        // The SSE conversion takes a signed operand. Halve the upper unsigned range
        // with a sticky low bit, round once, then double the exact result.
        try w.e.alu(.test_, .rax, .rax);
        const low = try w.e.jcc(.greater_equal);
        try w.e.mov(.rcx, .rax);
        try w.e.aluImm(.bit_and, .rcx, 1);
        try w.e.shrOne(.rax);
        try w.e.alu(.bit_or, .rax, .rcx);
        try w.e.intToFloat(width, dst, .rax);
        try w.e.floatAlu(width, .add, dst, dst);
        const end = try w.e.relative(&.{0xe9});
        try w.e.patch(low);
        try w.e.intToFloat(width, dst, .rax);
        try w.e.patch(end);
    }

    fn floatToInt(w: *Emit, width: enc.FloatWidth, wide: bool) !void {
        if (!wide) return w.e.floatToInt(width, .rax, .x0);
        // The core guard proves the truncated value is in [0, 2^64).
        if (width == .double) try w.double(0x1p63) else {
            try w.e.imm(.rcx, @as(u32, @bitCast(@as(f32, 0x1p63))));
            try w.e.floatMove(.single, .x1, .rcx, .into_xmm);
        }
        try w.e.floatCmp(width, .x0, .x1);
        const low = try w.e.jcc(.below);
        try w.e.floatAlu(width, .sub, .x0, .x1);
        try w.e.floatToInt(width, .rax, .x0);
        try w.e.imm(.rcx, 1 << 63);
        try w.e.alu(.bit_or, .rax, .rcx);
        const end = try w.e.relative(&.{0xe9});
        try w.e.patch(low);
        try w.e.floatToInt(width, .rax, .x0);
        try w.e.patch(end);
    }

    fn conversionExit(w: *Emit, c: @FieldType(M.Op, "exit_conversion")) !void {
        if (c.to == .f32) {
            // Fail where rounds_to_infinity <= |bits| < infinity, unsigned:
            // doubling drops the sign, then one subtraction tests the range.
            try w.e.mov(.rcx, .rax);
            try w.e.alu(.add, .rcx, .rcx);
            try w.e.imm(.rdx, G.f32_rounds_to_infinity << 1);
            try w.e.alu(.sub, .rcx, .rdx);
            try w.e.imm(.rdx, (G.f64_infinity - G.f32_rounds_to_infinity) << 1);
            try w.e.alu(.cmp, .rcx, .rdx);
            return w.jump(c.failure, .below);
        }
        const min = c.to.int.min();
        const max = c.to.int.max();
        if (c.from.isFloat()) {
            const width: enc.FloatWidth = if (c.from == .f32) .single else .double;
            try w.e.floatMove(width, .x0, .rax, .into_xmm);
            if (width == .single) try w.e.floatConvert(.single, .x0, .x0);
            const bounds = c.to.int.floatBounds();
            try w.double(bounds.lower);
            try w.e.floatCmp(.double, .x0, .x1);
            try w.jump(c.failure, if (bounds.inclusive) .below else .below_equal); // also NaN
            try w.double(bounds.upper);
            try w.e.floatCmp(.double, .x0, .x1);
            try w.jump(c.failure, .above_equal);
        } else {
            const from = c.from.int;
            if (from.min() < min) {
                try w.e.imm(.rcx, rawInt(min));
                try w.e.alu(.cmp, .rax, .rcx);
                try w.jump(c.failure, .less);
            }
            if (from.max() > max) {
                try w.e.imm(.rcx, rawInt(max));
                try w.e.alu(.cmp, .rax, .rcx);
                try w.jump(c.failure, if (from.signed) .greater else .above);
            }
        }
    }

    fn rawInt(value: i128) u64 {
        return @truncate(@as(u128, @bitCast(value)));
    }
    fn overflow(w: *Emit, fit: @FieldType(M.Op, "exit_overflow")) !void {
        if (fit.op == .div) {
            try w.e.aluImm(.cmp, .rcx, -1);
            const ok = try w.local(.not_equal);
            try w.e.imm(.rcx, rawInt(fit.int.min()));
            try w.e.alu(.cmp, .rax, .rcx);
            try w.jump(fit.failure, .equal);
            return w.land(ok);
        }
        if (fit.int.bits == 64 and !fit.int.signed and fit.op == .mul) {
            try w.e.mulWide(.rcx, false);
            try w.e.alu(.test_, .rdx, .rdx);
            return w.jump(fit.failure, .not_equal);
        }
        // Byte IMUL has an implicit accumulator, and two-address IMUL's
        // overflow flag is signed. Compare the full product to its lane.
        std.debug.assert(fit.op == .mul and fit.int.bits < 64);
        try w.e.mul(.rax, .rcx);
        try w.e.mov(.rdx, .rax);
        try w.e.canonical(.rax, fit.int.bits, fit.int.signed);
        try w.e.alu(.cmp, .rax, .rdx);
        try w.jump(fit.failure, .not_equal);
    }
};

test "a rotated loop branches back to its aligned top, not the padding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try G.Graph.init(a, .{ .params = &.{G.word}, .result = G.word });
    const head = try g.blockWith(&.{G.word});
    const done = try g.block();
    const body = try g.block();
    const latch = try g.blockWith(&.{G.word});
    try g.jumpWith(head, &.{@fromBackingInt(0)});
    g.begin(head);
    const index = g.param(head, 0);
    const bound = try g.emit(G.word, .{ .iconst = 100 });
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ index, bound } } });
    g.end(.{ .branch = .{ .cond = more, .yes = body, .no = done } });
    g.begin(done);
    g.end(.{ .ret = index });
    g.begin(body);
    const one = try g.emit(G.word, .{ .iconst = 1 });
    const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ index, one } } });
    try g.jumpWith(latch, &.{next});
    g.begin(latch);
    const after = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ g.param(latch, 0), one } } });
    try g.jumpWith(head, &.{after});

    const m = try M.select(&g, .{ .rules = &X.rules, .block_layout = true });
    const name: image.Name = .init("test", "loop");
    const bindings: Bindings = .{
        .private = &.{},
        .imports = &.{},
        .callbacks = &.{},
        .outlines = &.{},
        .closures = &.{},
        .shapes = &.{},
        .import_shapes = &.{},
        .pic = false,
        .hosted = false,
    };
    var constants: Constant.Pool = .{ .a = a, .pointer = Kind.abs64.tag() };
    const f = try fragment(a, &m, name, bindings, &constants, .full);
    const code = f.sections[0].bytes;
    // Rotated: the entry jumps to the test at the bottom, whose conditional
    // branch (`7x rel8`, in reach) is the only backward one, to the body's top.
    var target: ?usize = null;
    for (4..code.len - 1) |at| if (code[at] & 0xf0 == 0x70 and code[at - 3] == 0x83) {
        const back: i8 = @bitCast(code[at + 1]);
        if (back >= 0) continue;
        try std.testing.expectEqual(null, target);
        target = @intCast(@as(i64, @intCast(at + 2)) + back);
    };
    try std.testing.expectEqual(0, target.? % loop_alignment.toByteUnits());
}

test "a body that needs no frame makes none, and its panic path makes one before the call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // f(x) { if x == 0 { panic } else { x } }
    var g = try G.Graph.init(a, .{ .params = &.{G.word}, .result = G.word });
    const fail = try g.block();
    const ok = try g.block();
    const x: G.Value = @fromBackingInt(0);
    const zero = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ x, try g.emit(G.word, .{ .iconst = 0 }) } } });
    g.end(.{ .branch = .{ .cond = zero, .yes = fail, .no = ok } });
    g.begin(fail);
    g.end(.{ .panic = .{ .site = .{ .file = "f.kova", .line = 1, .col = 1 }, .reason = .{ .message = "zero" } } });
    g.begin(ok);
    g.end(.{ .ret = x });

    const m = try M.select(&g, .{ .rules = &X.rules, .block_layout = true });
    const bindings: Bindings = .{ .private = &.{}, .imports = &.{}, .callbacks = &.{}, .outlines = &.{}, .closures = &.{}, .shapes = &.{}, .import_shapes = &.{}, .pic = false, .hosted = false };
    var constants: Constant.Pool = .{ .a = a, .pointer = Kind.abs64.tag() };
    const code = (try fragment(a, &m, .init("test", "leaf"), bindings, &constants, .full)).sections[0].bytes;
    const enter = [_]u8{ 0x55, 0x48, 0x89, 0xe5 }; // push rbp; mov rbp, rsp
    try std.testing.expect(!std.mem.startsWith(u8, code, &enter));
    try std.testing.expectEqual(1, std.mem.count(u8, code, &enter));
    try std.testing.expect(std.mem.indexOf(u8, code, &.{ 0xc9, 0xc3 }) == null); // no `leave; ret`
}
