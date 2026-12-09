//! Small, use-site bounds for unsigned counters. A dominating taken test
//! describes the current SSA value, not an induction hypothesis about its
//! next value. There is no loop fixed point and no speculation onto an exit.
const std = @import("std");
const G = @import("graph.zig");
const Ix = @import("index.zig");

const max_walk = 48;
const max_tests = 12;
/// A comparison premise names the entered side, not just the test block.
/// The checker obtains the source and predicate from the frozen input.
pub const Edges = struct {
    blocks: [max_tests]G.Block = undefined,
    len: usize = 0,
};
const max_expression = 6;

pub const Range = struct {
    lo: u64 = 0,
    hi: u64,

    fn full(ty: G.Ty) ?Range {
        if (ty != .int or ty.int.signed) return null;
        return .{ .hi = @intCast(ty.int.max()) };
    }

    /// A mathematical interval, or null if the operation could wrap.
    fn exact(op: G.Arithmetic, x: Range, y: Range, limit: u64) ?Range {
        const lo: u128, const hi: u128 = switch (op) {
            .add => .{ @as(u128, x.lo) + y.lo, @as(u128, x.hi) + y.hi },
            .sub => if (x.lo >= y.hi) .{ x.lo - y.hi, x.hi - y.lo } else return null,
            .mul => .{ @as(u128, x.lo) * y.lo, @as(u128, x.hi) * y.hi },
            .div => if (y.lo != 0) .{ x.lo / y.hi, x.hi / y.lo } else return null,
            else => return null,
        };
        if (hi > limit) return null;
        return .{ .lo = @intCast(lo), .hi = @intCast(hi) };
    }
};

pub const Facts = struct {
    ix: *const Ix.Index,
    tests: [max_tests]Test = undefined,
    len: usize = 0,

    const Test = struct { value: G.Value, bound: G.Value, strict: bool, side: G.Block };

    // Normalize `value < bound` / `value <= bound`. A single predecessor
    // is necessary: block dominance alone does not prove which edge ran.
    fn taken(ix: *const Ix.Index, child: G.Block) ?Test {
        if (n(child) >= ix.g.blocks.items.len) return null;
        const preds = ix.preds(child);
        if (preds.len != 1) return null;
        const term = ix.g.basic(preds[0]).term.?;
        if (term == .check and term.check.pred == .index and term.check.success == child and term.check.failure != child) {
            const idx, const count = term.check.pred.index;
            return .{ .value = idx, .bound = count, .strict = true, .side = child };
        }
        if (term != .branch or term.branch.yes == term.branch.no) return null;
        const cond = ix.op(term.branch.cond) orelse return null;
        if (cond.* != .compare) return null;
        const c = cond.compare;
        if (Range.full(ix.g.ty(c.operands[0])) == null) return null;
        const flip = switch (c.op) {
            .lt, .le => false,
            .gt, .ge => true,
            else => return null,
        } != (term.branch.no == child);
        const strict = (c.op == .lt or c.op == .gt) != (term.branch.no == child);
        return .{ .value = c.operands[@intFromBool(flip)], .bound = c.operands[@intFromBool(!flip)], .strict = strict, .side = child };
    }

    /// Discovery only. Replay never searches for substitute premises.
    pub fn at(ix: *const Ix.Index, b: G.Block) Facts {
        var out: Facts = .{ .ix = ix };
        var child = b;
        for (0..max_walk) |_| {
            if (child == .entry or out.len == max_tests) break;
            const parent = ix.idom[n(child)];
            defer child = parent;
            out.tests[out.len] = taken(ix, child) orelse continue;
            out.len += 1;
        }
        return out;
    }

    pub fn edges(f: *const Facts) Edges {
        var out: Edges = .{ .len = f.len };
        for (f.tests[0..f.len], out.blocks[0..f.len]) |test_, *b| b.* = test_.side;
        return out;
    }

    pub fn replay(ix: *const Ix.Index, b: G.Block, sides: []const G.Block) ?Facts {
        if (sides.len > max_tests) return null;
        var out: Facts = .{ .ix = ix };
        for (sides, out.tests[0..sides.len]) |side, *test_| {
            test_.* = taken(ix, side) orelse return null;
            if (!ix.dominates(side, b)) return null;
        }
        out.len = sides.len;
        return out;
    }

    pub fn indexEdge(f: *const Facts, pair: G.Pair, words: anytype) ?G.Block {
        const index, const count = pair;
        for (f.tests[0..f.len]) |edge| {
            if (!edge.strict or !words.same(edge.bound, count)) continue;
            if (words.same(edge.value, index)) return edge.side;
            // For an exact unsigned square, p <= p*p even at p=0 or 1.
            if (f.squareOf(edge.value, index)) return edge.side;
        }
        return null;
    }

    fn squareOf(f: *const Facts, square: G.Value, v: G.Value) bool {
        const o = f.ix.op(square) orelse return false;
        if (o.* != .arithmetic or o.arithmetic.op != .mul or o.arithmetic.operands[0] != v or o.arithmetic.operands[1] != v or
            Range.full(f.ix.g.ty(v)) == null) return false;
        const guard = o.arithmetic.checked_at orelse return false;
        if (n(guard) >= f.ix.g.blocks.items.len) return false;
        const term = f.ix.g.basic(guard).term.?;
        return term == .check and term.check.pred == .fits and term.check.pred.fits.op == .mul and
            std.meta.eql(term.check.pred.fits.operands, o.arithmetic.operands) and
            f.ix.dominates(term.check.success, f.ix.def(square).?.block);
    }

    pub fn fits(f: *const Facts, op: G.Arithmetic, xs: G.Pair) bool {
        return f.calculate(op, xs, max_expression) != null;
    }

    pub fn range(f: *const Facts, v: G.Value) ?Range {
        return f.get(v, max_expression);
    }

    fn calculate(f: *const Facts, op: G.Arithmetic, xs: G.Pair, depth: u8) ?Range {
        if (depth == 0) return null;
        const x = f.get(xs[0], depth - 1) orelse return null;
        const y = if (xs[0] == xs[1]) x else f.get(xs[1], depth - 1) orelse return null;
        const full = Range.full(f.ix.g.ty(xs[0])) orelse return null;
        return Range.exact(op, x, y, full.hi);
    }

    fn get(f: *const Facts, v: G.Value, depth: u8) ?Range {
        const ty = f.ix.g.ty(v);
        var r = Range.full(ty) orelse return null;
        if (f.ix.constant(v)) |c| {
            const bits = c & r.hi;
            return .{ .lo = bits, .hi = bits };
        }
        if (f.ix.op(v)) |o| if (o.* == .arithmetic) {
            if (f.calculate(o.arithmetic.op, o.arithmetic.operands, depth)) |exact| r = exact;
        };
        for (f.tests[0..f.len]) |edge| {
            const max = (Range.full(f.ix.g.ty(edge.bound)) orelse continue).hi;
            const upper = (f.ix.constant(edge.bound) orelse max) & max;
            if (edge.strict and upper == 0) continue; // don't reason from an impossible edge
            const cap = upper - @intFromBool(edge.strict);
            if (edge.value == v) {
                r.hi = @min(r.hi, cap);
            } else {
                // The sieve-like guard `p * p < limit` bounds `p` only if
                // that square is exact. Its own checked multiply establishes
                // this on the continuing path; a wrapping square does not.
                if (f.squareOf(edge.value, v))
                    r.hi = @min(r.hi, std.math.sqrt(cap));
            }
        }
        return if (r.lo <= r.hi) r else Range.full(ty);
    }
};

fn n(id: anytype) u32 {
    return @backingInt(id);
}
