//! Unroll a small counted loop that checks (src/design/optimiser.md,
//! "Unrolled checked loops"): `factor` iterations a pass behind one test of
//! the trip count, then the loop as written for the rest. Each copy keeps
//! the iteration's checks, effects and order, so the first panic and what
//! runs before it are the loop's own; only the trip tests between copies
//! go, as `i < n - (factor - 1)` before them proves each of them holds. Runs
//! as a body is emitted, after its variant is kept: a caller splices the
//! loop as written and unrolls it once, in its own body.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const R = @import("../rebuild.zig");
const A = std.mem.Allocator;

pub const factor = 4;
/// A loop's blocks and instructions, its private exits included: bodies
/// this small spend their time in branches, and four copies of one stay small.
const max_blocks = 16;
const max_insts = 48;
const max_loops = 8;
const unset = Ix.unset;

/// Screen before building an index: in emission order, a trip test, a
/// fatal overflow check and a jump that adds to the counter it passes back.
pub fn hasCandidate(g: *const G.Graph) bool {
    var last_check: ?u32 = null;
    for (g.blocks.items) |b| {
        const term = b.term orelse continue;
        switch (term) {
            .check => |c| if (overflows(c)) {
                last_check = b.start;
            },
            .jump => |j| if (last_check) |at| {
                if (j.args.len != 0 and stepsCounter(g, b, j, at)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn stepsCounter(g: *const G.Graph, b: G.Basic, j: G.Edge, check: u32) bool {
    const head = g.basic(j.to);
    if (check < head.start or check > b.start) return false;
    const br = switch (head.term orelse return false) {
        .branch => |br| br,
        else => return false,
    };
    const trip = tripTest(g, head, br.cond) orelse return false;
    if (trip.op != .lt and trip.op != .ge) return false;
    const arg = j.args[trip.counter];
    const counter = g.param(j.to, trip.counter);
    for (g.insts.items[b.start..][0..b.count]) |row| {
        if (row.result != arg) continue;
        return row.op == .arithmetic and row.op.arithmetic.op == .add and
            (row.op.arithmetic.operands[0] == counter or row.op.arithmetic.operands[1] == counter) and
            smallBetween(g, j.to, b);
    }
    return false;
}

/// A fatal overflow check: the loops whose branches cost them most. A loop
/// with only bounds checks, or short trips, ran more instructions unrolled
/// (std regex's scans, +0.8%).
fn overflows(c: @FieldType(G.Term, "check")) bool {
    return c.fatal and c.pred == .fits;
}

/// Whether the blocks from `header` to `latch`, in the order a pass writes
/// them (reverse postorder, where a small loop's blocks lie together), are
/// few and small and call nothing: most loops an index would only reject
/// fail this first.
fn smallBetween(g: *const G.Graph, header: G.Block, latch: G.Basic) bool {
    const first = g.basic(header);
    if (latch.start < first.start or latch.start - first.start > 2 * max_insts) return false;
    for (g.insts.items[first.start .. latch.start + latch.count]) |row| if (!plain(g, row)) return false;
    return true;
}

/// No call or lifetime marker, and no float: a float loop waits on its
/// operations' latency, not on its branches, and four copies of it ran
/// slower (spectral norm's, +3.8% cycles).
fn plain(g: *const G.Graph, row: G.Inst) bool {
    if (row.result) |r| if (g.ty(r).isFloat()) return false;
    return switch (row.op) {
        .call, .call_indirect, .foreign_call, .runtime_call, .lifetime => false,
        .compare => |c| !g.ty(c.operands[0]).isFloat(),
        .bitcast => |v| !g.ty(v).isFloat(),
        .numeric_convert => |c| !g.ty(c.value).isFloat(),
        .store => |s| !g.ty(s.value).isFloat(),
        else => true,
    };
}

/// The compare in `b` that `cond` is, of a parameter of `b` against another
/// value of the same unsigned type: which side the parameter is on.
const Test = struct { op: G.Comparison, counter: u32, bound: G.Value };

fn tripTest(g: *const G.Graph, b: G.Basic, cond: G.Value) ?Test {
    if (b.params.len == 0) return null;
    for (g.insts.items[b.start..][0..b.count]) |row| {
        if (row.result != cond) continue;
        if (row.op != .compare) return null;
        const c = row.op.compare;
        const ty = g.ty(c.operands[0]);
        if (ty != .int or ty.int.signed) return null;
        for (c.operands, 0..) |v, side| {
            const at = n(v) -% b.params.start;
            if (at >= b.params.len) continue;
            // `bound op counter` reads as `counter op' bound`.
            const op: G.Comparison = if (side == 0) c.op else switch (c.op) {
                .lt => .gt,
                .gt => .lt,
                .le => .ge,
                .ge => .le,
                else => c.op,
            };
            return .{ .op = op, .counter = at, .bound = c.operands[1 - side] };
        }
        return null;
    }
    return null;
}

const Loop = struct {
    header: G.Block,
    pre: G.Block,
    latch: G.Block,
    inside: G.Block,
    counter: u32,
    bound: G.Value,
    /// The discarded trip test and its known result in the copies.
    cond: G.Value,
    taken: bool,
    /// The loop's blocks in reverse postorder, the header first, then the
    /// blocks only one of them enters that end the body (a check's panic).
    blocks: []G.Block,
    /// Output IDs.
    main: G.Block = undefined,
    rest: G.Block = undefined,
    limit: G.Value = undefined,

    fn has(l: *const Loop, b: G.Block) bool {
        return std.mem.indexOfScalar(G.Block, l.blocks, b) != null;
    }
};

/// The loop whose back edge is `latch` → `header`, if it is one to unroll:
/// innermost, entered by one jump, left only at the header's trip test of a
/// counter that each pass adds one to, with no call, at least one fatal
/// check and its receipts all inside.
fn find(a: A, ix: *const Ix.Index, header: G.Block, latch: G.Block) A.Error!?Loop {
    const g = ix.g;
    const preds = ix.preds(header);
    if (preds.len != 2) return null;
    const pre = if (preds[0] == latch) preds[1] else preds[0];
    if (pre == latch or ix.dominates(header, pre) or g.basic(pre).term.? != .jump) return null;
    const back = g.basic(latch).term.?;
    if (back != .jump or back.jump.to != header) return null;
    const head = g.basic(header);
    const br = switch (head.term.?) {
        .branch => |br| br,
        else => return null,
    };
    const trip = tripTest(g, head, br.cond) orelse return null;

    var members: [max_blocks]G.Block = undefined;
    var count: usize = 1;
    members[0] = header;
    var work: [max_blocks]G.Block = undefined;
    var pending: usize = 0;
    if (latch != header) {
        members[1] = latch;
        count = 2;
        work[0] = latch;
        pending = 1;
    }
    while (pending != 0) {
        pending -= 1;
        for (ix.preds(work[pending])) |p| {
            if (!ix.dominates(header, p)) return null;
            if (std.mem.indexOfScalar(G.Block, members[0..count], p) != null) continue;
            if (count == max_blocks) return null;
            members[count] = p;
            work[pending] = p;
            count += 1;
            pending += 1;
        }
    }
    const inside, const exit = if (contains(members[0..count], br.yes)) .{ br.yes, br.no } else .{ br.no, br.yes };
    if (!contains(members[0..count], inside) or contains(members[0..count], exit)) return null;
    // `counter < bound` holds on the way in.
    const forward: G.Comparison = if (inside == br.yes) .lt else .ge;
    if (trip.op != forward) return null;
    if (ix.def(trip.bound)) |d| if (!ix.dominates(d.block, pre)) return null;
    const counter = g.param(header, trip.counter);
    const next = back.jump.args[trip.counter];
    if ((ix.def(next) orelse return null).block != latch) return null;
    const step = ix.op(next) orelse return null;
    if (step.* != .arithmetic or step.arithmetic.op != .add or step.arithmetic.overflow_at != null) return null;
    const pair = step.arithmetic.operands;
    const one = if (pair[0] == counter) pair[1] else if (pair[1] == counter) pair[0] else return null;
    if (ix.constant(one) != 1) return null;

    std.mem.sort(G.Block, members[0..count], ix, byRank);
    var blocks: [2 * max_blocks]G.Block = undefined;
    @memcpy(blocks[0..count], members[0..count]);
    var total = count;
    var insts: usize = 0;
    // If a completed iteration can take a path with no overflow check,
    // most trips may be cheap already (e.g. counting the primes in a sieve).
    var checks = false;
    for (members[0..count]) |b| {
        const basic = g.basic(b);
        insts += basic.count;
        for (g.insts.items[basic.start..][0..basic.count]) |row| if (!plain(g, row)) return null;
        const term = &basic.term.?;
        if (term.* == .check and overflows(term.check)) {
            checks = checks or ix.dominates(b, latch);
            // A condition that supplies a value to a checked operation can be
            // more costly than the test we remove, even after if-conversion.
            for (term.check.pred.fits.operands) |v| {
                const op = ix.op(v) orelse continue;
                if (op.* == .select and contains(members[0..count], ix.def(v).?.block)) return null;
            }
        }
        var short: [2]G.Block = undefined;
        for (term.successors(&short)) |s| {
            if (contains(members[0..count], s)) {
                // One back edge, and no loop inside.
                if (ix.dominates(s, b) and !(s == header and b == latch)) return null;
                continue;
            }
            if (b == header and s == exit) continue;
            // An end of the body only this block enters: a check's panic, a return.
            const end = g.basic(s);
            if (ix.preds(s).len != 1 or end.term.?.successorAt(0) != null) return null;
            if (total == blocks.len) return null;
            blocks[total] = s;
            total += 1;
            insts += end.count;
            for (g.insts.items[end.start..][0..end.count]) |row| if (!plain(g, row)) return null;
        }
    }
    if (!checks or total > max_blocks or insts > max_insts) return null;
    if (loadedBound(ix, trip.bound)) {
        // A bound sampled from memory isn't a live read. Still, leave a
        // memory-using loop rolled in this shape: no alias proof is needed
        // to exclude reads or writes of the bound's storage.
        for (blocks[0..total]) |b| {
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count]) |row| switch (G.effects(row.op)) {
                .read, .write => return null,
                else => {},
            };
        }
    }
    const loop: Loop = .{
        .header = header,
        .pre = pre,
        .latch = latch,
        .inside = inside,
        .counter = trip.counter,
        .bound = trip.bound,
        .cond = br.cond,
        .taken = inside == br.yes,
        .blocks = try a.dupe(G.Block, blocks[0..total]),
    };
    // A receipt is copied with its check and address, so both are inside or neither is.
    for (g.item_bounds.items) |item| {
        const at = ix.def(item.pointer) orelse return null;
        if (loop.has(item.guard) != loop.has(at.block)) return null;
    }
    return loop;
}

/// See through simple lane forwarding, but don't trace the inputs of
/// computations of a new bound (for example a clamped remaining count).
fn loadedBound(ix: *const Ix.Index, bound: G.Value) bool {
    var value = bound;
    for (0..8) |_| {
        if (ix.op(value)) |op| {
            value = switch (op.*) {
                .load => return true,
                .convert => |v| v,
                .numeric_convert => |c| c.value,
                else => return false,
            };
        } else {
            const def = ix.def(value) orelse return false;
            const preds = ix.preds(def.block);
            if (preds.len != 1) return false;
            const term = ix.g.basic(preds[0]).term.?;
            if (term != .jump) return false;
            value = term.jump.args[n(value) - ix.g.basic(def.block).params.start];
        }
    }
    return true;
}

fn contains(blocks: []const G.Block, b: G.Block) bool {
    return std.mem.indexOfScalar(G.Block, blocks, b) != null;
}

fn byRank(ix: *const Ix.Index, x: G.Block, y: G.Block) bool {
    return ix.rank[n(x)] < ix.rank[n(y)];
}

/// One copy's IDs for the loop's values and blocks; the rest are the main map's.
const Copy = struct {
    main: *R.Map,
    values: []G.Value,
    blocks: []G.Block,

    pub fn value(c: *Copy, v: G.Value) G.Value {
        const out = c.values[n(v)];
        return if (n(out) != unset) out else c.main.value(v);
    }

    pub fn block(c: *Copy, b: G.Block) G.Block {
        const out = c.blocks[n(b)];
        return if (n(out) != unset) out else c.main.block(b);
    }
};

/// The body with its candidate loops unrolled, null if it has none.
pub fn run(a: A, ix: *Ix.Index, unrolled_loops: *u32) A.Error!?G.Graph {
    const g = ix.g;
    var found: [max_loops]Loop = undefined;
    var loops: usize = 0;
    for (ix.rpo) |b| {
        if (loops == max_loops) break;
        const term = g.basic(b).term.?;
        if (term != .jump or !ix.dominates(term.jump.to, b)) continue;
        if (try find(a, ix, term.jump.to, b)) |loop| {
            found[loops] = loop;
            loops += 1;
        }
    }
    if (loops == 0) return null;
    unrolled_loops.* = @intCast(loops);
    const all = found[0..loops];
    var extra: usize = 0;
    for (all) |l| extra += 2 + factor * l.blocks.len;
    var w = try R.Writer.init(a, g, ix.rpo.len + extra, null);
    var copies: [factor]Copy = undefined;
    for (&copies) |*c| {
        c.* = .{
            .main = &w.m,
            .values = try a.alloc(G.Value, g.types.items.len),
            .blocks = try a.alloc(G.Block, g.blocks.items.len),
        };
        @memset(c.blocks, @fromBackingInt(unset));
    }
    // Blocks in their order: before each header, its unrolled loop.
    for (ix.rpo) |b| {
        if (loopAt(all, b)) |l| {
            const head = g.basic(b).params;
            l.main = try w.g.blockWith(g.types.items[head.start..][0..head.len]);
            for (&copies) |*c| for (l.blocks) |lb| {
                const p = g.basic(lb).params;
                c.blocks[n(lb)] = if (lb == b) try w.g.block() else try w.g.blockWith(g.types.items[p.start..][0..p.len]);
            };
            l.rest = try w.g.block();
        }
        try w.addBlock(b, &.{});
    }
    for (ix.rpo) |b| {
        if (loopAt(all, b)) |l| try unrolled(&w, l, &copies);
        if (b != .entry) w.g.begin(w.m.block(b));
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count]) |*row| try w.write(row.result, &row.op);
        if (preheaderOf(all, b)) |l| {
            const bound = w.m.value(l.bound);
            const ty = g.ty(l.bound);
            l.limit = if (ix.constant(l.bound)) |known|
                try w.g.emit(ty, .{ .iconst = (known & ty.int.mask()) -| (factor - 1) })
            else
                try limit(&w.g, bound, ty);
            const args = basic.term.?.jump.args;
            const mapped = try w.g.a.alloc(G.Value, args.len);
            for (mapped, args) |*o, v| o.* = w.m.value(v);
            w.g.end(.{ .jump = .{ .to = l.main, .args = mapped } });
        } else try w.end(basic.term.?, &.{});
    }
    return try w.finish();
}

fn loopAt(loops: []Loop, b: G.Block) ?*Loop {
    for (loops) |*l| if (l.header == b) return l;
    return null;
}

fn preheaderOf(loops: []Loop, b: G.Block) ?*Loop {
    for (loops) |*l| if (l.pre == b) return l;
    return null;
}

/// `bound - (factor - 1)`, or 0 below it: a counter under it has `factor`
/// passes left at least.
fn limit(g: *G.Graph, bound: G.Value, ty: G.Ty) A.Error!G.Value {
    const gap = try g.emit(ty, .{ .iconst = factor - 1 });
    const room = try g.emit(.bool_, .{ .compare = .{ .op = .ge, .operands = .{ bound, gap } } });
    const clamped = try g.emit(ty, .{ .select = .{ .cond = room, .yes = bound, .no = gap } });
    return g.emit(ty, .{ .arithmetic = .{ .op = .sub, .operands = .{ clamped, gap } } });
}

/// The test of the trip count, the copies and the way on to the loop as written.
fn unrolled(w: *R.Writer, l: *const Loop, copies: *[factor]Copy) A.Error!void {
    const g = w.old;
    for (copies) |*c| @memset(c.values, @fromBackingInt(unset));
    const head = g.basic(l.header).params;
    w.g.begin(l.main);
    const counter = w.g.param(l.main, l.counter);
    // On this edge i + k < n for k = 0..3, and i + 4 <= n fits the
    // counter's unsigned type. A copied use of the trip test reads that edge's truth.
    const truth = try w.g.emit(.bool_, .{ .iconst = @intFromBool(l.taken) });
    for (copies) |*c| c.values[n(l.cond)] = truth;
    const more = try w.g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ counter, l.limit } } });
    w.g.end(.{ .branch = .{ .cond = more, .yes = copies[0].blocks[n(l.header)], .no = l.rest } });
    for (0..head.len) |k| copies[0].values[head.start + k] = w.g.param(l.main, k);
    for (copies, 0..) |*c, k| {
        for (l.blocks) |b| {
            const basic = g.basic(b);
            const into = c.blocks[n(b)];
            w.g.begin(into);
            if (b != l.header) for (0..basic.params.len) |p| {
                c.values[basic.params.start + p] = w.g.param(into, p);
            };
            for (g.insts.items[basic.start..][0..basic.count]) |*row| {
                if (b == l.header and row.result == l.cond) continue;
                const out = try w.g.appendMapped(if (row.result) |r| g.ty(r) else null, &row.op, c);
                if (row.result) |r| c.values[n(r)] = out.result.?;
            }
            if (b == l.header) {
                w.g.end(.{ .jump = .{ .to = c.blocks[n(l.inside)] } });
            } else if (b == l.latch) {
                const args = basic.term.?.jump.args;
                if (k + 1 < factor) {
                    const next = &copies[k + 1];
                    for (args, 0..) |v, p| next.values[head.start + p] = c.value(v);
                    w.g.end(.{ .jump = .{ .to = next.blocks[n(l.header)] } });
                } else {
                    const mapped = try w.g.a.alloc(G.Value, args.len);
                    for (mapped, args) |*o, v| o.* = c.value(v);
                    w.g.end(.{ .jump = .{ .to = l.main, .args = mapped } });
                }
            } else w.g.end(try G.mapTerm(basic.term.?, c, w.g.a));
        }
    }
    // Each copy's receipts, with its check and address.
    for (g.item_bounds.items) |item| {
        if (!l.has(item.guard)) continue;
        for (copies) |*c| try w.g.item_bounds.append(w.g.a, G.mapItem(item, c));
    }
    w.g.begin(l.rest);
    const args = try w.g.a.alloc(G.Value, head.len);
    for (args, 0..) |*o, k| o.* = w.g.param(l.main, k);
    w.g.end(.{ .jump = .{ .to = w.m.block(l.header), .args = args } });
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}

const testing = std.testing;
const Verify = @import("../verify.zig");

/// `var total = 0; for i in 0..<n { total += i }`, its counter stepping by
/// `step`, `signed` or not.
fn countedSum(a: A, step: u64, signed: bool) !G.Graph {
    const ty: G.Ty = .{ .int = .{ .bits = 64, .signed = signed } };
    const bound: G.Value = @fromBackingInt(0);
    // The graph keeps its shape's slice, and a pass reads it again: `&.{ty}`, of a runtime `ty`,
    // would point into this frame once it returns.
    var g = try G.Graph.init(a, .{ .params = try a.dupe(G.Ty, &.{ty}), .result = ty });
    const zero = try g.emit(ty, .{ .iconst = 0 });
    const header = try g.blockWith(&.{ ty, ty });
    const body = try g.block();
    const exit = try g.block();
    try g.jumpWith(header, &.{ zero, zero });
    g.begin(header);
    const i = g.param(header, 0);
    const total = g.param(header, 1);
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, bound } } });
    g.end(.{ .branch = .{ .cond = more, .yes = body, .no = exit } });
    g.begin(body);
    const pair: G.Pair = .{ total, i };
    const check = try g.guard(.{ .fits = .{ .op = .add, .operands = pair } }, .{ .file = "sum.kova", .line = 3, .col = 9 });
    const sum = try g.emit(ty, .{ .arithmetic = .{ .op = .add, .operands = pair, .checked_at = check } });
    const by = try g.emit(ty, .{ .iconst = step });
    const next = try g.emit(ty, .{ .arithmetic = .{ .op = .add, .operands = .{ i, by } } });
    try g.jumpWith(header, &.{ next, sum });
    g.begin(exit);
    g.end(.{ .ret = total });
    return g;
}

fn unrollFixture(g: *const G.Graph) !?G.Graph {
    var ix = try Verify.indexed(.init("unroll", "fixture"), g, &.{}, &.{}, 0, 0, 0, 0);
    if (!hasCandidate(g)) return null;
    var loops: u32 = 0;
    const out = try run(g.a, &ix, &loops) orelse return null;
    try testing.expectEqual(1, loops);
    _ = try Verify.indexed(.init("unroll", "fixture"), &out, &.{}, &.{}, 0, 0, 0, 0);
    return out;
}

test "a counted loop that checks runs four iterations a trip test, each with its check" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const g = try countedSum(arena.allocator(), 1, false);
    const out = (try unrollFixture(&g)).?;
    var checks: usize = 0;
    var tests: usize = 0;
    for (out.blocks.items) |b| switch (b.term.?) {
        .check => checks += 1,
        .branch => tests += 1,
        else => {},
    };
    // The copies' checks and the loop's own; the main test and the loop's own.
    try testing.expectEqual(factor + 1, checks);
    try testing.expectEqual(2, tests);
}

test "a counter that steps by more than one, or is signed, keeps its loop" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { u64, bool }{ .{ 2, false }, .{ 1, true } }) |shape| {
        const g = try countedSum(arena.allocator(), shape[0], shape[1]);
        try testing.expectEqual(null, try unrollFixture(&g));
    }
}
