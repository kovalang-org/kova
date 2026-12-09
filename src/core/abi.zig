//! C calling conventions as data (src/design/core-lowering.md, foreign
//! bindings): one pure placement function per convention maps a signature,
//! each by-value record flattened to its scalar leaves, to a `Plan` that says
//! where every byte of every argument and of the result travels. The plan is
//! the whole contract between a convention and the code that lowers calls and
//! entries: no callbacks, no per-target branches past the choice of `place`.
//! The tables in `abi/tables/` hold what Clang does for each convention
//! (`tools/c_abi_tables.py`); `abi/table_test.zig` checks every plan against them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Target = @import("../target.zig").Target;

pub const sysv = @import("abi/sysv.zig");
pub const aapcs64 = @import("abi/aapcs64.zig");
pub const apple_arm64 = @import("abi/apple_arm64.zig");
pub const win64 = @import("abi/win64.zig");
pub const private = @import("abi/private.zig");

pub const Convention = enum { sysv, aapcs64, apple_arm64, win64, private };

/// The C convention of `target`; null for arm64 Windows, AAPCS64 but for a variadic
/// call's floats, which travel in integer registers: no placement here models that yet.
pub fn ofTarget(target: Target) ?Convention {
    return switch (target.arch) {
        .x86_64 => if (target.os == .windows) .win64 else .sysv,
        .arm64 => switch (target.os) {
            .linux => .aapcs64,
            .macos => .apple_arm64,
            .windows => null,
        },
    };
}

pub const Error = error{ OutOfMemory, Unsupported, Disputed };

/// The plan of `sig` under `convention`. `error.Unsupported` for a shape the
/// convention's placement doesn't admit yet: an integer wider than eight
/// bytes, a vector wider than sixteen, a sixteen-byte float under Win64 or
/// the private convention, an empty record. `error.Disputed` for a record the
/// platform's C compilers, GCC and Clang, pass differently: no placement is
/// right for both.
pub fn place(convention: Convention, a: Allocator, sig: Signature) Error!Plan {
    return switch (convention) {
        .sysv => sysv.place(a, sig),
        .aapcs64 => aapcs64.place(a, sig),
        .apple_arm64 => apple_arm64.place(a, sig),
        .win64 => win64.place(a, sig),
        .private => private.place(a, sig),
    };
}

/// What a leaf holds: an integer or a pointer (`signed`, `unsigned`), a
/// binary float (a sixteen-byte one is a `long double`: x87's on x86-64, IEEE
/// quad precision on arm64 Linux), a SIMD vector,
/// the bytes a named bit-field's bits occupy (`bits`: an integer of any
/// size at any offset, which never makes a record unaligned), or those of an
/// unnamed one (`unnamed`: no member, which on x86-64 GCC counts as an
/// integer and Clang ignores, and on arm64 both count). A union's zero-width
/// bit-field is an `unnamed` leaf of no bytes at the union's offset: GCC counts
/// it as an integer there on both targets, Clang ignores it.
pub const Kind = enum { signed, unsigned, float, vector, bits, unnamed };

/// One scalar of a value, at byte `offset` from its start.
pub const Leaf = struct {
    offset: u32,
    size: u8,
    kind: Kind,
};

/// An argument or a result as C passes it. A scalar is one leaf at offset 0
/// with `record` false. A struct, a union or an array inside one is its
/// leaves in any order, overlapping where a union's members overlap, a
/// bit-field as a `bits` or `unnamed` leaf, padding and a struct's zero-width
/// bit-fields (which both compilers ignore) as no leaf.
/// An array may list only its items in a record's first 64 bytes: no
/// convention places a record past 64 bytes by its leaves.
pub const Value = struct {
    leaves: []const Leaf,
    size: u32,
    alignment: u32,
    record: bool = false,
    /// A record's alignment before its own alignment attribute (its members'
    /// greatest, theirs included; 1 when packed): AAPCS64's natural
    /// alignment, Clang's unadjusted one. Null where it is `alignment`.
    natural_alignment: ?u32 = null,

    pub fn natural(v: Value) u32 {
        return v.natural_alignment orelse v.alignment;
    }

    pub fn eql(v: Value, w: Value) bool {
        if (v.size != w.size or v.alignment != w.alignment or v.record != w.record or v.natural() != w.natural() or
            v.leaves.len != w.leaves.len) return false;
        for (v.leaves, w.leaves) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }

    pub fn leaf(v: Value) Leaf {
        std.debug.assert(!v.record and v.leaves.len == 1);
        return v.leaves[0];
    }

    /// How a scalar integer narrower than C's 32-bit `int` widens to it.
    pub fn extension(v: Value) Extend {
        if (v.record or v.size >= 4) return .none;
        return switch (v.leaves[0].kind) {
            .signed => .sign,
            .unsigned => .zero,
            else => .none,
        };
    }
};

pub const Signature = struct {
    params: []const Value,
    /// Null for `void`.
    result: ?Value = null,
    /// A call of a variadic function: `params[named..]` are the extra
    /// arguments after C's default promotions. Null for a fixed prototype
    /// (and for the definition of a variadic function, which reads only its named ones).
    named: ?u32 = null,

    pub fn variadic(s: Signature, i: usize) bool {
        return if (s.named) |n| i >= n else false;
    }
};

/// A register by its number in the architecture's encoding: x86-64 `rax` 0,
/// `rcx` 1, `rdx` 2, `rsi` 6, `rdi` 7, `r8`… 8…, `xmm0`… 0…; arm64 `x0`… 0…,
/// `v0`… 0…. `x87` is the top of the x87 stack.
pub const Reg = union(enum) {
    gpr: u5,
    fpr: u5,
    x87,
};

/// Where bytes travel: a register, from its lowest byte up, or the outgoing
/// stack area at a byte offset from the stack pointer at the call (a callee
/// adds what its own entry pushed, as x86-64's return address).
pub const Loc = union(enum) {
    reg: Reg,
    stack: u32,
};

/// How the caller widens a sub-word integer in a register; the bits above
/// its size are unspecified where `none`.
pub const Extend = enum { none, sign, zero };

/// Bytes `[offset, offset + size)` of a value, at `loc`. A part on the stack
/// may be a whole record. `extend` says whether the caller widens a sub-word
/// integer to 32 bits; for a result, whether the callee does.
pub const Part = struct {
    offset: u32,
    size: u32,
    loc: Loc,
    extend: Extend = .none,
};

pub const Arg = union(enum) {
    /// The value's bytes in place. Bytes may travel twice: a Win64 variadic
    /// call passes a float in both an XMM register and the slot's GPR.
    direct: []const Part,
    /// The caller copies the value to memory it owns, aligned to the value's
    /// alignment and to at least 16 bytes under every convention (Win64 asks
    /// it of a vector's copy), and passes the copy's address at `loc`; the
    /// callee may change the copy.
    indirect: Loc,
};

pub const Ret = union(enum) {
    none,
    direct: []const Part,
    /// The caller passes the address of fresh memory for the result in
    /// `address`; the callee writes the result there and, where `echo` is
    /// set, returns the same address in it.
    indirect: struct { address: Reg, echo: ?Reg },
};

/// Registers by bit, `1 << n` for register `n`.
pub const Clobbers = struct {
    /// GPRs a call may change.
    gpr: u32,
    /// Vector registers a call may change whole.
    fpr: u32,
    /// Vector registers whose low eight bytes survive a call and whose others
    /// may not (AAPCS64 `v8`–`v15`).
    fpr_upper: u32 = 0,
    /// The x87 stack and its control state.
    x87: bool = false,
    /// GPRs the platform owns: no code of ours writes them (Apple's `x18`).
    reserved: u32 = 0,
};

/// The count of vector registers a variadic call passes, in `reg`'s low byte
/// (x86-64 SysV `al`): an upper bound the callee's prologue reads.
pub const VectorCount = struct { reg: Reg, count: u8 };

pub const Plan = struct {
    /// One per `Signature.params`.
    args: []const Arg,
    ret: Ret,
    /// Bytes of outgoing stack area the call uses from the stack pointer:
    /// the end of the last stack argument rounded up to eight, at least `shadow`.
    stack_bytes: u32,
    /// The alignment the stack pointer needs at the call.
    stack_align: u32,
    /// Bytes at the bottom of the outgoing area the callee owns though no
    /// argument is there (Win64's home slots of the four register arguments).
    shadow: u32 = 0,
    clobbers: Clobbers,
    vector_count: ?VectorCount = null,
};

pub fn bit(n: u5) u32 {
    return @as(u32, 1) << n;
}

pub fn bits(ns: []const u5) u32 {
    var m: u32 = 0;
    for (ns) |n| m |= bit(n);
    return m;
}

/// A Plan's outgoing area: offsets handed out in order, each from a multiple
/// of its alignment.
pub const Stack = struct {
    next: u32 = 0,
    alignment: u32 = 16,

    pub fn take(s: *Stack, size: u32, alignment: u32) u32 {
        const at = std.mem.alignForward(u32, s.next, alignment);
        s.next = at + size;
        s.alignment = @max(s.alignment, alignment);
        return at;
    }

    pub fn bytes(s: Stack) u32 {
        return std.mem.alignForward(u32, s.next, 8);
    }
};

test ofTarget {
    try std.testing.expectEqual(Convention.sysv, ofTarget(.x86_64_linux));
    try std.testing.expectEqual(Convention.apple_arm64, ofTarget(Target.parse("macos-arm64").?));
    try std.testing.expectEqual(Convention.win64, ofTarget(Target.parse("windows-x86_64").?));
    try std.testing.expectEqual(null, ofTarget(Target.parse("windows-arm64").?));
}

test {
    _ = @import("abi/table_test.zig");
}
