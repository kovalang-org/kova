//! Registers as data. A physical register is a number below 64 (`PReg`), a set of them one
//! 64-bit word (`RegSet`, Go's `regMask`), and a target's register environment (`RegEnv`)
//! a plain struct of such sets: which registers each class may allocate, which a call
//! writes, which the emitter keeps as scratch, and where the private and C conventions put
//! arguments and results. Selection, allocation, liveness, frame layout and the allocation
//! checker read registers only through these; each target numbers its own registers
//! (`native/x86_64/env.zig`, `native/arm64/env.zig`) and its emitter maps a number to an
//! encoding.
const std = @import("std");
const abi = @import("abi.zig");

/// A physical register: its number, below 64, in its target's environment. Lower
/// numbers are preferred among equals (`RegEnv.first`). A whole byte holds it, so reading
/// one needs no mask.
pub const PReg = enum(u8) {
    _,

    pub inline fn bit(r: PReg) RegSet {
        return @as(RegSet, 1) << @as(u6, @intCast(@backingInt(r)));
    }

    pub inline fn of(n: u6) PReg {
        return @fromBackingInt(n);
    }
};

/// A set of physical registers, bit `n` for register `n`.
pub const RegSet = u64;

/// A register class: a value lives in one class, and allocation hands it a register of it.
/// `vec` holds floating-point values (and, later, vectors).
pub const Class = enum(u1) { gpr, vec };

/// Where a convention passes values in registers: per class, the argument registers in
/// order and the first result's register.
pub const Convention = struct {
    args: [2][]const PReg,
    result: [2]PReg,
    /// A result of several lanes (`G.Shape.results`): each lane in the next
    /// register of its class.
    results: [2][]const PReg = .{ &.{}, &.{} },

    pub fn arg(c: Convention, class: Class, n: usize) PReg {
        return c.args[@backingInt(class)][n];
    }

    pub fn resultOf(c: Convention, class: Class) PReg {
        return c.result[@backingInt(class)];
    }

    /// The register of each lane of a result of several lanes.
    pub fn resultLanes(c: Convention, lanes: []const Class, out: []PReg) void {
        var next: [2]u8 = .{ 0, 0 };
        for (lanes, out) |class, *r| {
            r.* = c.results[@backingInt(class)][next[@backingInt(class)]];
            next[@backingInt(class)] += 1;
        }
    }
};

pub const RegEnv = struct {
    /// Per class, the registers allocation may hand out. A function may reserve more
    /// (`allocate`'s `reserved`), never fewer.
    classes: [2]RegSet,
    /// What any call writes: the caller-saved registers of both classes, plus state a call
    /// may leave changed that no value lives in (x86-64's x87 stack).
    call_clobbers: RegSet,
    /// The emitter's own registers, written between an instruction's operands and inside
    /// edits it expands (arm64 `x16`/`x17`): never allocated, never live across an
    /// instruction or an edit, and outside every write check.
    scratch: RegSet,
    /// Kova-to-Kova calls: the same on every OS of an architecture.
    private: Convention,
    /// C calls the selector places itself (runtime entries, sanitizer hooks, panics).
    c: Convention,
    /// Registers a C caller expects preserved whose upper bits it doesn't (arm64 `v8`–`v15`,
    /// low 64 bits): a C-entry adapter saves them; the private convention preserves none.
    c_saved_low: RegSet = 0,
    /// Whether a two-input ALU instruction writes its first input (x86-64); a three-address
    /// target (arm64) writes any register.
    two_address: bool,
    /// Whether the plain ALU instructions used by deferred shifts and inversions
    /// preserve flags (arm64).
    deferred_alu_preserves_flags: bool = false,
    /// The number of the first vector register: a C convention's plan (`abi.Reg`) names
    /// registers by their encoding, vector ones from 0.
    vec_base: u6,
    /// x86-64's x87 stack, which a C call may change and a `long double` comes back on.
    x87: ?PReg = null,
    /// Whether a constant takes more than one instruction to write (arm64's past 16 bits
    /// and no bitmask immediate): such a constant used in a loop is written once before the
    /// body and kept, not written again at each use. Null: every constant is one
    /// instruction (x86-64's `mov` or `movabs`).
    wide_constant: ?*const fn (u64) bool = null,
    /// Release allocation: a value of one block live across a call takes a free preserved
    /// register before a volatile one, which the call would make it spill (arm64, with ten
    /// preserved registers to x86-64's five).
    preserve_across_calls: bool = false,

    /// The register a C convention's plan names.
    pub fn abiReg(e: *const RegEnv, r: abi.Reg) PReg {
        return switch (r) {
            .gpr => |n| .of(n),
            .fpr => |n| .of(e.vec_base + @as(u6, n)),
            .x87 => e.x87.?,
        };
    }

    /// What a C convention's plan says a call may change, and what any call writes that
    /// no value lives in (x86-64's stack pointer, by its push). A vector register whose
    /// upper bytes it may change counts as changed whole.
    pub fn abiClobbers(e: *const RegEnv, c: abi.Clobbers) RegSet {
        const vec = @as(RegSet, c.fpr | c.fpr_upper) << e.vec_base;
        const x87: RegSet = if (c.x87) e.x87.?.bit() else 0;
        return @as(RegSet, c.gpr) | vec | x87 | (e.call_clobbers & ~e.allocatable());
    }

    pub inline fn allocatable(e: *const RegEnv) RegSet {
        return e.classes[0] | e.classes[1];
    }

    pub inline fn class(e: *const RegEnv, c: Class) RegSet {
        return e.classes[@backingInt(c)];
    }

    /// The allocatable registers no call writes: a value in one survives a call, and the
    /// prologue saves it once written.
    pub inline fn preserved(e: *const RegEnv) RegSet {
        return e.allocatable() & ~e.call_clobbers;
    }

    /// The preferred register of a non-empty set: one a call writes (a preserved one
    /// costs a save and restore), then the lowest number.
    pub inline fn first(e: *const RegEnv, set: RegSet) PReg {
        std.debug.assert(set != 0);
        const caller_saved = set & e.call_clobbers;
        return @fromBackingInt(@intCast(@ctz(if (caller_saved != 0) caller_saved else set)));
    }

    /// The class a register belongs to, by the environment's sets.
    pub inline fn classOf(e: *const RegEnv, r: PReg) Class {
        return if (e.classes[1] & r.bit() != 0) .vec else .gpr;
    }

    /// The lowest `n` registers of `class`: scratch a selection rule claims as clobbers.
    pub fn lowest(e: *const RegEnv, c: Class, n: u7) RegSet {
        var set = e.class(c);
        var out: RegSet = 0;
        for (0..n) |_| {
            const low = set & (~set +% 1);
            out |= low;
            set &= ~low;
        }
        return out;
    }
};
