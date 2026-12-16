//! The Arm 64-bit procedure call standard (AAPCS64), as Linux uses it, and
//! the shared algorithm Apple's variant (`apple_arm64.zig`) sets knobs of.
//! A homogeneous float or vector aggregate (HFA, HVA: one to four members of
//! one type) takes one SIMD register per member; another record of at most
//! sixteen bytes takes consecutive GPRs, from an even one if it is 16-byte
//! aligned; a larger one is passed by reference, and returned through `x8`.
//! A value that doesn't fit its registers goes whole onto the stack, and its
//! bank takes nothing more. A sixteen-byte float (Linux's `long double`, IEEE
//! quad precision) is a member of an HFA as the narrower ones are, in one `q`
//! register; Apple's `long double` is `double`.
const std = @import("std");
const abi = @import("placement.zig");
const Allocator = std.mem.Allocator;

pub const registers = 8; // x0–x7, v0–v7
const x8 = 8;

/// The knobs a platform sets.
pub const Variant = struct {
    /// A named scalar or HFA on the stack takes its own size and alignment (an
    /// HFA its member's), not an eight-byte slot, and another record its
    /// alignment with its own attribute (at least eight), not its natural one.
    packed_stack: bool,
    /// Variadic extras all go on the stack, each in eight-byte slots.
    variadic_on_stack: bool,
    /// The caller widens a sub-word integer argument to 32 bits, and the
    /// callee a sub-word integer result.
    extends: bool,
    /// A record of natural alignment 16 starts at an even GPR (AAPCS64 C.8).
    even_pairs: bool,
    /// GCC is a C compiler of the platform beside Clang. A union's zero-width bit-field is
    /// an integer member to GCC and nothing to Clang, so a record that is an HFA or HVA but
    /// for it is refused, the two passing it differently. Apple's C is Clang's alone.
    gcc: bool,
    clobbers: abi.Clobbers,
};

/// x0–x18 and the link register; v0–v7 and v16–v31 whole, v8–v15 above their low eight bytes.
pub const linux: Variant = .{
    .packed_stack = false,
    .variadic_on_stack = false,
    .extends = false,
    .even_pairs = true,
    .gcc = true,
    .clobbers = .{ .gpr = 0x7ffff | abi.bit(30), .fpr = 0xffff_00ff, .fpr_upper = 0xff00 },
};

pub fn place(a: Allocator, sig: abi.Signature) abi.Error!abi.Plan {
    return placeFor(linux, a, sig);
}

/// How a value travels before registers are counted.
const Shape = union(enum) {
    /// One SIMD register per member of `size` bytes.
    simd: struct { members: u8, size: u8 },
    /// Consecutive GPRs, one per eight bytes.
    gpr,
    /// The address of a copy, as an integer.
    reference,
};

fn shape(variant: Variant, v: abi.Value) abi.Error!Shape {
    if (v.size == 0) return error.Unsupported;
    for (v.leaves) |l| switch (l.kind) {
        .signed, .unsigned => if (l.size > 8 or !std.math.isPowerOfTwo(l.size)) return error.Unsupported,
        .float => if (l.size != 4 and l.size != 8 and l.size != 16) return error.Unsupported,
        .vector => if (l.size != 8 and l.size != 16) return error.Unsupported,
        // An unnamed bit-field of nonzero width is an integer member to GCC and Clang alike: no HFA.
        .bits, .unnamed => if (!v.record) return error.Unsupported,
    };
    if (!v.record) {
        const l = v.leaf();
        return if (l.kind == .float or l.kind == .vector) .{ .simd = .{ .members = 1, .size = l.size } } else .gpr;
    }
    if (homogeneous(v)) |simd_| {
        for (v.leaves) |l| if (l.size == 0 and variant.gcc) return error.Disputed;
        return .{ .simd = simd_ };
    }
    return if (v.size > 16) .reference else .gpr;
}

/// An HFA or HVA as Clang has it: every leaf a float, or every one a vector, of
/// one size, one at each multiple of it, at most four; a union's zero-width
/// bit-field (a leaf of no bytes) ignored.
fn homogeneous(v: abi.Value) ?@FieldType(Shape, "simd") {
    var first: ?abi.Leaf = null;
    var seen: [4]bool = @splat(false);
    for (v.leaves) |l| {
        if (l.size == 0) continue;
        const f = first orelse f: {
            if (l.kind != .float and l.kind != .vector) return null;
            if (v.size % l.size != 0 or v.size / l.size > 4) return null;
            first = l;
            break :f l;
        };
        if (l.kind != f.kind or l.size != f.size or l.offset % l.size != 0) return null;
        seen[l.offset / l.size] = true;
    }
    const size = (first orelse return null).size;
    const members: u8 = @intCast(v.size / size);
    for (seen[0..members]) |s| if (!s) return null;
    return .{ .members = members, .size = size };
}

pub fn placeFor(variant: Variant, a: Allocator, sig: abi.Signature) abi.Error!abi.Plan {
    var ngrn: u8 = 0;
    var nsrn: u8 = 0;
    var stack: abi.Stack = .{};
    const ret: abi.Ret = if (sig.result) |r| switch (try shape(variant, r)) {
        .simd => |s| .{ .direct = try simd(a, s, 0) },
        .gpr => .{ .direct = try gprParts(a, r, 0, if (variant.extends) r.extension() else .none) },
        .reference => .{ .indirect = .{ .address = .{ .gpr = x8 }, .echo = null } },
    } else .none;
    const args = try a.alloc(abi.Arg, sig.params.len);
    for (args, sig.params, 0..) |*arg, p, i| {
        const s = try shape(variant, p);
        if (variant.variadic_on_stack and sig.variadic(i)) {
            arg.* = if (s == .reference)
                .{ .indirect = .{ .stack = stack.take(8, 8) } }
            else
                try stacked(a, &stack, p, std.mem.alignForward(u32, p.size, 8), @max(8, p.alignment));
            continue;
        }
        switch (s) {
            .simd => |m| {
                if (nsrn + m.members <= registers) {
                    arg.* = .{ .direct = try simd(a, m, nsrn) };
                    nsrn += m.members;
                    continue;
                }
                nsrn = registers;
                // Apple's Clang passes an HFA as an array of its members, aligned as one is,
                // whatever the record's own alignment.
                const alignment: u32 = if (variant.packed_stack) m.size else if (p.natural() >= 16) 16 else 8;
                const size = if (variant.packed_stack) p.size else std.mem.alignForward(u32, p.size, 8);
                arg.* = try stacked(a, &stack, p, size, alignment);
            },
            .reference => {
                if (ngrn < registers) {
                    arg.* = .{ .indirect = .{ .reg = .{ .gpr = @intCast(ngrn) } } };
                    ngrn += 1;
                } else arg.* = .{ .indirect = .{ .stack = stack.take(8, 8) } };
            },
            .gpr => {
                if (p.record and p.natural() == 16 and variant.even_pairs) ngrn = std.mem.alignForward(u8, ngrn, 2);
                const words: u8 = @intCast(std.math.divCeil(u32, p.size, 8) catch unreachable);
                if (ngrn + words <= registers) {
                    arg.* = .{ .direct = try gprParts(a, p, ngrn, if (variant.extends) p.extension() else .none) };
                    ngrn += words;
                    continue;
                }
                ngrn = registers;
                const alignment = if (variant.packed_stack) p.alignment else p.natural();
                arg.* = if (variant.packed_stack and !p.record)
                    try stacked(a, &stack, p, p.size, p.alignment)
                else
                    try stacked(a, &stack, p, std.mem.alignForward(u32, p.size, 8), @max(8, @min(alignment, 16)));
            },
        }
    }
    return .{
        .args = args,
        .ret = ret,
        .stack_bytes = stack.bytes(),
        .stack_align = stack.alignment,
        .clobbers = variant.clobbers,
    };
}

fn simd(a: Allocator, s: @FieldType(Shape, "simd"), first: u8) Allocator.Error![]const abi.Part {
    const parts = try a.alloc(abi.Part, s.members);
    for (parts, 0..) |*part, k| part.* = .{
        .offset = @intCast(k * s.size),
        .size = s.size,
        .loc = .{ .reg = .{ .fpr = @intCast(first + k) } },
    };
    return parts;
}

fn gprParts(a: Allocator, v: abi.Value, first: u8, extend: abi.Extend) Allocator.Error![]const abi.Part {
    const words = std.math.divCeil(u32, v.size, 8) catch unreachable;
    const parts = try a.alloc(abi.Part, words);
    for (parts, 0..) |*part, k| {
        const offset: u32 = @intCast(8 * k);
        part.* = .{ .offset = offset, .size = @min(8, v.size - offset), .loc = .{ .reg = .{ .gpr = @intCast(first + k) } }, .extend = extend };
    }
    return parts;
}

fn stacked(a: Allocator, stack: *abi.Stack, v: abi.Value, size: u32, alignment: u32) Allocator.Error!abi.Arg {
    const at = stack.take(size, alignment);
    return .{ .direct = try a.dupe(abi.Part, &.{.{ .offset = 0, .size = v.size, .loc = .{ .stack = at } }}) };
}
