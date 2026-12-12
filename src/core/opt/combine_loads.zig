//! Read a word assembled from its bytes, `u64(b[0]) | (u64(b[1]) << 8) |
//! …`, as one load once nothing between the byte reads can write or fail,
//! and a big-endian one as that load's byte swap.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Rebuild = @import("rebuild.zig");
const A = std.mem.Allocator;

/// Instructions walked back from a word to its first byte read.
const max_walk = 256;

/// Screen before building an index: two byte reads each widened by the
/// next instruction to a 2, 4 or 8-byte word, as lowering writes `u64(b[k])`.
pub fn hasCandidate(g: *const G.Graph) bool {
    if (g.insts.items.len < 2) return false;
    var widened: u32 = 0;
    for (g.insts.items[1..], g.insts.items[0..g.insts.items.len -| 1]) |inst, before| {
        const operand = switch (inst.op) {
            .convert => |v| v,
            .numeric_convert => |c| c.value,
            else => continue,
        };
        if (before.op != .load or before.result != operand or width(g.ty(inst.result.?)) == null) continue;
        const byte = g.ty(operand);
        if (byte != .int or byte.int.bits != 8 or byte.int.signed) continue;
        widened += 1;
        if (widened == 2) return true;
    }
    return false;
}

fn width(ty: G.Ty) ?u8 {
    if (ty != .int or ty.int.signed) return null;
    return switch (ty.int.bits) {
        16, 32, 64 => @intCast(ty.int.bits / 8),
        else => null,
    };
}

/// One byte of a word: its read, where it lies, where the word puts it.
const Byte = struct { load: G.Value, pointer: G.Value, at: Address, shift: u64 };
/// `base + index + k`, with `index` absent for a constant offset.
const Address = struct { base: G.Value, index: ?G.Value, k: u64 };

pub fn run(a: A, ix: *Ix.Index, count: *u32) A.Error!?G.Graph {
    const g = ix.g;
    try ix.analyse(a);
    var drop: []bool = &.{};
    var word: []?Word = &.{}; // per instruction: the word it reads instead
    for (ix.rpo) |b| {
        const block = g.basic(b);
        for (g.insts.items[block.start..][0..block.count], block.start..) |inst, i| {
            const x = switch (inst.op) {
                .arithmetic => |x| x,
                else => continue,
            };
            const root = inst.result.?;
            if (x.op != .bit_or) continue;
            const bytes = width(g.ty(root)) orelse continue;
            var found: [8]Byte = undefined;
            var tree: [32]G.Value = undefined;
            var shape: Shape = .{ .ix = ix, .ty = g.ty(root), .bytes = found[0..bytes], .tree = &tree };
            if (!shape.collect(root, true) or shape.len != bytes) continue;
            const first = order(found[0..bytes]) orelse continue;
            if (named(g, found[0..bytes]) or !quiet(ix, b, i, found[0..bytes])) continue;
            if (drop.len == 0) {
                drop = try a.alloc(bool, g.insts.items.len);
                word = try a.alloc(?Word, g.insts.items.len);
                @memset(drop, false);
                @memset(word, null);
            }
            for (tree[0..shape.nodes]) |v| drop[position(ix, v)] = true;
            drop[i] = false;
            word[i] = first;
            count.* += 1;
        }
    }
    if (drop.len == 0) return null;
    var w = try Rebuild.Writer.init(a, g, ix.rpo.len, null);
    for (ix.rpo) |b| try w.addBlock(b, &.{});
    for (ix.rpo) |b| {
        if (b != .entry) w.g.begin(w.m.block(b));
        const block = g.basic(b);
        for (g.insts.items[block.start..][0..block.count], block.start..) |*inst, i| {
            if (drop[i]) continue;
            if (word[i]) |read| {
                const ty = g.ty(inst.result.?);
                const loaded = try w.g.emit(ty, .{ .load = .{ .pointer = w.m.value(read.pointer) } });
                w.bind(inst.result.?, if (read.swap) try w.g.emit(ty, .{ .byte_swap = loaded }) else loaded);
            } else try w.write(inst.result, &inst.op);
        }
        try w.end(block.term.?, .{ &.{}, &.{} });
    }
    return try w.finish();
}

/// An `|` tree whose leaves are zero-extended byte reads, each shifted
/// left by a constant, every inner value used only by its parent.
const Shape = struct {
    ix: *const Ix.Index,
    ty: G.Ty,
    bytes: []Byte,
    len: usize = 0,
    tree: *[32]G.Value,
    nodes: usize = 0,

    fn collect(s: *Shape, v: G.Value, root: bool) bool {
        if (!root and s.ix.uses[n(v)] != 1) return false;
        const op = s.ix.op(v) orelse return false;
        if (op.* == .arithmetic and op.arithmetic.op == .bit_or and std.meta.eql(s.ix.g.ty(v), s.ty)) {
            if (!s.add(v)) return false;
            return s.collect(op.arithmetic.operands[0], false) and s.collect(op.arithmetic.operands[1], false);
        }
        var shift: u64 = 0;
        var extended = v;
        if (op.* == .arithmetic and op.arithmetic.op == .shl) {
            shift = s.ix.constant(op.arithmetic.operands[1]) orelse return false;
            extended = op.arithmetic.operands[0];
            if (s.ix.uses[n(extended)] != 1 or !s.add(v)) return false;
        }
        if (!std.meta.eql(s.ix.g.ty(extended), s.ty)) return false;
        // A widening of an unsigned byte is total: either conversion.
        const load = switch ((s.ix.op(extended) orelse return false).*) {
            .convert => |x| x,
            .numeric_convert => |x| if (x.checked_at == null) x.value else return false,
            else => return false,
        };
        const read = s.ix.op(load) orelse return false;
        const byte = s.ix.g.ty(load);
        if (read.* != .load or byte != .int or byte.int.bits != 8 or byte.int.signed or s.ix.uses[n(load)] != 1) return false;
        if (s.len == s.bytes.len or !s.add(extended) or !s.add(load)) return false;
        s.bytes[s.len] = .{ .load = load, .pointer = read.load.pointer, .at = address(s.ix, read.load.pointer), .shift = shift };
        s.len += 1;
        return true;
    }

    fn add(s: *Shape, v: G.Value) bool {
        if (s.nodes == s.tree.len) return false;
        s.tree[s.nodes] = v;
        s.nodes += 1;
        return true;
    }
};

/// Split an address into a base, at most one variable offset and a
/// constant: `p + (i + 3)` is `p`, `i`, 3. Target-width additions all, so
/// wrapping changes none of the byte distances.
fn address(ix: *const Ix.Index, pointer: G.Value) Address {
    var out: Address = .{ .base = pointer, .index = null, .k = 0 };
    for (0..4) |_| {
        const op = ix.op(out.base) orelse break;
        if (op.* != .ptr_add) break;
        const offset = op.ptr_add[1];
        if (ix.constant(offset)) |c| {
            out.k +%= c;
        } else {
            if (out.index != null) break;
            out.index = offset;
            if (ix.op(offset)) |o| if (o.* == .arithmetic and o.arithmetic.op == .add) {
                if (ix.constant(o.arithmetic.operands[1])) |c| {
                    out.index = o.arithmetic.operands[0];
                    out.k +%= c;
                }
            };
        }
        out.base = op.ptr_add[0];
    }
    return out;
}

/// A word read at its lowest byte's address, byte-swapped when the first
/// byte is the highest.
const Word = struct { pointer: G.Value, swap: bool };

/// The word the bytes make when they are consecutive from one base and
/// each is shifted to its place, in either byte order.
fn order(bytes: []const Byte) ?Word {
    var low = bytes[0];
    for (bytes[1..]) |b| if (b.at.k < low.at.k) {
        low = b;
    };
    const top = bytes.len - 1;
    var little = true;
    var big = true;
    var seen: u8 = 0;
    for (bytes) |b| {
        if (b.at.base != low.at.base or !std.meta.eql(b.at.index, low.at.index)) return null;
        const j = b.at.k - low.at.k;
        if (j > top or seen & (@as(u8, 1) << @intCast(j)) != 0) return null;
        seen |= @as(u8, 1) << @intCast(j);
        little = little and b.shift == 8 * j;
        big = big and b.shift == 8 * (top - j);
    }
    if (!little and !big) return null;
    return .{ .pointer = low.pointer, .swap = !little };
}

/// An item receipt describes one byte's address: a word read there would
/// pass its bounds.
fn named(g: *const G.Graph, bytes: []const Byte) bool {
    for (g.item_bounds.items) |item| for (bytes) |b| {
        if (item.pointer == b.pointer) return true;
    };
    return false;
}

/// From the word's `|` back to its first byte read nothing writes, calls,
/// or ends a lifetime, and no check that can fail lies between: the word
/// read where the `|` was reads the bytes each read read.
fn quiet(ix: *const Ix.Index, root_block: G.Block, root: usize, bytes: []const Byte) bool {
    const g = ix.g;
    var left = bytes.len;
    var b = root_block;
    var i = root;
    var fuel: usize = max_walk;
    while (true) {
        const start = g.basic(b).start;
        while (i > start) {
            i -= 1;
            if (fuel == 0) return false;
            fuel -= 1;
            const inst = g.insts.items[i];
            switch (G.effects(inst.op)) {
                .pure => {},
                .read => for (bytes) |byte| {
                    if (inst.result.? != byte.load) continue;
                    left -= 1;
                    if (left == 0) return true;
                },
                .write, .marker, .call => return false,
            }
        }
        const preds = ix.preds(b);
        if (preds.len != 1) return false;
        const p = preds[0];
        if (!cannotFail(ix, g.basic(p).term.?)) return false;
        b = p;
        i = g.basic(p).start + g.basic(p).count;
    }
}

/// A jump, or a check of a literal shift amount below the width.
fn cannotFail(ix: *const Ix.Index, term: G.Term) bool {
    return switch (term) {
        .jump => true,
        .check => |c| c.pred == .unsigned_limit and (ix.constant(c.pred.unsigned_limit.value) orelse return false) <= c.pred.unsigned_limit.bound,
        else => false,
    };
}

fn position(ix: *const Ix.Index, v: G.Value) usize {
    const d = ix.def(v).?;
    return ix.g.basic(d.block).start + d.order - 1;
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
