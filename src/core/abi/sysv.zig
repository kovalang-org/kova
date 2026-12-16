//! The x86-64 System V C convention (Linux): each eightbyte of a value takes
//! a class from the leaves in it (INTEGER, SSE, X87, MEMORY, a union's
//! members merged), and a value goes whole into registers of its classes or
//! whole onto the stack. A record of more than sixteen bytes, one with a
//! field off its natural alignment, and any `long double` argument go on the
//! stack; a MEMORY result is written through a hidden first argument. The
//! caller widens a sub-word integer argument in a register to 32 bits (Clang
//! and GCC rely on it); a sub-word result's upper bits are unspecified. No
//! AVX: a vector is at most sixteen bytes, in one XMM register.
const std = @import("std");
const abi = @import("placement.zig");
const Allocator = std.mem.Allocator;

pub const gprs = [_]u5{ 7, 6, 2, 1, 8, 9 }; // rdi rsi rdx rcx r8 r9
pub const fprs = 8; // xmm0–xmm7
const rax = 0;
const rdx = 2;

/// rax rcx rdx rsi rdi r8–r11, every XMM register and the x87 stack.
pub const clobbers: abi.Clobbers = .{
    .gpr = abi.bits(&.{ 0, 1, 2, 6, 7, 8, 9, 10, 11 }),
    .fpr = 0xffff,
    .x87 = true,
};

pub const Class = enum { none, integer, sse, sseup, x87, x87up, memory };

/// SysV's merge of two classes in one eightbyte.
fn merge(a: Class, b: Class) Class {
    if (a == b) return a;
    if (a == .none) return b;
    if (b == .none) return a;
    if (a == .memory or b == .memory) return .memory;
    if (a == .integer or b == .integer) return .integer;
    if (a == .x87 or a == .x87up or b == .x87 or b == .x87up) return .memory;
    return .sse;
}

/// The classes of a value's two eightbytes; `.memory` in the first for a
/// value passed in memory.
pub fn classify(v: abi.Value) abi.Error![2]Class {
    if (v.size == 0) return error.Unsupported;
    var classes: [2]Class = .{ .none, .none };
    // The eightbytes an unnamed bit-field touches: GCC counts it INTEGER there, Clang as nothing.
    var unnamed: [2]bool = .{ false, false };
    for (v.leaves) |l| {
        if (l.kind == .bits or l.kind == .unnamed) {
            // INTEGER in each eightbyte its bytes touch, wherever they are; a union's
            // zero-width one, to GCC, in the eightbyte holding the union's first byte.
            if (!v.record) return error.Unsupported;
            if (v.size > 16) {
                classes[0] = .memory;
                continue;
            }
            for (l.offset / 8..(l.offset + @max(l.size, 1) - 1) / 8 + 1) |k| {
                if (l.kind == .bits) classes[k] = merge(classes[k], .integer) else unnamed[k] = true;
            }
            continue;
        }
        const leaf = try leafClasses(l);
        if (v.size > 16 or l.offset % l.size != 0) {
            classes[0] = .memory;
            continue;
        }
        const first = l.offset / 8;
        for (leaf, 0..) |c, k| if (c != .none) {
            classes[first + k] = merge(classes[first + k], c);
        };
    }
    if (classes[0] == .memory or classes[1] == .memory) return .{ .memory, .none };
    // The two compilers agree only where another integer makes the eightbyte INTEGER anyway.
    for (unnamed, classes) |u, c| if (u and c != .integer) return error.Disputed;
    if (classes[1] == .x87up and classes[0] != .x87) return .{ .memory, .none };
    if (classes[0] == .x87 and classes[1] != .x87up) return .{ .memory, .none };
    if (classes[1] == .sseup and classes[0] != .sse) classes[1] = .sse;
    if (classes[0] == .sseup) classes[0] = .sse;
    if (classes[0] == .none) return error.Unsupported;
    return classes;
}

/// A leaf's classes from the eightbyte it starts in.
fn leafClasses(l: abi.Leaf) abi.Error![2]Class {
    return switch (l.kind) {
        .signed, .unsigned => if (l.size <= 8 and std.math.isPowerOfTwo(l.size)) .{ .integer, .none } else error.Unsupported,
        .float => switch (l.size) {
            4, 8 => .{ .sse, .none },
            16 => .{ .x87, .x87up },
            else => error.Unsupported,
        },
        .vector => switch (l.size) {
            8 => .{ .sse, .none },
            16 => .{ .sse, .sseup },
            else => error.Unsupported,
        },
        .bits, .unnamed => unreachable,
    };
}

/// Registers handed out in order, each bank on its own.
const Banks = struct {
    gp: u8 = 0,
    fp: u8 = 0,

    fn need(classes: [2]Class) [2]u8 {
        var n: [2]u8 = .{ 0, 0 };
        for (classes) |c| switch (c) {
            .integer => n[0] += 1,
            .sse => n[1] += 1,
            else => {},
        };
        return n;
    }

    fn fits(b: Banks, classes: [2]Class) bool {
        const n = need(classes);
        return b.gp + n[0] <= gprs.len and b.fp + n[1] <= fprs;
    }

    /// The register parts of a value whose classes `fits`.
    fn take(b: *Banks, a: Allocator, v: abi.Value, classes: [2]Class, extend: abi.Extend) Allocator.Error![]const abi.Part {
        var parts: std.ArrayList(abi.Part) = .empty;
        for (classes, 0..) |c, k| {
            if (c == .none or c == .sseup) continue;
            const offset: u32 = @intCast(8 * k);
            const size = @min(8, v.size - offset);
            switch (c) {
                .integer => {
                    try parts.append(a, .{ .offset = offset, .size = size, .loc = .{ .reg = .{ .gpr = gprs[b.gp] } }, .extend = extend });
                    b.gp += 1;
                },
                .sse => {
                    // An SSEUP eightbyte rides in the same register.
                    const whole = k == 0 and classes[1] == .sseup;
                    try parts.append(a, .{ .offset = offset, .size = if (whole) v.size else size, .loc = .{ .reg = .{ .fpr = @intCast(b.fp) } } });
                    b.fp += 1;
                },
                else => {},
            }
        }
        return parts.items;
    }
};

fn onStack(a: Allocator, stack: *abi.Stack, v: abi.Value) Allocator.Error!abi.Arg {
    const at = stack.take(std.mem.alignForward(u32, v.size, 8), @max(8, v.alignment));
    return .{ .direct = try a.dupe(abi.Part, &.{.{ .offset = 0, .size = v.size, .loc = .{ .stack = at } }}) };
}

pub fn place(a: Allocator, sig: abi.Signature) abi.Error!abi.Plan {
    var banks: Banks = .{};
    var stack: abi.Stack = .{};
    const ret: abi.Ret = if (sig.result) |r| ret: {
        const classes = try classify(r);
        if (classes[0] == .memory) {
            banks.gp = 1;
            break :ret .{ .indirect = .{ .address = .{ .gpr = gprs[0] }, .echo = .{ .gpr = rax } } };
        }
        if (classes[0] == .x87)
            break :ret .{ .direct = try a.dupe(abi.Part, &.{.{ .offset = 0, .size = 10, .loc = .{ .reg = .x87 } }}) };
        var parts: std.ArrayList(abi.Part) = .empty;
        var gp: u5 = rax;
        var fp: u5 = 0;
        for (classes, 0..) |c, k| {
            if (c == .none or c == .sseup) continue;
            const offset: u32 = @intCast(8 * k);
            const size = @min(8, r.size - offset);
            switch (c) {
                .integer => {
                    // A sub-word integer result's upper bits are unspecified.
                    try parts.append(a, .{ .offset = offset, .size = size, .loc = .{ .reg = .{ .gpr = gp } } });
                    gp = rdx;
                },
                .sse => {
                    const whole = k == 0 and classes[1] == .sseup;
                    try parts.append(a, .{ .offset = offset, .size = if (whole) r.size else size, .loc = .{ .reg = .{ .fpr = fp } } });
                    fp += 1;
                },
                else => {},
            }
        }
        break :ret .{ .direct = parts.items };
    } else .none;
    const args = try a.alloc(abi.Arg, sig.params.len);
    for (args, sig.params) |*arg, p| {
        const classes = try classify(p);
        arg.* = if (classes[0] != .memory and classes[0] != .x87 and banks.fits(classes))
            .{ .direct = try banks.take(a, p, classes, p.extension()) }
        else
            try onStack(a, &stack, p);
    }
    return .{
        .args = args,
        .ret = ret,
        .stack_bytes = stack.bytes(),
        .stack_align = stack.alignment,
        .clobbers = clobbers,
        .vector_count = if (sig.named != null) .{ .reg = .{ .gpr = rax }, .count = banks.fp } else null,
    };
}
