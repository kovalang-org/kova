//! One index of a frozen core graph, shared by the verifier and the optimiser's
//! passes: definitions, predecessors, reverse postorder and dominator
//! intervals; `analyse` adds use counts, loop headers and closed slots.
const std = @import("std");
const G = @import("graph.zig");
const A = std.mem.Allocator;

/// A block or rank no definition or walk reached.
pub const unset = std.math.maxInt(u32);
const no_block: G.Block = @fromBackingInt(unset);

/// Where a value is defined: its block and 1-based instruction, or 0 for a
/// block parameter or one of the body's inputs.
pub const Def = struct { block: G.Block, order: u32 };
/// A block's subtree of the dominator tree as nested DFS intervals.
pub const Interval = struct { enter: u32 = 0, leave: u32 = 1 };
/// The position of a malformed graph: a block and instruction as the
/// verifier reports them (past the last instruction, the terminator).
pub const Fault = struct { block: ?u32 = null, order: u32 = 0 };
pub const Error = error{ OutOfMemory, InvalidGraph, InvalidEdge };

pub const SlotUse = enum { closed, marked, escaping };

pub const Index = struct {
    g: *const G.Graph,
    defs: []Def,
    /// `pred_list[pred_start[b]..pred_start[b + 1]]` are `b`'s predecessors, one per edge.
    pred_start: []u32,
    pred_list: []G.Block,
    /// The blocks reachable from the entry, in reverse postorder.
    rpo: []G.Block,
    /// Each block's position in `rpo`, `unset` when unreachable.
    rank: []u32,
    idom: []G.Block,
    dom: []Interval,
    /// From `analyse`: uses of each value (instruction and terminator
    /// operands, edge arguments, check predicates, panic operands and
    /// item-bounds receipts, each time it is named).
    uses: []u32 = &.{},
    /// From `analyse`: the target of a back edge.
    header: []bool = &.{},
    /// From `analyse`: the slot a value's address is rooted in, through
    /// `ptr_add` of constants, else `unset`.
    slot_root: []u32 = &.{},
    /// From `analyse`: a slot whose address stays in constant projections and
    /// the address operands of loads, stores, copies or fills. Lifetime
    /// markers pin an extent, but do not make its address observable.
    slot_use: []SlotUse = &.{},
    analysed: bool = false,

    pub fn preds(ix: *const Index, b: G.Block) []const G.Block {
        return ix.pred_list[ix.pred_start[n(b)]..ix.pred_start[n(b) + 1]];
    }

    pub fn def(ix: *const Index, v: G.Value) ?Def {
        if (n(v) >= ix.defs.len) return null;
        const d = ix.defs[n(v)];
        return if (d.block == no_block) null else d;
    }

    /// The instruction defining `v`, null for a parameter or an input.
    pub fn inst(ix: *const Index, v: G.Value) ?*const G.Inst {
        const d = ix.def(v) orelse return null;
        if (d.order == 0) return null;
        return &ix.g.insts.items[ix.g.basic(d.block).start + d.order - 1];
    }

    pub fn op(ix: *const Index, v: G.Value) ?*const G.Op {
        return &(ix.inst(v) orelse return null).op;
    }

    pub fn reachable(ix: *const Index, b: G.Block) bool {
        return ix.rank[n(b)] != unset;
    }

    pub fn dominates(ix: *const Index, parent: G.Block, child: G.Block) bool {
        const p = ix.dom[n(parent)];
        const c = ix.dom[n(child)];
        return p.enter <= c.enter and c.leave <= p.leave;
    }

    /// Use counts, loop headers and closed slots, which the passes read and
    /// the verifier does not need.
    pub fn analyse(ix: *Index, a: A) A.Error!void {
        if (ix.analysed) return;
        const g = ix.g;
        ix.uses = try a.alloc(u32, g.types.items.len);
        @memset(ix.uses, 0);
        ix.header = try a.alloc(bool, g.blocks.items.len);
        @memset(ix.header, false);
        ix.slot_root = try a.alloc(u32, g.types.items.len);
        @memset(ix.slot_root, unset);
        ix.slot_use = try a.alloc(SlotUse, g.slots.items.len);
        @memset(ix.slot_use, .closed);
        var uses: Uses = .{ .ix = ix };
        for (ix.rpo) |b| {
            const basic = g.basic(b);
            // A definition dominates its uses, so each operand's root is
            // known when visited. Count uses and check escapes together.
            for (g.insts.items[basic.start..][0..basic.count]) |*i| switch (i.op) {
                .slot_addr => |s| if (i.result) |r| {
                    ix.slot_root[n(r)] = n(s);
                },
                .ptr_add => |p| {
                    if (ix.constant(p[1]) != null) {
                        if (i.result) |r| ix.slot_root[n(r)] = ix.slot_root[n(p[0])];
                        uses.count(p[0]);
                    } else _ = uses.value(p[0]);
                    uses.count(p[1]);
                },
                .load => |l| uses.count(l.pointer),
                .store => |s| {
                    uses.count(s.pointer);
                    _ = uses.value(s.value);
                },
                .mem_copy => |c| {
                    uses.count(c.dest);
                    uses.count(c.src);
                },
                .mem_fill => |f| {
                    uses.count(f.dest);
                    uses.count(f.byte);
                },
                .lifetime => |l| {
                    if (ix.slot_use[n(l.slot)] == .closed) ix.slot_use[n(l.slot)] = .marked;
                },
                else => _ = G.mapOp(i.op, &uses, null) catch unreachable,
            };
            const term = &g.blocks.items[n(b)].term.?;
            _ = G.mapTerm(term.*, &uses, null) catch unreachable;
            term.eachSuccessor(&Headers{ .ix = ix, .from = b }) catch unreachable;
        }
        for (g.item_bounds.items) |item| {
            uses.count(item.pointer);
            // A verifier use does not leak the descriptor's address.
            if (item.backing == .descriptor) uses.count(item.backing.descriptor.base);
        }
        ix.analysed = true;
    }

    /// Byte offset of a slot-rooted address found by `analyse`. A deep
    /// projection stays in memory rather than increasing per-access work.
    pub fn slotOffset(ix: *const Index, pointer: G.Value) ?u64 {
        std.debug.assert(ix.slot_root[n(pointer)] != unset);
        var v = pointer;
        var at: u64 = 0;
        for (0..16) |_| switch (ix.op(v).?.*) {
            .slot_addr => return at,
            .ptr_add => |pair| {
                at +%= ix.constant(pair[1]).?;
                v = pair[0];
            },
            else => unreachable,
        };
        return null;
    }

    /// Whether `bytes` read at `pointer` lie inside one read-only static
    /// object: its address plus offsets whose largest value is known, so the
    /// read can't fault and, unused, may go.
    pub fn inStatic(ix: *const Index, pointer: G.Value, bytes: u32) bool {
        var v = pointer;
        var reach: u64 = bytes;
        for (0..4) |_| switch ((ix.op(v) orelse return false).*) {
            .static_addr => |s| return reach <= s.bytes.len,
            .ptr_add => |p| {
                reach = std.math.add(u64, reach, ix.largest(p[1], 4) orelse return false) catch return false;
                v = p[0];
            },
            else => return false,
        };
        return false;
    }

    /// The largest value unsigned `v` can have, if a constant, a clamp
    /// `select(x < y, x, y)`, a narrower unsigned value widened, or sums,
    /// products and masks of them bound it. A signed value is held
    /// sign-extended, so a wrap makes it huge: none is bounded.
    fn largest(ix: *const Index, v: G.Value, depth: u8) ?u64 {
        if (depth == 0) return null;
        const ty = ix.g.ty(v);
        if (ty != .int or ty.int.signed) return null;
        const o = ix.op(v) orelse return null;
        return switch (o.*) {
            .iconst => |bits| bits,
            .convert => |x| switch (ix.g.ty(x)) {
                .bool_ => 1,
                .int => |i| if (i.signed) null else @min(i.mask(), ix.largest(x, depth - 1) orelse i.mask()),
                else => null,
            },
            .select => |s| {
                const no = ix.largest(s.no, depth - 1) orelse return null;
                // A clamp: the smaller of the two.
                if (ix.op(s.cond)) |c| if (c.* == .compare and c.compare.op == .lt and c.compare.operands[0] == s.yes and
                    c.compare.operands[1] == s.no and ix.g.ty(s.yes) == .int and !ix.g.ty(s.yes).int.signed) return no;
                return @max(no, ix.largest(s.yes, depth - 1) orelse return null);
            },
            .arithmetic => |x| {
                const l = ix.largest(x.operands[0], depth - 1);
                const r = ix.largest(x.operands[1], depth - 1);
                return switch (x.op) {
                    .add => std.math.add(u64, l orelse return null, r orelse return null) catch null,
                    .mul => std.math.mul(u64, l orelse return null, r orelse return null) catch null,
                    .bit_and => if (l == null) r else if (r == null) l else @min(l.?, r.?),
                    else => null,
                };
            },
            else => null,
        };
    }

    /// The literal bits of an `iconst` value.
    pub fn constant(ix: *const Index, v: G.Value) ?u64 {
        const o = ix.op(v) orelse return null;
        return if (o.* == .iconst) o.iconst else null;
    }
};

const Headers = struct {
    ix: *Index,
    from: G.Block,

    pub fn edge(h: *const Headers, to: G.Block) error{}!void {
        if (h.ix.dominates(to, h.from)) h.ix.header[n(to)] = true;
    }
};

const Uses = struct {
    ix: *Index,

    fn count(u: *Uses, v: G.Value) void {
        u.ix.uses[n(v)] += 1;
    }

    pub fn value(u: *Uses, v: G.Value) G.Value {
        u.count(v);
        const root = u.ix.slot_root[n(v)];
        if (root != unset) u.ix.slot_use[root] = .escaping;
        return v;
    }

    pub fn block(_: *Uses, b: G.Block) G.Block {
        return b;
    }
};

/// Build the index of `g`, checking what the walk itself relies on: edges to
/// existing, terminated, non-entry blocks; one argument per parameter of a
/// jump's target and none on other edges; at most `max_params` parameters and
/// none on the entry; ranges within the tables; one definition per value.
/// A failure leaves its position in `fault`.
pub fn build(a: A, g: *const G.Graph, fault: *Fault) Error!Index {
    const count = g.blocks.items.len;
    const defs = try a.alloc(Def, g.types.items.len);
    @memset(defs, .{ .block = no_block, .order = 0 });
    const inputs = g.shape.inputs();
    if (inputs > defs.len) return error.InvalidGraph;
    for (defs[0..inputs]) |*d| d.* = .{ .block = .entry, .order = 0 };
    const pred_start = try a.alloc(u32, count + 1);
    @memset(pred_start, 0);
    for (g.blocks.items, 0..) |*b, i| {
        const term = if (b.term) |*t| t else continue;
        fault.* = .{ .block = @intCast(i), .order = b.count +| 1 };
        // Only a jump passes arguments, one per parameter of its target.
        try term.eachSuccessor(&CountEdge{ .g = g, .passed = if (term.* == .jump) term.jump.args.len else 0, .pred_start = pred_start });
        // Parameters are defined on entry to their block, before its first instruction.
        if (b.params.len > G.max_params or (i == 0 and b.params.len != 0)) return error.InvalidEdge;
        if (b.params.start > defs.len or b.params.len > defs.len - b.params.start) return error.InvalidGraph;
        const from: G.Block = @fromBackingInt(@intCast(i));
        for (defs[b.params.start..][0..b.params.len]) |*d| {
            if (d.block != no_block) return error.InvalidGraph;
            d.* = .{ .block = from, .order = 0 };
        }
        if (b.start > g.insts.items.len or b.count > g.insts.items.len - b.start) return error.InvalidGraph;
        for (g.insts.items[b.start..][0..b.count], 1..) |i_, order| if (i_.result) |id| {
            fault.order = @intCast(order);
            if (n(id) >= defs.len or defs[n(id)].block != no_block) return error.InvalidGraph;
            defs[n(id)] = .{ .block = from, .order = @intCast(order) };
        };
    }
    fault.* = .{};
    for (1..count + 1) |i| pred_start[i] += pred_start[i - 1];
    const pred_list = try a.alloc(G.Block, pred_start[count]);
    const fill = try a.dupe(u32, pred_start[0..count]);
    for (g.blocks.items, 0..) |*b, i| {
        const term = if (b.term) |*t| t else continue;
        term.eachSuccessor(&FillEdge{ .from = @fromBackingInt(@intCast(i)), .pred_list = pred_list, .fill = fill }) catch unreachable;
    }
    const rank = try a.alloc(u32, count);
    @memset(rank, unset);
    const rpo = try reversePostorder(a, g, rank);
    var ix: Index = .{ .g = g, .defs = defs, .pred_start = pred_start, .pred_list = pred_list, .rpo = rpo, .rank = rank, .idom = try a.alloc(G.Block, count), .dom = undefined };
    @memset(ix.idom, no_block);
    // Iterative dominators over reverse postorder: near-linear on the
    // reducible graphs lowering produces.
    ix.idom[0] = .entry;
    while (true) {
        var changed = false;
        for (rpo[1..]) |id| {
            var above: ?G.Block = null;
            for (ix.preds(id)) |pred| if (ix.idom[n(pred)] != no_block) {
                above = if (above) |prev| common(ix.idom, rank, prev, pred) else pred;
            };
            if (above.? != ix.idom[n(id)]) {
                changed = true;
                ix.idom[n(id)] = above.?;
            }
        }
        if (!changed) break;
    }
    ix.dom = try intervals(a, rpo, ix.idom);
    return ix;
}

const CountEdge = struct {
    g: *const G.Graph,
    passed: usize,
    pred_start: []u32,

    pub fn edge(c: *const CountEdge, to: G.Block) Error!void {
        const count = c.g.blocks.items.len;
        if (to == .entry or n(to) >= count) return error.InvalidGraph;
        const target = &c.g.blocks.items[n(to)];
        if (target.term == null) return error.InvalidGraph;
        if (target.params.len != c.passed) return error.InvalidEdge;
        c.pred_start[n(to) + 1] += 1;
    }
};

const FillEdge = struct {
    from: G.Block,
    pred_list: []G.Block,
    fill: []u32,

    pub fn edge(f: *const FillEdge, to: G.Block) error{}!void {
        f.pred_list[f.fill[n(to)]] = f.from;
        f.fill[n(to)] += 1;
    }
};

fn reversePostorder(a: A, g: *const G.Graph, rank: []u32) ![]G.Block {
    const Frame = struct { block: G.Block, next: u32 = 0 };
    const stack = try a.alloc(Frame, rank.len);
    const post = try a.alloc(G.Block, rank.len);
    var first = post.len;
    var depth: usize = 1;
    stack[0] = .{ .block = .entry };
    rank[0] = 0;
    while (depth != 0) {
        const frame = &stack[depth - 1];
        if ((&g.blocks.items[n(frame.block)].term.?).successorAt(frame.next)) |to| {
            frame.next += 1;
            if (rank[n(to)] != unset) continue;
            rank[n(to)] = 0;
            stack[depth] = .{ .block = to };
            depth += 1;
        } else {
            depth -= 1;
            first -= 1;
            post[first] = frame.block;
        }
    }
    const rpo = post[first..];
    for (rpo, 0..) |block, i| rank[n(block)] = @intCast(i);
    return rpo;
}

pub fn intervals(a: A, rpo: []const G.Block, idom: []const G.Block) ![]Interval {
    const ranges = try a.alloc(Interval, idom.len);
    @memset(ranges, .{});
    // A dominator precedes each of its children in RPO. Accumulate subtree
    // sizes, then assign nested/disjoint DFS intervals without a second stack.
    var k = rpo.len;
    while (k > 1) {
        k -= 1;
        const block = n(rpo[k]);
        ranges[n(idom[block])].leave += ranges[block].leave;
    }
    ranges[0].enter = ranges[0].leave;
    for (rpo[1..]) |id| {
        const node = &ranges[n(id)];
        const parent = &ranges[n(idom[n(id)])];
        const size = node.leave;
        node.* = .{ .enter = parent.enter, .leave = parent.enter };
        parent.enter -= size;
    }
    return ranges;
}

/// The nearest block dominating both `x` and `y`.
pub fn common(idom: []const G.Block, rank: []const u32, x: G.Block, y: G.Block) G.Block {
    var l = x;
    var r = y;
    while (l != r) {
        if (rank[n(l)] > rank[n(r)]) l = idom[n(l)] else r = idom[n(r)];
    }
    return l;
}

/// Spend against an analysis bound. A caller that runs out discards its plan.
pub fn spend(left: *usize, count: usize) error{WorkLimit}!void {
    if (count > left.*) return error.WorkLimit;
    left.* -= count;
}

/// The natural loop of each header is the union of loops of its back edges.
pub fn loopDepth(ix: *const Index, a: A, left: *usize) (A.Error || error{WorkLimit})![]u16 {
    return (try loopNest(ix, a, left)).depth;
}

pub const Nest = struct {
    depth: []u16,
    /// Per block, the header of the innermost loop holding it, else `unset`.
    inner: []u32,
};

/// Loop depth and the innermost loop of each block. Headers are walked in
/// reverse postorder, so an inner loop's header comes after its outer one's.
pub fn loopNest(ix: *const Index, a: A, left: *usize) (A.Error || error{WorkLimit})!Nest {
    const depth = try a.alloc(u16, ix.g.blocks.items.len);
    @memset(depth, 0);
    const stamp = try a.alloc(u32, depth.len);
    @memset(stamp, unset);
    var work: std.ArrayList(G.Block) = .empty;
    for (ix.rpo) |h| {
        if (!ix.header[n(h)]) continue;
        stamp[n(h)] = n(h);
        depth[n(h)] +|= 1;
        try spend(left, ix.preds(h).len);
        for (ix.preds(h)) |p| if (ix.reachable(p) and ix.dominates(h, p) and stamp[n(p)] != n(h)) {
            stamp[n(p)] = n(h);
            try work.append(a, p);
        };
        while (work.pop()) |b| {
            depth[n(b)] +|= 1;
            try spend(left, ix.preds(b).len);
            for (ix.preds(b)) |p| if (ix.reachable(p) and stamp[n(p)] != n(h)) {
                stamp[n(p)] = n(h);
                try work.append(a, p);
            };
        }
    }
    return .{ .depth = depth, .inner = stamp };
}

/// Definitions whose shape the verifier re-reads, not just their values.
pub fn shapeUses(ix: *const Index, a: A) A.Error![]bool {
    return shapeUsesAfter(ix, a, .{});
}

pub fn shapeUsesAfter(ix: *const Index, a: A, edits: struct {
    discharged: []const bool = &.{},
    item_lanes: []const ?G.ItemBounds.Lanes = &.{},
}) A.Error![]bool {
    const g = ix.g;
    const pinned = try a.alloc(bool, g.types.items.len);
    @memset(pinned, false);
    for (ix.rpo) |b| switch (g.basic(b).term.?) {
        .check => |c| if (c.pred == .slice and c.pred.slice.inclusive) {
            pinned[n(c.pred.slice.stop)] = true;
        },
        .panic => |p| if (p.reason == .slice and p.reason.slice.inclusive) {
            pinned[n(p.reason.slice.stop)] = true;
        },
        else => {},
    };
    for (g.item_bounds.items, 0..) |item, k| {
        if (edits.discharged.len != 0 and edits.discharged[n(item.guard)]) continue;
        pinned[n(item.pointer)] = true;
        const add = (ix.op(item.pointer) orelse continue).*;
        if (add != .ptr_add) continue;
        pinned[n(add.ptr_add[1])] = true;
        if (item.backing == .lanes or (edits.item_lanes.len != 0 and edits.item_lanes[k] != null)) continue;
        pinned[n(add.ptr_add[0])] = true;
        const term = g.basic(item.guard).term orelse continue;
        if (term == .check and term.check.pred == .index) pinned[n(term.check.pred.index[1])] = true;
    }
    return pinned;
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}

test "dominance intervals distinguish sibling arms and the join on a deep CFG" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{.bool_}, .result = null });
    const yes = try g.block();
    const no = try g.block();
    const join = try g.block();
    g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = yes, .no = no } });
    g.begin(no);
    g.end(.{ .jump = .{ .to = join } });
    var tail = yes;
    for (0..16_384) |_| {
        const next = try g.block();
        g.begin(tail);
        g.end(.{ .jump = .{ .to = next } });
        tail = next;
    }
    g.begin(tail);
    g.end(.{ .jump = .{ .to = join } });
    g.begin(join);
    g.end(.{ .ret = null });
    var fault: Fault = .{};
    const ix = try build(g.a, &g, &fault);
    try std.testing.expectEqual(G.Block.entry, ix.idom[n(join)]);
    try std.testing.expectEqual(yes, ix.idom[4]);
    try std.testing.expect(ix.dominates(.entry, join));
    try std.testing.expect(ix.dominates(yes, tail));
    try std.testing.expect(!ix.dominates(tail, yes));
    try std.testing.expect(!ix.dominates(no, tail));
    try std.testing.expect(!ix.dominates(tail, join));
    try std.testing.expect(!ix.dominates(yes, join));
}

test "loop headers, depth and closed slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{G.word}, .result = null });
    const closed = try g.slot(16, 8);
    const passed = try g.slot(8, 8);
    const indexed = try g.slot(16, 8);
    const base = try g.emit(.ptr, .{ .slot_addr = closed });
    const eight = try g.emit(G.word, .{ .iconst = 8 });
    const field = try g.emit(.ptr, .{ .ptr_add = .{ base, eight } });
    try g.effect(.{ .store = .{ .pointer = field, .value = eight } });
    const out = try g.emit(.ptr, .{ .slot_addr = passed });
    try g.effect(.{ .runtime_call = .{ .callee = .free, .args = try g.a.dupe(G.Value, &.{out}) } });
    const items = try g.emit(.ptr, .{ .slot_addr = indexed });
    const at = try g.emit(.ptr, .{ .ptr_add = .{ items, @fromBackingInt(0) } });
    _ = try g.emit(G.word, .{ .load = .{ .pointer = at } });
    const outer = try g.block();
    const inner = try g.block();
    const done = try g.block();
    g.end(.{ .jump = .{ .to = outer } });
    g.begin(outer);
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ eight, @fromBackingInt(0) } } });
    g.end(.{ .branch = .{ .cond = more, .yes = inner, .no = done } });
    g.begin(inner);
    g.end(.{ .branch = .{ .cond = more, .yes = inner, .no = outer } });
    g.begin(done);
    g.end(.{ .ret = null });
    var fault: Fault = .{};
    var ix = try build(g.a, &g, &fault);
    try ix.analyse(g.a);
    try std.testing.expect(ix.header[n(outer)] and ix.header[n(inner)] and !ix.header[n(done)]);
    var left: usize = 100;
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 2, 0 }, try loopDepth(&ix, g.a, &left));
    try std.testing.expectEqualSlices(SlotUse, &.{ .closed, .escaping, .escaping }, ix.slot_use);
    try std.testing.expectEqual(@as(u32, 3), ix.uses[n(eight)]);
}
