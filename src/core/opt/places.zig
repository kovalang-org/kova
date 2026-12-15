//! Find checked items that can use a taken-edge proof on their input graph.
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Bounds = @import("../bounds.zig");
const Verify = @import("../verify.zig");
const A = @import("std").mem.Allocator;

pub const Plan = struct {
    memory: ?*const Verify.Memory = null,
    dropped: []bool = &.{}, // guard blocks
    edges: []?G.Block = &.{}, // only initialized for dropped guards
    addresses: []?Address = &.{},

    pub const Address = struct { base: Verify.Memory.Origin, index: G.Value, stride: u32, receipt: *const G.ItemBounds };

    const max_insts = 4096;

    fn inspect(p: *Plan, a: A, ix: *const Ix.Index) A.Error!void {
        const memory = try a.create(Verify.Memory);
        memory.* = try Verify.Memory.inspect(a, ix);
        p.memory = memory;
    }

    /// A loop may slice without ever indexing. The test and the slice can
    /// read the same count separately, even after promotion. Ask for word
    /// identity for a computed end against a loaded count in its own right.
    pub fn sliceWords(p: *Plan, a: A, ix: *const Ix.Index, slice: G.Slice) A.Error!void {
        if (p.memory != null or ix.g.insts.items.len > max_insts) return;
        const end = ix.op(slice.end orelse return) orelse return;
        if (end.* != .arithmetic or end.arithmetic.op != .add) return;
        const count = ix.op(slice.count) orelse return;
        if (count.* == .load) try p.inspect(a, ix);
    }

    pub fn init(a: A, ix: *const Ix.Index, enabled: bool) A.Error!Plan {
        const g = ix.g;
        if (!enabled or g.item_bounds.items.len == 0 or g.insts.items.len > max_insts) return .{};
        var p: Plan = .{};
        for (g.item_bounds.items) |*item| {
            const pair = g.basic(item.guard).term.?.check.pred.index;
            const facts = Bounds.Facts.at(ix, item.guard);
            if (p.memory == null) {
                const screen: Verify.Memory.Screen = .{ .ix = ix };
                if (facts.indexEdge(pair, screen) == null and !offsetCandidate(ix, pair, &facts)) continue;
                try p.inspect(a, ix);
            }
            const memory = p.memory.?;
            const side = facts.indexEdge(pair, memory.*) orelse below: {
                const claim: Below = .{ .pair = pair, .memory = memory };
                break :below (Bounds.search(ix, item.guard, claim) orelse continue).side;
            };
            if (p.dropped.len == 0) {
                p.dropped = try a.alloc(bool, g.blocks.items.len);
                p.edges = try a.alloc(?G.Block, g.blocks.items.len);
                p.addresses = try a.alloc(?Address, g.types.items.len);
                @memset(p.dropped, false);
                @memset(p.addresses, null);
            }
            const elem = ix.op(item.pointer).?.ptr_add;
            p.dropped[n(item.guard)] = true;
            p.edges[n(item.guard)] = side;
            p.addresses[n(item.pointer)] = .{ .base = memory.origin(elem[0]), .index = pair[0], .stride = item.stride, .receipt = item };
        }
        return p;
    }

    pub fn edge(p: Plan, b: G.Block) ?CheckEdge {
        return if (p.dropped.len != 0 and p.dropped[n(b)]) .{ .side = p.edges[n(b)] } else null;
    }

    pub const CheckEdge = struct { side: ?G.Block };
};

/// An index a constant offset may bound, worth reading descriptor memory
/// for: a literal into a count held in a frame slot (a spliced callee's or
/// a sub-slice's home, whose stored count may be a literal), or an index a
/// near test of a sum of its base bounds (`i + 7` under `i + 6 < n`), or
/// a count less a constant (a list's last index, `n - 1`), or an index
/// whose definitions keep it below the count's (`usize(byte)` into 256
/// items).
fn offsetCandidate(ix: *const Ix.Index, pair: G.Pair, facts: *const Bounds.Facts) bool {
    if (facts.range(pair[0])) |index| if (facts.range(pair[1])) |count| if (index.hi < count.lo) return true;
    if (ix.op(pair[0])) |index| if (index.* == .arithmetic and index.arithmetic.op == .sub) {
        const from = index.arithmetic.operands[0];
        if ((ix.constant(index.arithmetic.operands[1]) orelse 0) != 0 and (from == pair[1] or isLoad(ix, from) and isLoad(ix, pair[1]))) return true;
    };
    const o = Bounds.offsetOf(ix, pair[0]) orelse return false;
    if (o.base == null) if (ix.op(pair[1])) |count| {
        if (count.* == .load and ix.slot_root[n(count.load.pointer)] != Ix.unset) return true;
    };
    for (facts.tests[0..facts.len]) |t| {
        if (t.value != pair[0] and Bounds.bears(ix, t, pair[0])) return true;
    }
    return false;
}

fn isLoad(ix: *const Ix.Index, v: G.Value) bool {
    const op = ix.op(v) orelse return false;
    return op.* == .load;
}

const Below = struct {
    pair: G.Pair,
    memory: *const Verify.Memory,

    pub fn holds(c: Below, facts: *const Bounds.Facts) bool {
        return facts.below(c.pair[0], c.pair[1], true, c.memory.*);
    }

    pub fn bears(c: Below, t: Bounds.Facts.Test) bool {
        return Bounds.bears(c.memory.ix, t, c.memory.lane(c.pair[0]));
    }
};

fn n(id: anytype) u32 {
    return @backingInt(id);
}
