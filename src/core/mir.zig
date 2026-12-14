//! Immutable selected instructions. Fixed operands and clobbers are explicit.
const std = @import("std");
const G = @import("graph.zig");
const R = @import("regs.zig");
const abi = @import("abi.zig");
const Foreign = @import("foreign.zig");
pub const Reg = R.PReg;
pub const RegSet = R.RegSet;

pub const Arg = union(enum) { reg: Reg, stack: u32 };
// Scalar placement for entries and calls by a convention's registers. Exhausting one
// class does not affect the other; only spilled arguments consume stack slots.
pub const ArgCursor = struct {
    conv: *const R.Convention,
    gp: u8 = 0,
    fp: u8 = 0,
    stack: u32 = 0,

    pub fn next(a: *ArgCursor, ty: G.Ty) Arg {
        if (ty.isFloat()) {
            if (a.fp < a.conv.args[1].len) {
                defer a.fp += 1;
                return .{ .reg = a.conv.args[1][a.fp] };
            }
        } else if (a.gp < a.conv.args[0].len) {
            defer a.gp += 1;
            return .{ .reg = a.conv.args[0][a.gp] };
        }
        defer a.stack += 8;
        return .{ .stack = a.stack };
    }
};

/// An instruction form whose operands a target may pin to registers, as Go's per-op
/// register constraints do: what the selector writes alike on every target, where only
/// the registers differ. A target with no pins for a form leaves its operands to allocation.
pub const Form = enum {
    switch_wide,
    switch_index,
    /// Integer division: dividend, divisor; quotient or remainder.
    div,
    /// A shift by a register: value, count; result.
    shift,
    /// A multiply whose overflow is checked on its full product: operands; product.
    overflow_mul,
    /// A signed division's overflow check: dividend, divisor.
    overflow_div,
    /// An integer conversion's range check: value.
    conversion,
    conversion_to_f32,
    conversion_from_float,
    /// An unsigned limit check whose bound isn't an immediate: value.
    limit_wide,
    /// Integer to float: value. `wide`: from an unsigned 64-bit integer.
    int_to_float,
    int_to_float_wide,
    /// Float to integer: value; result. `wide`: to an unsigned 64-bit integer.
    float_to_int,
    float_to_int_wide,
    /// A float comparison's bool: result.
    float_compare,
    /// A C call returning a record in registers: its destination address, kept by the
    /// call and given as its result. A register the call preserves, as the registers are
    /// stored through it after the call.
    record_call,
    /// A C record's bytes copied to the outgoing area: the source address.
    stack_copy,
    /// An indirect call's code address.
    call_target,
    /// A body returning a C record in registers: the record's address.
    record_ret,
    /// A call site's location when the private convention passes it on the stack: result.
    stack_site,
};

/// The registers a form pins: its uses in order, its result, and what else it writes.
/// Null: any register.
pub const Pins = struct { uses: [2]?Reg = .{ null, null }, def: ?Reg = null, clobbers: RegSet = 0 };

/// Which immediates an instruction can take in place of a register.
pub const Imm = enum(u8) {
    /// None: the value goes through a register.
    none,
    /// A sign-extended 32-bit value (x86-64).
    i32,
    /// A 12-bit unsigned value, or the negation of one through the opposite instruction
    /// (arm64 `add`/`sub`, `cmp`/`cmn`).
    u12_or_negated,
    /// A 64-bit pattern a logical instruction's bitmask immediate encodes (arm64 `and`,
    /// `orr`, `eor`: a run of ones, rotated, repeated in 2 to 64 bits), or all ones, which
    /// `and` keeps, `orr` sets and `eor` inverts (`mvn`).
    bitmask,
    /// A multiplier one or two shifts and adds make (arm64): `2^k`, `2^k + 1` or `2^k - 1`,
    /// each times a power of two, below 2^31.
    shift_add,

    pub fn fits(f: Imm, v: i64) bool {
        return switch (f) {
            .none => false,
            .i32 => std.math.cast(i32, v) != null,
            .u12_or_negated => v > -4096 and v < 4096,
            .bitmask => v == -1 or @import("../native/arm64/encode.zig").bitmask(@bitCast(v)) != null,
            .shift_add => v > 0 and v < 1 << 31 and blk: {
                const odd: u64 = @intCast(v >> @intCast(@ctz(v)));
                break :blk std.math.isPowerOfTwo(odd + 1) or std.math.isPowerOfTwo(odd - 1) or odd == 1;
            },
        };
    }

    pub fn fitsUnsigned(f: Imm, v: u64) bool {
        return f.fits(std.math.cast(i64, v) orelse return false);
    }
};

/// Which addresses a load or store encodes beside its base register.
pub const Address = struct {
    /// A displacement: any sign-extended 32-bit value (x86-64), or a multiple of the
    /// access's size below 4096 of them or a signed 9-bit byte count (arm64).
    disp: enum(u8) { i32, scaled_u12_or_s9 },
    /// An index register: scaled by 1, 2, 4 or 8 beside any displacement (x86-64), or
    /// unscaled or scaled by the access's size, with no displacement (arm64).
    index: enum(u8) { any, access_size },

    /// `ty`: the access's type, which sizes it.
    pub inline fn fitsDisp(a: Address, disp: i32, ty: G.Ty) bool {
        return switch (a.disp) {
            .i32 => true,
            .scaled_u12_or_s9 => (disp >= -256 and disp < 256) or
                (disp >= 0 and @rem(disp, @as(i32, ty.bytes())) == 0 and @divExact(disp, @as(i32, ty.bytes())) < 4096),
        };
    }

    pub inline fn fitsIndex(a: Address, shift: u2, disp: i32, ty: G.Ty) bool {
        return switch (a.index) {
            .any => true,
            .access_size => disp == 0 and (shift == 0 or @as(u32, 1) << shift == ty.bytes()),
        };
    }
};

/// A target's selection rules as data, beside its register environment.
pub const Rules = struct {
    env: *const R.RegEnv,
    pins: std.EnumArray(Form, Pins),
    /// A single instruction worth keeping in a spare register in a loop.
    spare_constant: ?*const fn (u64) bool = null,
    /// An add or subtract of an immediate, an address displacement `lea` computes, and a
    /// checked add or subtract.
    arith: Imm,
    /// `and`, `or`, `xor` with an immediate.
    logical: Imm,
    /// A multiply by an immediate.
    mul: Imm,
    /// A compare with an immediate, the bound of a limit check included.
    compare: Imm,
    address: Address,
    /// A register that reads as zero in a store's value, a select's arm and a subtraction's
    /// first operand (arm64 `xzr`), so a zero there takes no register.
    zero_register: bool = false,
    /// A store that writes a constant from the instruction itself (x86-64 `mov $imm, mem`:
    /// a sign-extended 32 bits, or the access's own low bytes), so it takes no register.
    store_immediate: bool = false,
    /// An ALU operation whose second operand is shifted by a constant or inverted (arm64's
    /// shifted-register `add`, `sub`, `and`, `orr`, `eor`, and `bic`, `orn`, `eon`):
    /// `alu_shifted`. A conversion that keeps a value's bits is then no instruction either:
    /// its uses read its input, as a three-address target has no result that reuses an
    /// input's register to make the copy free.
    shifted_operands: bool = false,
    /// The longest fill of zeros written in place (`zero`), with no call to `memset`: 0 for
    /// none.
    fill_inline: u32 = 0,
    /// The C convention calls and entries of C prototypes follow (`abi.zig`): the one
    /// of the architecture on Linux, the only operating system yet.
    convention: abi.Convention,
};
/// Register arguments a call can take, across both classes.
const register_args = 16;

/// The register class of a value of type `ty`: f32 and f64 live in `vec`.
pub fn classOf(ty: G.Ty) R.Class {
    return if (ty.isFloat()) .vec else .gpr;
}

pub const Operand = struct { value: G.Value, fixed: ?Reg = null };
/// A load or a store. Its operands, which `memoryOperands` reads: a store's value, none
/// for a store of a constant, `imm` (`storeImmediate`), then the address's base, unless it
/// is `slot`, and its index.
const Memory = struct { ty: G.Ty, slot: ?G.Slot = null, offset: i32 = 0, index_shift: ?u2 = null, imm: i32 = 0 };

/// A load's or a store's operands, of a slice `S` of them (`memoryOperands`).
pub fn MemoryOperands(comptime S: type) type {
    return struct {
        /// What a store writes: null for a load, and for a store of a constant, which has
        /// no value operand (`storeImmediate`).
        value: ?@TypeOf(&@as(S, undefined)[0]),
        /// The address's base, unless it is the access's `slot`, then its index, if any.
        address: S,
    };
}

/// The operands `src` of a load or store `op`: its uses, or the registers allocation gave
/// them. The only reader of a store's operands (tools/core_lint.py), so none takes an
/// address for the value of a store of a constant.
pub fn memoryOperands(op: Op, src: anytype) MemoryOperands(@TypeOf(src)) {
    const mem = switch (op) {
        .load, .store => |mem| mem,
        else => unreachable,
    };
    const address = @as(usize, @intFromBool(mem.slot == null)) + @intFromBool(mem.index_shift != null);
    std.debug.assert(src.len == address or (op == .store and src.len == address + 1));
    return .{ .value = if (src.len > address) &src[0] else null, .address = src[src.len - address ..] };
}

/// A condition on the flags a compare or a flag-setting instruction leaves: unsigned
/// (`below`, `above`), signed (`less`, `greater`), overflow, and whether a float compare
/// was unordered. Numbered in pairs, so flipping the low bit negates a condition.
pub const Cond = enum(u4) {
    overflow = 0,
    not_overflow = 1,
    below = 2,
    above_equal = 3,
    equal = 4,
    not_equal = 5,
    below_equal = 6,
    above = 7,
    unordered = 10,
    ordered = 11,
    less = 12,
    greater_equal = 13,
    less_equal = 14,
    greater = 15,
};
// Whole bytes, as the encoders' own kinds are: rows read them without masking.
/// A two-input integer operation an instruction applies.
pub const Alu = enum(u8) { add, sub, bit_and, bit_or, bit_xor };
/// A rotate reads its operand's type, whose width it rotates in: the emitter takes it
/// from the result's type.
pub const Shift = enum(u8) {
    left,
    right,
    arithmetic_right,
    rotate_left,
    rotate_right,

    pub fn rotates(s: Shift) bool {
        return s == .rotate_left or s == .rotate_right;
    }
};
pub const FloatWidth = enum(u8) { single, double };
pub const FloatOp = enum(u8) { add, sub, mul, div };
pub const Compare = struct { cond: Cond, imm: ?i32 = null };
pub const Shifted = struct { op: Alu, shift: Shift = .left, count: u8 = 0, invert: bool = false };
/// A select's operands: its `no` arm, then its `yes` arm, but an arm `zero` names, which
/// reads zero (`Rules.zero_register`), then, unless `cond` reads the preceding compare's
/// flags, a materialized bool to test.
pub const Select = struct { cond: ?Cond = null, zero: ?enum(u1) { no, yes } = null };
pub const FloatCompare = struct {
    width: FloatWidth,
    op: G.Comparison,
    literal: ?u32 = null, // index into Func.compare_literals

    pub fn reversed(c: FloatCompare) bool {
        return c.op == .lt or c.op == .le;
    }
};
pub const Op = union(enum) {
    parameter,
    stack_parameter: u32,
    /// The address of a C record parameter's bytes on the incoming stack.
    stack_record: u32,
    /// The argument's own bytes at `offset` in the outgoing area.
    stack_arg: struct { offset: u32, bytes: u8 },
    /// A C record's bytes, from the operand's address to the outgoing area.
    stack_copy: struct { offset: u32, bytes: u32 },
    /// `bytes` from the second operand's address to the first's, all read
    /// into XMM registers before any is written, so the ranges may overlap.
    copy: u32,
    /// `bytes`, at least a word, of zeros at the operand's address (`Rules.fill_inline`). A
    /// last part shorter than the stores is written by one that ends at the last byte.
    zero: u32,
    div: struct { remainder: bool, signed: bool },
    shift: Shift,
    shift_imm: struct { op: Shift, count: u8 },
    exit_nonzero: G.Block,
    exit_conversion: struct { from: G.Ty, to: G.Ty, failure: G.Block },
    exit_limit: struct { bound: u64, failure: G.Block },
    /// Fails unless the operand, a byte count, is `width`.
    exit_byte_order: struct { width: u8, failure: G.Block },
    imm: u64,
    address: G.Slot,
    lifetime: @FieldType(G.Op, "lifetime"),
    /// The sanitizer's read or write hook for a native access through a pointer.
    sanitizer_access: struct { write: bool, size: ?u8 },
    lea: u2,
    lea_disp: i32,
    load: Memory,
    store: Memory,
    canonical: G.Ty,
    alu: Alu,
    alu_imm: struct { op: Alu, value: i64 },
    /// `op` of the first operand and the second shifted by `count`, and where `invert`
    /// inverted (`Rules.shifted_operands`); with one operand, of zero and it (`neg`).
    alu_shifted: Shifted,
    mul,
    mul_imm: i32,
    float_const: u64,
    float_sqrt: FloatWidth,
    /// The operand's low `bits` (16, 32 or 64) in reverse byte order, zero-extended.
    byte_swap: u8,
    /// A one-input form reads the same value twice.
    float_alu: struct { width: FloatWidth, op: FloatOp },
    float_compare: FloatCompare,
    float_convert: FloatWidth, // source precision
    int_to_float: FloatInt,
    float_to_int: FloatInt,
    compare: Compare,
    set_site: *const G.Site,
    /// No code: the line of the next call, for the development PC table.
    note_site: *const G.Site,
    /// No code: the line of the raw-pointer access whose code follows, for the
    /// development PC table (`G.Graph.access_lines`).
    note_access: *const G.Site,
    call: G.Code,
    /// A record result in registers is stored through the first operand after the call;
    /// the call's `quads` are the next of the body's (`Quads.args`).
    foreign_call: struct { callee: G.Import, record: ?Parts = null, quads: u8 = 0 },
    runtime_call: G.Runtime,
    /// The runtime's hash seed, a word read where it lies (`Options.read_seed`).
    hash_seed,
    data_addr: []const u8,
    static_addr: *const G.Static,
    sym_addr: G.Callback,
    import_addr: G.Import,
    witness_addr: G.Witness,
    outline_addr: G.Outline,
    closure_addr: G.Closure,
    entry_addr: G.Entry,
    /// A C call's as a direct one's (`foreign_call`).
    call_indirect: struct { record: ?Parts = null, quads: u8 = 0 },
    scalar_select: Select,
    jump: G.Block,
    branch: struct {
        yes: G.Block,
        no: G.Block,
        cmp: ?union(enum) { int: Compare, float: FloatCompare } = null,
    },
    switch_: *const Switch,
    exit_bounds: G.Block,
    /// Operands: the count, then the written end if any, then the written
    /// start and the end it is compared with if a start is written.
    exit_slice: struct { failure: G.Block, start: bool, end: bool, inclusive: bool },
    exit_alu: struct { op: G.Arithmetic, int: G.Ty.Int, imm: ?i32, failure: G.Block },
    exit_overflow: struct { op: G.Arithmetic, int: G.Ty.Int, failure: G.Block },
    panic: *const G.Panic,
    /// A record result in registers is loaded from the first operand's address.
    ret: ?Parts,
};
/// A C record's bytes in registers, as its convention's plan places them: each part a
/// register and the record's bytes at its offset, read or written in whole words of
/// the record's home (`G.Records`).
pub const Parts = []const abi.Part;
/// A C record's sixteen-byte parts in vector registers (AAPCS64's quad-precision
/// `long double`), which no lane holds: the emitter moves each between its register
/// and the record's home itself, beside the instruction that needs it there.
pub const Quads = struct {
    /// Calls', in their order, each call's count in its op: loaded just before the call
    /// from the home whose address is its use `base`.
    args: std.ArrayList(struct { base: u8, part: abi.Part }) = .empty,
    /// A C entry's: stored to its home `slot` before the body's first instruction, so
    /// nothing has written the register yet.
    inputs: std.ArrayList(struct { slot: G.Slot, part: abi.Part }) = .empty,
};

/// Whether a part travels in a vector register as a quad (`Quads`).
pub fn isQuad(part: abi.Part) bool {
    return part.loc == .reg and part.loc.reg == .fpr and part.size == 16;
}
pub const Inst = struct {
    block: G.Block,
    op: Op,
    src: G.Range,
    dst: ?Operand,
    clobbers: RegSet = 0,
};
pub const Func = struct {
    a: std.mem.Allocator,
    /// The target's registers: every fixed operand and clobber is one of its numbers.
    env: *const R.RegEnv,
    /// Set by selection, and read only by it.
    rules: *const Rules = undefined,
    /// Only selection grows the row arrays.
    row_allocator: std.mem.Allocator = undefined,
    /// By value, set by selection and read only by it: the block of a shift or inversion
    /// deferred for its one use, which an ALU operation there reads in place (`Fold`).
    folds: []?G.Block = &.{},
    /// By core value, set by selection and read only by it: the value a conversion that
    /// keeps the bits stands for (`convertCopy`), itself where none.
    copies: []G.Value = &.{},
    /// Hoisted single-instruction literals: rematerialize if no register fits.
    spare_constants: []const G.Value = &.{},
    insts: std.ArrayList(Inst) = .empty,
    operands: std.ArrayList(Operand) = .empty,
    compare_literals: std.ArrayList(u64) = .empty,
    blocks: []?u32,
    /// Each core block's parameters; a jump's uses are its arguments in order.
    params: []const G.Range = &.{},
    types: std.ArrayList(G.Ty),
    slots: []const G.Storage,
    trace: G.Trace = .none,
    sanitize: G.Sanitizer = .none,
    outgoing: u32 = 0,
    /// The outgoing area starts at a multiple of this: a C record on the
    /// stack past 16 bytes realigns the frame.
    outgoing_alignment: u32 = 16,
    /// C calls this body: it can't rely on C's caller for the stack's alignment.
    c_entry: bool = false,
    /// A C entry's result as its convention returns it, and the address C gave
    /// for a result it passes by address.
    c_ret: abi.Ret = .none,
    c_dest: ?G.Value = null,
    sse_inputs: u8 = 0,
    quads: Quads = .{},
    block: G.Block = .entry,

    /// Whether every instruction keeps to registers and memory through
    /// pointers: no call, stack access or hook, so the stack pointer stays where
    /// the call left it. A check's failure path calls only after its panic
    /// makes the frame.
    pub fn leaf(m: *const Func) bool {
        for (m.insts.items) |i| switch (i.op) {
            .stack_parameter, .stack_record, .stack_arg, .stack_copy, .zero, .address, .lifetime, .sanitizer_access => return false,
            .set_site, .note_site, .note_access, .call, .foreign_call, .runtime_call, .call_indirect => return false,
            .parameter, .copy, .div, .shift, .shift_imm, .imm, .lea, .lea_disp, .load, .store, .canonical, .alu, .alu_imm, .alu_shifted, .mul, .mul_imm => {},
            .float_const, .float_sqrt, .byte_swap, .float_alu, .float_compare, .float_convert, .int_to_float, .float_to_int, .compare => {},
            .hash_seed, .data_addr, .static_addr, .sym_addr, .import_addr, .witness_addr, .outline_addr, .closure_addr, .entry_addr => {},
            .exit_nonzero, .exit_conversion, .exit_limit, .exit_byte_order, .exit_bounds, .exit_slice, .exit_alu, .exit_overflow, .panic => {},
            .scalar_select, .jump, .branch, .switch_, .ret => {},
        };
        return true;
    }

    inline fn add(m: *Func, op: Op, src: []const Operand, dst: ?Operand, clobbers: RegSet) !void {
        const inst = if (m.insts.items.len == m.insts.capacity) blk: {
            @branchHint(.unlikely);
            break :blk try m.growInsts();
        } else m.insts.addOneAssumeCapacity();
        try m.writeRow(inst, op, src, dst, clobbers);
    }

    noinline fn growInsts(m: *Func) std.mem.Allocator.Error!*Inst {
        return m.insts.addOne(m.row_allocator);
    }

    // Ordinary rows and deferred definitions use the same writer, with
    // the destination already reserved in instruction order.
    inline fn writeRow(m: *Func, inst: *Inst, op: Op, src: []const Operand, dst: ?Operand, clobbers: RegSet) !void {
        const span: G.Range = .{ .start = @intCast(m.operands.items.len), .len = @intCast(src.len) };
        try m.operands.appendSlice(m.row_allocator, src);
        inst.* = .{ .block = m.block, .op = op, .src = span, .dst = dst, .clobbers = clobbers };
    }

    const AccessSize = union(enum) { scalar: u8, bulk: G.Value };

    fn access(m: *Func, g: *const G.Graph, write: bool, ptr: G.Value, size: AccessSize) !void {
        if (g.slotOf(ptr)) |slot| if (!g.slots.items[@backingInt(slot)].exposed) return;
        switch (size) {
            .scalar => |bytes| try m.add(.{ .sanitizer_access = .{ .write = write, .size = bytes } }, &.{m.cArg(0, ptr)}, null, m.env.call_clobbers),
            .bulk => |count| try m.add(.{ .sanitizer_access = .{ .write = write, .size = null } }, &.{ m.cArg(0, ptr), m.cArg(1, count) }, null, m.env.call_clobbers),
        }
    }

    inline fn pins(m: *const Func, form: Form) *const Pins {
        return m.rules.pins.getPtrConst(form);
    }

    /// Operand `k` of `form` holding `value`.
    inline fn use(m: *const Func, form: Form, k: usize, value: G.Value) Operand {
        return .{ .value = value, .fixed = m.pins(form).uses[k] };
    }

    /// The two operands of a binary `form`.
    inline fn pair(m: *const Func, form: Form, v: G.Pair) [2]Operand {
        return .{ m.use(form, 0, v[0]), m.use(form, 1, v[1]) };
    }

    /// The result of `form`.
    inline fn def(m: *const Func, form: Form, value: G.Value) Operand {
        return .{ .value = value, .fixed = m.pins(form).def };
    }

    inline fn clobbersOf(m: *const Func, form: Form) RegSet {
        return m.pins(form).clobbers;
    }

    /// C argument register `n` of the general class, for the calls selection places itself.
    inline fn cArg(m: *const Func, n: usize, value: G.Value) Operand {
        return at(m.env.c.arg(.gpr, n), value);
    }

    fn temp(m: *Func, ty: G.Ty) !G.Value {
        const i: G.Value = @fromBackingInt(@intCast(m.types.items.len));
        try m.types.append(m.row_allocator, ty);
        return i;
    }

    /// AddressSanitizer keeps an exposed slot in a poisoned frame of its own;
    /// otherwise every slot stays on the native stack.
    pub fn inSlab(m: *const Func, s: G.Storage) bool {
        return m.sanitize == .address and s.exposed;
    }

    /// The value `v` stands for, through conversions that keep the bits (`convertCopy`).
    inline fn original(m: *const Func, v: G.Value) G.Value {
        if (m.copies.len == 0) return v;
        var at_ = v;
        while (@backingInt(at_) < m.copies.len and m.copies[@backingInt(at_)] != at_) at_ = m.copies[@backingInt(at_)];
        return at_;
    }

    pub fn uses(m: *const Func, i: Inst) []const Operand {
        return m.operands.items[i.src.start..][0..i.src.len];
    }
};

fn at(reg: Reg, value: G.Value) Operand {
    return .{ .fixed = reg, .value = value };
}
fn inReg(v: G.Value) Operand {
    return .{ .value = v };
}
fn registers(v: G.Pair) [2]Operand {
    return .{ inReg(v[0]), inReg(v[1]) };
}
const FloatInt = struct { width: FloatWidth, wide: bool };

/// The block an exit jumps to when its check fails: an edge from the middle of its block.
pub fn exitTarget(op: Op) ?G.Block {
    return switch (op) {
        .exit_nonzero, .exit_bounds => |b| b,
        inline .exit_conversion, .exit_limit, .exit_slice, .exit_alu, .exit_overflow, .exit_byte_order => |x| x.failure,
        else => null,
    };
}

/// On a two-address target, emission copies the first input to the destination
/// before reading later inputs: the result reuses the first input's register.
pub fn reusesFirst(m: *const Func, op: Op) bool {
    return m.env.two_address and reusesFirstOp(op);
}

pub fn reusesFirstOp(op: Op) bool {
    return op == .alu or op == .alu_imm or op == .exit_alu or op == .shift_imm or op == .mul or op == .canonical or op == .scalar_select or op == .float_alu or op == .byte_swap;
}
fn alu(op: G.Arithmetic, signed: bool) Op {
    return switch (op) {
        .add => .{ .alu = .add },
        .sub => .{ .alu = .sub },
        .mul => .mul,
        .bit_and => .{ .alu = .bit_and },
        .bit_or => .{ .alu = .bit_or },
        .bit_xor => .{ .alu = .bit_xor },
        .div, .rem => .{ .div = .{ .remainder = op == .rem, .signed = signed } },
        .shl => .{ .shift = .left },
        .shr => .{ .shift = if (signed) .arithmetic_right else .right },
        .rotl => .{ .shift = .rotate_left },
        .rotr => .{ .shift = .rotate_right },
    };
}

const BlockOrder = @import("block_order.zig");

pub const Options = struct {
    /// The target's selection rules and register environment.
    rules: *const Rules,
    direct_code: bool = false,
    mul_immediate: bool = false,
    select_flags: bool = false,
    scalar_float: bool = false,
    schedule_float: bool = false,
    /// Read a shift by a constant or an inversion in place in its one ALU use, where the
    /// target can (`Rules.shifted_operands`).
    shifted_operands: bool = false,
    /// Rotate loops and pass through blocks that only jump on (`block_order.zig`);
    /// otherwise blocks go in the graph's order.
    block_layout: bool = false,
    /// Read the hash seed where the runtime keeps it, a load, not a call: everywhere start-up
    /// sets it before any body runs. A library, which C may call first, keeps the call, which
    /// sets it on the first read.
    read_seed: bool = false,
};

pub const Rows = struct {
    // Like translated graph rows, these die before the linker runs.
    const a = std.heap.page_allocator;

    insts: std.ArrayList(Inst) = .empty,
    operands: std.ArrayList(Operand) = .empty,
    types: std.ArrayList(G.Ty) = .empty,

    pub fn recycle(r: *Rows, m: *const Func) void {
        inline for (@typeInfo(Rows).@"struct".field_names) |field| {
            const list = &@field(r, field);
            list.* = @field(m, field);
            @import("../scratch_arena.zig").trimPageRows(list);
        }
    }

    pub fn deinit(r: *Rows) void {
        inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(r, field).deinit(a);
    }
};

pub fn select(g: *const G.Graph, options: Options) !Func {
    return selectWithRows(g, options, null);
}

/// MIR borrows slots and wide payloads (sites, static addresses and panics)
/// from the frozen graph. Do not mutate or grow its lists or reset the arena
/// backing the graph or its payloads until emission returns.
pub fn selectWithRows(g: *const G.Graph, options: Options, rows: ?*Rows) !Func {
    const a = g.a;
    var m: Func = .{
        .a = a,
        .env = options.rules.env,
        .rules = options.rules,
        .row_allocator = if (rows == null) a else Rows.a,
        .blocks = try a.alloc(?u32, g.blocks.items.len),
        .types = .empty,
        .slots = g.slots.items,
        .trace = g.trace,
        .sanitize = g.sanitize,
        .c_entry = g.shape.foreign,
    };
    if (rows) |r| {
        inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(m, field) = @field(r, field);
        r.* = .{};
    }
    errdefer if (rows) |r| r.recycle(&m);
    @memset(m.blocks, null);
    const params = try a.alloc(G.Range, g.blocks.items.len);
    for (g.blocks.items, params) |b, *p| p.* = b.params;
    m.params = params;
    try m.types.appendSlice(m.row_allocator, g.types.items);
    const defs = try a.alloc(?*const G.Op, g.types.items.len);
    @memset(defs, null);
    var has_bitcast = false;
    for (g.insts.items) |*i| if (i.result) |v| {
        defs[@backingInt(v)] = &i.op;
        has_bitcast = has_bitcast or i.op == .bitcast;
    };
    const side = try a.alloc(bool, g.blocks.items.len);
    const joined = try a.alloc(bool, g.blocks.items.len);
    @memset(side, false);
    @memset(joined, false);
    for (g.blocks.items) |basic| {
        if (basic.term) |term| if (term == .check) {
            side[@backingInt(term.check.failure)] = term.check.fatal;
            joined[@backingInt(term.check.success)] = true;
        };
    }
    // Emit the private panic blocks after the normal blocks, in check order.
    var exits: std.ArrayList(G.Block) = .empty;
    var deferred: std.ArrayList(Deferred) = .empty;
    var use_counts: ?[]const u8 = null;
    const layout: ?BlockOrder.Layout = if (options.block_layout) blk: {
        const starts = try a.alloc(bool, g.blocks.items.len);
        for (g.blocks.items, starts, side, joined) |basic, *s, failure, success| s.* = !failure and !success and basic.term != null;
        break :blk try BlockOrder.layout(a, g, starts);
    } else null;
    const forward = if (layout) |l| l.forward else null;
    for (0..if (layout) |l| l.order.len else g.blocks.items.len) |place| {
        const n = if (layout) |l| l.order[place] else place;
        const basic = &g.blocks.items[n];
        if (layout == null and (side[n] or joined[n] or basic.term == null)) continue;
        m.block = @fromBackingInt(@intCast(n));
        m.blocks[n] = @intCast(m.insts.items.len);
        if (n == 0 and g.shape.foreign) {
            try cEntry(&m, g);
        } else if (n == 0) {
            // Every register input is defined before any stack input is
            // read, so that read never takes a register a later input still holds.
            for ([_]bool{ false, true }) |stack| {
                var args: ArgCursor = .{ .conv = &m.env.private };
                for (0..g.shape.inputs()) |i| {
                    const v: G.Value = @fromBackingInt(@intCast(i));
                    switch (args.next(g.ty(v))) {
                        .reg => |r| if (!stack) try m.add(.parameter, &.{}, at(r, v), 0),
                        .stack => |offset| if (stack) try stackParameter(&m, g, offset, v),
                    }
                }
                m.sse_inputs = args.fp;
            }
        }
        var frame: FrameValues = .{};
        var core_block = m.block;
        var b = basic;
        var skip: usize = 0;
        while (true) {
            const start = b.start + skip;
            const insts = g.insts.items[start .. b.start + b.count];
            var k: usize = 0;
            while (k < insts.len) : (k += 1) {
                const i = &insts[k];
                if (g.access_lines.items.len != 0) try noteAccess(&m, g, start + k);
                switch (i.op) {
                    .fconst => if (options.scalar_float)
                        try deferred.append(a, .{ .before = @intCast(m.insts.items.len), .block = m.block, .value = i.result.? })
                    else
                        try selectInst(&m, g, defs, i, &frame, options),
                    .iconst, .pnull, .ptr_add, .slot_addr => {
                        // ASan's unpoisoning is an effect even when the address is folded.
                        if (i.op == .slot_addr and g.sanitize == .address) {
                            const slot = i.op.slot_addr;
                            const storage = g.slots.items[@backingInt(slot)];
                            if (storage.exposed and !storage.source) try m.add(.{ .lifetime = .{ .slot = slot, .live = true } }, &.{}, null, m.env.call_clobbers);
                        }
                        try deferred.append(a, .{ .before = @intCast(m.insts.items.len), .block = m.block, .value = i.result.? });
                    },
                    .compare => {
                        if (options.select_flags and k + 1 < insts.len) {
                            const consumed = try selectWithFlags(&m, g, defs, insts[k..], &deferred, &use_counts);
                            if (consumed != 0) {
                                k += consumed - 1;
                                continue;
                            }
                            const unwrapped = try selectUnwrapped(&m, g, defs, insts[k..], &deferred, &use_counts);
                            if (unwrapped != 0) {
                                k += unwrapped - 1;
                                continue;
                            }
                        }
                        try selectInst(&m, g, defs, i, &frame, options);
                    },
                    .arithmetic => {
                        if (options.schedule_float and insts.len - k >= 3 and schedulable(g, i)) {
                            k += try selectFloatRun(&m, g, defs, insts[k..], &frame, options) - 1;
                        } else if (options.shifted_operands and m.rules.shifted_operands and
                            operandFold(&m, defs, i.result.?) != null and try deferFold(&m, g, i.result.?, &use_counts))
                        {
                            try deferred.append(a, .{ .before = @intCast(m.insts.items.len), .block = m.block, .value = i.result.? });
                        } else try selectInst(&m, g, defs, i, &frame, options);
                    },
                    else => try selectInst(&m, g, defs, i, &frame, options),
                }
            }
            skip = 0;
            const term = &b.term.?;
            if (term.* != .check) {
                // Preserve the original comparison/branch selection even if
                // materialization later drops the intervening definitions.
                const adjacent = if (deferred.getLastOrNull()) |last| last.before != m.insts.items.len else true;
                try selectTerm(&m, g, term, adjacent, &use_counts, forward);
                break;
            }
            const c = term.check;
            const next = &g.blocks.items[@backingInt(c.success)];
            if (c.fatal and literalCheckHolds(g, defs, c.pred)) {
                core_block = c.success;
                b = next;
                continue;
            }
            if (c.fatal) {
                const panic_block = &g.blocks.items[@backingInt(c.failure)];
                std.debug.assert(panic_block.count == 0 and panic_block.term.? == .panic);
                try exits.append(a, c.failure);
            }
            switch (c.pred) {
                .fits => |f| {
                    // This successor has only the check as predecessor. Its first
                    // operation can both produce the result and test the witness.
                    const first = if (f.op != .div and next.count != 0) g.insts.items[next.start] else null;
                    const result: ?G.Value = if (first) |i| blk: {
                        if (i.op != .arithmetic or i.op.arithmetic.checked_at != core_block or
                            i.op.arithmetic.op != f.op or !std.meta.eql(i.op.arithmetic.operands, f.operands)) break :blk null;
                        skip = 1;
                        break :blk i.result.?;
                    } else null;
                    const ty = g.ty(f.operands[0]);
                    const int = ty.int;
                    if (f.op == .add or f.op == .sub or (f.op == .mul and int.signed and int.bits >= 16)) {
                        const imm = if (f.op == .mul) null else immediate(m.rules.arith, canonicalImmediate(defs, f.operands[1], ty));
                        const src = registers(f.operands);
                        // A check without a fused result still needs an ALU destination.
                        const dst = inReg(result orelse try m.temp(ty));
                        try m.add(.{ .exit_alu = .{ .op = f.op, .int = int, .imm = imm, .failure = c.failure } }, src[0..@as(usize, if (imm == null) 2 else 1)], dst, 0);
                    } else {
                        const form: Form = if (f.op == .div) .overflow_div else .overflow_mul;
                        const dst = if (result) |v| m.def(form, v) else null;
                        try m.add(.{ .exit_overflow = .{ .op = f.op, .int = int, .failure = c.failure } }, &m.pair(form, f.operands), dst, m.clobbersOf(form));
                    }
                },
                .nonzero => |v| try m.add(.{ .exit_nonzero = c.failure }, &.{inReg(v)}, null, 0),
                .conversion => |x| {
                    const from = g.ty(x.value);
                    const form: Form = if (x.to == .f32) .conversion_to_f32 else if (from.isFloat()) .conversion_from_float else .conversion;
                    try m.add(.{ .exit_conversion = .{ .from = from, .to = x.to, .failure = c.failure } }, &.{m.use(form, 0, x.value)}, null, m.clobbersOf(form));
                },
                .unsigned_limit => |v| {
                    const op: Op = .{ .exit_limit = .{ .bound = v.bound, .failure = c.failure } };
                    if (m.rules.compare.fitsUnsigned(v.bound))
                        try m.add(op, &.{inReg(v.value)}, null, 0)
                    else
                        try m.add(op, &.{m.use(.limit_wide, 0, v.value)}, null, m.clobbersOf(.limit_wide));
                },
                .index => |args| try m.add(.{ .exit_bounds = c.failure }, &registers(args), null, 0),
                .byte_order => |order| try m.add(.{ .exit_byte_order = .{ .width = order.width, .failure = c.failure } }, &.{inReg(order.count)}, null, 0),
                .slice => |s| {
                    var operands: [4]Operand = undefined;
                    var count: usize = 0;
                    for ([_]?G.Value{ s.count, s.end, s.start, if (s.start != null) s.stop else null }) |v| if (v) |value| {
                        operands[count] = inReg(value);
                        count += 1;
                    };
                    try m.add(.{ .exit_slice = .{ .failure = c.failure, .start = s.start != null, .end = s.end != null, .inclusive = s.inclusive } }, operands[0..count], null, 0);
                },
            }
            core_block = c.success;
            b = next;
        }
    }
    for (exits.items) |exit| {
        const n = @backingInt(exit);
        m.block = exit;
        m.blocks[n] = @intCast(m.insts.items.len);
        try selectTerm(&m, g, &g.blocks.items[n].term.?, true, &use_counts, forward);
    }
    if (m.copies.len != 0) for (m.operands.items) |*u| {
        u.value = m.original(u.value);
    };
    if (!g.shape.foreign) {
        if (m.env.wide_constant) |wide| {
            try hoistConstants(&m, defs, deferred.items, wide, null);
        } else if (m.rules.spare_constant) |wide| {
            if (layout) |l| if (l.hoist.len != 0) try hoistConstants(&m, defs, deferred.items, wide, l.hoist);
        }
    }
    try materialize(&m, defs, deferred.items);
    if (has_bitcast) try combineFloatMemory(&m);
    return m;
}

/// Whether a register holding `from` canonically (`Func`: sign- or zero-extended) holds
/// the same bits as `to`: `canonical` would only copy it.
fn sameBits(from: G.Ty, to: G.Ty) bool {
    if (to != .int) return false;
    const to_bits = to.bytes() * 8;
    const from_bits, const from_signed = switch (from) {
        .bool_ => .{ 8, false },
        .int => |int| .{ from.bytes() * 8, int.signed },
        else => return false,
    };
    if (to_bits >= 64) return true;
    if (from_signed) return to.int.signed and from_bits <= to_bits;
    return from_bits < to_bits or (from_bits == to_bits and !to.int.signed);
}

/// `from` as a value of type `to`, the result `dst`. On a three-address target
/// (`Rules.shifted_operands`) a conversion that keeps the bits selects nothing: its uses
/// read `from`, as x86-64's copy is free when the result reuses its input's register.
inline fn convertCopy(m: *Func, defs: []const ?*const G.Op, to: G.Ty, from: G.Value, dst: Operand) !void {
    // Core values only: a selector temporary's row is its definition.
    if (m.rules.shifted_operands and dst.fixed == null and @backingInt(dst.value) < defs.len and
        @backingInt(from) < defs.len and sameBits(m.types.items[@backingInt(from)], to)) return standFor(m, defs.len, dst.value, from);
    try m.add(.{ .canonical = to }, &.{inReg(from)}, dst, 0);
}

fn standFor(m: *Func, core_values: usize, v: G.Value, from: G.Value) !void {
    if (m.copies.len == 0) {
        m.copies = try m.a.alloc(G.Value, core_values);
        for (m.copies, 0..) |*c, n| c.* = @fromBackingInt(@intCast(n));
    }
    m.copies[@backingInt(v)] = from;
}

/// Match a same-block scalar access whose integer lane lives only between
/// memory and a bitcast. Keep the access (and any sanitizer hook) at its
/// original position. Allocation sees the new live ranges and spill types.
fn combineFloatMemory(m: *Func) !void {
    const no_row = std.math.maxInt(u32);
    const Def = struct { row: u32 = no_row, uses: u8 = 0 };
    const defs = try m.a.alloc(Def, m.types.items.len);
    @memset(defs, .{});
    for (m.insts.items, 0..) |i, row| {
        if (i.dst) |d| defs[@backingInt(d.value)].row = @intCast(row);
        for (m.uses(i)) |u| defs[@backingInt(u.value)].uses +|= 1;
    }

    var changed = false;
    for (m.insts.items) |*i| switch (i.op) {
        .canonical => |ty| {
            if (!ty.isFloat()) continue;
            const raw = defs[@backingInt(m.uses(i.*)[0].value)];
            if (raw.uses != 1 or raw.row == no_row) continue;
            const load = &m.insts.items[raw.row];
            if (load.block != i.block or load.op != .load or !std.meta.eql(load.op.load.ty, ty.floatBits())) continue;
            load.op.load.ty = ty;
            load.dst = i.dst;
            i.dst = null;
            changed = true;
        },
        .store => |mem| {
            if (mem.ty != .int) continue;
            // A store of a constant has no value operand to combine.
            const operand = memoryOperands(i.op, m.operands.items[i.src.start..][0..i.src.len]).value orelse continue;
            const raw = defs[@backingInt(operand.value)];
            if (raw.uses != 1 or raw.row == no_row) continue;
            const cast = &m.insts.items[raw.row];
            if (cast.block != i.block or cast.op != .canonical) continue;
            const src = m.uses(cast.*)[0];
            const ty = m.types.items[@backingInt(src.value)];
            if (!ty.isFloat() or !std.meta.eql(mem.ty, ty.floatBits())) continue;
            i.op.store.ty = ty;
            operand.* = src;
            cast.dst = null;
            changed = true;
        },
        else => {},
    };
    if (!changed) return;

    // Only combined canonical rows lose their destinations.
    var count: usize = 0;
    for (m.insts.items) |i| {
        if (i.op == .canonical and i.dst == null) continue;
        m.insts.items[count] = i;
        count += 1;
    }
    m.insts.items.len = count;
    indexBlocks(m);
}

const Deferred = struct { before: u32, block: G.Block, value: G.Value };

/// Share a wide literal at a loop's preheader, or at the function entry
/// after the inputs for targets with multi-instruction literals.
fn hoistConstants(m: *Func, defs: []const ?*const G.Op, deferred: []Deferred, wide: *const fn (u64) bool, preheaders: ?[]const u32) !void {
    var first: u32 = m.blocks[0].?;
    while (first < m.insts.items.len and m.insts.items[first].block == .entry and
        (m.insts.items[first].op == .parameter or m.insts.items[first].op == .stack_parameter)) first += 1;
    const Key = struct { bits: u64, ty: G.Ty, block: G.Block };
    var kept: std.array_hash_map.Auto(Key, G.Value) = .empty;
    var same: std.AutoHashMapUnmanaged(G.Value, G.Value) = .empty;
    var depth: ?[]const u8 = null;
    for (deferred) |*d| {
        const op = defs[@backingInt(d.value)].?;
        if (op.* != .iconst or !wide(op.iconst)) continue;
        const b = @backingInt(d.block);
        const target = if (preheaders) |p| p[b] else blk: {
            // Multi-instruction constants share one definition at entry.
            if (depth == null) depth = try @import("liveness.zig").depths(m.a, m);
            if (depth.?[b] == 0) continue;
            break :blk 0;
        };
        if (target == std.math.maxInt(u32)) continue;
        d.before = if (target == 0) first else m.blocks[target].?;
        d.block = @fromBackingInt(target);
        const slot = try kept.getOrPut(m.a, .{ .bits = op.iconst, .ty = m.types.items[@backingInt(d.value)], .block = d.block });
        if (slot.found_existing) try same.put(m.a, d.value, slot.value_ptr.*) else slot.value_ptr.* = d.value;
    }
    if (same.count() != 0) for (m.operands.items) |*u| {
        if (same.get(u.value)) |v| u.value = v;
    };
    if (kept.count() == 0) return;
    if (preheaders != null) m.spare_constants = kept.values();
    // Linear stable grouping: deferred addresses can use earlier definitions
    // at the same insertion point. Do not sort the whole body per literal.
    const next = try m.a.alloc(u32, m.insts.items.len + 1);
    @memset(next, 0);
    for (deferred) |d| next[d.before] += 1;
    var start: u32 = 0;
    for (next) |*cursor| {
        const count = cursor.*;
        cursor.* = start;
        start += count;
    }
    const original = try m.a.dupe(Deferred, deferred);
    for (original) |d| {
        deferred[next[d.before]] = d;
        next[d.before] += 1;
    }
}

// Selection knows which operands survived folding (including side exits and
// edge moves). Follow only those uses through deferred LEAs, whose inputs
// can themselves fold. Keep the original placement of surviving definitions.
fn materialize(m: *Func, defs: []const ?*const G.Op, deferred: []const Deferred) !void {
    if (deferred.len == 0) return;
    const live = try m.a.alloc(bool, defs.len);
    @memset(live, false);
    // Deferred definitions with inputs: addresses, and shifts and inversions (`Fold`).
    var pending: std.ArrayList(G.Value) = .empty;
    for (m.operands.items) |u| try mark(m, defs, live, &pending, u.value);
    while (pending.pop()) |v| switch (defs[@backingInt(v)].?.*) {
        .ptr_add => |p| {
            try mark(m, defs, live, &pending, p[0]);
            switch (leaOffset(m, defs, p[1])) {
                .disp => {},
                .index => |idx| try mark(m, defs, live, &pending, idx.value),
            }
        },
        .arithmetic => |x| try mark(m, defs, live, &pending, x.operands[0]),
        else => unreachable,
    };

    var count: usize = 0;
    for (deferred) |d| count += @intFromBool(live[@backingInt(d.value)]);
    if (count == 0) return;
    var read = m.insts.items.len;
    try m.insts.resize(m.row_allocator, read + count);
    var write = m.insts.items.len;
    var next = deferred.len;
    while (next != 0) {
        next -= 1;
        const d = deferred[next];
        if (!live[@backingInt(d.value)]) continue;
        const rows = read - d.before;
        std.mem.copyBackwards(Inst, m.insts.items[write - rows ..][0..rows], m.insts.items[d.before..read]);
        read = d.before;
        write -= rows + 1;
        m.block = d.block;
        try writeDef(m, &m.insts.items[write], defs, d.value);
    }
    indexBlocks(m);
}

fn indexBlocks(m: *Func) void {
    var block: ?G.Block = null;
    for (m.insts.items, 0..) |*i, at_| if (block != i.block) {
        block = i.block;
        m.blocks[@backingInt(i.block)] = @intCast(at_);
    };
}

fn mark(m: *const Func, defs: []const ?*const G.Op, live: []bool, pending: *std.ArrayList(G.Value), v: G.Value) !void {
    const n = @backingInt(m.original(v));
    // Selector temporaries already have their definitions in MIR.
    if (n >= defs.len or live[n]) return;
    live[n] = true;
    if (defs[n]) |op| {
        if (op.* == .ptr_add or (n < m.folds.len and m.folds[n] != null)) try pending.append(m.a, @fromBackingInt(n));
    }
}

fn writeDef(m: *Func, inst: *Inst, defs: []const ?*const G.Op, v: G.Value) !void {
    const dst = inReg(v);
    return switch (defs[@backingInt(v)].?.*) {
        .iconst => |bits| m.writeRow(inst, .{ .imm = bits }, &.{}, dst, 0),
        .fconst => |bits| m.writeRow(inst, .{ .float_const = bits }, &.{}, dst, 0),
        .pnull => m.writeRow(inst, .{ .imm = 0 }, &.{}, dst, 0),
        .slot_addr => |slot| m.writeRow(inst, .{ .address = slot }, &.{}, dst, 0),
        .ptr_add => |p| switch (leaOffset(m, defs, p[1])) {
            .disp => |off| m.writeRow(inst, .{ .lea_disp = off }, &.{inReg(m.original(p[0]))}, dst, 0),
            .index => |idx| m.writeRow(inst, .{ .lea = idx.shift }, &registers(.{ m.original(p[0]), m.original(idx.value) }), dst, 0),
        },
        // A fold its use didn't read in place: as `selectInst` writes it.
        .arithmetic => {
            const f = operandFold(m, defs, v).?;
            const op: Op = if (f.invert)
                .{ .alu_imm = .{ .op = .bit_xor, .value = canonicalValue(defs, defs[@backingInt(v)].?.arithmetic.operands[1], m.types.items[@backingInt(v)]).? } }
            else
                .{ .shift_imm = .{ .op = f.shift, .count = f.count } };
            return m.writeRow(inst, op, &.{inReg(m.original(f.value))}, dst, 0);
        },
        else => unreachable,
    };
}

/// A shift by a constant below its type's width, or an inversion (a `^` of all ones),
/// which an ALU instruction can apply to its second operand (`Rules.shifted_operands`):
/// the value shifted or inverted, and how.
const Fold = struct { value: G.Value, shift: Shift = .left, count: u8 = 0, invert: bool = false };

fn operandFold(m: *const Func, defs: []const ?*const G.Op, v: G.Value) ?Fold {
    if (@backingInt(v) >= defs.len) return null;
    const x = switch ((defs[@backingInt(v)] orelse return null).*) {
        .arithmetic => |x| x,
        else => return null,
    };
    const ty = m.types.items[@backingInt(v)];
    if (ty != .int) return null;
    const literal = defs[@backingInt(x.operands[1])] orelse return null;
    if (literal.* != .iconst) return null;
    const bits = ty.int.bits;
    if (bits == 0 or bits > 64) return null;
    const ones = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - @as(u32, bits));
    const k = literal.iconst & ones;
    return switch (x.op) {
        .shl, .shr => if (k < bits) .{ .value = x.operands[0], .shift = alu(x.op, ty.int.signed).shift, .count = @intCast(k) } else null,
        .bit_xor => if (k == ones) .{ .value = x.operands[0], .invert = true } else null,
        else => null,
    };
}

/// Whether to defer `v`, a `Fold`, for an ALU use to read in place: it has one use, so
/// reading it there leaves no instruction behind. Records its block.
fn deferFold(m: *Func, g: *const G.Graph, v: G.Value, use_counts: *?[]const u8) !bool {
    if (use_counts.* == null) use_counts.* = try UseCounts.scan(g);
    if (use_counts.*.?[@backingInt(v)] != 1) return false;
    if (m.folds.len == 0) {
        m.folds = try m.a.alloc(?G.Block, g.types.items.len);
        @memset(m.folds, null);
    }
    m.folds[@backingInt(v)] = m.block;
    return true;
}

/// `kind` of `operands` in a shifted-register form (`Rules.shifted_operands`): reading a
/// `Fold` deferred in this block in place, or a zero first operand of a subtraction as the
/// zero register (`neg`). Whether it selected one.
fn selectShifted(m: *Func, defs: []const ?*const G.Op, kind: Alu, operands: G.Pair, dst: Operand) !bool {
    var pair = operands;
    var fold: ?Fold = null;
    // The second operand first; the first only where the operation commutes.
    for ([_]usize{ 1, 0 }) |k| {
        if (k == 0 and kind == .sub) break;
        const v = pair[k];
        if (@backingInt(v) >= m.folds.len or m.folds[@backingInt(v)] != m.block) continue;
        const f = operandFold(m, defs, v).?;
        if (f.invert and (kind == .add or kind == .sub)) continue;
        // A constant other operand is better an immediate, but zero to subtract from.
        const other = pair[1 - k];
        if (defs[@backingInt(other)]) |def| if ((def.* == .iconst or def.* == .pnull) and
            !(kind == .sub and m.rules.zero_register and isZero(defs, other))) continue;
        if (k == 0) std.mem.swap(G.Value, &pair[0], &pair[1]);
        fold = f;
        break;
    }
    const zero_first = kind == .sub and m.rules.zero_register and isZero(defs, pair[0]);
    if (fold == null and !zero_first) return false;
    const f = fold orelse Fold{ .value = pair[1] };
    const op: Op = .{ .alu_shifted = .{ .op = kind, .shift = f.shift, .count = f.count, .invert = f.invert } };
    try if (zero_first) m.add(op, &.{inReg(f.value)}, dst, 0) else m.add(op, &.{ inReg(pair[0]), inReg(f.value) }, dst, 0);
    return true;
}

/// `value` if the target's instruction takes it as an immediate under `rule`.
fn immediate(rule: Imm, value: ?i32) ?i32 {
    const v = value orelse return null;
    return if (rule.fits(v)) v else null;
}

fn displacement(defs: []const ?*const G.Op, v: G.Value) ?i32 {
    const op = defs[@backingInt(v)] orelse return null;
    return if (op.* == .iconst) std.math.cast(i32, @as(i64, @bitCast(op.iconst))) else null;
}

fn canonicalImmediate(defs: []const ?*const G.Op, v: G.Value, ty: G.Ty) ?i32 {
    // Match the canonical GPR value against a sign-extended imm32.
    return std.math.cast(i32, canonicalValue(defs, v, ty) orelse return null);
}

/// A constant operand as a register holds it: its type's bits, sign- or zero-extended.
fn canonicalValue(defs: []const ?*const G.Op, v: G.Value, ty: G.Ty) ?i64 {
    return switch ((defs[@backingInt(v)] orelse return null).*) {
        .pnull => 0,
        .iconst => |bits| @bitCast(ty.extend(bits)),
        else => null,
    };
}

fn isZero(defs: []const ?*const G.Op, v: G.Value) bool {
    // A selector temporary has its definition in MIR, not the graph.
    if (@backingInt(v) >= defs.len) return false;
    const op = defs[@backingInt(v)] orelse return false;
    return switch (op.*) {
        .iconst => |bits| bits == 0,
        .pnull => true,
        else => false,
    };
}

fn integerLiteral(g: *const G.Graph, defs: []const ?*const G.Op, v: G.Value) ?u64 {
    const op = defs[@backingInt(v)] orelse return null;
    if (op.* != .iconst) return null;
    const shift: u6 = @intCast(64 - g.ty(v).int.bits);
    return (op.iconst << shift) >> shift;
}

fn literalCheckHolds(g: *const G.Graph, defs: []const ?*const G.Op, pred: G.Check) bool {
    return switch (pred) {
        .nonzero => |v| (integerLiteral(g, defs, v) orelse 0) != 0,
        .unsigned_limit => |l| blk: {
            if (unsignedBound(g, defs, l.value, 4)) |most| break :blk most <= l.bound;
            const imm = canonicalImmediate(defs, l.value, g.ty(l.value)) orelse break :blk false;
            break :blk imm >= 0 and @as(u64, @intCast(imm)) <= l.bound;
        },
        .byte_order => |b| exactCount(defs, b.count) == b.width,
        else => false,
    };
}

/// A word count known from how it is computed: a literal, or the count of a
/// range `[a..<a + k]` with `k` a literal, `(a + k) - a`, which is `k` for
/// every `a`: word arithmetic wraps, and the slice was checked before it.
fn exactCount(defs: []const ?*const G.Op, v: G.Value) ?u64 {
    const op = defs[@backingInt(v)] orelse return null;
    switch (op.*) {
        .iconst => |k| return k,
        .arithmetic => |sub| {
            if (sub.op != .sub) return null;
            const stop, const start = sub.operands;
            if (wordLiteral(defs, start)) |s| return (wordLiteral(defs, stop) orelse return null) -% s;
            const end = defs[@backingInt(stop)] orelse return null;
            if (end.* != .arithmetic or end.arithmetic.op != .add) return null;
            const x, const y = end.arithmetic.operands;
            if (x == start) return wordLiteral(defs, y);
            if (y == start) return wordLiteral(defs, x);
            return null;
        },
        else => return null,
    }
}

fn wordLiteral(defs: []const ?*const G.Op, v: G.Value) ?u64 {
    const op = defs[@backingInt(v)] orelse return null;
    return if (op.* == .iconst) op.iconst else null;
}

/// The most an unsigned value can be, from how it is computed: a mask, a
/// shift by a literal of a bounded value, a remainder by a literal, or a
/// narrower unsigned value widened. A shift amount such as `(s & 7) << 3`
/// then needs no test.
fn unsignedBound(g: *const G.Graph, defs: []const ?*const G.Op, v: G.Value, depth: u8) ?u64 {
    const ty = g.ty(v);
    if (ty != .int or ty.int.signed) return null;
    const max: u64 = @intCast(ty.int.max());
    if (depth == 0) return max;
    const op = defs[@backingInt(v)] orelse return max;
    switch (op.*) {
        .iconst => |bits| return bits & max,
        .convert => |from| {
            const f = g.ty(from);
            if (f == .bool_) return 1;
            if (f != .int or f.int.signed or f.int.bits > ty.int.bits) return max;
            return unsignedBound(g, defs, from, depth - 1) orelse max;
        },
        .arithmetic => |x| {
            const k = integerLiteral(g, defs, x.operands[1]);
            switch (x.op) {
                .bit_and => {
                    const l = unsignedBound(g, defs, x.operands[0], depth - 1) orelse max;
                    const r = unsignedBound(g, defs, x.operands[1], depth - 1) orelse max;
                    return @min(l, r);
                },
                .shl => {
                    const amount = k orelse return max;
                    if (amount >= ty.int.bits) return max;
                    const l = unsignedBound(g, defs, x.operands[0], depth - 1) orelse return max;
                    return if (l <= max >> @intCast(amount)) l << @intCast(amount) else max;
                },
                .shr => {
                    const amount = k orelse return max;
                    if (amount >= ty.int.bits) return max;
                    return (unsignedBound(g, defs, x.operands[0], depth - 1) orelse max) >> @intCast(amount);
                },
                .rem => return if (k) |m| (if (m != 0) m - 1 else max) else max,
                else => return max,
            }
        },
        else => return max,
    }
}

const Index = struct { value: G.Value, shift: u2 = 0 };
const LeaOffset = union(enum) { disp: i32, index: Index };

inline fn leaOffset(m: *const Func, defs: []const ?*const G.Op, value: G.Value) LeaOffset {
    return if (immediate(m.rules.arith, displacement(defs, value))) |off| .{ .disp = off } else .{ .index = addressIndex(defs, value) };
}

fn addressIndex(defs: []const ?*const G.Op, value: G.Value) Index {
    if (defs[@backingInt(value)]) |op| if (op.* == .arithmetic and op.arithmetic.op == .mul and op.arithmetic.checked_at == null) {
        // A word multiply by a SIB scale is just address arithmetic.
        const source, const scale = op.arithmetic.operands;
        if (displacement(defs, scale)) |stride| switch (stride) {
            1, 2, 4, 8 => return .{ .value = source, .shift = @intCast(@ctz(@as(u32, @intCast(stride)))) },
            else => {},
        };
    };
    return .{ .value = value };
}

// Direct frame accesses in one selected block are ordinary bytes, not
// observable reads. Forward exact lanes only; unknown writes and calls kill
// the cache. This bounded cache does not speculate about pointer provenance.
const FrameValues = struct {
    const Entry = struct { memory: Memory, value: G.Value };
    // Only occupied entries may be read; lookup keeps array order.
    recent: [16]Entry = undefined,
    occupied: std.bit_set.Integer(16) = .empty,
    next: u4 = 0,

    fn clear(f: *FrameValues) void {
        f.occupied = .empty;
        f.next = 0;
    }

    fn forget(f: *FrameValues, slot: G.Slot) void {
        var entries = f.occupied.iterator(.{});
        while (entries.next()) |i| {
            if (f.recent[i].memory.slot == slot) f.occupied.unset(i);
        }
    }

    fn store(f: *FrameValues, dest: Memory, value: G.Value) void {
        var entries = f.occupied.iterator(.{});
        while (entries.next()) |i| {
            const e = f.recent[i];
            if (e.memory.slot == dest.slot and @as(i64, e.memory.offset) < @as(i64, dest.offset) + dest.ty.bytes() and
                @as(i64, dest.offset) < @as(i64, e.memory.offset) + e.memory.ty.bytes()) f.occupied.unset(i);
        }
        f.remember(dest, value);
    }

    fn remember(f: *FrameValues, memory: Memory, value: G.Value) void {
        f.recent[f.next] = .{ .memory = memory, .value = value };
        f.occupied.set(f.next);
        f.next +%= 1;
    }

    fn lookup(f: *const FrameValues, address: Memory) ?G.Value {
        var entries = f.occupied.iterator(.{});
        while (entries.next()) |i| {
            const e = f.recent[i];
            if (address.slot == e.memory.slot and address.offset == e.memory.offset and
                address.ty.bytes() == e.memory.ty.bytes()) return e.value;
        }
        return null;
    }
};

fn selectMemory(m: *Func, g: *const G.Graph, defs: []const ?*const G.Op, ty: G.Ty, ptr: G.Value, offset: ?i32, value: ?G.Value, dst: ?Operand, frame: *FrameValues) !void {
    if (g.sanitize != .none) try m.access(g, value != null, ptr, .{ .scalar = ty.bytes() });
    var addr: Memory = .{ .ty = ty, .offset = offset orelse 0 };
    var base = ptr;
    // A field of a field: each displacement the address adds is the access's own.
    while (defs[@backingInt(base)]) |def| {
        if (def.* != .ptr_add) break;
        const off = std.math.add(i32, addr.offset, displacement(defs, def.ptr_add[1]) orelse break) catch break;
        if (!m.rules.address.fitsDisp(off, ty)) break;
        addr.offset = off;
        base = def.ptr_add[0];
    }
    var index: ?G.Value = null;
    if (g.sanitize == .none) {
        // Use an indexed address, optionally with the outer field offset.
        // Leave sanitized accesses on the pointer passed to the access hook.
        if (defs[@backingInt(base)]) |def| if (def.* == .ptr_add and displacement(defs, def.ptr_add[1]) == null) fold: {
            var idx = addressIndex(defs, def.ptr_add[1]);
            // `p + (i + 8)`: the literal is a displacement, the same address.
            if (idx.shift == 0) fold_sum: {
                const sum = defs[@backingInt(idx.value)] orelse break :fold_sum;
                if (sum.* != .arithmetic or sum.arithmetic.op != .add) break :fold_sum;
                const k = displacement(defs, sum.arithmetic.operands[1]) orelse break :fold_sum;
                const off = std.math.add(i32, addr.offset, k) catch break :fold_sum;
                if (!m.rules.address.fitsIndex(0, off, ty) or !m.rules.address.fitsDisp(off, ty)) break :fold_sum;
                idx.value = sum.arithmetic.operands[0];
                addr.offset = off;
            }
            if (!m.rules.address.fitsIndex(idx.shift, addr.offset, ty)) break :fold;
            index = idx.value;
            addr.index_shift = idx.shift;
            base = def.ptr_add[0];
        };
    }
    if (defs[@backingInt(base)]) |def| if (def.* == .slot_addr and g.sanitize == .none and index == null) {
        // Frame accesses use their own slot; no pointer needs a spill home.
        // Slot and valid field offsets are added by the frame layout.
        const size = g.slots.items[@backingInt(def.slot_addr)].size;
        if (addr.offset >= 0 and @as(u32, @intCast(addr.offset)) + ty.bytes() <= size) addr.slot = def.slot_addr;
    };
    if (g.sanitize == .none) {
        if (value) |v| {
            if (addr.slot != null) frame.store(addr, v) else frame.clear();
        } else if (addr.slot != null) {
            if (frame.lookup(addr)) |v| return convertCopy(m, defs, ty, v, dst.?);
            frame.remember(addr, dst.?.value);
        }
    }
    var uses: [3]Operand = undefined;
    var n: usize = 0;
    if (value) |v| {
        if (storeImmediate(m, g, defs, ty, v)) |k| addr.imm = k else {
            uses[n] = inReg(v);
            n += 1;
        }
    }
    if (addr.slot == null) {
        uses[n] = inReg(base);
        n += 1;
    }
    if (index) |idx| {
        uses[n] = inReg(idx);
        n += 1;
    }
    try m.add(if (value != null) .{ .store = addr } else .{ .load = addr }, uses[0..n], dst, 0);
}

/// The constant a store of `v`, of type `ty`, writes from the instruction itself, with no
/// register of its own: a zero from the zero register (`Rules.zero_register`), or an
/// immediate (`Rules.store_immediate`), which a word's store sign-extends from 32 bits
/// and a narrower one takes its own low bytes of.
fn storeImmediate(m: *const Func, g: *const G.Graph, defs: []const ?*const G.Op, ty: G.Ty, v: G.Value) ?i32 {
    if (g.sanitize != .none or ty.isFloat() or @backingInt(v) >= defs.len) return null;
    if (m.rules.zero_register) return if (isZero(defs, v)) 0 else null;
    if (!m.rules.store_immediate) return null;
    const bits = canonicalValue(defs, v, ty) orelse return null;
    return if (ty.bytes() == 8) std.math.cast(i32, bits) else @truncate(bits);
}

fn selectPowerOfTwo(m: *Func, defs: []const ?*const G.Op, ty: G.Ty, dividend: G.Value, dst: Operand, divisor: u64, remainder: bool) !void {
    const src = inReg(dividend);
    if (!remainder) {
        if (divisor == 1) return convertCopy(m, defs, ty, dividend, dst);
        return m.add(.{ .shift_imm = .{ .op = .right, .count = @ctz(divisor) } }, &.{src}, dst, 0);
    }
    const mask = divisor - 1;
    if (mask == 0) return m.add(.{ .imm = 0 }, &.{}, dst, 0);
    if (m.rules.logical.fitsUnsigned(mask))
        return m.add(.{ .alu_imm = .{ .op = .bit_and, .value = @intCast(mask) } }, &.{src}, dst, 0);
    // An immediate the target can't encode (on x86-64, past a sign-extended 32 bits) goes through a register.
    const wide = inReg(try m.temp(ty));
    try m.add(.{ .imm = mask }, &.{}, wide, 0);
    try m.add(.{ .alu = .bit_and }, &.{ src, wide }, dst, 0);
}

fn schedulable(g: *const G.Graph, i: *const G.Inst) bool {
    if (i.op != .arithmetic or !g.ty(i.result.?).isFloat()) return false;
    return switch (i.op.arithmetic.op) {
        .add, .sub, .mul => true,
        else => false,
    };
}

// Start independent chains early in a short run of exact scalar arithmetic.
// Operands stay unchanged and moves never cross a non-arithmetic row or a
// block boundary. Only Kova images with no user C code use this ordering:
// their masked FP exceptions cannot expose the order of independent ops.
noinline fn selectFloatRun(m: *Func, g: *const G.Graph, defs: []const ?*const G.Op, insts: []const G.Inst, frame: *FrameValues, options: Options) !usize {
    const Rank = struct { row: u8, level: u8 };
    var ranks: [12]Rank = undefined;
    var len: usize = 0;
    var deepest: u8 = 0;
    var interleave = false;
    for (insts[0..@min(insts.len, ranks.len)]) |*i| {
        if (!schedulable(g, i)) break;
        var level: u8 = 0;
        for (insts[0..len], ranks[0..len]) |prev, r| {
            const lhs, const rhs = i.op.arithmetic.operands;
            if (prev.result.? == lhs or prev.result.? == rhs) level = @max(level, r.level + 1);
        }
        ranks[len] = .{ .row = @intCast(len), .level = level };
        interleave = interleave or level < deepest;
        deepest = @max(deepest, level);
        len += 1;
    }
    if (interleave) std.mem.sort(Rank, ranks[0..len], {}, struct {
        fn less(_: void, a: Rank, b: Rank) bool {
            return if (a.level != b.level) a.level < b.level else a.row < b.row;
        }
    }.less);
    for (ranks[0..len]) |r| try selectInst(m, g, defs, &insts[r.row], frame, options);
    return len;
}

fn floatTwo(width: FloatWidth) u64 {
    return if (width == .single) 0x4000_0000 else 0x4000_0000_0000_0000;
}

fn floatLiteral(defs: []const ?*const G.Op, v: G.Value) ?u64 {
    const op = defs[@backingInt(v)] orelse return null;
    return if (op.* == .fconst) op.fconst else null;
}

const IntComparison = @FieldType(G.Op, "compare");

fn intCond(ty: G.Ty, op: G.Comparison) Cond {
    const signed = ty == .int and ty.int.signed;
    return switch (op) {
        .eq => .equal,
        .ne => .not_equal,
        .lt => if (signed) .less else .below,
        .le => if (signed) .less_equal else .below_equal,
        .gt => if (signed) .greater else .above,
        .ge => if (signed) .greater_equal else .above_equal,
    };
}

fn opposite(cond: Cond) Cond {
    return @fromBackingInt(@backingInt(cond) ^ 1);
}

/// A literal first operand goes second, where an instruction takes it as
/// an immediate: `8 <= n` compares `n >= 8`.
fn literalSecond(m: *const Func, defs: []const ?*const G.Op, ty: G.Ty, cmp: IntComparison) IntComparison {
    const x, const y = cmp.operands;
    if (immediate(m.rules.compare, canonicalImmediate(defs, x, ty)) == null or
        immediate(m.rules.compare, canonicalImmediate(defs, y, ty)) != null) return cmp;
    const op: G.Comparison = switch (cmp.op) {
        .lt => .gt,
        .le => .ge,
        .gt => .lt,
        .ge => .le,
        .eq, .ne => cmp.op,
    };
    return .{ .op = op, .operands = .{ y, x } };
}

fn selectIntCompare(m: *Func, defs: []const ?*const G.Op, ty: G.Ty, written: IntComparison, dst: ?Operand) !void {
    const cmp = literalSecond(m, defs, ty, written);
    const imm = immediate(m.rules.compare, canonicalImmediate(defs, cmp.operands[1], ty));
    const operands = registers(cmp.operands);
    try m.add(.{ .compare = .{ .cond = intCond(ty, cmp.op), .imm = imm } }, operands[0..@as(usize, if (imm == null) 2 else 1)], dst, 0);
}

/// A compare whose bool only a second compare reads, against a literal `false` or
/// `true` (`(x != 0) == false`, as a negated loop test is), is the second's value: one
/// compare of the first's operands, its condition negated where the second inverts it. A
/// branch on it then reads the flags of that one compare. The number of instructions it
/// covers, or 0.
fn selectUnwrapped(m: *Func, g: *const G.Graph, defs: []const ?*const G.Op, insts: []const G.Inst, deferred: *std.ArrayList(Deferred), use_counts: *?[]const u8) !usize {
    const first = &insts[0];
    const ty = g.ty(first.op.compare.operands[0]);
    if (ty.isFloat()) return 0;
    // The flags are those of the compare as selected, its literal second.
    const cmp = literalSecond(m, defs, ty, first.op.compare);
    const end = for (insts[1..@min(insts.len, 4)], 1..) |*i, n| switch (i.op) {
        .iconst => {},
        .compare => |other| {
            if (other.operands[0] != first.result.? or (other.op != .eq and other.op != .ne)) return 0;
            const imm = canonicalImmediate(defs, other.operands[1], .bool_) orelse return 0;
            if (imm != 0 and imm != 1) return 0;
            break n;
        },
        else => return 0,
    } else return 0;
    if (use_counts.* == null) use_counts.* = try UseCounts.scan(g);
    if (use_counts.*.?[@backingInt(first.result.?)] != 1) return 0;
    const wrapper = &insts[end];
    const other = wrapper.op.compare;
    const keeps = (other.op == .eq) == (canonicalImmediate(defs, other.operands[1], .bool_).? == 1);
    for (insts[1..end]) |i| try deferred.append(m.a, .{ .before = @intCast(m.insts.items.len), .block = m.block, .value = i.result.? });
    try selectIntCompare(m, defs, ty, .{ .op = if (keeps) cmp.op else negated(cmp.op), .operands = cmp.operands }, inReg(wrapper.result.?));
    return end + 1;
}

fn negated(op: G.Comparison) G.Comparison {
    return switch (op) {
        .eq => .ne,
        .ne => .eq,
        .lt => .ge,
        .ge => .lt,
        .le => .gt,
        .gt => .le,
    };
}

/// Cover a compare and select in one core block, through only integer
/// compares and literals. In particular, do not sink a predicate past an
/// arithmetic instruction, call, check or memory access.
noinline fn selectWithFlags(m: *Func, g: *const G.Graph, defs: []const ?*const G.Op, insts: []const G.Inst, deferred: *std.ArrayList(Deferred), use_counts: *?[]const u8) !usize {
    const first = &insts[0];
    const ty = g.ty(first.op.compare.operands[0]);
    if (ty.isFloat()) return 0;
    // The flags are those of the compare as selected, its literal second.
    const cmp = literalSecond(m, defs, ty, first.op.compare);

    var test_value = first.result.?;
    var cond = intCond(ty, cmp.op);
    var wrapper: ?*const G.Inst = null;
    const tail = insts[1..@min(insts.len, 6)];
    const end = for (tail, 0..) |*i, n| switch (i.op) {
        .iconst => {},
        .compare => |other| {
            const t = g.ty(other.operands[0]);
            if (t.isFloat()) return 0;
            if (wrapper == null and other.operands[0] == test_value and (other.op == .eq or other.op == .ne)) {
                const imm = canonicalImmediate(defs, other.operands[1], .bool_) orelse continue;
                if (imm != 0 and imm != 1) continue;
                if ((other.op == .eq) == (imm == 0)) cond = opposite(cond);
                test_value = i.result.?;
                wrapper = i;
            }
        },
        .select => |s| if (s.cond == test_value) break n else return 0,
        else => return 0,
    } else return 0;
    const sel = &tail[end];
    const sel_ty = g.ty(sel.result.?);
    if (sel_ty != .bool_ and sel_ty != .int) return 0;
    const s = sel.op.select;

    if (use_counts.* == null) use_counts.* = try UseCounts.scan(g);
    const counts = use_counts.*.?;
    if (counts[@backingInt(first.result.?)] != 1 or counts[@backingInt(test_value)] != 1) return 0;

    // An arm's compare of the same bits can supply ZF as well as its own
    // bool. Keep that bool in the default CMOV operand so the def can reuse it.
    var arms = G.Pair{ s.no, s.yes };
    var shared: ?*const G.Inst = null;
    for (tail[0..end]) |*i| {
        if (i == wrapper) continue;
        if (i.op == .iconst) {
            try deferred.append(m.a, .{ .before = @intCast(m.insts.items.len), .block = m.block, .value = i.result.? });
            continue;
        }
        const other = i.op.compare;
        const v = i.result.?;
        if (shared == null and (cmp.op == .eq or cmp.op == .ne) and (v == arms[0] or v == arms[1]) and
            counts[@backingInt(v)] == 1 and (std.meta.eql(cmp.operands, other.operands) or
            std.meta.eql(cmp.operands, G.Pair{ other.operands[1], other.operands[0] })))
        {
            shared = i;
            if (v != arms[0]) {
                std.mem.swap(G.Value, &arms[0], &arms[1]);
                cond = opposite(cond);
            }
        } else {
            try selectIntCompare(m, defs, g.ty(other.operands[0]), other, inReg(v));
        }
    }
    if (shared) |i| {
        try selectIntCompare(m, defs, ty, i.op.compare, inReg(i.result.?));
    } else {
        try selectIntCompare(m, defs, ty, cmp, null);
    }
    try addSelect(m, defs, cond, arms, null, inReg(sel.result.?));
    return end + 2;
}

/// A select of `arms`, `no` then `yes`, on `cond`, or else on the bool `test_`. A zero arm
/// reads the zero register where the target has one.
fn addSelect(m: *Func, defs: []const ?*const G.Op, cond: ?Cond, arms: G.Pair, test_: ?G.Value, dst: Operand) !void {
    var uses: [3]Operand = undefined;
    var n: usize = 0;
    var s: Select = .{ .cond = cond };
    for (arms, 0..) |arm, k| {
        if (s.zero == null and m.rules.zero_register and isZero(defs, arm)) {
            s.zero = @fromBackingInt(@as(u1, @intCast(k)));
            continue;
        }
        uses[n] = inReg(arm);
        n += 1;
    }
    if (test_) |t| {
        uses[n] = inReg(t);
        n += 1;
    }
    try m.add(.{ .scalar_select = s }, uses[0..n], dst, 0);
}

/// The line of a raw-pointer access whose code starts at instruction `inst`: the last
/// recorded there, as one that emitted nothing has no code of its own.
fn noteAccess(m: *Func, g: *const G.Graph, inst: usize) !void {
    const lines = g.access_lines.items;
    var lo: usize = 0;
    var hi = lines.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (lines[mid].inst <= inst) lo = mid + 1 else hi = mid;
    }
    if (lo != 0 and lines[lo - 1].inst == inst) try m.add(.{ .note_access = &lines[lo - 1].site }, &.{}, null, 0);
}

fn selectInst(m: *Func, g: *const G.Graph, defs: []const ?*const G.Op, i: *const G.Inst, frame: *FrameValues, options: Options) !void {
    const dst = if (i.result) |v| inReg(v) else null;
    if (options.read_seed) if (i.op == .runtime_call and i.op.runtime_call.callee == .hash_seed)
        return m.add(.hash_seed, &.{}, dst, 0);
    switch (i.op) {
        .call, .call_indirect, .foreign_call, .runtime_call, .mem_fill => frame.clear(),
        else => {},
    }
    switch (i.op) {
        .iconst, .pnull, .slot_addr, .ptr_add => unreachable, // deferred by the driver
        .fconst => |bits| {
            // Bits into a GPR, then across to the xmm bank.
            const ty = g.ty(i.result.?);
            const raw = try m.temp(ty.floatBits());
            try m.add(.{ .imm = bits }, &.{}, inReg(raw), 0);
            try m.add(.{ .canonical = ty }, &.{inReg(raw)}, dst, 0);
        },
        .lifetime => |l| {
            const storage = g.slots.items[@backingInt(l.slot)];
            // A bounded home's markers emit nothing: frame layout reads them.
            if (storage.bounded) {
                frame.forget(l.slot);
                try m.add(.{ .lifetime = l }, &.{}, null, 0);
            } else if (storage.exposed) try m.add(.{ .lifetime = l }, &.{}, null, m.env.call_clobbers);
        },
        .load => |l| try selectMemory(m, g, defs, g.ty(i.result.?), l.pointer, null, null, dst, frame),
        .store => |st| try selectMemory(m, g, defs, g.ty(st.value), st.pointer, null, st.value, null, frame),
        .mem_copy => |c| if (g.compactWordCopy(c.bytes) or
            (c.snapshot and c.bytes >= 32 and c.bytes <= G.max_compact_copy_words * G.word.bytes() and c.bytes % G.word.bytes() == 0))
        {
            try copyWords(m, g, defs, c, frame);
        } else {
            frame.clear();
            try bulk(m, g, .memmove, c.dest, c.src, c.bytes);
        },
        .mem_fill => |f| if (!try fillInline(m, g, defs, f, frame)) try bulk(m, g, .memset, f.dest, f.byte, f.bytes),
        .arithmetic => |op| {
            const ty = g.ty(i.result.?);
            if (ty.isFloat()) {
                const code: FloatOp = switch (op.op) {
                    .add => .add,
                    .sub => .sub,
                    .mul => .mul,
                    .div => .div,
                    else => unreachable,
                };
                const width = floatWidth(ty);
                if (options.scalar_float and code == .mul) {
                    const two = floatTwo(width);
                    for (op.operands, 0..) |operand, k| {
                        if (floatLiteral(defs, operand) == two) {
                            // x+x and 2*x round the same exact value once. Both
                            // preserve the sign of zero; NaN payloads are unspecified.
                            const x = op.operands[1 - k];
                            return m.add(.{ .float_alu = .{ .width = width, .op = .add } }, &.{inReg(x)}, dst, 0);
                        }
                    }
                }
                try m.add(.{ .float_alu = .{ .width = width, .op = code } }, &registers(op.operands), dst, 0);
                return;
            }
            switch (alu(op.op, ty.int.signed)) {
                .div => |d| {
                    const divisor = if (d.signed) 0 else integerLiteral(g, defs, op.operands[1]) orelse 0;
                    if (divisor != 0 and std.math.isPowerOfTwo(divisor))
                        try selectPowerOfTwo(m, defs, ty, op.operands[0], dst.?, divisor, d.remainder)
                    else
                        try m.add(.{ .div = d }, &m.pair(.div, op.operands), m.def(.div, i.result.?), m.clobbersOf(.div));
                },
                .mul => {
                    // This computes only the low bits. A surviving overflow
                    // check uses its own lane-width or full-product check above.
                    const imm = if (options.mul_immediate) immediate(m.rules.mul, canonicalImmediate(defs, op.operands[1], ty)) else null;
                    if (imm) |k|
                        try m.add(.{ .mul_imm = k }, &.{inReg(op.operands[0])}, dst, 0)
                    else
                        try m.add(.mul, &registers(op.operands), dst, 0);
                },
                .shift => |shift| if (shift.rotates()) {
                    // A constant amount is taken modulo the width here, so the
                    // emitters see a count below it.
                    if (integerLiteral(g, defs, op.operands[1])) |count|
                        try m.add(.{ .shift_imm = .{ .op = shift, .count = @intCast(count & (ty.int.bits - 1)) } }, &.{inReg(op.operands[0])}, dst, 0)
                    else
                        try m.add(.{ .shift = shift }, &m.pair(.shift, op.operands), m.def(.shift, i.result.?), m.clobbersOf(.shift));
                } else if (displacement(defs, op.operands[1])) |count|
                    try m.add(.{ .shift_imm = .{ .op = shift, .count = @truncate(@as(u32, @bitCast(count))) } }, &.{inReg(op.operands[0])}, dst, 0)
                else
                    try m.add(.{ .shift = shift }, &m.pair(.shift, op.operands), m.def(.shift, i.result.?), m.clobbersOf(.shift)),
                .alu => |kind| {
                    if (m.rules.shifted_operands and try selectShifted(m, defs, kind, op.operands, dst.?)) return;
                    const rule = if (kind == .add or kind == .sub) m.rules.arith else m.rules.logical;
                    // A bitmask is a whole register's pattern; the other rules take a small displacement.
                    const imm: ?i64 = if (rule == .bitmask) wide: {
                        const value = canonicalValue(defs, op.operands[1], ty) orelse break :wide null;
                        break :wide if (rule.fits(value)) value else null;
                    } else if (immediate(rule, displacement(defs, op.operands[1]))) |value| value else null;
                    if (imm) |value|
                        try m.add(.{ .alu_imm = .{ .op = kind, .value = value } }, &.{inReg(op.operands[0])}, dst, 0)
                    else
                        try m.add(.{ .alu = kind }, &registers(op.operands), dst, 0);
                },
                else => unreachable,
            }
        },
        .float_sqrt => |v| try m.add(.{ .float_sqrt = floatWidth(g.ty(v)) }, &.{inReg(v)}, dst, 0),
        .byte_swap => |v| try m.add(.{ .byte_swap = g.ty(v).int.bits }, &.{inReg(v)}, dst, 0),
        .numeric_convert => |c| {
            const from = g.ty(c.value);
            const to = g.ty(i.result.?);
            if (to.isFloat() and from.isFloat()) {
                try m.add(.{ .float_convert = floatWidth(from) }, &.{inReg(c.value)}, dst, 0);
            } else if (to.isFloat()) {
                const wide = !from.int.signed and from.int.bits == 64;
                const form: Form = if (wide) .int_to_float_wide else .int_to_float;
                try m.add(.{ .int_to_float = .{ .width = floatWidth(to), .wide = wide } }, &.{m.use(form, 0, c.value)}, dst, m.clobbersOf(form));
            } else if (from.isFloat()) {
                const wide = !to.int.signed and to.int.bits == 64;
                const form: Form = if (wide) .float_to_int_wide else .float_to_int;
                try m.add(.{ .float_to_int = .{ .width = floatWidth(from), .wide = wide } }, &.{m.use(form, 0, c.value)}, m.def(form, i.result.?), m.clobbersOf(form));
            } else try convertCopy(m, defs, to, c.value, dst.?);
        },
        .bitcast, .convert => |v| try convertCopy(m, defs, g.ty(i.result.?), v, dst.?),
        .compare => |cmp| {
            const ty = g.ty(cmp.operands[0]);
            if (ty.isFloat()) {
                var fc: FloatCompare = .{ .width = floatWidth(ty), .op = cmp.op };
                const operands = registers(cmp.operands);
                if (options.scalar_float) {
                    const lhs: usize = @intFromBool(fc.reversed());
                    // Positive zero is cheaper to synthesize than to pool.
                    const bits = floatLiteral(defs, cmp.operands[1 - lhs]) orelse 0;
                    if (bits != 0) {
                        fc.literal = @intCast(m.compare_literals.items.len);
                        try m.compare_literals.append(m.a, bits);
                        return m.add(.{ .float_compare = fc }, &.{operands[lhs]}, m.def(.float_compare, i.result.?), m.clobbersOf(.float_compare));
                    }
                }
                try m.add(.{ .float_compare = fc }, &operands, m.def(.float_compare, i.result.?), m.clobbersOf(.float_compare));
                return;
            }
            try selectIntCompare(m, defs, ty, cmp, dst);
        },
        .sym_addr => |c| try m.add(.{ .sym_addr = c }, &.{}, dst, 0),
        .import_addr => |c| try m.add(.{ .import_addr = c }, &.{}, dst, 0),
        .witness_addr => |c| try m.add(.{ .witness_addr = c }, &.{}, dst, 0),
        .select => |v| {
            const ty = g.ty(i.result.?);
            var no = v.no;
            var yes = v.yes;
            var result = dst.?;
            if (ty.isFloat()) {
                // Select the exact bits, including signed zero and NaN payloads.
                // CMOV only has GPR operands; the bank moves are flag-neutral.
                const bits = ty.floatBits();
                no = try m.temp(bits);
                yes = try m.temp(bits);
                result = inReg(try m.temp(bits));
                try m.add(.{ .canonical = bits }, &.{inReg(v.no)}, inReg(no), 0);
                try m.add(.{ .canonical = bits }, &.{inReg(v.yes)}, inReg(yes), 0);
            }
            try addSelect(m, defs, null, .{ no, yes }, v.cond, result);
            if (ty.isFloat()) try m.add(.{ .canonical = ty }, &.{result}, dst, 0);
        },
        .data_addr => |data| try m.add(.{ .data_addr = data }, &.{}, dst, 0),
        .static_addr => |*data| try m.add(.{ .static_addr = data }, &.{}, dst, 0),
        .runtime_call => |c| {
            // A count the optimiser folded to a constant, as a literal's length once
            // `String.append` is inlined: the copy needs no call.
            if (c.callee == .memmove and g.sanitize == .none) if (integerLiteral(g, defs, c.args[2])) |bytes| if (bytes <= inline_copy_bytes) {
                if (bytes != 0) try copyInline(m, c.args[0], c.args[1], @intCast(bytes));
                return;
            };
            if (g.sanitize != .none and (c.callee == .memmove or c.callee == .memset)) {
                if (c.callee == .memmove) try m.add(.{ .sanitizer_access = .{ .write = false, .size = null } }, &.{ m.cArg(0, c.args[1]), m.cArg(1, c.args[2]) }, null, m.env.call_clobbers);
                try m.add(.{ .sanitizer_access = .{ .write = true, .size = null } }, &.{ m.cArg(0, c.args[0]), m.cArg(1, c.args[2]) }, null, m.env.call_clobbers);
            }
            try runtimeCall(m, g, c.callee, c.args, i.result);
        },
        .foreign_call => |*c| {
            try noteSite(m, g, &c.site);
            try foreignCall(m, g, .{ .foreign_call = .{ .callee = c.callee } }, c.args, null, c.shape, i.result);
        },
        .closure_addr => |c| try m.add(.{ .closure_addr = c }, &.{}, dst, 0),
        .entry_addr => |c| try m.add(.{ .entry_addr = c }, &.{}, dst, 0),
        .outline_addr => |outline| try m.add(.{ .outline_addr = outline }, &.{}, dst, 0),
        .call_indirect => |*c| if (c.shape.foreign) {
            try noteSite(m, g, &c.site);
            try foreignCall(m, g, .{ .call_indirect = .{} }, c.args, c.code, c.shape, i.result);
        } else {
            const def = defs[@backingInt(c.code)];
            const code = if (options.direct_code and def != null) G.Code.of(def.?.*) else null;
            const dst_call = callResult(m, g, i.result);
            if (code) |target|
                try privateCall(m, g, .{ .call = target }, c.args, &c.site, null, dst_call)
            else
                try privateCall(m, g, .{ .call_indirect = .{} }, c.args, &c.site, c.code, dst_call);
        },
        .call => |*c| try privateCall(m, g, .{ .call = .{ .entry = c.callee } }, c.args, &c.site, null, callResult(m, g, i.result)),
    }
}

/// Keep scalar accesses for store-to-load and frame-cache forwarding. Widening
/// the memory operations can stall a load after separate scalar stores.
/// Each lane is also visible to frame layout as a slot access or a pointer use.
fn copyWords(m: *Func, g: *const G.Graph, defs: []const ?*const G.Op, c: @FieldType(G.Op, "mem_copy"), frame: *FrameValues) !void {
    const width = G.word.bytes();
    var words: [G.max_compact_copy_words]G.Value = undefined;
    const lanes = words[0 .. c.bytes / width];
    // Read the entire source before writing anything: the ranges may overlap.
    for (lanes, 0..) |*v, i| {
        v.* = try m.temp(G.word);
        try selectMemory(m, g, defs, G.word, c.src, @intCast(i * width), null, inReg(v.*), frame);
    }
    for (lanes, 0..) |v, i| try selectMemory(m, g, defs, G.word, c.dest, @intCast(i * width), v, null, frame);
}

test "literal unsigned division and remainder select without an exit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{G.word}, .result = G.word });
    const n: G.Value = @fromBackingInt(0);
    const d = try g.emit(G.word, .{ .iconst = 8 });
    const guard_at = try g.guard(.{ .nonzero = d }, .{ .file = "t.kova", .line = 1, .col = 1 });
    const q = try g.emit(G.word, .{ .arithmetic = .{ .op = .div, .operands = .{ n, d }, .checked_at = guard_at } });
    const r = try g.emit(G.word, .{ .arithmetic = .{ .op = .rem, .operands = .{ q, d }, .checked_at = guard_at } });
    g.end(.{ .ret = r });
    try @import("verify.zig").body(&g, &.{}, &.{}, 0, 0, 0);

    const m = try select(&g, .{ .rules = &@import("../native/x86_64/env.zig").rules });
    const body = m.insts.items[g.shape.inputs()..];
    try std.testing.expectEqual(@as(usize, 3), body.len);
    try std.testing.expectEqual(Op{ .shift_imm = .{ .op = .right, .count = 3 } }, body[0].op);
    try std.testing.expectEqual(Op{ .alu_imm = .{ .op = .bit_and, .value = 7 } }, body[1].op);
    try std.testing.expectEqual(Op{ .ret = null }, body[2].op);
}

test "a byte-order count of a literal or a range `[a..<a + k]` selects without an exit; any other keeps it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Count = enum { literal, range, swapped_range, other_start, wrong_width };
    for (std.enums.values(Count)) |form| {
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .ptr, G.word, G.word }, .result = G.word });
        const p: G.Value = @fromBackingInt(0);
        const a: G.Value = @fromBackingInt(1);
        const b: G.Value = @fromBackingInt(2);
        const eight = try g.emit(G.word, .{ .iconst = 8 });
        const stop = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = if (form == .swapped_range) .{ eight, a } else .{ a, eight } } });
        const count = switch (form) {
            .literal => eight,
            .other_start => try g.emit(G.word, .{ .arithmetic = .{ .op = .sub, .operands = .{ stop, b } } }),
            else => try g.emit(G.word, .{ .arithmetic = .{ .op = .sub, .operands = .{ stop, a } } }),
        };
        const width: u8 = if (form == .wrong_width) 4 else 8;
        _ = try g.guard(.{ .byte_order = .{ .count = count, .width = width } }, .{ .file = "t.kova", .line = 1, .col = 1 });
        g.end(.{ .ret = try g.emit(G.word, .{ .byte_swap = try g.emit(G.word, .{ .load = .{ .pointer = p } }) }) });
        try @import("verify.zig").body(&g, &.{}, &.{}, 0, 0, 0);

        const m = try select(&g, .{ .rules = &@import("../native/x86_64/env.zig").rules });
        var exits: usize = 0;
        for (m.insts.items) |i| exits += @intFromBool(i.op == .exit_byte_order);
        try std.testing.expectEqual(@as(usize, @intFromBool(form == .other_start or form == .wrong_width)), exits);
    }
}

test "a negated test of a compare's bool selects one compare its branch reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{G.word}, .result = G.word });
    const yes = try g.block();
    const no = try g.block();
    const x: G.Value = @fromBackingInt(0);
    const zero = try g.emit(G.word, .{ .iconst = 0 });
    const is_zero = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ x, zero } } });
    const false_ = try g.emit(.bool_, .{ .iconst = 0 });
    const nonzero = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ is_zero, false_ } } });
    g.end(.{ .branch = .{ .cond = nonzero, .yes = yes, .no = no } });
    g.begin(yes);
    g.end(.{ .ret = x });
    g.begin(no);
    g.end(.{ .ret = x });
    try @import("verify.zig").body(&g, &.{}, &.{}, 0, 0, 0);
    for ([_]*const Rules{ &@import("../native/x86_64/env.zig").rules, &@import("../native/arm64/env.zig").rules }) |rules| {
        const m = try select(&g, .{ .rules = rules, .select_flags = true });
        // The one compare defines the second's bool, which allocation drops, and the
        // branch reads its flags.
        const entry = m.insts.items[g.shape.inputs()..m.blocks[@backingInt(yes)].?];
        try std.testing.expectEqual(2, entry.len);
        try std.testing.expectEqual(Op{ .compare = .{ .cond = .not_equal, .imm = 0 } }, entry[0].op);
        try std.testing.expectEqual(nonzero, entry[0].dst.?.value);
        const cmp = entry[1].op.branch.cmp.?.int;
        try std.testing.expectEqual(Cond.not_equal, cmp.cond);
        try std.testing.expectEqual(@as(?i32, 0), cmp.imm);
    }
}

test "folded addresses are absent but a join edge can demand an address chain" {
    const A = @import("allocate.zig");
    const V = @import("values.zig");
    const expectEqual = std.testing.expectEqual;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{.bool_}, .result = .ptr });
    const join = try g.blockWith(&.{.ptr});
    const edge = try g.block();
    const def = try g.block();
    const other = try g.block();
    g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = def, .no = other } });
    g.begin(def);
    const slot = try g.slot(24, 8);
    const base = try g.emit(.ptr, .{ .slot_addr = slot });
    const folded = try V.itemAddress(&g, base, 8);
    const bits = try g.emit(G.word, .{ .iconst = 9 });
    try V.write(&g, folded, bits);
    const needed = try V.itemAddress(&g, base, 16);
    g.end(.{ .jump = .{ .to = edge } });
    g.begin(edge);
    try g.jumpWith(join, &.{needed});
    g.begin(other);
    const null_ptr = try g.emit(.ptr, .pnull);
    try g.jumpWith(join, &.{null_ptr});
    g.begin(join);
    g.end(.{ .ret = g.param(join, 0) });
    try @import("verify.zig").body(&g, &.{}, &.{}, 0, 0, 0);
    const m = try select(&g, .{ .rules = &@import("../native/x86_64/env.zig").rules });
    const start = m.blocks[@backingInt(def)].?;
    const rows = m.insts.items[start..m.blocks[@backingInt(other)].?];
    // The constant is stored from the instruction (`Rules.store_immediate`).
    try expectEqual(4, rows.len);
    try expectEqual(base, rows[0].dst.?.value);
    try expectEqual(slot, rows[1].op.store.slot.?);
    try expectEqual(8, rows[1].op.store.offset);
    try expectEqual(9, rows[1].op.store.imm);
    try expectEqual(needed, rows[2].dst.?.value);
    try expectEqual(16, rows[2].op.lea_disp);
    for ([_]A.Mode{ .fast, .full }) |mode| try A.check(&m, try A.allocate(&m, 0, mode));
}

test "an overlapping development copy captures every source word before storing" {
    const V = @import("values.zig");
    const expectEqual = std.testing.expectEqual;
    const width = G.word.bytes();
    for (2..G.max_compact_copy_words + 1) |lanes| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{}, .result = null });
        g.compact_copies = true;
        const bytes: u32 = @intCast(lanes * width);
        const slot = try g.slot(bytes + width, width);
        const src = try g.emit(.ptr, .{ .slot_addr = slot });
        const dest = try V.itemAddress(&g, src, width);
        const first = try g.emit(G.word, .{ .iconst = 1 });
        try g.effect(.{ .store = .{ .pointer = src, .value = first } });
        try V.copyBytes(&g, dest, src, .{ .size = bytes, .alignment = width });
        g.end(.{ .ret = null });
        try expectEqual(.mem_copy, std.meta.activeTag(g.insts.items[g.insts.items.len - 1].op));
        try @import("verify.zig").body(&g, &.{}, &.{}, 0, 0, 0);

        const m = try select(&g, .{ .rules = &@import("../native/x86_64/env.zig").rules });
        // Before the return, the forwarded first word and all the loads
        // precede even the first overlapping write.
        const copy = m.insts.items[m.insts.items.len - 1 - 2 * lanes ..][0 .. 2 * lanes];
        try expectEqual(.canonical, std.meta.activeTag(copy[0].op));
        try expectEqual(first, m.uses(copy[0])[0].value);
        for (copy[1..lanes], 1..) |load, i| {
            try expectEqual(.load, std.meta.activeTag(load.op));
            try expectEqual(@as(i32, @intCast(i * width)), load.op.load.offset);
        }
        for (copy[lanes..], copy[0..lanes]) |store, captured| {
            try expectEqual(.store, std.meta.activeTag(store.op));
            try expectEqual(captured.dst.?.value, memoryOperands(store.op, m.uses(store)).value.?.value);
        }
    }
}

/// The longest copy `copy` makes inline: one 16-byte chunk per XMM register.
const inline_copy_bytes = 16 * 16;

fn inlineBulkCopy(bytes: u32) bool {
    return bytes >= 16 and bytes <= inline_copy_bytes;
}

/// In an uninstrumented graph, these fixed copies need no native call.
/// Word-copy selection also fits within the inline bulk range.
pub fn copyNeedsCall(bytes: u32) bool {
    return bytes != 0 and !inlineBulkCopy(bytes);
}

fn bulk(m: *Func, g: *const G.Graph, callee: G.Runtime, dest: G.Value, src_or_byte: G.Value, bytes: u32) !void {
    if (bytes == 0) return;
    const inline_copy = callee == .memmove and inlineBulkCopy(bytes);
    const count = if (!inline_copy or g.sanitize != .none) blk: {
        const value = try m.temp(G.word);
        try m.add(.{ .imm = bytes }, &.{}, inReg(value), 0);
        break :blk value;
    } else null;
    if (g.sanitize != .none) {
        if (callee == .memmove) try m.access(g, false, src_or_byte, .{ .bulk = count.? });
        try m.access(g, true, dest, .{ .bulk = count.? });
    }
    if (inline_copy) return copyInline(m, dest, src_or_byte, bytes);
    // The fill's u8 lane already has the byte in the low bits of its GPR;
    // memset converts its int argument to unsigned char before storing it.
    try m.add(.{ .runtime_call = callee }, &.{ m.cArg(0, dest), m.cArg(1, src_or_byte), m.cArg(2, count.?) }, null, m.env.call_clobbers);
}

/// A fill of zeros, at least a word and no longer than the target's `fill_inline`, as one
/// `zero`: a fresh record's fields, which `memset` would spend a call on, and the call's
/// clobbers.
fn fillInline(m: *Func, g: *const G.Graph, defs: []const ?*const G.Op, f: @FieldType(G.Op, "mem_fill"), frame: *FrameValues) !bool {
    if (f.bytes < G.word.bytes() or f.bytes > m.rules.fill_inline or g.sanitize != .none) return false;
    if ((integerLiteral(g, defs, f.byte) orelse return false) != 0) return false;
    frame.clear();
    // Without a zero register (x86-64) the zeros come from the lowest vector register.
    try m.add(.{ .zero = f.bytes }, &.{inReg(f.dest)}, null, if (m.rules.zero_register) 0 else m.env.lowest(.vec, 1));
    return true;
}

fn copyInline(m: *Func, dest: G.Value, src: G.Value, bytes: u32) !void {
    const chunks: u5 = @intCast(bytes / 16);
    const prefix = @as(u32, chunks) * 16;
    const clobbers = m.env.lowest(.vec, chunks);
    // The tail uses disjoint scalar lanes. Capture them before the vector
    // stores so this remains a memmove even when the two ranges overlap.
    var tail: [4]struct { lane: Memory, value: G.Value } = undefined;
    var n: usize = 0;
    var offset = prefix;
    for ([_]u8{ 8, 4, 2, 1 }) |width| {
        if (bytes - offset < width) continue;
        const lane: Memory = .{ .ty = .{ .int = .{ .bits = width * 8, .signed = false } }, .offset = @intCast(offset) };
        const value = try m.temp(lane.ty);
        try m.add(.{ .load = lane }, &.{inReg(src)}, inReg(value), 0);
        tail[n] = .{ .lane = lane, .value = value };
        n += 1;
        offset += width;
    }
    if (prefix != 0) try m.add(.{ .copy = prefix }, &.{ inReg(dest), inReg(src) }, null, clobbers);
    for (tail[0..n]) |t| try m.add(.{ .store = t.lane }, &.{ inReg(t.value), inReg(dest) }, null, 0);
}

fn floatWidth(ty: G.Ty) FloatWidth {
    std.debug.assert(ty.isFloat());
    return if (ty == .f32) .single else .double;
}

fn callResult(m: *const Func, g: *const G.Graph, result: ?G.Value) ?Operand {
    return if (result) |v| at(m.env.private.resultOf(classOf(g.ty(v))), v) else null;
}

fn callArg(m: *Func, uses: []Operand, count: *usize, loc: Arg, value: G.Value) !void {
    switch (loc) {
        .reg => |r| {
            uses[count.*] = at(r, value);
            count.* += 1;
        },
        .stack => |offset| {
            m.outgoing = @max(m.outgoing, offset + 8);
            try m.add(.{ .stack_arg = .{ .offset = offset, .bytes = @intCast(m.types.items[@backingInt(value)].bytes()) } }, &.{inReg(value)}, null, 0);
        },
    }
}

/// The site a private call passes as its callee's inherited one, or null for the caller's own.
fn localSite(loc: *const ?G.Site) ?*const G.Site {
    const site = if (loc.*) |*s| s else return null;
    return if (site.passed()) site else null;
}

// A traced frame's PC table names the line of a call that passes no site: a C call's, so a
// fault inside C reports it, or a relayed one's.
fn noteSite(m: *Func, g: *const G.Graph, loc: *const ?G.Site) !void {
    const site = if (loc.*) |*s| s else return;
    if (site.inherited or site.line == 0 or g.trace != .linked) return;
    try m.add(.{ .note_site = site }, &.{}, null, 0);
}

/// A runtime entry's call: each lane in the C convention's next register of its class,
/// or its next stack word; on Apple's arm64, where the stack packs named arguments by their
/// size (a `bool` in one byte), as its plan places them.
fn runtimeCall(m: *Func, g: *const G.Graph, callee: G.Runtime, args: []const G.Value, result: ?G.Value) !void {
    var uses: [register_args]Operand = undefined;
    var count: usize = 0;
    if (m.rules.convention == .apple_arm64) {
        const params = try m.a.alloc(abi.Value, args.len);
        for (params, args) |*p, arg| p.* = Foreign.scalarValue(g.ty(arg));
        const plan = try abi.place(.apple_arm64, m.a, .{ .params = params, .result = null });
        for (plan.args, args) |placed, arg| try placeScalar(m, &uses, &count, placed.direct[0].loc, arg);
    } else {
        var cursor: ArgCursor = .{ .conv = &m.env.c };
        for (args) |arg| try callArg(m, &uses, &count, cursor.next(g.ty(arg)), arg);
    }
    const dst = if (result) |v| at(m.env.c.resultOf(classOf(g.ty(v))), v) else null;
    try m.add(.{ .runtime_call = callee }, uses[0..count], dst, m.env.call_clobbers);
}

/// The plan of a C prototype's call or entry under the target's convention: the
/// declared operands `args` (a record's lane its home's address), then a variadic
/// call's promoted extras.
fn cPlan(m: *Func, g: *const G.Graph, shape: G.Shape, args: []const G.Value) !abi.Plan {
    const params = try m.a.alloc(abi.Value, args.len);
    for (params, args, 0..) |*p, arg, i| p.* = shape.recordAt(i) orelse Foreign.scalarValue(g.ty(arg));
    const sig: abi.Signature = .{
        .params = params,
        .result = shape.recordResult() orelse if (shape.result) |r| Foreign.scalarValue(r) else null,
        .named = if (shape.variadic) @intCast(shape.params.len) else null,
    };
    // Admission keeps out of core every record a target's convention doesn't place
    // (`foreign.recordValue`).
    return abi.place(m.rules.convention, m.a, sig) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unsupported, error.Disputed => std.debug.panic("internal compiler error: a C prototype its convention doesn't place passed admission", .{}),
    };
}

/// Where a scalar travels: its register, or a store to the outgoing area.
fn placeScalar(m: *Func, uses: []Operand, count: *usize, loc: abi.Loc, value: G.Value) !void {
    try callArg(m, uses, count, switch (loc) {
        .reg => |r| .{ .reg = m.env.abiReg(r) },
        .stack => |offset| .{ .stack = offset },
    }, value);
}

/// The lane a record's part travels in a register of `reg`'s class: a whole word of
/// its home, or a float of the part's size; a quad has none (`Quads`).
fn partType(reg: abi.Reg, size: u32) G.Ty {
    return switch (reg) {
        .gpr => G.word,
        .fpr => if (size <= 4) .f32 else .f64,
        .x87 => unreachable,
    };
}

/// One argument as its plan places it. A record's `value` is the address of its
/// call's own home, of whole words: each part in a register is loaded from it (a quad
/// by the call, from a use of the call), a part on the stack copied from it, and a
/// record passed by address is that home.
fn placeArg(m: *Func, uses: []Operand, count: *usize, arg: abi.Arg, value: G.Value, record: bool) !void {
    const parts = switch (arg) {
        .indirect => |loc| return placeScalar(m, uses, count, loc, value),
        .direct => |parts| parts,
    };
    if (!record) return placeScalar(m, uses, count, parts[0].loc, value);
    var base: ?u8 = null;
    for (parts) |part| switch (part.loc) {
        .reg => |r| if (isQuad(part)) {
            if (base == null) {
                base = @intCast(count.*);
                uses[count.*] = inReg(value);
                count.* += 1;
            }
            try m.quads.args.append(m.a, .{ .base = base.?, .part = part });
        } else {
            const ty = partType(r, part.size);
            const word = try m.temp(ty);
            try m.add(.{ .load = .{ .ty = ty, .offset = @intCast(part.offset) } }, &.{inReg(value)}, inReg(word), 0);
            uses[count.*] = at(m.env.abiReg(r), word);
            count.* += 1;
        },
        .stack => |offset| {
            const from = if (part.offset == 0) value else from: {
                const v = try m.temp(.ptr);
                try m.add(.{ .lea_disp = @intCast(part.offset) }, &.{inReg(value)}, inReg(v), 0);
                break :from v;
            };
            try m.add(.{ .stack_copy = .{ .offset = offset, .bytes = part.size } }, &.{m.use(.stack_copy, 0, from)}, null, m.clobbersOf(.stack_copy));
        },
    };
}

/// A call of a C prototype, lowered from its convention's plan: `all` is a record
/// result's destination, then the declared operands and a variadic call's extras.
fn foreignCall(m: *Func, g: *const G.Graph, op: Op, all: []const G.Value, code: ?G.Value, shape: G.Shape, result: ?G.Value) !void {
    const hidden = shape.hidden();
    const args = all[hidden..];
    const plan = try cPlan(m, g, shape, args);
    var uses: [2 * register_args + 3]Operand = undefined;
    var count: usize = 0;
    var dst: ?Operand = null;
    var call = op;
    var echo: ?G.Value = null;
    switch (plan.ret) {
        .none => {},
        .direct => |parts| if (hidden != 0) {
            // The destination survives the call; the registers are stored there
            // before any allocation edit, and it is the result.
            const dest = all[0];
            if (g.sanitize != .none) try m.access(g, true, dest, .{ .scalar = @intCast(shape.recordResult().?.size) });
            uses[0] = m.use(.record_call, 0, dest);
            count = 1;
            if (result) |v| dst = m.def(.record_call, v);
            switch (call) {
                .foreign_call => |*c| c.record = parts,
                .call_indirect => |*c| c.record = parts,
                else => unreachable,
            }
        } else if (result) |v| {
            dst = at(m.env.abiReg(parts[0].loc.reg), v);
        },
        .indirect => |ind| {
            uses[0] = at(m.env.abiReg(ind.address), all[0]);
            count = 1;
            if (result) |v| {
                if (ind.echo) |r| dst = at(m.env.abiReg(r), v) else echo = v;
            }
        },
    }
    m.outgoing = @max(m.outgoing, plan.stack_bytes);
    m.outgoing_alignment = @max(m.outgoing_alignment, plan.stack_align);
    const quads = m.quads.args.items.len;
    for (plan.args, args, 0..) |arg, value, i| try placeArg(m, &uses, &count, arg, value, shape.recordAt(i) != null);
    if (code) |v| {
        uses[count] = m.use(.call_target, 0, v);
        count += 1;
    }
    if (plan.vector_count) |vc| {
        // An upper bound on the vector registers a variadic callee saves.
        const vectors = try m.temp(G.status);
        try m.add(.{ .imm = vc.count }, &.{}, inReg(vectors), 0);
        uses[count] = at(m.env.abiReg(vc.reg), vectors);
        count += 1;
    }
    switch (call) {
        inline .foreign_call, .call_indirect => |*c| c.quads = @intCast(m.quads.args.items.len - quads),
        else => unreachable,
    }
    try m.add(call, uses[0..count], dst, m.env.abiClobbers(plan.clobbers));
    // A convention that doesn't give the destination back: the result is the address passed.
    if (echo) |v| try m.add(.{ .canonical = .ptr }, &.{inReg(all[0])}, inReg(v), 0);
}

/// A C entry's inputs from its convention's plan. A record's input is the address of
/// its bytes: where the caller put them on the stack or passed them by address, or a
/// fresh home of whole words its registers are stored to (a quad's by the emitter,
/// before the body). Every register input is
/// defined before any stack input is read, so that read never takes a register a later
/// input still holds.
fn cEntry(m: *Func, g: *const G.Graph) !void {
    const shape = g.shape;
    const inputs = try m.a.alloc(G.Value, shape.params.len);
    for (inputs, 0..) |*v, i| v.* = @fromBackingInt(@intCast(i));
    const plan = try cPlan(m, g, shape, inputs);
    m.c_ret = plan.ret;
    m.outgoing_alignment = @max(m.outgoing_alignment, plan.stack_align);
    var fp: u8 = 0;
    if (plan.ret == .indirect) {
        const dest = try m.temp(.ptr);
        try m.add(.parameter, &.{}, at(m.env.abiReg(plan.ret.indirect.address), dest), 0);
        m.c_dest = dest;
    }
    // Records in registers, each with the parts it stores.
    var homes: std.ArrayList(struct { value: G.Value, record: abi.Value, parts: []const abi.Part, words: []const G.Value }) = .empty;
    for (plan.args, inputs, 0..) |arg, v, i| {
        const loc = switch (arg) {
            .indirect => |loc| loc,
            .direct => |parts| loc: {
                const record = shape.recordAt(i) orelse break :loc parts[0].loc;
                if (parts[0].loc == .stack) break :loc parts[0].loc;
                const words = try m.a.alloc(G.Value, parts.len);
                for (parts, words) |part, *word| {
                    const r = part.loc.reg;
                    if (r == .fpr) fp = @max(fp, r.fpr + 1);
                    if (isQuad(part)) continue;
                    word.* = try m.temp(partType(r, part.size));
                    try m.add(.parameter, &.{}, at(m.env.abiReg(r), word.*), 0);
                }
                try homes.append(m.a, .{ .value = v, .record = record, .parts = parts, .words = words });
                continue;
            },
        };
        if (loc == .reg) {
            try m.add(.parameter, &.{}, at(m.env.abiReg(loc.reg), v), 0);
            if (loc.reg == .fpr) fp = @max(fp, loc.reg.fpr + 1);
        }
    }
    m.sse_inputs = fp;
    if (homes.items.len != 0) {
        const slots = try m.a.alloc(G.Storage, m.slots.len + homes.items.len);
        @memcpy(slots[0..m.slots.len], m.slots);
        for (homes.items, slots[m.slots.len..], m.slots.len..) |home, *storage, k| {
            storage.* = .{ .size = std.mem.alignForward(u32, home.record.size, 8), .alignment = @max(8, home.record.alignment) };
            const slot: G.Slot = @fromBackingInt(@intCast(k));
            for (home.parts, home.words) |part, word| if (isQuad(part))
                try m.quads.inputs.append(m.a, .{ .slot = slot, .part = part })
            else
                try m.add(.{ .store = .{ .ty = m.types.items[@backingInt(word)], .slot = slot, .offset = @intCast(part.offset) } }, &.{inReg(word)}, null, 0);
            try m.add(.{ .address = slot }, &.{}, inReg(home.value), 0);
        }
        m.slots = slots;
    }
    for (plan.args, inputs, 0..) |arg, v, i| switch (arg) {
        .indirect => |loc| if (loc == .stack) try stackParameter(m, g, loc.stack, v),
        .direct => |parts| if (parts[0].loc == .stack) {
            if (shape.recordAt(i) != null)
                try m.add(.{ .stack_record = parts[0].loc.stack }, &.{}, inReg(v), 0)
            else
                try stackParameter(m, g, parts[0].loc.stack, v);
        },
    };
}

/// A stack input read through a GPR at its own size, a float's bits then moved across to
/// its bank.
fn stackParameter(m: *Func, g: *const G.Graph, offset: u32, v: G.Value) !void {
    if (g.ty(v).isFloat()) {
        const raw = try m.temp(g.ty(v).floatBits());
        try m.add(.{ .stack_parameter = offset }, &.{}, inReg(raw), 0);
        try m.add(.{ .canonical = g.ty(v) }, &.{inReg(raw)}, inReg(v), 0);
    } else try m.add(.{ .stack_parameter = offset }, &.{}, inReg(v), 0);
}

/// A C entry's return from its plan: a record result's home `v` is loaded into its
/// registers, or copied to the address C gave, which goes back where the convention
/// says.
fn cReturn(m: *Func, g: *const G.Graph, v: ?G.Value) !void {
    switch (m.c_ret) {
        .none => try m.add(.{ .ret = null }, &.{}, null, 0),
        .direct => |parts| if (g.shape.recordResult() != null)
            try m.add(.{ .ret = parts }, &.{m.use(.record_ret, 0, v.?)}, null, 0)
        else
            try m.add(.{ .ret = null }, &.{at(m.env.abiReg(parts[0].loc.reg), v.?)}, null, 0),
        .indirect => |ind| {
            const dest = m.c_dest.?;
            try bulk(m, g, .memmove, dest, v.?, g.shape.recordResult().?.size);
            if (ind.echo) |r|
                try m.add(.{ .ret = null }, &.{at(m.env.abiReg(r), dest)}, null, 0)
            else
                try m.add(.{ .ret = null }, &.{}, null, 0);
        },
    }
}

fn privateCall(m: *Func, g: *const G.Graph, op: Op, args: []const G.Value, loc: *const ?G.Site, code: ?G.Value, dst: ?Operand) !void {
    var uses: [register_args + 1]Operand = undefined;
    var count: usize = 0;
    var cursor: ArgCursor = .{ .conv = &m.env.private };
    for (args) |arg| try callArg(m, &uses, &count, cursor.next(g.ty(arg)), arg);
    const inherited: G.Value = @fromBackingInt(@intCast(g.shape.params.len));
    const site_arg = cursor.next(.ptr);
    const site_value = if (localSite(loc)) |site| blk: {
        const v = try m.temp(.ptr);
        try m.add(.{ .set_site = site }, &.{}, if (site_arg == .reg) at(site_arg.reg, v) else m.def(.stack_site, v), 0);
        break :blk v;
    } else blk: {
        try noteSite(m, g, loc);
        break :blk inherited;
    };
    try callArg(m, &uses, &count, site_arg, site_value);
    if (code) |v| {
        uses[count] = m.use(.call_target, 0, v);
        count += 1;
    }
    try m.add(op, uses[0..count], dst, m.env.call_clobbers);
}

const UseCounts = struct {
    counts: []u8,

    fn scan(g: *const G.Graph) ![]const u8 {
        const counts = try g.a.alloc(u8, g.types.items.len);
        @memset(counts, 0);
        const uses: UseCounts = .{ .counts = counts };
        for (g.blocks.items) |b| {
            const term = b.term orelse continue;
            for (g.insts.items[b.start..][0..b.count]) |i| _ = G.mapOp(i.op, uses, null) catch unreachable;
            _ = G.mapTerm(term, uses, null) catch unreachable;
        }
        return counts;
    }

    pub fn value(u: UseCounts, v: G.Value) G.Value {
        u.counts[@backingInt(v)] +|= 1;
        return v;
    }

    pub fn block(_: UseCounts, b: G.Block) G.Block {
        return b;
    }
};

/// A multi-way dispatch reads one canonical integer. Its internal branches
/// have no allocation edits; only the named successors are CFG edges.
pub const Switch = struct {
    cases: []const Case,
    default: G.Block,
    signed: bool,
    dispatch: union(enum) {
        search,
        table: []const G.Block, // indexed from the first case
        bits: []const Mask,
    },

    pub const Case = struct { bits: u64, to: G.Block }; // GPR-extended bits, in lane order
    pub const Mask = struct { to: G.Block, bits: u64 = 0 };

    pub fn bound(sw: Switch) u64 {
        return sw.cases[sw.cases.len - 1].bits -% sw.cases[0].bits;
    }
};

fn selectSwitch(m: *Func, int: G.Ty.Int, sw: G.Switch, forward: ?[]const G.Block) !void {
    const default = if (forward) |f| f[@backingInt(sw.default())] else sw.default();
    const cases = try m.a.alloc(Switch.Case, sw.keys.len);
    var count: usize = 0;
    var wide = false;
    for (sw.keys, sw.targets[0..sw.keys.len]) |key, target| {
        const to = if (forward) |f| f[@backingInt(target)] else target;
        if (to == default) continue;
        const bits = int.extend(key);
        cases[count] = .{ .bits = bits, .to = to };
        count += 1;
        wide = wide or std.math.cast(i32, @as(i64, @bitCast(bits))) == null;
    }
    if (count == 0) return m.add(.{ .jump = default }, &.{}, null, 0);
    const p = try m.a.create(Switch);
    p.* = .{ .cases = cases[0..count], .default = default, .signed = int.signed, .dispatch = .search };
    if (count >= 4) {
        const width = p.bound();
        const base = cases[0].bits;
        if (width < 64) {
            var masks: [2]Switch.Mask = undefined;
            var used: usize = 0;
            for (p.cases) |c| {
                const mask = for (masks[0..used]) |*mask| {
                    if (mask.to == c.to) break mask;
                } else new: {
                    if (used == masks.len) break;
                    used += 1;
                    masks[used - 1] = .{ .to = c.to };
                    break :new &masks[used - 1];
                };
                mask.bits |= @as(u64, 1) << @intCast(c.bits -% base);
            } else p.dispatch = .{ .bits = try m.a.dupe(Switch.Mask, masks[0..used]) };
        }
        if (p.dispatch == .search and width < 4096 and width < count * 5) {
            const table = try m.a.alloc(G.Block, @intCast(width + 1));
            @memset(table, default);
            for (p.cases) |c| table[@intCast(c.bits -% base)] = c.to;
            p.dispatch = .{ .table = table };
        }
    }
    const pins: Pins = if (p.dispatch != .search) m.rules.pins.get(.switch_index) else if (wide) m.rules.pins.get(.switch_wide) else .{};
    try m.add(.{ .switch_ = p }, &.{.{ .value = sw.value, .fixed = pins.uses[0] }}, null, pins.clobbers);
}

/// `forward`: where a jump to each block goes (`block_order.Layout`), if laid out.
fn selectTerm(m: *Func, g: *const G.Graph, term: *const G.Term, adjacent: bool, use_counts: *?[]const u8, forward: ?[]const G.Block) !void {
    switch (term.*) {
        .jump => |edge| {
            var args: [G.max_params]Operand = undefined;
            for (edge.args, args[0..edge.args.len]) |v, *arg| arg.* = inReg(v);
            try m.add(.{ .jump = if (forward) |f| f[@backingInt(edge.to)] else edge.to }, args[0..edge.args.len], null, 0);
        },
        .branch => |original| {
            var b = original;
            if (forward) |f| {
                b.yes = f[@backingInt(b.yes)];
                b.no = f[@backingInt(b.no)];
            }
            if (adjacent and m.insts.items.len != 0) {
                const prev = &m.insts.items[m.insts.items.len - 1];
                if (prev.block == m.block and prev.dst != null and prev.dst.?.value == b.cond) switch (prev.op) {
                    .compare => |cmp| {
                        // Keep the definition for any other uses; allocation drops it if dead.
                        var operands: [2]Operand = undefined;
                        const uses = m.uses(prev.*);
                        @memcpy(operands[0..uses.len], uses);
                        return m.add(.{ .branch = .{ .yes = b.yes, .no = b.no, .cmp = .{ .int = cmp } } }, operands[0..uses.len], null, 0);
                    },
                    .float_compare => |cmp| {
                        // Only scan uses in bodies with a candidate. If the bool is
                        // live elsewhere, keep one comparison and branch on the bool.
                        if (use_counts.* == null) use_counts.* = try UseCounts.scan(g);
                        if (use_counts.*.?[@backingInt(b.cond)] == 1) {
                            prev.* = .{
                                .block = m.block,
                                .op = .{ .branch = .{ .yes = b.yes, .no = b.no, .cmp = .{ .float = cmp } } },
                                .src = prev.src,
                                .dst = null,
                            };
                            return;
                        }
                    },
                    else => {},
                };
            }
            try m.add(.{ .branch = .{ .yes = b.yes, .no = b.no } }, &.{inReg(b.cond)}, null, 0);
        },
        .switch_ => |sw| try selectSwitch(m, g.ty(sw.value).int, sw, forward),
        .ret => |v| if (g.shape.foreign)
            try cReturn(m, g, v)
        else
            try m.add(.{ .ret = null }, if (callResult(m, g, v)) |result| &.{result} else &.{}, null, 0),
        .panic => |*p| {
            var operands: [4]Operand = undefined;
            var count: usize = 0;
            if (p.reason == .slice) {
                // `kova_native_slice_fail(count, start, end, flags, at)`; the stub
                // writes a bound left out and the flags.
                const s = p.reason.slice;
                operands[0] = m.cArg(0, s.count);
                count = 1;
                if (s.start) |v| {
                    operands[count] = m.cArg(1, v);
                    count += 1;
                }
                if (s.end) |v| {
                    operands[count] = m.cArg(2, v);
                    count += 1;
                }
            }
            if (p.reason == .dynamic) {
                operands[0] = m.cArg(0, p.reason.dynamic);
                count = 1;
            }
            if (p.reason == .index) {
                operands[0] = m.cArg(0, p.reason.index[0]);
                operands[1] = m.cArg(1, p.reason.index[1]);
                count = 2;
            }
            if (p.reason == .byte_order) {
                // `kova_endian_length(width, count, at)`; the stub writes the width.
                operands[0] = m.cArg(1, p.reason.byte_order.count);
                count = 1;
            }
            if (p.site.inherited) {
                // The site follows the reported values: a slice's after its flags.
                const site_arg: usize = switch (p.reason) {
                    .slice => 4,
                    .byte_order => 2,
                    else => @max(count, 1),
                };
                operands[count] = m.cArg(site_arg, @fromBackingInt(@intCast(g.shape.params.len)));
                count += 1;
            }
            try m.add(.{ .panic = p }, operands[0..count], null, m.env.call_clobbers);
        },
        .check => unreachable,
    }
}

test "the scalar calls selection places itself go where the C convention's plan puts them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const targets = [_]*const Rules{ &@import("../native/x86_64/env.zig").rules, &@import("../native/arm64/env.zig").rules };
    // i: a word, b: a byte, f: an f64, s: an f32.
    for (targets) |rules| for ([_][]const u8{ "iiiiiiiiii", "ffffffffffff", "ifsbifsbifsbifsbifsbifsb", "ffffffffiiiiiiiiffi", "" }) |lanes| {
        const values = try a.alloc(abi.Value, lanes.len);
        const tys = try a.alloc(G.Ty, lanes.len);
        for (lanes, values, tys) |c, *v, *ty| {
            ty.* = switch (c) {
                'i' => G.word,
                'b' => .{ .int = .{ .bits = 8, .signed = false } },
                'f' => .f64,
                else => .f32,
            };
            v.* = Foreign.scalarValue(ty.*);
        }
        const plan = try abi.place(rules.convention, a, .{ .params = values, .result = Foreign.scalarValue(G.word) });
        var cursor: ArgCursor = .{ .conv = &rules.env.c };
        for (plan.args, tys) |arg, ty| {
            const loc = arg.direct[0].loc;
            const want: Arg = switch (loc) {
                .reg => |r| .{ .reg = rules.env.abiReg(r) },
                .stack => |s| .{ .stack = s },
            };
            try std.testing.expectEqual(want, cursor.next(ty));
        }
        try std.testing.expectEqual(rules.env.c.resultOf(.gpr), rules.env.abiReg(plan.ret.direct[0].loc.reg));
        try std.testing.expectEqual(rules.env.call_clobbers, rules.env.abiClobbers(plan.clobbers));
    };
}
