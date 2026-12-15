//! Small, use-site bounds for integers. A dominating taken test of unsigned
//! values describes the current SSA value, not an induction hypothesis about
//! its next value. There is no loop fixed point and no speculation onto an
//! exit. Definitions bound signed values too: a constant, a conversion that
//! keeps its operand's value (`i64(x)` of an `i32` is within ±2^31), exact
//! arithmetic of bounded operands.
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

/// The mathematical values an integer may hold, signed or not.
pub const Range = struct {
    lo: i128 = 0,
    hi: i128,

    fn full(ty: G.Ty) ?Range {
        if (ty != .int) return null;
        return .{ .lo = ty.int.min(), .hi = ty.int.max() };
    }

    fn within(r: Range, outer: Range) bool {
        return outer.lo <= r.lo and r.hi <= outer.hi;
    }

    /// A mathematical interval, or null if the operation could wrap.
    fn exact(op: G.Arithmetic, x: Range, y: Range, limit: Range) ?Range {
        const lo: i128, const hi: i128 = switch (op) {
            .add => .{ x.lo + y.lo, x.hi + y.hi },
            .sub => .{ x.lo - y.hi, x.hi - y.lo },
            .mul => corners: {
                // |x|, |y| <= 2^64, so a product may not fit an i128.
                var lo: i128 = std.math.maxInt(i128);
                var hi: i128 = std.math.minInt(i128);
                for ([_]i128{ x.lo, x.hi }) |a| for ([_]i128{ y.lo, y.hi }) |b| {
                    const p = std.math.mul(i128, a, b) catch return null;
                    lo = @min(lo, p);
                    hi = @max(hi, p);
                };
                break :corners .{ lo, hi };
            },
            .div => if (x.lo >= 0 and y.lo > 0) .{ @divTrunc(x.lo, y.hi), @divTrunc(x.hi, y.lo) } else return null,
            else => return null,
        };
        const r: Range = .{ .lo = lo, .hi = hi };
        return if (r.within(limit)) r else null;
    }
};

fn unsigned(ty: G.Ty) bool {
    return ty == .int and !ty.int.signed;
}

/// `bits` read at `ty`'s width as the integer they mean.
fn valueOf(ty: G.Ty, bits: u64) i128 {
    const t = ty.int;
    const low = bits & t.mask();
    return if (t.signed) @as(i64, @bitCast(t.extend(low))) else low;
}

pub const Facts = struct {
    ix: *const Ix.Index,
    tests: [max_tests]Test = undefined,
    len: usize = 0,

    pub const Test = struct { value: G.Value, bound: G.Value, strict: bool, side: G.Block };

    // Normalize `value < bound` / `value <= bound`, and `x != 0` on its
    // unequal side as `0 < x`. A single predecessor is necessary: block
    // dominance alone does not prove which edge ran.
    pub fn taken(ix: *const Ix.Index, child: G.Block) ?Test {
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
        if (!unsigned(ix.g.ty(c.operands[0]))) return null;
        if (c.op == .eq or c.op == .ne) {
            if ((c.op == .ne) != (term.branch.yes == child)) return null;
            const k = for (0..2) |side| {
                if (ix.constant(c.operands[side]) == 0) break side;
            } else return null;
            return .{ .value = c.operands[k], .bound = c.operands[1 - k], .strict = true, .side = child };
        }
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
            !unsigned(f.ix.g.ty(v))) return false;
        const guard = o.arithmetic.checked_at orelse return false;
        if (n(guard) >= f.ix.g.blocks.items.len) return false;
        const term = f.ix.g.basic(guard).term.?;
        return term == .check and term.check.pred == .fits and term.check.pred.fits.op == .mul and
            std.meta.eql(term.check.pred.fits.operands, o.arithmetic.operands) and
            f.ix.dominates(term.check.success, f.ix.def(square).?.block);
    }

    /// Whether `x < n` (`strict`) or `x <= n` holds where the facts hold:
    /// from the operands' own definitions (a constant offset from the same
    /// base, or intervals), or from one test of a constant offset from that
    /// base against the same bound, `i + 7 < n` from `i + 8 <= n`. `words`
    /// says which descriptor words are equal and gives the value a word holds.
    pub fn below(f: *const Facts, x: G.Value, bound: G.Value, strict: bool, words: anytype) bool {
        const lx = words.lane(x);
        const ln = words.lane(bound);
        const ox = offsetOf(f.ix, lx) orelse return false;
        const need: u128 = @as(u128, ox.k) + @intFromBool(strict);
        if (offsetOf(f.ix, ln)) |on| {
            if (on.exact and sameBase(ox, on, words) and need <= on.k) return true;
        }
        if (f.decrement(lx)) |d| {
            if (d.k >= @intFromBool(strict) and words.same(d.from, bound)) return true;
        }
        if (f.range(lx)) |rx| if (f.range(ln)) |rn| {
            if (rx.hi + @intFromBool(strict) <= rn.lo) return true;
        };
        for (f.tests[0..f.len]) |edge| {
            if (!words.same(edge.bound, bound)) continue;
            const ov = offsetOf(f.ix, edge.value) orelse continue;
            if (ov.exact and sameBase(ox, ov, words) and need <= @as(u128, ov.k) + @intFromBool(edge.strict)) return true;
        }
        return false;
    }

    /// `x` as `n - k` for a constant `k` where the subtraction cannot wrap:
    /// a checked one has a value only where it fits, and an unchecked one
    /// fits where the facts say so (`n != 0` before `n -% 1`).
    fn decrement(f: *const Facts, x: G.Value) ?struct { from: G.Value, k: u64 } {
        const o = f.ix.op(x) orelse return null;
        if (o.* != .arithmetic or o.arithmetic.op != .sub) return null;
        const ty = f.ix.g.ty(x);
        if (!unsigned(ty)) return null;
        const k = f.ix.constant(o.arithmetic.operands[1]) orelse return null;
        if (o.arithmetic.checked_at == null and !f.fits(.sub, o.arithmetic.operands)) return null;
        return .{ .from = o.arithmetic.operands[0], .k = k & ty.int.mask() };
    }

    /// A slice's bounds hold: its written end within the count (before it
    /// when `inclusive`), its written start at most the end it names.
    pub fn slice(f: *const Facts, s: G.Slice, words: anytype) bool {
        if (s.end) |end| if (!f.below(end, s.count, s.inclusive, words)) return false;
        if (s.start) |start| if (!f.below(start, s.stop, false, words)) return false;
        return true;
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
        return Range.exact(op, x, y, full);
    }

    fn get(f: *const Facts, v: G.Value, depth: u8) ?Range {
        const ty = f.ix.g.ty(v);
        var r = Range.full(ty) orelse return null;
        if (f.ix.constant(v)) |c| {
            const value = valueOf(ty, c);
            return .{ .lo = value, .hi = value };
        }
        if (f.ix.op(v)) |o| switch (o.*) {
            .arithmetic => |x| {
                if (difference(f.ix, x)) |k| {
                    const value = valueOf(ty, k);
                    return .{ .lo = value, .hi = value };
                }
                if (f.calculate(x.op, x.operands, depth)) |exact| r = exact;
            },
            // A conversion keeps its operand's value where that fits the
            // result type: a wrapping one by its range, a checked one by
            // its check, as its value exists only once that passed.
            .convert => |from| if (depth != 0) if (f.get(from, depth - 1)) |source| {
                if (source.within(r)) r = source;
            },
            .numeric_convert => |c| if (depth != 0 and f.ix.g.ty(c.value) == .int) if (f.get(c.value, depth - 1)) |source| {
                r = .{ .lo = @max(r.lo, source.lo), .hi = @min(r.hi, source.hi) };
            },
            else => {},
        };
        for (f.tests[0..f.len]) |edge| {
            const max = (Range.full(f.ix.g.ty(edge.bound)) orelse continue).hi;
            const upper = valueOf(f.ix.g.ty(edge.bound), f.ix.constant(edge.bound) orelse @intCast(max));
            if (edge.strict and upper == 0) continue; // don't reason from an impossible edge
            const cap = upper - @intFromBool(edge.strict);
            if (edge.bound == v) {
                // `c < v` or `c <= v` for a constant `c`: a lower bound.
                const c = f.ix.constant(edge.value) orelse continue;
                const lo = valueOf(ty, c) + @intFromBool(edge.strict);
                if (lo <= r.hi) r.lo = @max(r.lo, lo);
            } else if (edge.value == v) {
                r.hi = @min(r.hi, cap);
            } else if (offsetOf(f.ix, edge.value)) |o| {
                // `v + k < n`, an exact sum, bounds `v` by k less: a test of
                // the next byte's index bounds the counter it is built from.
                if (o.exact and o.base == v and o.k != 0 and o.k <= cap) r.hi = @min(r.hi, cap - o.k);
                // The sieve-like guard `p * p < limit` bounds `p` only if
                // that square is exact. Its own checked multiply establishes
                // this on the continuing path; a wrapping square does not.
                if (f.squareOf(edge.value, v))
                    r.hi = @min(r.hi, std.math.sqrt(@as(u64, @intCast(cap))));
            }
        }
        return if (r.lo <= r.hi) r else Range.full(ty);
    }
};

/// The search for one premise of a bounds check: none at all, or the
/// first test on the dominator path that `claim.holds` with alone. Discovery
/// only; the witness is the side found, which the verifier replays.
pub fn search(ix: *const Ix.Index, b: G.Block, claim: anytype) ?Premise {
    var facts: Facts = .{ .ix = ix };
    if (claim.holds(&facts)) return .{ .side = null };
    var child = b;
    for (0..max_search) |_| {
        if (child == .entry) break;
        const parent = ix.idom[n(child)];
        defer child = parent;
        const test_ = Facts.taken(ix, child) orelse continue;
        if (!claim.bears(test_)) continue;
        facts.tests[0] = test_;
        facts.len = 1;
        if (claim.holds(&facts)) return .{ .side = child };
    }
    return null;
}

/// Whether a test can bear on `x`: it tests `x` itself, or an exact sum
/// of `x`'s base (none for a literal) and a constant. A cheap screen before
/// a claim's full proof, which the search runs on few tests.
pub fn bears(ix: *const Ix.Index, t: Facts.Test, x: G.Value) bool {
    if (t.value == x) return true;
    // `n != 0` lets `n -% 1` be below `n`.
    if (ix.op(x)) |o| if (o.* == .arithmetic and o.arithmetic.op == .sub and t.bound == o.arithmetic.operands[0]) return true;
    const ov = offsetOf(ix, t.value) orelse return false;
    const ox = offsetOf(ix, x) orelse return false;
    return ov.exact and std.meta.eql(ov.base, ox.base);
}

/// A bounds check's premise: the operands' definitions, and at most one
/// taken edge.
pub const Premise = struct { side: ?G.Block };
/// A loop test far above a run of byte reads still bounds them: one block
/// or more per byte, 32 bytes a block of a hash.
const max_search = 160;

/// `v` as `base + k`: a constant (no base), the value itself, or an
/// addition of a constant. `exact` when that sum is the value itself, not
/// its remainder modulo the width: not a wrapping addition. A checked
/// addition is exact, as its value exists only once its check passed.
pub const Offset = struct { base: ?G.Value, k: u64, exact: bool };

pub fn offsetOf(ix: *const Ix.Index, v: G.Value) ?Offset {
    const ty = ix.g.ty(v);
    if (!unsigned(ty)) return null;
    const mask = ty.int.mask();
    if (ix.constant(v)) |c| return .{ .base = null, .k = c & mask, .exact = true };
    if (ix.op(v)) |o| if (o.* == .arithmetic and o.arithmetic.op == .add) {
        const x = o.arithmetic;
        for (0..2) |side| if (ix.constant(x.operands[1 - side])) |c| {
            return .{ .base = x.operands[side], .k = c & mask, .exact = x.checked_at != null };
        };
    };
    return .{ .base = v, .k = 0, .exact = true };
}

fn sameBase(x: Offset, y: Offset, words: anytype) bool {
    const a = x.base orelse return y.base == null;
    const b = y.base orelse return false;
    return words.same(a, b);
}

/// `(q + k) - (q + j)` is `k - j` modulo the width whether or not any of
/// the operations wraps; a checked subtraction has a value only where it is.
fn difference(ix: *const Ix.Index, x: @FieldType(G.Op, "arithmetic")) ?u64 {
    if (x.op != .sub) return null;
    const p = offsetOf(ix, x.operands[0]) orelse return null;
    const q = offsetOf(ix, x.operands[1]) orelse return null;
    if (p.base == null or q.base == null or p.base.? != q.base.?) return null;
    return p.k -% q.k;
}

/// Words compared by identity and constants alone: no descriptor memory.
pub const Values = struct {
    ix: *const Ix.Index,

    pub fn same(w: Values, x: G.Value, y: G.Value) bool {
        if (x == y) return true;
        const c = w.ix.constant(x) orelse return false;
        return w.ix.constant(y) == c and std.meta.eql(w.ix.g.ty(x), w.ix.g.ty(y));
    }

    pub fn lane(_: Values, v: G.Value) G.Value {
        return v;
    }
};

fn n(id: anytype) u32 {
    return @backingInt(id);
}
