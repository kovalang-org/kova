//! Tests of one key: a chain of equality tests of one integer against
//! literals, however the source wrote it (an or-chain of `==`, an and-chain
//! of `!=`, `if`/`else if`, a small `match`), becomes a `switch` where
//! `G.Switch.plan` dispatches its keys better than the chain does
//! (src/design/optimiser.md, "Tests of one key").
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Rebuild = @import("rebuild.zig");
const A = std.mem.Allocator;

/// Tests followed along one chain.
const max_chain = 64;

/// One test: control goes to `yes` when `value` holds `key`, else to `no`.
const Test = struct { value: G.Value, key: u64, yes: G.Block, no: G.Block };

/// Screen before building an index: three tests in a row, each on a side
/// of the one before, past empty jumps, that compare one value (`compared`
/// reads it without definitions).
pub fn hasCandidate(g: *const G.Graph) bool {
    for (g.blocks.items, 0..) |b, id| {
        const pair = compared(g, b) orelse continue;
        const term = b.term.?.branch;
        for ([_]G.Block{ term.yes, term.no }) |edge| {
            const next = through(g, edge);
            if (n(next) == id) continue;
            const second = bare(g, next) orelse continue;
            const v = shared(pair, second) orelse continue;
            const after = g.basic(next).term.?.branch;
            for ([_]G.Block{ after.yes, after.no }) |out| {
                const third = through(g, out);
                if (third == next) continue;
                const pair3 = bare(g, third) orelse continue;
                if (pair3[0] == v or pair3[1] == v) return true;
            }
        }
    }
    return false;
}

/// The operands of the compare `b`'s branch reads, the last instruction of
/// `b`, or of the compare in `b` that one negates.
fn compared(g: *const G.Graph, b: G.Basic) ?G.Pair {
    const term = b.term orelse return null;
    if (term != .branch or b.count == 0) return null;
    const rows = g.insts.items[b.start..][0..b.count];
    const last = rows[rows.len - 1];
    if (last.result != term.branch.cond or last.op != .compare) return null;
    const pair = last.op.compare.operands;
    if (g.ty(pair[0]) != .bool_) return pair;
    for (rows[0 .. rows.len - 1]) |inner| {
        if (inner.op == .compare and (inner.result == pair[0] or inner.result == pair[1])) return inner.op.compare.operands;
    }
    return pair;
}

/// A test block of at most four instructions: its compare's operands.
fn bare(g: *const G.Graph, b: G.Block) ?G.Pair {
    const basic = g.basic(b);
    if (basic.params.len != 0 or basic.count > 4) return null;
    return compared(g, basic);
}

fn shared(x: G.Pair, y: G.Pair) ?G.Value {
    for (x) |v| if (v == y[0] or v == y[1]) return v;
    return null;
}

pub fn run(a: A, ix: *Ix.Index, formed: *u32) A.Error!?G.Graph {
    const g = ix.g;
    try ix.analyse(a);
    var terms: []?G.Term = &.{};
    var done: []bool = &.{};
    var dropped: []Rebuild.Action = &.{};
    for (ix.rpo) |head| {
        if (done.len != 0 and done[n(head)]) continue;
        const first = testOf(ix, head) orelse continue;
        var blocks: [max_chain]G.Block = undefined;
        var keys: [max_chain]u64 = undefined;
        // Per key: where it goes, with blocks that do the same thing as one.
        var targets: [max_chain]G.Block = undefined;
        var arms: [max_chain]G.Block = undefined;
        var count: usize = 0;
        var at = head;
        var t = first;
        while (true) {
            // An edge moved up the chain must stay a forward edge: moving
            // a backedge could make another way into a loop.
            if (ix.rank[n(t.yes)] <= ix.rank[n(at)] or ix.rank[n(t.no)] <= ix.rank[n(at)]) break;
            if (std.mem.indexOfScalar(u64, keys[0..count], t.key) != null) break;
            blocks[count] = at;
            keys[count] = t.key;
            arms[count] = for (arms[0..count]) |arm| {
                if (same(ix, arm, t.yes)) break arm;
            } else t.yes;
            targets[count] = through(g, arms[count]);
            count += 1;
            const follow = if (count == max_chain) null else private(ix, at, t.no);
            const to = follow orelse break;
            const next = testOf(ix, to) orelse break;
            if (next.value != first.value) break;
            at = to;
            t = next;
        }
        if (count < G.Switch.bit_keys[0]) continue;
        if (done.len == 0) {
            done = try a.alloc(bool, g.blocks.items.len);
            @memset(done, false);
        }
        for (blocks[1..count]) |b| done[n(b)] = true;
        const int = g.ty(first.value).int;
        var start: usize = 0;
        while (start + G.Switch.bit_keys[0] <= count) {
            // The longest run from this test that the plan doesn't keep a chain.
            var end = count;
            const plan = while (end >= start + G.Switch.bit_keys[0]) : (end -= 1) {
                const default = through(g, testOf(ix, blocks[end - 1]).?.no);
                const p = G.Switch.plan(int, keys[start..end], targets[start..end], default);
                if (p != .chain) break p;
            } else null;
            if (plan == null) {
                start += 1;
                continue;
            }
            if (terms.len == 0) {
                terms = try a.alloc(?G.Term, g.blocks.items.len);
                for (terms, g.blocks.items) |*term, b| term.* = b.term;
                dropped = try a.alloc(Rebuild.Action, g.insts.items.len);
                @memset(dropped, .keep);
            }
            const out_keys = try a.dupe(u64, keys[start..end]);
            const out_targets = try a.alloc(G.Block, end - start + 1);
            @memcpy(out_targets[0 .. end - start], arms[start..end]);
            out_targets[end - start] = testOf(ix, blocks[end - 1]).?.no;
            G.Switch.sort(out_keys, out_targets, int);
            terms[n(blocks[start])] = .{ .switch_ = .{ .value = first.value, .keys = out_keys, .targets = out_targets } };
            dropTest(ix, blocks[start], dropped);
            formed.* += 1;
            start = end;
        }
    }
    if (terms.len == 0) return null;
    const lay = try Rebuild.layout(a, terms, false);
    return try Rebuild.emit(a, g, terms, lay, dropped, &.{}, &.{}, &.{}, &.{});
}

/// The test `b`'s branch makes: `x == k` or `x != k` of an integer `x` and
/// a literal `k`, either one negated by a compare with a literal bool.
fn testOf(ix: *const Ix.Index, b: G.Block) ?Test {
    const term = ix.g.basic(b).term.?;
    if (term != .branch) return null;
    var yes = term.branch.yes;
    var no = term.branch.no;
    var cond = term.branch.cond;
    var op = ix.op(cond) orelse return null;
    if (op.* != .compare) return null;
    if (ix.g.ty(op.compare.operands[0]) == .bool_) {
        const x, const y = op.compare.operands;
        const inner, const bit = if (ix.constant(y)) |k| .{ x, k } else .{ y, ix.constant(x) orelse return null };
        // `c == false`, `c != true`: the negation of `c`.
        if ((op.compare.op == .eq) == (bit & 1 != 0)) {} else std.mem.swap(G.Block, &yes, &no);
        if (op.compare.op != .eq and op.compare.op != .ne) return null;
        cond = inner;
        op = ix.op(cond) orelse return null;
        if (op.* != .compare) return null;
    }
    if (op.compare.op != .eq and op.compare.op != .ne) return null;
    const x, const y = op.compare.operands;
    const value, const bits = if (ix.constant(y)) |k| .{ x, k } else .{ y, ix.constant(x) orelse return null };
    const ty = ix.g.ty(value);
    if (ty != .int) return null;
    if (op.compare.op == .ne) std.mem.swap(G.Block, &yes, &no);
    return .{ .value = value, .key = bits & ty.int.mask(), .yes = yes, .no = no };
}

/// Where a jump to `b` goes: past blocks that hold nothing and only jump on,
/// as layout passes them through (`block_order`), so tests whose arms
/// simplify left empty are seen to reach one target.
fn through(g: *const G.Graph, b: G.Block) G.Block {
    var to = b;
    for (0..8) |_| to = emptyJump(g, to) orelse break;
    return to;
}

fn emptyJump(g: *const G.Graph, b: G.Block) ?G.Block {
    const basic = g.basic(b);
    if (b == .entry or basic.count != 0 or basic.params.len != 0) return null;
    const term = basic.term.?;
    return if (term == .jump and term.jump.args.len == 0) term.jump.to else null;
}

/// The next test after `from`'s not-equal edge to `to`: a block entered
/// only that way, past empty blocks entered only that way, that holds only
/// its own test: the literals and compares its branch reads, each used
/// once, there. Null if there is none.
fn private(ix: *const Ix.Index, from: G.Block, to: G.Block) ?G.Block {
    var prev = from;
    var b = to;
    for (0..8) |_| {
        if (ix.rank[n(b)] <= ix.rank[n(prev)]) return null;
        const preds = ix.preds(b);
        if (preds.len != 1 or preds[0] != prev) return null;
        prev = b;
        b = emptyJump(ix.g, b) orelse break;
    } else return null;
    const basic = ix.g.basic(b);
    if (basic.params.len != 0 or basic.count > 4 or basic.term.? != .branch) return null;
    const rows = ix.g.insts.items[basic.start..][0..basic.count];
    for (rows) |inst| {
        const v = inst.result orelse return null;
        if (ix.uses[n(v)] != 1 or (inst.op != .iconst and inst.op != .compare)) return null;
        // Its one use is here: the branch, or a compare of the block's own.
        if (v == basic.term.?.branch.cond) continue;
        for (rows) |user| {
            if (user.op == .compare and (user.op.compare.operands[0] == v or user.op.compare.operands[1] == v)) break;
        } else return null;
    }
    return b;
}

/// Whether `x` and `y` do the same: equal pure operations and reads, with
/// equal operands or the corresponding results of their own, then the same
/// jump or return. Either may then take the other's edges: a block another
/// reaches only through a branch or a jump of several ways in, as these
/// arms are, has no definition used outside it but through its terminator.
fn same(ix: *const Ix.Index, x: G.Block, y: G.Block) bool {
    if (x == y) return true;
    const g = ix.g;
    const bx = g.basic(x);
    const by = g.basic(y);
    if (bx.count != by.count or bx.count > 8 or bx.params.len != 0 or by.params.len != 0) return false;
    const m: Corresponding = .{ .g = g, .x = bx, .y = by };
    for (g.insts.items[bx.start..][0..bx.count], g.insts.items[by.start..][0..by.count]) |i, j| {
        const effect = G.effects(i.op);
        if (effect != .pure and effect != .read) return false;
        if ((i.result == null) != (j.result == null)) return false;
        if (i.result) |r| if (!std.meta.eql(g.ty(r), g.ty(j.result.?))) return false;
        const mapped = G.mapOp(i.op, &m, null) catch return false;
        if (!std.meta.eql(mapped, j.op)) return false;
    }
    return switch (bx.term.?) {
        .jump => |e| blk: {
            const f = by.term.?;
            if (f != .jump or f.jump.to != e.to or f.jump.args.len != e.args.len) break :blk false;
            for (e.args, f.jump.args) |v, w| if (m.value(v) != w) break :blk false;
            break :blk true;
        },
        .ret => |v| by.term.? == .ret and (if (v) |r| by.term.?.ret != null and m.value(r) == by.term.?.ret.? else by.term.?.ret == null),
        else => false,
    };
}

/// `x`'s own results as `y`'s at the same place; other values as they are.
const Corresponding = struct {
    g: *const G.Graph,
    x: G.Basic,
    y: G.Basic,

    pub fn value(m: *const Corresponding, v: G.Value) G.Value {
        for (m.g.insts.items[m.x.start..][0..m.x.count], m.g.insts.items[m.y.start..][0..m.y.count]) |i, j| {
            if (i.result == v) return j.result.?;
        }
        return v;
    }

    pub fn block(_: *const Corresponding, b: G.Block) G.Block {
        return b;
    }
};

/// A switch takes the place of `b`'s branch: drop its test's own
/// literals and compares that nothing else reads.
fn dropTest(ix: *const Ix.Index, b: G.Block, actions: []Rebuild.Action) void {
    const basic = ix.g.basic(b);
    var cond = basic.term.?.branch.cond;
    while (true) {
        const d = ix.def(cond) orelse return;
        if (d.block != b or d.order == 0 or ix.uses[n(cond)] != 1) return;
        const i = basic.start + d.order - 1;
        const op = ix.g.insts.items[i].op;
        if (op != .compare) return;
        actions[i] = .drop;
        var next: ?G.Value = null;
        for (op.compare.operands) |v| {
            if (ix.constant(v) != null) {
                const k = ix.def(v).?;
                if (k.block == b and ix.uses[n(v)] == 1) actions[basic.start + k.order - 1] = .drop;
            } else if (ix.g.ty(v) == .bool_) next = v;
        }
        cond = next orelse return;
    }
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
