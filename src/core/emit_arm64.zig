//! Lay out arm64 frames and encode the selected instructions and allocation edits: the
//! arm64 back end, for bodies of integer, pointer and scalar float values that may call C
//! and the runtime, which the image links; a development body gets its PC-table row
//! (`pc_table.zig`). Selection and allocation run with arm64's
//! register environment and rules (`native/arm64/env.zig`); an instruction or operand
//! outside this subset is a gap, reported with what it is (`Gap`).
//!
//! A frame keeps its record (`x29`, `x30`) at its low end, above the outgoing area, with
//! `x29` pointing at it, the callee-saved registers it writes just above (and, in a body C
//! calls, the low halves of `v8`–`v15` C expects kept), then every slot and spill at a
//! positive offset from `x29`; a frame of a page or more probes each page on
//! the way down. A frame holding something aligned past 16 bytes rounds `sp` down to it
//! and keeps the caller's `sp` in a word above the saves. `x16` and `x17` are the emitter's scratch, `v30` and `v31` its vector
//! scratch; `x18` is never touched. Under AddressSanitizer a body whose slots' addresses
//! leave the frame keeps those slots in a slab of their own, its base in `x28`; the sanitizer's
//! entry and exit hooks run after the saves and before the restores, with the inputs or
//! results kept below `sp` around them.
const std = @import("std");
const G = @import("graph.zig");
const M = @import("mir.zig");
const A = @import("allocate.zig");
const Frame = @import("frame.zig");
const JumpTables = @import("jump_table.zig");
const PcTable = @import("pc_table.zig");
const image = @import("../native/image.zig");
const a64 = @import("../native/arm64/encode.zig");
const E = @import("../native/arm64/env.zig");
const Kind = @import("../native/arm64/relocate.zig").Kind;
const runtime = @import("../native/symbols.zig").runtime;
const Bindings = @import("bindings.zig").Set;
const Constant = @import("constant.zig");
const Reg = a64.Reg;

/// What a body uses that this back end doesn't build, in the writer's words.
pub const Gap = struct { what: []const u8 };

pub const Error = std.mem.Allocator.Error || error{Unsupported};

const phys = E.gpr;
const page = 4096;
/// The AddressSanitizer slab's base, through a body that has one.
const slab: Reg = .x28;
/// The farthest offset from its base `stp` and `ldp` of two words reach.
const max_pair = 504;

/// The registers an instruction may write, as the encoder's mask of general registers.
fn writes(set: M.RegSet) u32 {
    return @truncate(set);
}

pub fn fragment(out: std.mem.Allocator, m: *const M.Func, name: image.Name, bindings: Bindings, constants: *Constant.Pool, mode: A.Mode, gap: *Gap) Error!image.Fragment {
    const a = m.a;
    // Calls' stack arguments at the bottom of the frame, the frame record above them.
    const outgoing = std.mem.alignForward(u32, m.outgoing, 16);
    // Under AddressSanitizer, slots whose address leaves the frame live in a slab of their
    // own, which `slab` holds through the body.
    const protected = for (m.slots) |s| {
        if (m.inSlab(s)) break true;
    } else false;
    const reg_reserved = if (protected) E.x(@backingInt(slab)).bit() else 0;
    const p = try A.allocate(m, reg_reserved, mode);
    const tape = @import("mir_tape.zig");
    if (comptime tape.enabled) if (tape.active) |trace| trace.body(m, reg_reserved, mode, p);
    if (@import("builtin").mode == .debug or @import("build_options").verify_lowered) {
        A.check(m, p) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.debug.panic("internal compiler error: core allocation in {s}:{s}: {s}", .{ name.scope, name.spelling, @errorName(err) }),
        };
    }
    // A slot or an outgoing stack record aligned past the 16 bytes AAPCS64 keeps `sp` at
    // realigns the frame: `sp` goes down to a multiple of the strictest, and a word above
    // the saves keeps the caller's `sp`, where the stack inputs are and the return goes.
    var alignment: u64 = m.outgoing_alignment;
    var slab_alignment: u64 = 16;
    for (m.slots) |s| {
        if (m.inSlab(s)) slab_alignment = @max(slab_alignment, s.alignment) else alignment = @max(alignment, s.alignment);
    }
    const realigned = alignment > 16;
    // From the low end: the outgoing area, the frame record, the saves, then the area
    // `Frame.layout` places homes in, its top at the frame's top. A body C calls saves the
    // low halves of v8–v15 C expects kept that it, or a call it makes, may change: Kova's
    // convention keeps no vector register.
    var changed = p.written;
    if (m.c_entry) for (m.insts.items) |i| {
        changed |= i.clobbers;
    };
    var preserved = (p.written & m.env.preserved()) | (if (m.c_entry) changed & m.env.c_saved_low else 0) | if (protected) E.x(@backingInt(slab)).bit() else 0;
    const saves = try a.alloc(Frame.Desc.Save, @popCount(preserved));
    for (saves, 0..) |*save, k| {
        save.* = .{ .reg = .of(@intCast(@ctz(preserved))), .offset = 16 + 8 * @as(i32, @intCast(k)) };
        preserved &= preserved - 1;
    }
    const caller_sp: u64 = 16 + 8 * @as(u64, saves.len);
    const fixed = caller_sp + @as(u64, if (realigned) 8 else 0);
    const layout = Frame.layout(m, p, 0, mode) catch |err| switch (err) {
        error.OutsideExtent => std.debug.panic("internal compiler error: core frame layout in {s}:{s}: a bounded home is used outside its extent", .{ name.scope, name.spelling }),
        else => |x| return x,
    };
    // Positions keep their alignment down from the area's top, so a realigned frame's top,
    // `sp + outgoing + top`, is a multiple of the strictest too.
    const area = std.mem.alignForward(u64, fixed + layout.spill_base + 8 * @as(u64, layout.spill_count), 16);
    const top = std.mem.alignForward(u64, outgoing + area, alignment) - outgoing;
    const desc: Frame.Desc = .{ .size = outgoing + top, .cfa = @intCast(top), .saves = saves };
    // As on x86-64: a body that touches no stack, saves nothing and calls nothing but a
    // panic keeps `x29` and `x30` as its caller left them; a panic path makes the record
    // before its call.
    const frameless = mode == .full and !protected and !realigned and m.sanitize == .none and
        m.trace == .none and !m.c_entry and m.slots.len == 0 and layout.spill_count == 0 and outgoing == 0 and saves.len == 0 and m.leaf();
    // `stack` moves `sp` by two 12-bit immediates, a realigned frame's by up to the
    // alignment more.
    if (desc.size + alignment >= 1 << 24) return unsupported(gap, "a stack frame of 16 MiB or more");
    const slot_offsets = try a.alloc(u64, m.slots.len);
    for (m.slots, layout.positions, slot_offsets) |s, at, *off| off.* = if (m.inSlab(s)) at else top - at;
    // A conditional branch reaches ±1 MiB; past that, the body is encoded again with each
    // one as the inverted branch over a `b`, which reaches ±128 MiB.
    var long = false;
    encode: while (true) : (long = true) {
        var e: Emit = .{ .e = .{ .a = a }, .m = m, .near = !long and m.trace == .none, .constants = constants, .gap = gap, .slot_offsets = slot_offsets, .spill_top = top - layout.spill_base, .edits_list = layout.edits, .pc = .{ .on = m.trace == .linked }, .long = long };
        try e.symbols.append(a, undefined);
        if (frameless) {} else if (realigned) {
            // `sp` rounded down from the frame's size below the caller's is at most the
            // alignment less 16 further: that much more is reserved, each page probed, and
            // `sp` rounded back up into it. x17 keeps the caller's `sp`.
            const reserved = desc.size + alignment - 16;
            try e.reserve(reserved);
            try e.addImm(.x17, Reg.sp, @intCast(reserved));
            try e.addImm(.x16, Reg.sp, @intCast(alignment - 1));
            const bits: u6 = @intCast(@ctz(alignment));
            try e.e.shiftImm(.lsr, .x16, .x16, bits);
            try e.e.shiftImm(.lsl, .x16, .x16, bits);
            try e.e.movSp(Reg.sp, .x16);
        } else try e.reserve(desc.size);
        // `stp` reaches 504 bytes from `sp`; past that the record's address goes through x16.
        if (frameless) {} else if (outgoing <= max_pair) {
            try e.e.pair(false, .signed_offset, .x29, .x30, Reg.sp, @intCast(outgoing));
            try e.addImm(.x29, Reg.sp, outgoing);
        } else {
            try e.addImm(.x16, Reg.sp, outgoing);
            try e.e.pair(false, .signed_offset, .x29, .x30, .x16, 0);
            try e.e.mov(.x, .x29, .x16);
        }
        if (realigned) try e.e.memory(.store, .b8, .x17, .x29, @intCast(caller_sp));
        try e.saves(.store, desc.saves);
        // The sanitizer's entry hooks, with the inputs kept around them: every argument
        // register but the vector ones no input is in, and x8, a C result's address.
        if (m.sanitize == .thread or protected) {
            var inputs: [9 + 8]M.Reg = undefined;
            for (0..9) |k| inputs[k] = E.x(@intCast(k));
            for (0..m.sse_inputs) |k| inputs[9 + k] = E.v(@intCast(k));
            const kept = inputs[0 .. 9 + m.sse_inputs];
            try e.keep(.store, kept);
            if (protected) {
                try e.e.imm(.x0, layout.slab);
                try e.e.imm(.x1, slab_alignment);
                try e.call(runtime("kova_asan_frame_enter"));
                try e.e.mov(.x, slab, .x0);
            } else {
                // The caller's PC, from the frame record.
                try e.e.memory(.load, .b8, .x0, .x29, 8);
                try e.call(runtime("kova_tsan_enter"));
            }
            try e.keep(.load, kept);
        }
        for (m.quads.inputs.items) |q| {
            const base, const offset = e.slotAt(q.slot);
            try e.e.vectorMemory(false, .q, q.part.loc.reg.fpr, base, offset + q.part.offset);
        }
        var quad: usize = 0;
        const addresses = try a.alloc(usize, m.insts.items.len);
        // The instruction before was written as a pair with this one (`Emit.pair`).
        var paired = false;
        for (m.insts.items, p.points, addresses, 0..) |i, point, *address, index| {
            const next_index: u32 = @intCast(index + 1);
            address.* = e.e.at();
            e.inst = @intCast(index);
            if (paired) {
                paired = false;
                try e.edits(point.after);
                continue;
            }
            if (!point.emits(i)) {
                try e.edits(point.after);
                continue;
            }
            try e.edits(point.before);
            if (i.op == .jump) try e.edits(point.after);
            const src = p.uses[i.src.start..][0..i.src.len];
            // An instruction with no result that still computes one writes scratch: x16, or
            // v31 for a floating-point result.
            const def_vec = if (point.def) |d| E.isVec(d) else false;
            const dst: Reg = if (point.def) |d| (if (def_vec) .x16 else phys(d)) else .x16;
            const vdst: u5 = if (def_vec) E.vec(point.def.?) else E.vec_scratch[0];
            e.e.writes = writes(i.clobbers | if (point.def) |d| d.bit() else 0);
            // Every integer register value is canonical: its type's low bits, sign- or
            // zero-extended to 64, so an instruction whose result is narrower extends it after
            // (below). Where the result is canonical already, it doesn't: a bitwise result of
            // canonical inputs, a right shift's in the type's own signedness, a conversion
            // extended as it moves, a select of canonical arms, a private body's parameters and
            // a private call's result, which the other side made canonical, and an add,
            // subtract, multiply or left shift of a u32 in the 32-bit form (`w32`), whose write
            // clears the upper half.
            const ty: ?G.Ty = if (i.dst) |d| m.types.items[@backingInt(d.value)] else null;
            const w32 = if (ty) |t| !def_vec and t == .int and t.int.bits == 32 and !t.int.signed else false;
            const lane: a64.Width = if (w32) .w else .x;
            var extended_already = false;
            switch (i.op) {
                // A private caller and callee keep their values canonical; C doesn't.
                .parameter => extended_already = !m.c_entry,
                // A later lane of a private call's result, which the callee made canonical.
                .call_part => extended_already = true,
                .imm, .address => try e.materialize(i.op, dst, ty.?),
                .canonical => |to| extended_already = try e.canonical(to, point.def.?, src[0]),
                .alu => |op| {
                    switch (op) {
                        .add => try e.e.arith(.add, lane, dst, phys(src[0]), phys(src[1]), .lsl, 0),
                        .sub => try e.e.arith(.sub, lane, dst, phys(src[0]), phys(src[1]), .lsl, 0),
                        .bit_and => try e.e.logic(.bit_and, .x, dst, phys(src[0]), phys(src[1])),
                        .bit_or => try e.e.logic(.bit_or, .x, dst, phys(src[0]), phys(src[1])),
                        .bit_xor => try e.e.logic(.bit_xor, .x, dst, phys(src[0]), phys(src[1])),
                    }
                    extended_already = w32 or (op != .add and op != .sub);
                },
                .alu_imm => |op| switch (op.op) {
                    .add, .sub => {
                        const value: i64 = if (op.op == .add) op.value else -@as(i64, op.value);
                        if (w32 and @abs(value) < 4096) {
                            try e.e.arithImm(if (value < 0) .sub else .add, .w, dst, phys(src[0]), @intCast(@abs(value)), false);
                            extended_already = true;
                        } else try e.addImm(dst, phys(src[0]), value);
                    },
                    .bit_and, .bit_or, .bit_xor => {
                        const value: u64 = @bitCast(op.value);
                        const logic: a64.Logic = switch (op.op) {
                            .bit_and => .bit_and,
                            .bit_or => .bit_or,
                            else => .bit_xor,
                        };
                        if (value == std.math.maxInt(u64)) switch (op.op) {
                            .bit_and => try e.e.mov(.x, dst, phys(src[0])),
                            .bit_or => try e.e.imm(dst, value),
                            else => try e.e.not(dst, phys(src[0])),
                        } else if (a64.bitmask(value) != null)
                            try e.e.logicImm(logic, .x, dst, phys(src[0]), value)
                        else {
                            try e.e.imm(.x16, value);
                            try e.e.logic(logic, .x, dst, phys(src[0]), .x16);
                        }
                        extended_already = ty.?.extend(value) == value;
                    },
                },
                // A narrow result is extended after unless the 32-bit form wrote it (`w32`), or
                // a bitwise operation of canonical inputs did: of an operand shifted in its
                // type's kind, and inverted only for `bic`, as `~` of a zero-extended value isn't.
                .alu_mem, .alu_rmw => unreachable, // `Rules.memory_operands` is x86-64's
                .alu_shifted => |s| {
                    const rn = if (src.len == 2) phys(src[0]) else Reg.zr;
                    const rm = phys(src[src.len - 1]);
                    const shift = shiftOf(s.shift);
                    switch (s.op) {
                        .add => try e.e.arith(.add, lane, dst, rn, rm, shift, @intCast(s.count)),
                        .sub => try e.e.arith(.sub, lane, dst, rn, rm, shift, @intCast(s.count)),
                        .bit_and => try e.e.logicShifted(.bit_and, lane, dst, rn, rm, shift, @intCast(s.count), s.invert),
                        .bit_or => try e.e.logicShifted(.bit_or, lane, dst, rn, rm, shift, @intCast(s.count), s.invert),
                        .bit_xor => try e.e.logicShifted(.bit_xor, lane, dst, rn, rm, shift, @intCast(s.count), s.invert),
                    }
                    extended_already = w32 or (s.op != .add and s.op != .sub and (s.count == 0 or rightInKind(s.shift, ty.?)) and (!s.invert or s.op == .bit_and));
                },
                .mul => {
                    try e.e.multiplyAdd(lane, false, dst, phys(src[0]), phys(src[1]), Reg.zr);
                    extended_already = w32;
                },
                .mul_imm => |value| try e.multiplyBy(dst, phys(src[0]), @intCast(value)),
                .div => |d| if (d.remainder) {
                    try e.e.divide(.x, d.signed, .x16, phys(src[0]), phys(src[1]));
                    try e.e.multiplyAdd(.x, true, dst, .x16, phys(src[1]), phys(src[0]));
                } else try e.e.divide(.x, d.signed, dst, phys(src[0]), phys(src[1])),
                .shift => |op| if (op.rotates()) {
                    extended_already = try e.rotate(op == .rotate_left, ty.?, dst, phys(src[0]), .{ .register = phys(src[1]) });
                } else {
                    try e.e.shiftReg(.x, shiftOf(op), dst, phys(src[0]), phys(src[1]));
                    extended_already = rightInKind(op, ty.?);
                },
                // A count past 63 wraps, as x86-64's does.
                .shift_imm => |s| if (s.op.rotates()) {
                    extended_already = try e.rotate(s.op == .rotate_left, ty.?, dst, phys(src[0]), .{ .count = s.count });
                } else if (w32 and s.op == .left and s.count < 32) {
                    try e.e.shiftLeft32(dst, phys(src[0]), @intCast(s.count));
                    extended_already = true;
                } else {
                    try e.e.shiftImm(shiftOf(s.op), dst, phys(src[0]), @truncate(s.count));
                    extended_already = rightInKind(s.op, ty.?);
                },
                .lea => |shift| try e.e.arith(.add, .x, dst, phys(src[0]), phys(src[1]), .lsl, shift),
                // A copy as `mov`, which the core renames away; `add #0` takes a cycle.
                .lea_disp => |disp| if (disp == 0) try e.e.mov(.x, dst, phys(src[0])) else try e.addImm(dst, phys(src[0]), disp),
                .load, .store => |mem| if (mem.ty.isFloat())
                    try e.floatAccess(i.op == .load, mem, M.memoryOperands(i.op, src), vdst)
                else if (point.after.len == 0 and index + 1 < m.insts.items.len and try e.pair(p, index)) {
                    paired = true;
                } else try e.access(i.op == .load, mem, M.memoryOperands(i.op, src), dst),
                .compare => |cmp| {
                    if (!cmp.again) try e.compare(cmp, src);
                    if (i.dst != null) try e.e.set(dst, try e.cond(cmp.cond));
                },
                .scalar_select => |s| {
                    var arms: [2]Reg = .{ Reg.zr, Reg.zr };
                    var next: usize = 0;
                    for (&arms, 0..) |*arm, k| if (s.zero == null or @backingInt(s.zero.?) != k) {
                        arm.* = phys(src[next]);
                        next += 1;
                    };
                    const on = if (s.cond) |x| try e.cond(x) else on: {
                        try e.e.logic(.ands, .x, Reg.zr, phys(src[next]), phys(src[next]));
                        break :on .ne;
                    };
                    try e.e.select(dst, arms[1], arms[0], on);
                    // Canonical arms, a canonical result.
                    extended_already = true;
                },
                .set_site => |site| e.pc.note(site.*, try e.location(dst, site.*)),
                .note_site => |site| e.pc.note(site.*, try e.siteText(site.*)),
                .note_access => |site| try e.pc.access(a, e.e.at(), try e.siteText(site.*)),
                .data_addr => |data| try e.text(dst, data),
                .static_addr => |data| try e.static(dst, data.*),
                .sym_addr => |id| try e.codeAddress(dst, bindings.callbacks[@backingInt(id)]),
                .witness_addr => |id| try e.codeAddress(dst, bindings.witnesses[@backingInt(id)]),
                .closure_addr => |id| try e.codeAddress(dst, bindings.closures[@backingInt(id)]),
                .entry_addr => |id| try e.codeAddress(dst, bindings.private[@backingInt(id)]),
                .outline_addr => |id| try e.codeAddress(dst, bindings.outlines[@backingInt(id)]),
                .call => |code| {
                    try e.call(switch (code) {
                        .entry => |id| bindings.private[@backingInt(id)],
                        .closure => |id| bindings.closures[@backingInt(id)],
                        .outline => |id| bindings.outlines[@backingInt(id)],
                    });
                    // The private callee returns it canonical.
                    extended_already = true;
                },
                .call_indirect => |c| {
                    try e.quadArgs(&quad, c.quads, src);
                    try e.e.branchRegister(true, phys(src[src.len - 1]));
                    try e.pc.called(a, e.e.at());
                    if (c.record) |parts| try e.recordParts(.store, parts, phys(src[0]));
                },
                .jump => |to| if (m.blocks[@backingInt(to)] != next_index) try e.jump(to, null),
                .branch => |br| {
                    const inverted = m.blocks[@backingInt(br.yes)] == next_index;
                    const to = if (inverted) br.no else br.yes;
                    // A test of a register against zero is one `cbz` or `cbnz`, no flags.
                    if (yesWhenNonzero(br.cmp)) |nonzero|
                        try e.jumpZero(to, nonzero != inverted, phys(src[0]))
                    else {
                        const on: a64.Cond = switch (br.cmp.?) {
                            .int => |int| c: {
                                try e.compare(int, src);
                                break :c try e.cond(int.cond);
                            },
                            .float => |float| try e.floatCompare(float, src),
                        };
                        try e.jump(to, if (inverted) on.invert() else on);
                    }
                    if (!inverted and m.blocks[@backingInt(br.no)] != next_index) try e.jump(br.no, null);
                },
                .switch_ => |sw| try e.dispatch(sw, src, next_index),
                .exit_nonzero => |f| try e.jumpZero(f, false, phys(src[0])),
                // A bound of low ones past an immediate's reach (`u32.MAX`): a test of the
                // bits above it, `tst x0, #0xffffffff00000000`.
                .exit_limit => |f| if (f.bound >= 4096 and f.bound != std.math.maxInt(u64) and std.math.isPowerOfTwo(f.bound + 1)) {
                    try e.e.logicImm(.ands, .x, Reg.zr, phys(src[0]), ~f.bound);
                    try e.jump(f.failure, .ne);
                } else {
                    try e.compareImm(phys(src[0]), f.bound);
                    try e.jump(f.failure, .hi);
                },
                .exit_bounds => |f| {
                    try e.e.arith(.subs, .x, Reg.zr, phys(src[0]), phys(src[1]), .lsl, 0);
                    try e.jump(f.failure, .hs);
                },
                .exit_byte_order => |f| {
                    try e.compareImm(phys(src[0]), f.width);
                    try e.jump(f.failure, .ne);
                },
                .exit_slice => |s| {
                    var next: usize = 1;
                    if (s.end) {
                        try e.e.arith(.subs, .x, Reg.zr, phys(src[next]), phys(src[0]), .lsl, 0);
                        try e.jump(s.failure, if (s.inclusive) .hs else .hi);
                        next += 1;
                    }
                    if (s.start) {
                        try e.e.arith(.subs, .x, Reg.zr, phys(src[next]), phys(src[next + 1]), .lsl, 0);
                        try e.jump(s.failure, .hi);
                    }
                },
                .exit_alu => |fit| try e.checkedArithmetic(fit, src, dst),
                .exit_overflow => |fit| try e.overflow(fit, src, dst),
                .panic => |panic| {
                    if (frameless) {
                        e.e.writes = a64.Encoder.unrestricted;
                        try e.e.pair(false, .pre_index, .x29, .x30, Reg.sp, -16);
                        try e.e.movSp(.x29, Reg.sp);
                    }
                    const site = !panic.site.inherited;
                    switch (panic.reason) {
                        .message => |message| {
                            try e.text(.x0, message);
                            if (site) _ = try e.location(.x1, panic.site);
                            try e.call(runtime("kova_panic"));
                        },
                        .inline_message => |inlined| {
                            try e.text(.x0, inlined.message);
                            _ = try e.location(.x1, panic.site);
                            try e.text(.x2, inlined.name);
                            // The suspended caller's line is that of the inlined call.
                            e.pc.next = try e.location(.x3, inlined.caller);
                            try e.call(runtime("kova_inline_panic"));
                        },
                        .dynamic => {
                            if (site) _ = try e.location(.x1, panic.site);
                            try e.call(runtime("kova_panic"));
                        },
                        .index => {
                            if (site) _ = try e.location(.x2, panic.site);
                            try e.call(runtime("kova_index_fail"));
                        },
                        .byte_order => |b| {
                            try e.e.imm(.x0, b.width);
                            if (site) _ = try e.location(.x2, panic.site);
                            try e.call(runtime("kova_endian_length"));
                        },
                        .slice => |s| {
                            if (s.start == null) try e.e.imm(.x1, 0);
                            if (s.end == null) try e.e.imm(.x2, 0);
                            try e.e.imm(.x3, s.flags());
                            if (site) _ = try e.location(.x4, panic.site);
                            try e.call(runtime("kova_native_slice_fail"));
                        },
                    }
                    try e.e.brk(1);
                },
                .ret => |record| {
                    e.e.writes = a64.Encoder.unrestricted;
                    // The slab retired and the sanitizer's exit hook, with the results kept.
                    if (m.sanitize == .thread or protected) {
                        try e.keep(.store, src);
                        if (protected) {
                            try e.e.mov(.x, .x0, slab);
                            try e.call(runtime("kova_asan_frame_leave"));
                        } else try e.call(runtime("kova_tsan_exit"));
                        try e.keep(.load, src);
                    }
                    if (record) |parts| {
                        // The record's address out of the registers its parts load into.
                        const base = phys(src[0]);
                        if (@backingInt(base) < 8) try e.e.mov(.x, .x16, base);
                        try e.recordParts(.load, parts, if (@backingInt(base) < 8) .x16 else base);
                    }
                    try e.saves(.load, desc.saves);
                    if (frameless) {} else if (realigned) {
                        try e.e.memory(.load, .b8, .x16, .x29, @intCast(caller_sp));
                        try e.e.pair(true, .signed_offset, .x29, .x30, .x29, 0);
                        try e.e.movSp(Reg.sp, .x16);
                    } else if (outgoing <= max_pair) {
                        try e.e.pair(true, .signed_offset, .x29, .x30, Reg.sp, @intCast(outgoing));
                        try e.stack(.add, desc.size);
                    } else {
                        try e.e.movSp(Reg.sp, .x29);
                        try e.e.pair(true, .signed_offset, .x29, .x30, Reg.sp, 0);
                        try e.stack(.add, top);
                    }
                    try e.e.ret();
                },
                // The caller's stack arguments start where its `sp` was: the top of this
                // frame, or the address a realigned one keeps. Each is read at its own size
                // and widened by its sign: the rest of its slot is the caller's to leave
                // undefined, and on Apple's arm64, which packs them, the next arguments' bytes.
                .stack_parameter => |offset| {
                    const size = scalarSize(ty.?.bytes()) orelse return e.gapOf("a stack parameter of this width");
                    const how: a64.Encoder.Access = if (signed(ty.?)) .load_signed else .load;
                    if (realigned) {
                        try e.e.memory(.load, .b8, .x16, .x29, @intCast(caller_sp));
                        try e.e.memory(how, size, dst, .x16, offset);
                    } else try e.e.memory(how, size, dst, .x29, @as(i64, desc.cfa) + offset);
                },
                .stack_record => |offset| if (realigned) {
                    try e.e.memory(.load, .b8, .x16, .x29, @intCast(caller_sp));
                    try e.addImm(dst, .x16, offset);
                } else try e.addImm(dst, .x29, @as(i64, desc.cfa) + offset),
                // Exactly the argument's bytes: Apple's arm64 packs stack arguments by size,
                // so a wider store would reach the next one's.
                .stack_arg => |arg| if (E.isVec(src[0]))
                    try e.e.vectorMemory(false, if (arg.bytes == 4) .s else .d, E.vec(src[0]), Reg.sp, arg.offset)
                else
                    try e.e.memory(.store, scalarSize(arg.bytes) orelse return e.gapOf("a stack argument of this width"), phys(src[0]), Reg.sp, arg.offset),
                .stack_copy => |copy| {
                    // Whole words: the record's home and its outgoing slot are rounded to them.
                    var k: u32 = 0;
                    while (k < copy.bytes) : (k += 8) {
                        try e.e.memory(.load, .b8, .x16, phys(src[0]), k);
                        try e.e.memory(.store, .b8, .x16, Reg.sp, copy.offset + k);
                    }
                },
                .foreign_call => |c| {
                    try e.quadArgs(&quad, c.quads, src);
                    try e.call(bindings.imports[@backingInt(c.callee)]);
                    if (c.record) |parts| try e.recordParts(.store, parts, phys(src[0]));
                },
                .import_addr => |id| try e.codeAddress(dst, bindings.imports[@backingInt(id)]),
                .runtime_call => |rt| {
                    const callee = @import("runtime.zig").name(rt, bindings.hosted);
                    try e.call(callee);
                },
                .hash_seed => try e.hashSeed(dst),
                // Every chunk is read before any is written: the ranges may overlap.
                .copy => |bytes| for (0..2) |pass| for (0..bytes / 16) |k| {
                    const load = pass == 0;
                    try e.e.vectorMemory(load, .q, @intCast(k), phys(src[@intFromBool(load)]), @intCast(k * 16));
                },
                // Pairs of the zero register, then words; a shorter last part by a word
                // that ends at the last byte.
                .zero => |bytes| {
                    var off: u32 = 0;
                    while (off + 16 <= bytes) : (off += 16) try e.e.pair(false, .signed_offset, Reg.zr, Reg.zr, phys(src[0]), @intCast(off));
                    while (off < bytes) : (off += 8) try e.e.memory(.store, .b8, Reg.zr, phys(src[0]), @min(off, bytes - 8));
                },
                // A bounded home's markers emit nothing: frame layout reads them. Another's
                // are a slab slot's, poisoned outside its lifetime.
                .lifetime => |life| if (!m.slots[@backingInt(life.slot)].bounded) {
                    const s = m.slots[@backingInt(life.slot)];
                    const base, const offset = e.slotAt(life.slot);
                    try e.addImm(.x0, base, offset);
                    try e.e.imm(.x1, std.mem.alignForward(u64, @max(1, s.size), 8));
                    try e.e.imm(.x2, @intFromBool(life.live));
                    try e.call(runtime("kova_asan_lifetime"));
                },
                // The address is in x0 and a block's size in x1, as selection placed them.
                .sanitizer_access => |access| {
                    if (access.size) |n| try e.e.imm(.x1, n);
                    const hook: [2][:0]const u8 = switch (m.sanitize) {
                        .none => unreachable,
                        .address => .{ "kova_asan_read", "kova_asan_write" },
                        .thread => .{ "kova_tsan_read", "kova_tsan_write" },
                    };
                    try e.call(runtime(hook[@intFromBool(access.write)]));
                },
                .exit_conversion => |c| if (c.to == .f32)
                    try e.roundsToInfinity(c.failure, E.vec(src[0]))
                else if (c.from.isFloat())
                    try e.floatOutside(c, E.vec(src[0]))
                else
                    try e.conversion(c, phys(src[0])),
                .float_const => |bits| try e.floatConst(floatWidth(m.types.items[@backingInt(i.dst.?.value)]), vdst, bits),
                .float_sqrt => |width| try e.e.floatSqrt(floatOf(width), vdst, E.vec(src[0])),
                // A 32-bit `rev` clears the upper half; a u16's swapped bytes are the
                // top two of the 32-bit swap.
                .byte_swap => |bits| {
                    try e.e.byteSwap(if (bits == 64) .x else .w, dst, phys(src[0]));
                    if (bits == 16) try e.e.shiftImm(.lsr, dst, dst, 16);
                    extended_already = true;
                },
                // A one-input form reads the same value twice.
                .float_alu => |op| try e.e.floatArith(floatOf(op.width), switch (op.op) {
                    .add => .add,
                    .sub => .sub,
                    .mul => .mul,
                    .div => .div,
                }, vdst, E.vec(src[0]), E.vec(src[src.len - 1])),
                .float_compare => |cmp| try e.e.set(dst, try e.floatCompare(cmp, src)),
                .float_convert => |from| try e.e.floatConvert(floatOf(from), vdst, E.vec(src[0])),
                // An integer below 64 bits is canonical in 64, so converts as a signed one.
                .int_to_float => |c| try e.e.intToFloat(floatOf(c.width), !c.wide, vdst, phys(src[0])),
                // The core guard before it proves the value fits.
                .float_to_int => |c| try e.e.floatToInt(floatOf(c.width), !c.wide, dst, E.vec(src[0])),
            }
            if (ty) |t| if (!def_vec and !extended_already and i.op != .imm and i.op != .set_site and i.op != .compare and i.op != .load and i.op != .stack_parameter and i.op != .exit_overflow and i.op != .exit_alu)
                try e.e.extend(dst, dst, t.bytes() * 8, signed(t));
            e.e.writes = a64.Encoder.unrestricted;
            if (i.op != .jump) try e.edits(point.after);
        }
        if (!long) try e.fuseJumps(addresses, p.points);
        for (e.jumps.items) |j| a64.Encoder.patch(e.e.code.items, j.at, addresses[m.blocks[@backingInt(j.to)].?]) catch {
            if (long) return unsupported(gap, "a body past a branch's 128 MiB");
            continue :encode;
        };
        for (e.local_jumps.items) |j| a64.Encoder.patch(e.e.code.items, j[0], j[1]) catch {
            if (long) return unsupported(gap, "a body past a branch's 128 MiB");
            continue :encode;
        };
        const body_size = e.e.code.items.len;
        if (e.near) {
            // The body's own texts and tables after its code, each reached by one `adr`.
            const base = std.mem.alignForward(usize, body_size, e.tail_alignment);
            try e.e.code.appendNTimes(a, 0, base - body_size);
            try e.e.code.appendSlice(a, e.tail.items);
            for (e.nears.items) |n| {
                const delta = @as(i64, @intCast(base + n.offset)) - @as(i64, @intCast(n.at));
                if (delta >= 1 << 20) continue :encode;
                const word = std.mem.readInt(u32, e.e.code.items[n.at..][0..4], .little);
                const imm: u21 = @intCast(delta);
                std.mem.writeInt(u32, e.e.code.items[n.at..][0..4], word | @as(u32, imm & 3) << 29 | @as(u32, imm >> 2) << 5, .little);
            }
            for (e.tables.list.items) |*t| t.anchor = base + t.offset;
            try e.tables.patch(e.e.code.items[base..], m.blocks, addresses);
        } else try e.tables.patch(e.data.items, m.blocks, addresses);
        e.symbols.items[0] = .{ .linkage = .{ .global = .{ .name = name, .range = .{ .section = 0, .size = body_size } } } };
        const code: image.Section = .{ .permissions = .code, .alignment = .@"16", .bytes = try out.dupe(u8, e.e.code.items) };
        const table: ?[]const u8 = if (m.trace != .none) try PcTable.row(out, .{
            .a = a,
            .code_size = e.e.code.items.len,
            .data = &e.data,
            .data_alignment = &e.data_alignment,
            .symbols = &e.symbols,
            .fixups = &e.fixups,
            .rel32 = Kind.prel32.tag(),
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
}

/// Whether a branch on `cmp` tests a register against zero, and if so whether it takes
/// its `yes` edge when the register is nonzero: a bool (no compare), or an integer
/// compared with an immediate 0 for equality, or unsigned `<= 0` and `> 0`.
fn yesWhenNonzero(cmp: @FieldType(@FieldType(M.Op, "branch"), "cmp")) ?bool {
    const c = cmp orelse return true;
    const int = switch (c) {
        .int => |int| int,
        .float => return null,
    };
    if (int.imm != 0) return null;
    return switch (int.cond) {
        .not_equal, .above => true,
        .equal, .below_equal => false,
        else => null,
    };
}

fn unsupported(gap: *Gap, what: []const u8) error{Unsupported} {
    gap.what = what;
    return error.Unsupported;
}

fn shiftOf(s: M.Shift) a64.Shift {
    return switch (s) {
        .left => .lsl,
        .right => .lsr,
        .arithmetic_right => .asr,
        .rotate_left, .rotate_right => unreachable, // `Emit.rotate`
    };
}

fn floatOf(width: M.FloatWidth) a64.Encoder.Float {
    return if (width == .single) .single else .double;
}

fn floatWidth(t: G.Ty) a64.Encoder.Float {
    return if (t == .f32) .single else .double;
}

fn signed(t: G.Ty) bool {
    return t == .int and t.int.signed;
}

/// Whether a right shift of a canonical `ty` keeps it canonical: a logical one of an
/// unsigned value, an arithmetic one of a signed value.
fn rightInKind(op: M.Shift, ty: G.Ty) bool {
    if (ty != .int) return false;
    return switch (op) {
        .left => false,
        .right => !ty.int.signed,
        .arithmetic_right => ty.int.signed,
        .rotate_left, .rotate_right => false,
    };
}

/// The general-register access of a scalar of `bytes`, if one has that width.
fn scalarSize(bytes: u32) ?a64.Encoder.Size {
    return switch (bytes) {
        1 => .b1,
        2 => .b2,
        4 => .b4,
        8 => .b8,
        else => null,
    };
}

fn rawInt(value: i128) u64 {
    return @truncate(@as(u128, @bitCast(value)));
}

const Emit = struct {
    e: a64.Encoder,
    m: *const M.Func,
    constants: *Constant.Pool,
    gap: *Gap,
    /// By slot: its offset from `x29`.
    slot_offsets: []const u64,
    /// Spill `k` is at `x29 + spill_top - 8 * (k + 1)`.
    spill_top: u64,
    /// The allocation's edits, with the frame's spill numbers.
    edits_list: []const A.Edit,
    pc: PcTable.Calls,
    /// Every conditional branch to a block as the inverted one over a `b`.
    long: bool,
    /// Each jump to a block: its offset, target and the instruction that wrote it.
    jumps: std.ArrayList(struct { at: usize, to: G.Block, inst: u32 }) = .empty,
    /// The instruction being written.
    inst: u32 = 0,
    tables: JumpTables = .{},
    local_jumps: std.ArrayList([2]usize) = .empty,
    data: std.ArrayList(u8) = .empty,
    data_alignment: u32 = 1,
    /// A body with no PC table keeps its texts and jump tables after its code, in one
    /// section with it, where one `adr` reaches them (±1 MiB; a body past that is encoded
    /// again with them in `data`): the tail and the `adr`s to patch.
    near: bool,
    tail: std.ArrayList(u8) = .empty,
    tail_alignment: u32 = 4,
    nears: std.ArrayList(struct { at: usize, offset: usize }) = .empty,
    /// The data's word holding the hash seed's address, once a read needs it (`hashSeed`).
    seed_slot: ?usize = null,
    symbols: std.ArrayList(image.Symbol) = .empty,
    fixups: std.ArrayList(image.Fixup) = .empty,

    fn gapOf(w: *Emit, what: []const u8) error{Unsupported} {
        return unsupported(w.gap, what);
    }

    /// `sp` moved down by `size`, touching each page on the way so a frame never steps
    /// over the guard page below the stack: the caller's call wrote the page `sp` is in.
    fn reserve(w: *Emit, size: u64) !void {
        if (size < page) return w.stack(.sub, size);
        const pages = size & ~@as(u64, page - 1);
        if (pages == page) {
            try w.e.arithImm(.sub, .x, Reg.sp, Reg.sp, 1, true);
            try w.e.memory(.store, .b8, Reg.zr, Reg.sp, 0);
        } else {
            // x16: where the page loop stops.
            try w.e.movSp(.x16, Reg.sp);
            try w.e.imm(.x17, pages);
            try w.e.arith(.sub, .x, .x16, .x16, .x17, .lsl, 0);
            const loop = w.e.at();
            try w.e.arithImm(.sub, .x, Reg.sp, Reg.sp, 1, true);
            try w.e.memory(.store, .b8, Reg.zr, Reg.sp, 0);
            try w.e.movSp(.x17, Reg.sp);
            try w.e.arith(.subs, .x, Reg.zr, .x17, .x16, .lsl, 0);
            const back = try w.e.branchIf(.ne);
            a64.Encoder.patch(w.e.code.items, back, loop) catch unreachable;
        }
        if (size != pages) {
            try w.stack(.sub, size - pages);
            try w.e.memory(.store, .b8, Reg.zr, Reg.sp, 0);
        }
    }

    /// `sp` moved down (`sub`) or up (`add`) by a frame of under 16 MiB.
    fn stack(w: *Emit, op: a64.Arith, size: u64) !void {
        if (size >> 12 != 0) try w.e.arithImm(op, .x, Reg.sp, Reg.sp, @intCast(size >> 12), true);
        if (size & 0xfff != 0) try w.e.arithImm(op, .x, Reg.sp, Reg.sp, @intCast(size & 0xfff), false);
    }

    /// `rd = rn + value`: below 16 MiB as one or two 12-bit immediates, so either may be
    /// `sp`; past that through x16, and neither may be `sp`, which the register form reads
    /// as the zero register.
    fn addImm(w: *Emit, rd: Reg, rn: Reg, value: i64) !void {
        const op: a64.Arith = if (value < 0) .sub else .add;
        const magnitude = @abs(value);
        if (magnitude < 1 << 24) {
            if (magnitude >> 12 == 0) return w.e.arithImm(op, .x, rd, rn, @intCast(magnitude), false);
            try w.e.arithImm(op, .x, rd, rn, @intCast(magnitude >> 12), true);
            if (magnitude & 0xfff != 0) try w.e.arithImm(op, .x, rd, rd, @intCast(magnitude & 0xfff), false);
            return;
        }
        if (rd == Reg.sp or rn == Reg.sp) @panic("internal compiler error: arm64: an offset from sp past 16 MiB");
        try w.e.imm(.x16, @bitCast(value));
        try w.e.arith(.add, .x, rd, rn, .x16, .lsl, 0);
    }

    /// `rd = rn * value`, a multiplier selection's `shift_add` rule admits: `value` is
    /// `2^k`, `2^k + 1` or `2^k - 1` times `2^j`, made of a shift, an add or subtract of a
    /// shifted register, and a shift.
    fn multiplyBy(w: *Emit, rd: Reg, rn: Reg, value: u32) !void {
        const j: u5 = @intCast(@ctz(value));
        const odd = value >> j;
        if (odd == 1) return w.e.shiftImm(.lsl, rd, rn, j);
        if (std.math.isPowerOfTwo(odd - 1)) {
            try w.e.arith(.add, .x, rd, rn, rn, .lsl, @intCast(std.math.log2_int(u32, odd - 1)));
        } else {
            try w.e.shiftImm(.lsl, .x16, rn, @intCast(std.math.log2_int(u32, odd + 1)));
            try w.e.arith(.sub, .x, rd, .x16, rn, .lsl, 0);
        }
        if (j != 0) try w.e.shiftImm(.lsl, rd, rd, j);
    }

    /// The saved registers at their offsets from x29, two general ones in adjacent words
    /// by one `stp` or `ldp`.
    fn saves(w: *Emit, how: a64.Encoder.Access, list: []const Frame.Desc.Save) !void {
        var k: usize = 0;
        while (k < list.len) : (k += 1) {
            const s = list[k];
            if (k + 1 < list.len) {
                const next = list[k + 1];
                if (!E.isVec(s.reg) and !E.isVec(next.reg) and next.offset == s.offset + 8 and
                    @rem(s.offset, 8) == 0 and s.offset >= -512 and s.offset <= max_pair)
                {
                    try w.e.pair(how == .load, .signed_offset, phys(s.reg), phys(next.reg), .x29, @intCast(s.offset));
                    k += 1;
                    continue;
                }
            }
            try w.save(how, s);
        }
    }

    /// A saved register at its offset from x29: a general one whole, a vector one's low half.
    fn save(w: *Emit, how: a64.Encoder.Access, s: Frame.Desc.Save) !void {
        if (E.isVec(s.reg)) return w.e.vectorMemory(how == .load, .d, E.vec(s.reg), .x29, s.offset);
        try w.e.memory(how, .b8, phys(s.reg), .x29, s.offset);
    }

    fn edits(w: *Emit, range: G.Range) !void {
        const list = w.edits_list[range.start..][0..range.len];
        var k: usize = 0;
        while (k < list.len) : (k += 1) {
            if (k + 1 < list.len and try w.spillPair(list[k], list[k + 1])) {
                k += 1;
                continue;
            }
            try w.edit(list[k]);
        }
    }

    /// Two spills of general registers to adjacent spill slots as one `stp` where it reaches
    /// them: whether it wrote them. Reloads stay apart (`pair`).
    fn spillPair(w: *Emit, first: A.Edit, second: A.Edit) !bool {
        const Word = struct { reg: M.Reg, slot: u32 };
        var words: [2]Word = undefined;
        for ([_]A.Edit{ first, second }, &words) |move, *word| {
            word.* = switch (move) {
                .spill, .save, .argument => |v| .{ .reg = v.from, .slot = v.spill },
                else => return false,
            };
            if (E.isVec(word.reg)) return false;
        }
        // Slot `k + 1` is the word below slot `k`.
        if (words[0].slot == words[1].slot + 1) std.mem.swap(Word, &words[0], &words[1]);
        if (words[1].slot != words[0].slot + 1) return false;
        const offset: i64 = @intCast(w.spill_top - 8 * (@as(u64, words[1].slot) + 1));
        if (!a64.Encoder.pairReaches(.b8, offset)) return false;
        try w.e.pairOf(.store, .b8, phys(words[1].reg), phys(words[0].reg), .x29, offset);
        return true;
    }

    /// Store `k` and the next instruction, two stores of adjacent words of one base with no
    /// allocation edit between them, as one `stp` where it reaches them (`Pairs (arm64)` in
    /// machine.md): whether it wrote them. Loads stay apart: on Apple's cores an `ldp` whose
    /// upper word a store still in flight wrote alone waits about five cycles more than two
    /// `ldr`s, which Lox's `trees` met at every field update (+10% cycles).
    fn pair(w: *Emit, p: A.Plan, k: usize) !bool {
        const m = w.m;
        const first = m.insts.items[k];
        const second = m.insts.items[k + 1];
        if (second.block != first.block or first.op != .store or second.op != .store) return false;
        const mems = [2]M.Memory{ first.op.store, second.op.store };
        const ty = mems[0].ty;
        if (ty.isFloat() or mems[1].ty.isFloat() or ty.bytes() != mems[1].ty.bytes() or (ty.bytes() != 4 and ty.bytes() != 8)) return false;
        if (p.points[k + 1].before.len != 0) return false;
        var regs: [2]Reg = undefined;
        var bases: [2]Reg = undefined;
        var offsets: [2]i64 = undefined;
        for ([_]M.Inst{ first, second }, mems, 0..) |inst, mem, n| {
            if (mem.index_shift != null) return false;
            const src = M.memoryOperands(inst.op, p.uses[inst.src.start..][0..inst.src.len]);
            if (mem.slot) |slot| {
                const base, const at = w.slotAt(slot);
                bases[n] = base;
                offsets[n] = at + mem.offset;
            } else {
                bases[n] = phys(src.address[0]);
                offsets[n] = mem.offset;
            }
            regs[n] = if (src.value) |v| phys(v.*) else Reg.zr;
        }
        if (bases[0] != bases[1]) return false;
        const bytes: i64 = ty.bytes();
        const low: usize = if (offsets[1] == offsets[0] + bytes) 0 else if (offsets[0] == offsets[1] + bytes) 1 else return false;
        const size: a64.Encoder.Size = if (bytes == 8) .b8 else .b4;
        if (!a64.Encoder.pairReaches(size, offsets[low])) return false;
        try w.e.pairOf(.store, size, regs[low], regs[1 - low], bases[0], offsets[low]);
        return true;
    }

    fn edit(w: *Emit, move: A.Edit) !void {
        switch (move) {
            .move => |v| if (v.to != v.from) switch (@as(u2, @intFromBool(E.isVec(v.to))) << 1 | @intFromBool(E.isVec(v.from))) {
                0 => try w.e.mov(.x, phys(v.to), phys(v.from)),
                1 => try w.e.floatToBits(.double, phys(v.to), E.vec(v.from)),
                2 => try w.e.floatFromBits(.double, E.vec(v.to), phys(v.from)),
                3 => try w.e.vectorMove(E.vec(v.to), E.vec(v.from)),
            },
            .reload => |v| try w.spillSlot(.load, v.to, v.spill),
            .spill, .save, .argument => |v| try w.spillSlot(.store, v.from, v.spill),
            // Through the environment's scratch: three moves, no flags.
            .swap => |v| if (E.isVec(v.a)) {
                const t = E.vec_scratch[0];
                try w.e.vectorMove(t, E.vec(v.a));
                try w.e.vectorMove(E.vec(v.a), E.vec(v.b));
                try w.e.vectorMove(E.vec(v.b), t);
            } else {
                try w.e.mov(.x, E.scratch, phys(v.a));
                try w.e.mov(.x, phys(v.a), phys(v.b));
                try w.e.mov(.x, phys(v.b), E.scratch);
            },
            .remat => |v| {
                const i = w.m.insts.items[v.inst];
                const ty = w.m.types.items[@backingInt(i.dst.?.value)];
                try w.materialize(i.op, phys(v.to), ty);
                if (i.op != .imm) try w.e.extend(phys(v.to), phys(v.to), ty.bytes() * 8, signed(ty));
            },
        }
    }

    fn spillSlot(w: *Emit, how: a64.Encoder.Access, r: M.Reg, slot: u32) !void {
        const offset: i64 = @intCast(w.spill_top - 8 * (@as(u64, slot) + 1));
        if (E.isVec(r)) return w.e.vectorMemory(how == .load, .d, E.vec(r), .x29, offset);
        try w.e.memory(how, .b8, phys(r), .x29, offset);
    }

    /// A constant or a slot's address, at its instruction or recomputed at a use: a
    /// constant already extended from `ty`'s width, as an `extend` after it would.
    fn materialize(w: *Emit, op: M.Op, to: Reg, ty: G.Ty) !void {
        switch (op) {
            .imm => |bits| try w.e.imm(to, ty.extend(bits)),
            .address => |slot| {
                const base, const offset = w.slotAt(slot);
                try w.addImm(to, base, offset);
            },
            else => unreachable,
        }
    }

    /// A slot's base register and offset: the slab's for a slot in it, else the frame's.
    fn slotAt(w: *const Emit, slot: G.Slot) struct { Reg, i64 } {
        const k = @backingInt(slot);
        return .{ if (w.m.inSlab(w.m.slots[k])) slab else .x29, @intCast(w.slot_offsets[k]) };
    }

    /// `regs` stored below `sp` (`.store`, `sp` moved down first) or loaded back (`.load`,
    /// `sp` moved up after), around a call that may change them: 16 bytes each.
    fn keep(w: *Emit, how: a64.Encoder.Access, regs: []const M.Reg) !void {
        if (regs.len == 0) return;
        const size = 16 * regs.len;
        if (how == .store) try w.stack(.sub, size);
        for (regs, 0..) |r, k| {
            if (E.isVec(r)) try w.e.vectorMemory(how == .load, .q, E.vec(r), Reg.sp, @intCast(16 * k)) else try w.e.memory(how, .b8, phys(r), Reg.sp, @intCast(16 * k));
        }
        if (how == .load) try w.stack(.add, size);
    }

    fn access(w: *Emit, load: bool, mem: @FieldType(M.Op, "load"), src: M.MemoryOperands([]const M.Reg), dst: Reg) !void {
        const size = scalarSize(mem.ty.bytes()) orelse return w.gapOf("a load of this width");
        const how: a64.Encoder.Access = if (!load) .store else if (signed(mem.ty)) .load_signed else .load;
        // A store with no value stores zero.
        const reg = if (load) dst else if (src.value) |v| phys(v.*) else Reg.zr;
        if (mem.slot) |slot| {
            const base, const offset = w.slotAt(slot);
            return w.e.memory(how, size, reg, base, offset + mem.offset);
        }
        const address = src.address;
        const base = phys(address[0]);
        const shift = mem.index_shift orelse return w.e.memory(how, size, reg, base, mem.offset);
        const index = phys(address[1]);
        if (mem.offset == 0 and (shift == 0 or shift == @backingInt(size))) return w.e.memoryIndexed(how, size, reg, base, index, shift != 0);
        try w.e.arith(.add, .x, .x16, base, index, .lsl, shift);
        try w.e.memory(how, size, reg, .x16, mem.offset);
    }

    /// A float load or store: `s` or `d`, at a slot, a base and offset, or a base and an
    /// index unscaled or scaled by the access's size.
    fn floatAccess(w: *Emit, load: bool, mem: @FieldType(M.Op, "load"), src: M.MemoryOperands([]const M.Reg), def: u5) !void {
        const size: a64.Encoder.VSize = if (mem.ty == .f32) .s else .d;
        // Only an integer is stored as zero: a float store has a value.
        const reg = if (load) def else E.vec(src.value.?.*);
        if (mem.slot) |slot| {
            const base, const offset = w.slotAt(slot);
            return w.e.vectorMemory(load, size, reg, base, offset + mem.offset);
        }
        const address = src.address;
        const base = phys(address[0]);
        const shift = mem.index_shift orelse return w.e.vectorMemory(load, size, reg, base, mem.offset);
        const index = phys(address[1]);
        const scale: u2 = if (size == .s) 2 else 3;
        if (mem.offset == 0 and (shift == 0 or shift == scale)) return w.e.vectorIndexed(load, size, reg, base, index, shift != 0);
        try w.e.arith(.add, .x, .x16, base, index, .lsl, shift);
        try w.e.vectorMemory(load, size, reg, .x16, mem.offset);
    }

    /// A rotate of `ty`'s bits by a register's low bits or a count below the width: one
    /// `ror`, after a `neg` of a register amount for a left one, as `ror` takes its amount
    /// modulo the width. A u8 or u16 has no rotate of its own: its bits are repeated
    /// through the 32 bits of `x16` first, whose 32-bit `ror` then rotates them, and the
    /// result is extended after. Whether the result is extended already: an unsigned
    /// 32-bit write clears the upper half.
    fn rotate(w: *Emit, left: bool, ty: G.Ty, dst: Reg, value: Reg, amount: union(enum) { register: Reg, count: u8 }) !bool {
        const bits = ty.int.bits;
        const lane: a64.Width = if (bits == 64) .x else .w;
        var from = value;
        if (bits < 32) {
            // A signed value's sign-extended bits would repeat into the pattern.
            if (ty.int.signed) {
                try w.e.extend(.x16, value, bits, false);
                from = .x16;
            }
            try w.e.logicShifted(.bit_or, .w, .x16, from, from, .lsl, @intCast(bits), false);
            if (bits == 8) try w.e.logicShifted(.bit_or, .w, .x16, .x16, .x16, .lsl, 16, false);
            from = .x16;
        }
        switch (amount) {
            .count => |k| try w.e.rotateImm(lane, dst, from, @intCast(if (left and k != 0) bits - k else k)),
            .register => |n| if (left) {
                try w.e.arith(.sub, lane, .x17, .zr, n, .lsl, 0);
                try w.e.shiftReg(lane, .ror, dst, from, .x17);
            } else try w.e.shiftReg(lane, .ror, dst, from, n),
        }
        return bits == 64 or (bits == 32 and !ty.int.signed);
    }

    /// A value given another type of the same bits or lane: between general registers a
    /// move that extends it to `to`, between a general and a vector register its bits (a
    /// float selected as an integer, `bitcast`). Whether the result is extended already.
    fn canonical(w: *Emit, to: G.Ty, def: M.Reg, from: M.Reg) !bool {
        if (!E.isVec(def) and !E.isVec(from)) {
            try w.e.extend(phys(def), phys(from), to.bytes() * 8, signed(to));
            return true;
        }
        if (def == from) return false;
        switch (@as(u2, @intFromBool(E.isVec(def))) << 1 | @intFromBool(E.isVec(from))) {
            0 => unreachable,
            1 => try w.e.floatToBits(if (to.bytes() == 4) .single else .double, phys(def), E.vec(from)),
            2 => try w.e.floatFromBits(floatWidth(to), E.vec(def), phys(from)),
            3 => try w.e.vectorMove(E.vec(def), E.vec(from)),
        }
        return false;
    }

    /// `fcmp` of a float compare's operands, in their order, one maybe a pooled literal
    /// (in `v31`); the condition that holds when the comparison does. Unordered operands
    /// set C and V: `eq`, `mi` (less), `ls`, `gt` and `ge` then fail and `ne` holds, as
    /// IEEE's do, and each inverted condition holds.
    fn floatCompare(w: *Emit, cmp: M.FloatCompare, src: []const M.Reg) !a64.Cond {
        const width = floatOf(cmp.width);
        if (cmp.literal) |k| {
            const literal = E.vec_scratch[0];
            try w.floatConst(width, literal, w.m.compare_literals.items[k]);
            // The literal is the operand `reversed` names first.
            if (cmp.reversed()) try w.e.floatCompare(width, literal, E.vec(src[0])) else try w.e.floatCompare(width, E.vec(src[0]), literal);
        } else try w.e.floatCompare(width, E.vec(src[0]), E.vec(src[1]));
        return switch (cmp.op) {
            .eq => .eq,
            .ne => .ne,
            .lt => .mi,
            .le => .ls,
            .gt => .gt,
            .ge => .ge,
        };
    }

    /// A float's `bits` in `vd`: `fmov` of zero or of an 8-bit immediate when it has one, else
    /// through x16.
    fn floatConst(w: *Emit, width: a64.Encoder.Float, vd: u5, bits: u64) !void {
        if (bits == 0) return w.e.floatFromBits(.double, vd, Reg.zr);
        if (a64.floatImmediate(width, bits)) |imm8| return w.e.floatMoveImm(width, vd, imm8);
        try w.e.imm(.x16, bits);
        try w.e.floatFromBits(width, vd, .x16);
    }

    /// Fails where a finite f64 would round to an f32 infinity: unsigned, doubling drops
    /// the sign, then one subtraction tests the range of bits.
    fn roundsToInfinity(w: *Emit, failure: G.Block, value: u5) !void {
        try w.e.floatToBits(.double, .x16, value);
        try w.e.arith(.add, .x, .x16, .x16, .x16, .lsl, 0);
        try w.e.imm(.x17, G.f32_rounds_to_infinity << 1);
        try w.e.arith(.sub, .x, .x16, .x16, .x17, .lsl, 0);
        try w.e.imm(.x17, (G.f64_infinity - G.f32_rounds_to_infinity) << 1);
        try w.e.arith(.subs, .x, Reg.zr, .x16, .x17, .lsl, 0);
        try w.jump(failure, .lo);
    }

    /// Fails where a float truncated toward zero is outside the integer type, or is NaN,
    /// compared in double precision against the type's exact bounds.
    fn floatOutside(w: *Emit, c: @FieldType(M.Op, "exit_conversion"), value: u5) !void {
        var v = value;
        if (c.from == .f32) {
            v = E.vec_scratch[0];
            try w.e.floatConvert(.single, v, value);
        }
        const bound = E.vec_scratch[1];
        const bounds = c.to.int.floatBounds();
        try w.e.imm(.x16, @bitCast(bounds.lower));
        try w.e.floatFromBits(.double, bound, .x16);
        try w.e.floatCompare(.double, v, bound);
        // Unordered holds `lt` and `le`: NaN fails here.
        try w.jump(c.failure, if (bounds.inclusive) .lt else .le);
        try w.e.imm(.x16, @bitCast(bounds.upper));
        try w.e.floatFromBits(.double, bound, .x16);
        try w.e.floatCompare(.double, v, bound);
        try w.jump(c.failure, .ge);
    }

    fn cond(w: *Emit, c: M.Cond) !a64.Cond {
        return switch (c) {
            .overflow => .vs,
            .not_overflow => .vc,
            .below => .lo,
            .above_equal => .hs,
            .equal => .eq,
            .not_equal => .ne,
            .below_equal => .ls,
            .above => .hi,
            .less => .lt,
            .greater_equal => .ge,
            .less_equal => .le,
            .greater => .gt,
            .unordered, .ordered => w.gapOf("a floating-point value's order"),
        };
    }

    fn compare(w: *Emit, cmp: M.Compare, src: []const M.Reg) !void {
        const lhs = phys(src[0]);
        if (cmp.imm) |rhs| {
            if (rhs == 0 and (cmp.cond == .equal or cmp.cond == .not_equal)) return w.e.logic(.ands, .x, Reg.zr, lhs, lhs);
            return w.compareImm(lhs, @bitCast(@as(i64, rhs)));
        }
        try w.e.arith(.subs, .x, Reg.zr, lhs, phys(src[1]), .lsl, 0);
    }

    /// Flags of `lhs - value`, a 64-bit pattern.
    fn compareImm(w: *Emit, lhs: Reg, value: u64) !void {
        const v: i64 = @bitCast(value);
        if (v >= 0 and v < 4096) return w.e.arithImm(.subs, .x, Reg.zr, lhs, @intCast(v), false);
        if (v < 0 and v > -4096) return w.e.arithImm(.adds, .x, Reg.zr, lhs, @intCast(-v), false);
        try w.e.imm(.x16, value);
        try w.e.arith(.subs, .x, Reg.zr, lhs, .x16, .lsl, 0);
    }

    fn jump(w: *Emit, to: G.Block, c: ?a64.Cond) !void {
        if (c) |x| if (w.long) {
            const over = try w.e.branchIf(x.invert());
            try w.jump(to, null);
            return w.e.patchHere(over) catch unreachable;
        };
        try w.jumps.append(w.e.a, .{ .at = if (c) |x| try w.e.branchIf(x) else try w.e.branch(false), .to = to, .inst = w.inst });
    }

    fn dispatch(w: *Emit, sw: *const M.Switch, src: []const M.Reg, next: u32) !void {
        const fallthrough = w.m.blocks[@backingInt(sw.default)] == next;
        const index = phys(src[0]);
        if (sw.dispatch == .search) return w.search(sw, index, sw.cases, fallthrough);
        // Range-check the index (the key less `origin()`) unsigned.
        try w.compareImm(index, sw.bound());
        try w.jump(sw.default, .hi);
        switch (sw.dispatch) {
            .search => unreachable,
            .bits => |masks| {
                var k: usize = 1;
                for (masks) |mask| {
                    // One key is one compare.
                    if (@popCount(mask.bits) == 1) {
                        try w.compareImm(index, @ctz(mask.bits));
                        try w.jump(mask.to, .eq);
                        continue;
                    }
                    try w.e.shiftReg(.x, .lsr, .x16, phys(src[k]), index);
                    try w.e.logicImm(.ands, .x, Reg.zr, .x16, 1);
                    try w.jump(mask.to, .ne);
                    k += 1;
                }
                if (!fallthrough) try w.jump(sw.default, null);
            },
            // After the body's code, a table's words count from the table itself.
            .table => |targets| if (w.near) {
                const offset = try JumpTables.reserve(w.e.a, &w.tail, &w.tail_alignment, targets.len);
                try w.nearAddress(.x16, offset);
                try w.e.memoryIndexed(.load_signed, .b4, .x17, .x16, index, true);
                try w.e.arith(.add, .x, .x17, .x16, .x17, .lsl, 0);
                try w.e.branchRegister(false, .x17);
                try w.tables.add(w.e.a, offset, undefined, targets);
            } else {
                const offset = try JumpTables.reserve(w.e.a, &w.data, &w.data_alignment, targets.len);
                try w.symbolAddress(.x16, try w.dataSymbol(offset, targets.len * 4));
                try w.e.memoryIndexed(.load_signed, .b4, .x17, .x16, index, true);
                const anchor = w.e.at();
                try w.e.here(.x16);
                try w.e.arith(.add, .x, .x17, .x16, .x17, .lsl, 0);
                try w.e.branchRegister(false, .x17);
                try w.tables.add(w.e.a, offset, anchor, targets);
            },
        }
    }

    fn search(w: *Emit, sw: *const M.Switch, lhs: Reg, cases: []const M.Switch.Case, fallthrough: bool) error{OutOfMemory}!void {
        if (cases.len <= 3) {
            for (cases) |c| {
                try w.compareImm(lhs, c.bits);
                try w.jump(c.to, .eq);
            }
            if (!fallthrough) try w.jump(sw.default, null);
            return;
        }
        const mid = cases.len / 2;
        try w.compareImm(lhs, cases[mid].bits);
        try w.jump(cases[mid].to, .eq);
        // The local subtree can be large, even in a function whose arm
        // targets are close. In long mode use an inverted short branch.
        const more: a64.Cond = if (sw.signed) .gt else .hi;
        const right = if (w.long) blk: {
            const left = try w.e.branchIf(more.invert());
            const right = try w.e.branch(false);
            w.e.patchHere(left) catch unreachable;
            break :blk right;
        } else try w.e.branchIf(more);
        try w.search(sw, lhs, cases[0..mid], false);
        // Patched with the same short/long retry as branches to arm blocks.
        try w.local_jumps.append(w.e.a, .{ right, w.e.at() });
        try w.search(sw, lhs, cases[mid + 1 ..], fallthrough);
    }

    /// Jumps rewritten once the body's code is written, as x86-64's are: a jump to a block
    /// that only jumps on, with no edits, goes where that one goes; then a branch or
    /// switch's `b.cc L; b M; L:` is `b.!cc M` (`cbz` as `cbnz`) where nothing else reaches
    /// the `b`, which comes from the branch itself or from a block that is only that jump.
    /// Moves every code offset taken so far.
    fn fuseJumps(w: *Emit, addresses: []usize, points: []const A.Point) !void {
        const a = w.e.a;
        const m = w.m;
        const code = w.e.code.items;
        const jumps = w.jumps.items;
        // A block whose one instruction is a jump with no edits: where it goes.
        const onward = struct {
            fn of(mm: *const M.Func, ps: []const A.Point, b: G.Block) ?G.Block {
                const n = mm.blocks[@backingInt(b)] orelse return null;
                const i = mm.insts.items[n];
                if (i.op != .jump or ps[n].before.len != 0 or ps[n].after.len != 0) return null;
                if (n + 1 < mm.insts.items.len and mm.insts.items[n + 1].block == b) return null;
                return i.op.jump;
            }
        }.of;
        for (jumps) |*j| {
            var hops: usize = 0;
            while (hops < 4) : (hops += 1) j.to = onward(m, points, j.to) orelse break;
        }
        // Code words something lands on, once a `b` could go: one there stays.
        var landings: ?std.DynamicBitSetUnmanaged = null;
        var gone: std.ArrayList(usize) = .empty;
        var k: usize = 0;
        while (k + 1 < jumps.len) : (k += 1) {
            const first = &jumps[k];
            const second = jumps[k + 1];
            if (second.at != first.at + 4 or addresses[m.blocks[@backingInt(first.to)].?] != second.at + 4) continue;
            switch (m.insts.items[first.inst].op) {
                .branch, .switch_ => {},
                else => continue,
            }
            if (second.inst != first.inst and m.insts.items[second.inst].op != .jump) continue;
            if (landings == null) {
                var set = try std.DynamicBitSetUnmanaged.initEmpty(a, code.len / 4 + 1);
                set.set(0);
                for (jumps) |j| set.set(addresses[m.blocks[@backingInt(j.to)].?] / 4);
                for (w.local_jumps.items) |j| set.set(j[1] / 4);
                for (w.tables.list.items) |t| for (t.targets) |b| set.set(addresses[m.blocks[@backingInt(b)].?] / 4);
                landings = set;
            }
            if (landings.?.isSet(second.at / 4)) continue;
            const op = std.mem.readInt(u32, code[first.at..][0..4], .little);
            const then = std.mem.readInt(u32, code[second.at..][0..4], .little);
            if (then & 0xfc000000 != 0x14000000) continue;
            const inverted: u32 = if (op & 0xff000010 == 0x54000000)
                op ^ 1 // `b.cc`: the condition's low bit
            else if (op & 0x7e000000 == 0x34000000)
                op ^ 1 << 24 // `cbz` and `cbnz`
            else
                continue;
            std.mem.writeInt(u32, code[first.at..][0..4], inverted, .little);
            first.to = second.to;
            try gone.append(a, second.at);
            k += 1;
        }
        if (gone.items.len == 0) return;
        // In place, each word moves down past the `b`s before it.
        var to: usize = 0;
        var from: usize = 0;
        for (gone.items) |at| {
            @memmove(code[to..][0 .. at - from], code[from..at]);
            to += at - from;
            from = at + 4;
        }
        @memmove(code[to..][0 .. code.len - from], code[from..]);
        w.e.code.items.len = to + code.len - from;
        const Moved = struct {
            gone: []const usize,
            fn of(cut: @This(), off: usize) usize {
                var lo: usize = 0;
                var hi = cut.gone.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    if (cut.gone[mid] < off) lo = mid + 1 else hi = mid;
                }
                return off - 4 * lo;
            }
        };
        const moved: Moved = .{ .gone = gone.items };
        var kept: usize = 0;
        for (jumps) |j| {
            if (std.sort.binarySearch(usize, gone.items, j.at, struct {
                fn order(x: usize, y: usize) std.math.Order {
                    return std.math.order(x, y);
                }
            }.order) != null) continue;
            jumps[kept] = j;
            jumps[kept].at = moved.of(j.at);
            kept += 1;
        }
        w.jumps.items.len = kept;
        for (w.local_jumps.items) |*j| j.* = .{ moved.of(j[0]), moved.of(j[1]) };
        for (w.nears.items) |*n| n.at = moved.of(n.at);
        for (addresses) |*address| address.* = moved.of(address.*);
        for (w.tables.list.items) |*t| t.anchor = moved.of(t.anchor);
        for (w.fixups.items) |*f| if (f.section == 0) {
            f.offset = moved.of(f.offset);
        };
        for (w.pc.list.items) |*ret| ret[0] = @intCast(moved.of(ret[0]));
        for (w.pc.accesses.items) |*row| row[0] = @intCast(moved.of(row[0]));
    }

    /// `cbz` (or `cbnz` when `nonzero`) to a block.
    fn jumpZero(w: *Emit, to: G.Block, nonzero: bool, reg: Reg) !void {
        if (w.long) {
            const over = try w.e.branchZero(!nonzero, reg);
            try w.jump(to, null);
            return w.e.patchHere(over) catch unreachable;
        }
        try w.jumps.append(w.e.a, .{ .at = try w.e.branchZero(nonzero, reg), .to = to, .inst = w.inst });
    }

    /// An add, subtract or multiply that fails when its result leaves the lane. A narrow
    /// lane computes on the canonical 64-bit inputs and fails when the result isn't its own
    /// extension; an add or subtract of 64 or 32 bits reads the flags of its own width, a
    /// 64-bit multiply the high product.
    fn checkedArithmetic(w: *Emit, fit: @FieldType(M.Op, "exit_alu"), src: []const M.Reg, dst: Reg) !void {
        const lhs = phys(src[0]);
        const bits = fit.int.bits;
        // An add or subtract of an immediate that fits keeps it in the instruction, a negative
        // one as the opposite operation, which sets the same flags.
        if (fit.imm) |value| if ((fit.op == .add or fit.op == .sub) and value != 0 and @abs(value) < 4096) {
            const add = (fit.op == .add) == (value > 0);
            const k: u12 = @intCast(@abs(value));
            if (bits == 64 or bits == 32) {
                try w.e.arithImm(if (add) .adds else .subs, if (bits == 64) .x else .w, dst, lhs, k, false);
                return w.checkedLane(fit, dst);
            }
            try w.e.arithImm(if (add) .add else .sub, .x, dst, lhs, k, false);
            try w.e.compareExtended(dst, dst, bits, fit.int.signed);
            return w.jump(fit.failure, .ne);
        };
        const rhs: Reg = if (fit.imm) |value| r: {
            try w.e.imm(.x16, @bitCast(@as(i64, value)));
            break :r .x16;
        } else phys(src[1]);
        if ((fit.op == .add or fit.op == .sub) and (bits == 64 or bits == 32)) {
            try w.e.arith(if (fit.op == .add) .adds else .subs, if (bits == 64) .x else .w, dst, lhs, rhs, .lsl, 0);
            return w.checkedLane(fit, dst);
        }
        if (bits == 64) switch (fit.op) {
            .mul => {
                try w.e.mulHigh(fit.int.signed, .x17, lhs, rhs);
                try w.e.multiplyAdd(.x, false, dst, lhs, rhs, Reg.zr);
                if (fit.int.signed) {
                    // The high half is the low half's sign.
                    try w.e.arith(.subs, .x, Reg.zr, .x17, dst, .asr, 63);
                    return w.jump(fit.failure, .ne);
                }
                return w.jumpZero(fit.failure, true, .x17);
            },
            else => return w.gapOf("this arithmetic"),
        };
        switch (fit.op) {
            .add => try w.e.arith(.add, .x, dst, lhs, rhs, .lsl, 0),
            .sub => try w.e.arith(.sub, .x, dst, lhs, rhs, .lsl, 0),
            .mul => try w.e.multiplyAdd(.x, false, dst, lhs, rhs, Reg.zr),
            else => return w.gapOf("this arithmetic"),
        }
        // The 64-bit result against its own extension from the lane, in one compare.
        try w.e.compareExtended(dst, dst, bits, fit.int.signed);
        try w.jump(fit.failure, .ne);
    }

    /// The branch of a checked add or subtract written in its lane's own width (64 or 32
    /// bits), whose flags hold its overflow: on overflow when signed, else on a carry out of
    /// an add or a borrow of a subtract (carry clear). A signed 32-bit result is then
    /// sign-extended, as its 32-bit write cleared the upper half.
    fn checkedLane(w: *Emit, fit: @FieldType(M.Op, "exit_alu"), dst: Reg) !void {
        try w.jump(fit.failure, if (fit.int.signed) .vs else if (fit.op == .add) .hs else .lo);
        if (fit.int.bits == 32 and fit.int.signed) try w.e.extend(dst, dst, 32, true);
    }

    /// An integer conversion that fails when the canonical value is outside the target type.
    fn conversion(w: *Emit, c: @FieldType(M.Op, "exit_conversion"), value: Reg) !void {
        const from = c.from.int;
        const to = c.to.int;
        // To a narrower lane: the value fits when its low bits, extended as the target's, give
        // it back, in one extended-register compare. Not from a `u64` to a signed lane, whose
        // top bit the extension can repeat.
        if (to.bits < 64 and !(from.bits == 64 and !from.signed and to.signed)) {
            try w.e.compareExtended(value, value, to.bits, to.signed);
            return w.jump(c.failure, .ne);
        }
        if (from.min() < to.min()) {
            try w.compareImm(value, rawInt(to.min()));
            try w.jump(c.failure, .lt);
        }
        if (from.max() > to.max()) {
            try w.compareImm(value, rawInt(to.max()));
            try w.jump(c.failure, if (from.signed) .gt else .hi);
        }
    }

    /// A division's overflow (the most negative value by -1) or a multiply's.
    fn overflow(w: *Emit, fit: @FieldType(M.Op, "exit_overflow"), src: []const M.Reg, dst: Reg) !void {
        const lhs = phys(src[0]);
        const rhs = phys(src[1]);
        if (fit.op == .div) {
            try w.e.arithImm(.adds, .x, Reg.zr, rhs, 1, false);
            const ok = try w.e.branchIf(.ne);
            try w.compareImm(lhs, rawInt(fit.int.min()));
            try w.jump(fit.failure, .eq);
            // Three words ahead.
            return w.e.patchHere(ok) catch unreachable;
        }
        if (fit.op != .mul) return w.gapOf("this arithmetic");
        // The product is computed whether or not a value reads it: into scratch when none does.
        const product = dst;
        if (fit.int.bits == 64) {
            try w.e.mulHigh(fit.int.signed, .x17, lhs, rhs);
            try w.e.multiplyAdd(.x, false, product, lhs, rhs, Reg.zr);
            if (fit.int.signed) {
                try w.e.arith(.subs, .x, Reg.zr, .x17, product, .asr, 63);
                try w.jump(fit.failure, .ne);
            } else try w.jumpZero(fit.failure, true, .x17);
        } else {
            try w.e.multiplyAdd(.x, false, product, lhs, rhs, Reg.zr);
            try w.e.compareExtended(product, product, fit.int.bits, fit.int.signed);
            try w.jump(fit.failure, .ne);
        }
    }

    /// A C record's parts between their registers and the record's home, as whole words,
    /// floats or quads.
    fn recordParts(w: *Emit, how: a64.Encoder.Access, parts: M.Parts, base: Reg) !void {
        for (parts) |part| switch (part.loc.reg) {
            .gpr => |n| try w.e.memory(how, .b8, @fromBackingInt(n), base, part.offset),
            .fpr => |n| try w.e.vectorMemory(how == .load, if (part.size <= 4) .s else if (part.size <= 8) .d else .q, n, base, part.offset),
            .x87 => unreachable,
        };
    }

    /// A call's `count` quads, the body's next from `next` on, each loaded from the home its
    /// use names into its vector register, which the call writes and no operand holds.
    fn quadArgs(w: *Emit, next: *usize, count: u8, src: []const M.Reg) !void {
        for (w.m.quads.args.items[next.*..][0..count]) |q|
            try w.e.vectorMemory(true, .q, q.part.loc.reg.fpr, phys(src[q.base]), q.part.offset);
        next.* += count;
    }

    fn call(w: *Emit, name: image.Name) !void {
        const n = w.symbols.items.len;
        try w.symbols.append(w.e.a, .{ .linkage = .{ .imported = name } });
        try w.fixups.append(w.e.a, .{ .section = 0, .offset = try w.e.branch(true), .symbol = n, .kind = Kind.call26.tag() });
        try w.pc.called(w.e.a, w.e.at());
    }

    /// A site's text in the data, its address in `reg`; returns the text's offset. A body
    /// with no PC table keeps it after its code instead (`near`).
    fn location(w: *Emit, reg: Reg, site: G.Site) !u32 {
        if (w.near) {
            const at: u32 = @intCast(w.tail.items.len);
            if (site.line == 0) try w.tail.appendSlice(w.e.a, site.file) else try w.tail.print(w.e.a, "{s}:{d}:{d}", .{ site.file, site.line, site.col });
            try w.tail.append(w.e.a, 0);
            try w.nearAddress(reg, at);
            return at;
        }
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
        if (w.near) {
            const at = w.tail.items.len;
            try w.tail.appendSlice(w.e.a, s);
            try w.tail.append(w.e.a, 0);
            return w.nearAddress(reg, at);
        }
        const n = try w.dataSymbol(w.data.items.len, s.len + 1);
        try w.data.appendSlice(w.e.a, s);
        try w.data.append(w.e.a, 0);
        try w.symbolAddress(reg, n);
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

    /// The runtime's hash seed, loaded through a word of the data that holds its address:
    /// an image in memory is at no fixed distance from the runtime's shared object, which
    /// only a doubleword's fixup reaches (`relocate.trampoline`), and a written image binds
    /// the word as any other.
    fn hashSeed(w: *Emit, reg: Reg) !void {
        const slot = w.seed_slot orelse slot: {
            w.data_alignment = @max(w.data_alignment, 8);
            const offset = std.mem.alignForward(usize, w.data.items.len, 8);
            try w.data.appendNTimes(w.e.a, 0, offset + 8 - w.data.items.len);
            try w.symbols.append(w.e.a, .{ .linkage = .{ .imported = @import("runtime.zig").seed } });
            try w.fixups.append(w.e.a, .{ .section = 1, .offset = offset, .symbol = w.symbols.items.len - 1, .kind = Kind.abs64.tag() });
            w.seed_slot = try w.dataSymbol(offset, 8);
            break :slot w.seed_slot.?;
        };
        try w.fixups.append(w.e.a, .{ .section = 0, .offset = try w.e.adrp(reg), .symbol = slot, .kind = Kind.adr_prel_pg_hi21.tag() });
        try w.fixups.append(w.e.a, .{ .section = 0, .offset = w.e.at(), .symbol = slot, .kind = Kind.ldst64_abs_lo12_nc.tag() });
        try w.e.memoryScaled(.load, .b8, reg, reg, 0);
        try w.e.memoryScaled(.load, .b8, reg, reg, 0);
    }

    /// `adr` of the byte at `offset` in the body's tail (`near`), patched once the code's
    /// size is known.
    fn nearAddress(w: *Emit, reg: Reg, offset: usize) !void {
        try w.nears.append(w.e.a, .{ .at = w.e.at(), .offset = offset });
        try w.e.here(reg);
    }

    /// `adrp` + `add`: a PC-relative address within ±4 GiB.
    fn symbolAddress(w: *Emit, reg: Reg, n: usize) !void {
        try w.fixups.append(w.e.a, .{ .section = 0, .offset = try w.e.adrp(reg), .symbol = n, .kind = Kind.adr_prel_pg_hi21.tag() });
        try w.fixups.append(w.e.a, .{ .section = 0, .offset = w.e.at(), .symbol = n, .kind = Kind.add_abs_lo12_nc.tag() });
        try w.e.arithImm(.add, .x, reg, reg, 0, false);
    }
};

test "a loop body linked with a bare entry exits with its result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // main() u8 { var i = 0; while i < 100 { i += 1 }; return i % 58 }, a body C calls.
    var g = try G.Graph.init(a, .{ .params = &.{}, .result = .{ .int = .{ .bits = 8, .signed = false } }, .foreign = true });
    const head = try g.blockWith(&.{G.word});
    const body = try g.block();
    const done = try g.block();
    try g.jumpWith(head, &.{try g.emit(G.word, .{ .iconst = 0 })});
    g.begin(head);
    const index = g.param(head, 0);
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ index, try g.emit(G.word, .{ .iconst = 100 }) } } });
    g.end(.{ .branch = .{ .cond = more, .yes = body, .no = done } });
    g.begin(body);
    const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ index, try g.emit(G.word, .{ .iconst = 1 }) } } });
    try g.jumpWith(head, &.{next});
    g.begin(done);
    const rest = try g.emit(G.word, .{ .arithmetic = .{ .op = .rem, .operands = .{ index, try g.emit(G.word, .{ .iconst = 58 }) } } });
    g.end(.{ .ret = try g.emit(.{ .int = .{ .bits = 8, .signed = false } }, .{ .convert = rest }) });

    const m = try M.select(&g, .{ .rules = &E.rules });
    const name: image.Name = .init("test", "main");
    const bindings: Bindings = .{ .private = &.{}, .imports = &.{}, .callbacks = &.{}, .outlines = &.{}, .closures = &.{}, .shapes = &.{}, .import_shapes = &.{}, .pic = false, .hosted = false };
    var gap: Gap = .{ .what = "" };
    var constants: Constant.Pool = .{ .a = a, .pointer = Kind.abs64.tag() };
    const leaf = try fragment(a, &m, name, bindings, &constants, .fast, &gap);
    // `_start`: `bl main`, then `exit_group` with its result; no C library or runtime.
    const start: image.Fragment = .{
        .sections = &.{.{ .permissions = .code, .alignment = .@"4", .bytes = std.mem.sliceAsBytes(&[_]u32{ 0x94000000, 0xd2800bc8, 0xd4000001 }) }},
        .symbols = &.{ .{ .linkage = .{ .local = .{ .section = 0, .size = 12 } } }, .{ .linkage = .{ .imported = name } } },
        .fixups = &.{.{ .section = 0, .offset = 0, .symbol = 1, .kind = Kind.call26.tag() }},
    };
    const machine: @import("../native/machine.zig").Machine = .arm64_linux_musl;
    var out: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectEqual(null, try machine.fileWriter()(a, .{
        .target = machine,
        .image = .{ .entry = .{ .fragment = 0, .symbol = 0 }, .fragments = &.{ start, leaf } },
    }, &out.writer));
    const file = out.written();
    const header = std.mem.bytesToValue(std.elf.Elf64.Ehdr, file[0..@sizeOf(std.elf.Elf64.Ehdr)]);
    try std.testing.expectEqual(std.elf.EM.AARCH64, header.machine);
    const load = std.mem.bytesToValue(std.elf.Elf64.Phdr, file[header.phoff..][0..@sizeOf(std.elf.Elf64.Phdr)]);
    try std.testing.expectEqual(64 << 10, load.@"align");
    // Run it where it runs: on an arm64 Linux host.
    if (!@import("../host/target.zig").target.eql(.arm64_linux)) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "loop", .data = file, .flags = .{ .permissions = .executable_file } });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "loop", a);
    var child = try std.process.spawn(std.testing.io, .{ .argv = &.{path} });
    defer child.kill(std.testing.io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 100 % 58 }, try child.wait(std.testing.io));
}

test "a conditional branch past 1 MiB goes over a `b`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // f(x) { if x == 0 { x + 1 + 1 + … (300,000 times) } else { 7 } }: the branch to the
    // else block is past the 1 MiB a `cbnz` reaches.
    var g = try G.Graph.init(a, .{ .params = &.{G.word}, .result = G.word, .foreign = true });
    const long = try g.block();
    const short = try g.block();
    const x: G.Value = @fromBackingInt(0);
    const zero = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ x, try g.emit(G.word, .{ .iconst = 0 }) } } });
    g.end(.{ .branch = .{ .cond = zero, .yes = long, .no = short } });
    g.begin(long);
    var sum = x;
    for (0..300_000) |_| sum = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ sum, try g.emit(G.word, .{ .iconst = 1 }) } } });
    g.end(.{ .ret = sum });
    g.begin(short);
    g.end(.{ .ret = try g.emit(G.word, .{ .iconst = 7 }) });

    const m = try M.select(&g, .{ .rules = &E.rules });
    const bindings: Bindings = .{ .private = &.{}, .imports = &.{}, .callbacks = &.{}, .outlines = &.{}, .closures = &.{}, .shapes = &.{}, .import_shapes = &.{}, .pic = false, .hosted = false };
    var gap: Gap = .{ .what = "" };
    var constants: Constant.Pool = .{ .a = a, .pointer = Kind.abs64.tag() };
    const f = try fragment(a, &m, .init("test", "f"), bindings, &constants, .fast, &gap);
    const bytes = f.sections[0].bytes;
    const words = try a.alloc(u32, bytes.len / 4);
    for (words, 0..) |*w, k| w.* = std.mem.readInt(u32, bytes[4 * k ..][0..4], .little);
    try std.testing.expect(words.len > 1 << 18);
    // `cbz x, .+8; b short`, the inverted branch over a jump that reaches the else block.
    const at = for (words, 0..) |w, k| {
        if (w & 0xffffffe0 == 0xb4000040 and words[k + 1] & 0xfc000000 == 0x14000000) break k;
    } else return error.TestUnexpectedResult;
    const to = at + 1 + (words[at + 1] & 0x3ffffff);
    try std.testing.expect(to - at > 1 << 18);
    try std.testing.expect(to < words.len);
}

test "a frame record past `stp`'s reach and a 12-bit offset goes through x16, never `add x29, sp, x16`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // f(x) { x + 1 }, with an outgoing area of 4624 bytes, as a call with 578 stack
    // arguments would have.
    var g = try G.Graph.init(a, .{ .params = &.{G.word}, .result = G.word, .foreign = false });
    g.end(.{ .ret = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ @fromBackingInt(0), try g.emit(G.word, .{ .iconst = 1 }) } } }) });
    var m = try M.select(&g, .{ .rules = &E.rules });
    m.outgoing = 4624;
    const bindings: Bindings = .{ .private = &.{}, .imports = &.{}, .callbacks = &.{}, .outlines = &.{}, .closures = &.{}, .shapes = &.{}, .import_shapes = &.{}, .pic = false, .hosted = false };
    var gap: Gap = .{ .what = "" };
    var constants: Constant.Pool = .{ .a = a, .pointer = Kind.abs64.tag() };
    const f = try fragment(a, &m, .init("test", "f"), bindings, &constants, .fast, &gap);
    const code = f.sections[0].bytes;
    // The record's address in x16 by two immediates, stored there, then x29 from it; the
    // epilogue loads it back from x29 as `sp`.
    var want: a64.Encoder = .{ .a = a };
    try want.arithImm(.add, .x, .x16, Reg.sp, 1, true);
    try want.arithImm(.add, .x, .x16, .x16, 4624 - 4096, false);
    try want.pair(false, .signed_offset, .x29, .x30, .x16, 0);
    try want.mov(.x, .x29, .x16);
    try std.testing.expect(std.mem.indexOf(u8, code, want.code.items) != null);
    want.code.clearRetainingCapacity();
    try want.movSp(Reg.sp, .x29);
    try want.pair(true, .signed_offset, .x29, .x30, Reg.sp, 0);
    try std.testing.expect(std.mem.indexOf(u8, code, want.code.items) != null);
    // No `add` of a register to register 31, which that form reads as the zero register.
    for (0..code.len / 4) |k| {
        const word = std.mem.readInt(u32, code[4 * k ..][0..4], .little);
        try std.testing.expect(!(word & 0xff200000 == 0x8b000000 and (word >> 5) & 31 == 31));
    }
}
