//! Bytes of a scalar value as another scalar: a part of a wider integer
//! read out, or written in. Rotations, not shifts: a rotation never fails,
//! so the result needs no check, and a part's low bytes are the same.
const std = @import("std");
const G = @import("../graph.zig");
const A = std.mem.Allocator;

fn unsigned(bytes: u8) G.Ty {
    return .{ .int = .{ .bits = bytes * 8, .signed = false } };
}

/// `v`, of type `ty`, as the unsigned integer of its bytes.
fn toBits(g: *G.Graph, v: G.Value, ty: G.Ty) A.Error!G.Value {
    const to = unsigned(ty.bytes());
    return switch (ty) {
        .int => |i| if (i.signed) try g.emit(to, .{ .convert = v }) else v,
        .bool_ => try g.emit(to, .{ .convert = v }),
        .f32, .f64, .ptr => try g.emit(to, .{ .bitcast = v }),
    };
}

/// The unsigned integer `x` of `ty`'s width as a value of `ty`.
fn fromBits(g: *G.Graph, x: G.Value, ty: G.Ty) A.Error!G.Value {
    return switch (ty) {
        .int => |i| if (i.signed) try g.emit(ty, .{ .convert = x }) else x,
        .f32, .f64, .ptr => try g.emit(ty, .{ .bitcast = x }),
        .bool_ => try g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ x, try g.emit(unsigned(1), .{ .iconst = 0 }) } } }),
    };
}

/// Whether `extract` can read a `ty` at `shift` bytes into a `from`.
pub fn fits(from: G.Ty, shift: u32, ty: G.Ty) bool {
    if (std.meta.eql(from, ty) and shift == 0) return true;
    if (ty == .ptr and (shift != 0 or from.bytes() != 8)) return false;
    if (from == .bool_) return false;
    return shift + ty.bytes() <= from.bytes();
}

/// The bytes `shift` above the low end of `v`, a value of type `from`, as a `ty`.
pub fn extract(g: *G.Graph, v: G.Value, from: G.Ty, shift: u32, ty: G.Ty) A.Error!G.Value {
    if (shift == 0 and std.meta.eql(from, ty)) return v;
    const wide = unsigned(from.bytes());
    var x = try toBits(g, v, from);
    if (shift != 0) x = try g.emit(wide, .{ .arithmetic = .{ .op = .rotr, .operands = .{ x, try g.emit(wide, .{ .iconst = shift * 8 }) } } });
    if (ty.bytes() < from.bytes()) x = try g.emit(unsigned(ty.bytes()), .{ .convert = x });
    return fromBits(g, x, ty);
}

/// `v`'s bytes as a value of `ty`, a type of the same width.
pub fn reinterpret(g: *G.Graph, v: G.Value, ty: G.Ty) A.Error!G.Value {
    const from = g.ty(v);
    std.debug.assert(from.bytes() == ty.bytes());
    if (std.meta.eql(from, ty)) return v;
    return fromBits(g, try toBits(g, v, from), ty);
}

/// `cell`, a value of type `ty`, with `v`'s bytes written `shift` above its low end.
pub fn insert(g: *G.Graph, cell: G.Value, ty: G.Ty, v: G.Value, shift: u32) A.Error!G.Value {
    const part = g.ty(v);
    if (shift == 0 and std.meta.eql(part, ty)) return v;
    const wide = unsigned(ty.bytes());
    var x = try toBits(g, v, part);
    if (part.bytes() < ty.bytes()) x = try g.emit(wide, .{ .convert = x });
    if (shift != 0) x = try g.emit(wide, .{ .arithmetic = .{ .op = .rotl, .operands = .{ x, try g.emit(wide, .{ .iconst = shift * 8 }) } } });
    const low = if (part.bytes() == 8) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(part.bytes() * 8)) - 1;
    const keep = ~(low << @intCast(shift * 8)) & mask(wide);
    const rest = try g.emit(wide, .{ .arithmetic = .{ .op = .bit_and, .operands = .{ try toBits(g, cell, ty), try g.emit(wide, .{ .iconst = keep }) } } });
    return fromBits(g, try g.emit(wide, .{ .arithmetic = .{ .op = .bit_or, .operands = .{ rest, x } } }), ty);
}

pub fn mask(ty: G.Ty) u64 {
    return @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - @as(u32, ty.bytes()) * 8));
}
