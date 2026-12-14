//! Lay out x86-64 frames and encode machine instructions and allocation edits.
const std = @import("std");
const G = @import("graph.zig");
const M = @import("mir.zig");
const abi = @import("abi.zig");
const A = @import("allocate.zig");
const L = @import("liveness.zig");
const Frame = @import("frame.zig");
const JumpTables = @import("jump_table.zig");
const PcTable = @import("pc_table.zig");
const image = @import("../native/image.zig");
const enc = @import("../native/x86_64/encode.zig");
const X = @import("../native/x86_64/env.zig");
const sysv = @import("../native/x86_64/sysv.zig");
const Kind = @import("../native/x86_64/relocate.zig").Kind;
const runtime = @import("../native/symbols.zig").runtime;
const Reg = enc.Reg;
const report = @import("../native/x86_64/spill_report.zig");
const code_alignment: std.mem.Alignment = .@"16";
const loop_alignment = code_alignment;
const max_larger_loop_padding = 7;
/// The instruction fetch line: a loop's straight run that fits one is kept
/// inside one, and its body starts on one.
const fetch_line: std.mem.Alignment = .@"64";

const Bindings = @import("bindings.zig").Set;
const Constant = @import("constant.zig");

pub fn fragment(out: std.mem.Allocator, m: *const M.Func, name: image.Name, bindings: Bindings, constants: *Constant.Pool, mode: A.Mode) !image.Fragment {
    const a = m.a;
    const slot_offsets = try a.alloc(i32, m.slots.len);
    const protected = for (m.slots) |s| {
        if (m.inSlab(s)) break true;
    } else false;
    const p = try A.allocate(m, if (protected) X.r15.bit() else 0, mode);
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
            try e.report_body.?.block(a, @backingInt(report_block), report_start, e.e.code.items.len, L.weight(depth[@backingInt(report_block)]));
            report_start = e.e.code.items.len;
            report_block = i.block;
        }
        address.* = e.e.code.items.len;
        if (i.dst != null and point.def == null) {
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
            .parameter => {},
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
            .lea => |shift| try e.e.leaAddress(X.gpr(dst), .{ .base = X.gpr(src[0]), .index = X.gpr(src[1]), .shift = shift }),
            .lea_disp => |disp| if (disp == 0) try e.e.mov(X.gpr(dst), X.gpr(src[0])) else try e.e.lea(X.gpr(dst), X.gpr(src[0]), disp),
            .alu_shifted => unreachable, // `Rules.shifted_operands` is arm64's
            .load, .store => |mem| access: {
                const load = i.op == .load;
                const operands = M.memoryOperands(i.op, src);
                const addr_src = operands.address;
                const addr: enc.Address = if (mem.slot) |slot|
                    .{ .base = .rbp, .disp = mem.offset + slot_offsets[@backingInt(slot)] }
                else
                    .{
                        .base = X.gpr(addr_src[0]),
                        .disp = mem.offset,
                        .index = if (mem.index_shift != null) X.gpr(addr_src[1]) else null,
                        .shift = mem.index_shift orelse 0,
                    };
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
                try e.e.alu(X.alu(op), X.gpr(dst), X.gpr(src[1]));
            },
            .alu_imm => |op| {
                try e.e.mov(X.gpr(dst), X.gpr(src[0]));
                // x86-64's rules give only a sign-extended imm32.
                try e.e.aluImm(X.alu(op.op), X.gpr(dst), @intCast(op.value));
            },
            .mul => {
                try e.e.mov(X.gpr(dst), X.gpr(src[0]));
                try e.e.mul(X.gpr(dst), X.gpr(src[1]));
            },
            .mul_imm => |imm| try e.e.mulImm(X.gpr(dst), X.gpr(src[0]), imm),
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
                try e.compare(cmp, src);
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
            .runtime_call => |rt| try e.call(@import("runtime.zig").name(rt, bindings.hosted), e.pic),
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
            .switch_ => |sw| try e.dispatch(sw, X.gpr(src[0]), next_index),
            .exit_bounds => |failure| {
                try e.e.alu(.cmp, X.gpr(src[0]), X.gpr(src[1]));
                try e.jump(failure, .above_equal);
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
        // A constant is written extended (`materialize`).
        if (i.dst) |d| if (i.op != .imm and i.op != .set_site and i.op != .compare and i.op != .load and i.op != .stack_parameter and i.op != .exit_overflow and i.op != .exit_alu and i.op != .byte_swap and !X.isXmm(dst)) {
            const ty = m.types.items[@backingInt(d.value)];
            // An unsigned 32-bit rotate's write clears the upper half already.
            const rotated32 = ty.bytes() == 4 and !signed(ty) and switch (i.op) {
                .shift => |shift| shift.rotates(),
                .shift_imm => |shift| shift.op.rotates(),
                else => false,
            };
            if (!rotated32) try e.e.canonical(X.gpr(dst), ty.bytes() * 8, signed(ty));
        };
        e.e.write_mask = enc.unrestricted;
        if (i.op != .jump) try e.edits(layout.edits, point.after);
    }
    if (e.report_body) |*body| try body.block(a, @backingInt(report_block), report_start, e.e.code.items.len, L.weight(depth[@backingInt(report_block)]));
    const body_alignment = try e.padLoops(p.inner_loops, addresses);
    try e.tables.patch(e.data.items, m.blocks, addresses);
    for (e.jumps.items) |j| enc.Encoder.patchRelative(e.e.code.items, j.at, addresses[m.blocks[@backingInt(j.to)].?]) catch @panic("core: branch displacement");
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
const Emit = struct {
    e: enc.Encoder,
    m: *const M.Func,
    constants: *Constant.Pool,
    slot_offsets: []const i32,
    spill_base: i32,
    pic: bool,
    pc: PcTable.Calls,
    report_body: ?report.Body = null,
    jumps: std.ArrayList(struct { at: usize, to: G.Block }) = .empty,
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
            std.mem.copyBackwards(u8, code.items[to - tail .. to], code.items[pad.at..from]);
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
        for (w.jumps.items) |*j| j.at = moved(pads.items, j.at, true);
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
        try w.jumps.append(w.e.a, .{ .at = if (cond) |c| try w.e.jcc(c) else try w.e.relative(&.{0xe9}), .to = to });
    }
    fn dispatch(w: *Emit, sw: *const M.Switch, lhs: Reg, next: u32) !void {
        const fallthrough = w.m.blocks[@backingInt(sw.default)] == next;
        const base = sw.cases[0].bits;
        const index = if (base == 0) lhs else .r10;
        switch (sw.dispatch) {
            .search => return w.search(sw, lhs, sw.cases, fallthrough),
            .bits, .table => {
                // Subtract modulo the GPR width, then range-check unsigned.
                const bias: i64 = @bitCast(0 -% base);
                if (base != 0) if (std.math.cast(i32, bias)) |disp| {
                    try w.e.leaAddress(.r10, .{ .base = lhs, .disp = disp });
                } else {
                    try w.e.imm(.r11, base);
                    try w.e.mov(.r10, lhs);
                    try w.e.alu(.sub, .r10, .r11);
                };
                try w.e.aluImm(.cmp, index, @intCast(sw.bound()));
                try w.jump(sw.default, .above);
            },
        }
        switch (sw.dispatch) {
            .search => unreachable,
            .bits => |masks| {
                for (masks) |mask| {
                    try w.e.imm(.r11, mask.bits);
                    try w.e.bitTest(.r11, index);
                    try w.jump(mask.to, .below);
                }
                if (!fallthrough) try w.jump(sw.default, null);
            },
            .table => |targets| {
                const offset = try JumpTables.reserve(w.e.a, &w.data, &w.data_alignment, targets.len);
                try w.symbolAddress(.r11, try w.dataSymbol(offset, targets.len * 4));
                try w.e.laneAddress(true, .r10, .{ .base = .r11, .index = index, .shift = 2 }, 32, true);
                const anchor = w.e.code.items.len;
                const lea = try w.e.ripAddress(.r11, false);
                try enc.Encoder.patchRelative(w.e.code.items, lea, anchor);
                try w.e.alu(.add, .r10, .r11);
                try w.e.jumpRegister(.r10);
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
        const right = try w.e.jcc(if (sw.signed) .greater else .above);
        try w.search(sw, lhs, cases[0..mid], false);
        w.e.patch(right) catch @panic("core: switch displacement");
        try w.search(sw, lhs, cases[mid + 1 ..], fallthrough);
    }

    fn jumpOn(w: *Emit, to: G.Block, flags: Condition, inverted: bool) !void {
        // x86 condition codes come in complement pairs.
        const cond: enc.Cond = @fromBackingInt(@backingInt(flags.cond) ^ @intFromBool(inverted));
        const skip = if (flags.unordered) |truth| p: {
            if (truth == inverted) break :p try w.e.jcc(.parity);
            try w.jump(to, .parity);
            break :p null;
        } else null;
        try w.jump(to, cond);
        if (skip) |at| try w.e.patch(at);
    }
    fn compare(w: *Emit, cmp: M.Compare, src: []const M.Reg) !void {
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
        try w.symbolAddress(reg, try w.dataSymbol(at, w.data.items.len - at));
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
        try w.symbolAddress(reg, n);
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
        try w.symbols.append(w.e.a, .{ .linkage = .{ .imported = @import("runtime.zig").seed } });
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
        if (d.signed and d.remainder) {
            try w.e.aluImm(.cmp, .rcx, -1);
            const regular = try w.e.jcc(.not_equal);
            try w.e.alu(.bit_xor, .rax, .rax);
            const end = try w.e.relative(&.{0xe9});
            try w.e.patch(regular);
            try w.e.divide(.rcx, true);
            try w.e.mov(.rax, .rdx);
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
            const ok = try w.e.jcc(.not_equal);
            try w.e.imm(.rcx, rawInt(fit.int.min()));
            try w.e.alu(.cmp, .rax, .rcx);
            try w.jump(fit.failure, .equal);
            return w.e.patch(ok);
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
    // branch (`0f 8x rel32`) is the only backward one, to the body's top.
    var target: ?usize = null;
    for (4..code.len - 5) |at| if (code[at] == 0x0f and code[at + 1] & 0xf0 == 0x80) {
        const back = std.mem.readInt(i32, code[at + 2 ..][0..4], .little);
        if (back >= 0) continue;
        try std.testing.expectEqual(null, target);
        target = @intCast(@as(i64, @intCast(at + 6)) + back);
        try std.testing.expectEqual(0x83, code[at - 3]); // CMP r64, imm8 just before it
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
