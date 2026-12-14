//! Control flow and liveness of selected instructions. The allocation checker
//! and the spill report read the successors and loop depths; full allocation
//! reads the live ranges of the values that cross blocks, one segment per block,
//! and their weights, from how often each block runs as its shape suggests.
const std = @import("std");
const G = @import("graph.zig");
const M = @import("mir.zig");
const R = @import("regs.zig");

pub const none = std.math.maxInt(u32);

/// Where to align an innermost loop, in emission order. `skip`: the padding
/// budget of its 16-byte alignment, if it has one. `run_end`: where the
/// straight run an iteration likely takes from `first` back to it ends, if it
/// is short enough to keep inside one cache line, else `none`.
pub const LoopAlign = struct { first: u32, skip: Skip, run_end: u32 = none };
pub const Skip = enum { none, short, full };
const tight_loop_rows = 16;
const max_aligned_loop_rows = 32;

/// Each block's predecessors, by block index: `list[start[k]..start[k + 1]]`.
pub const Preds = struct {
    start: []const u32 = &.{},
    list: []const u32 = &.{},

    pub fn of(p: Preds, k: usize) []const u32 {
        return p.list[p.start[k]..p.start[k + 1]];
    }
};

/// Blocks in instruction order; every per-block array is by this index.
pub const Cfg = struct {
    ids: []G.Block,
    /// By block id: its index, or `none` for a block without instructions.
    index: []u32,
    first: []u32,
    end: []u32,
    /// Block k's successors are `succ[succ_start[k]..succ_start[k + 1]]`: the
    /// failure blocks of its exits (`exit_at` holds each exit's instruction),
    /// then from `term_start[k]` its terminator's targets.
    succ_start: []u32,
    term_start: []u32,
    succ: []u32,
    exit_at: []u32,
    /// Postorder from the entry (`order`), once liveness has walked it.
    post: []const u32 = &.{},

    pub fn init(a: std.mem.Allocator, m: *const M.Func) !Cfg {
        const index = try a.alloc(u32, m.blocks.len);
        @memset(index, none);
        var ids: std.ArrayList(G.Block) = .empty;
        var first: std.ArrayList(u32) = .empty;
        for (m.insts.items, 0..) |i, at| {
            if (at != 0 and m.insts.items[at - 1].block == i.block) continue;
            index[@backingInt(i.block)] = @intCast(ids.items.len);
            try ids.append(a, i.block);
            try first.append(a, @intCast(at));
        }
        const n = ids.items.len;
        const end = try a.alloc(u32, n);
        for (end, 0..) |*e, k| e.* = if (k + 1 < n) first.items[k + 1] else @intCast(m.insts.items.len);
        var c: Cfg = .{
            .ids = ids.items,
            .index = index,
            .first = first.items,
            .end = end,
            .succ_start = try a.alloc(u32, n + 1),
            .term_start = try a.alloc(u32, n),
            .succ = &.{},
            .exit_at = &.{},
        };
        var succ: std.ArrayList(u32) = .empty;
        var exit_at: std.ArrayList(u32) = .empty;
        for (0..n) |k| {
            c.succ_start[k] = @intCast(succ.items.len);
            for (c.first[k]..c.end[k]) |at| if (M.exitTarget(m.insts.items[at].op)) |f| {
                try succ.append(a, index[@backingInt(f)]);
                try exit_at.append(a, @intCast(at));
            };
            c.term_start[k] = @intCast(succ.items.len);
            switch (m.insts.items[c.end[k] - 1].op) {
                .jump => |t| try succ.append(a, index[@backingInt(t)]),
                .branch => |b| try succ.appendSlice(a, &.{ index[@backingInt(b.yes)], index[@backingInt(b.no)] }),
                .switch_ => |sw| {
                    for (sw.cases) |c_| try succ.append(a, index[@backingInt(c_.to)]);
                    try succ.append(a, index[@backingInt(sw.default)]);
                },
                else => {},
            }
            while (exit_at.items.len < succ.items.len) try exit_at.append(a, none);
        }
        c.succ_start[n] = @intCast(succ.items.len);
        for (succ.items) |s| std.debug.assert(s != none);
        c.succ = succ.items;
        c.exit_at = exit_at.items;
        return c;
    }

    pub fn len(c: *const Cfg) usize {
        return c.ids.len;
    }

    pub fn successors(c: *const Cfg, k: usize) []const u32 {
        return c.succ[c.succ_start[k]..c.succ_start[k + 1]];
    }

    pub fn targets(c: *const Cfg, k: usize) []const u32 {
        return c.succ[c.term_start[k]..c.succ_start[k + 1]];
    }

    /// Postorder from the entry (unreachable blocks last) and each block's
    /// loop depth: the natural loops of the depth-first back edges that
    /// contain it. Also collect leaf-loop alignment points when requested.
    /// An irreducible body only gets odd depths and layout hints.
    pub fn order(c: *const Cfg, a: std.mem.Allocator, layout: bool) !struct { post: []u32, depth: []u8, inner_loops: []const LoopAlign, preds: Preds = .{} } {
        const n = c.len();
        const post = try a.alloc(u32, n);
        const depth = try a.alloc(u8, n);
        @memset(depth, 0);
        const state = try a.alloc(u8, n);
        @memset(state, 0);
        const Frame = struct { k: u32, next: u32 };
        var stack: std.ArrayList(Frame) = .empty;
        var back: std.ArrayList([2]u32) = .empty;
        var np: usize = 0;
        if (n != 0) {
            state[0] = 1;
            try stack.append(a, .{ .k = 0, .next = c.succ_start[0] });
        }
        while (stack.items.len != 0) {
            const top = &stack.items[stack.items.len - 1];
            if (top.next < c.succ_start[top.k + 1]) {
                const s = c.succ[top.next];
                top.next += 1;
                if (state[s] == 0) {
                    state[s] = 1;
                    try stack.append(a, .{ .k = s, .next = c.succ_start[s] });
                } else if (state[s] == 1) try back.append(a, .{ top.k, s });
                continue;
            }
            state[top.k] = 2;
            post[np] = top.k;
            np += 1;
            _ = stack.pop();
        }
        for (state, 0..) |s, k| if (s == 0) {
            post[np] = @intCast(k);
            np += 1;
        };
        // Predecessors, then each header's loop: what reaches a latch without passing the header.
        const pred_start = try a.alloc(u32, n + 1);
        @memset(pred_start, 0);
        for (c.succ) |s| pred_start[s + 1] += 1;
        for (1..n + 1) |k| pred_start[k] += pred_start[k - 1];
        const fill = try a.dupe(u32, pred_start[0..n]);
        const preds = try a.alloc(u32, c.succ.len);
        for (0..n) |k| for (c.successors(k)) |s| {
            preds[fill[s]] = @intCast(k);
            fill[s] += 1;
        };
        if (back.items.len == 0) return .{ .post = post, .depth = depth, .inner_loops = &.{}, .preds = .{ .start = pred_start, .list = preds } };
        std.mem.sort([2]u32, back.items, {}, struct {
            fn less(_: void, x: [2]u32, y: [2]u32) bool {
                return x[1] < y[1];
            }
        }.less);
        const stamp = try a.alloc(u32, n);
        @memset(stamp, none);
        var work: std.ArrayList(u32) = .empty;
        var inner_loops: std.ArrayList(LoopAlign) = .empty;
        if (layout) {
            @memset(state, 0);
            for (back.items) |edge| state[edge[1]] = 1;
        }
        var at: usize = 0;
        while (at < back.items.len) {
            const header = back.items[at][1];
            stamp[header] = header;
            depth[header] +|= 1;
            while (at < back.items.len and back.items[at][1] == header) : (at += 1) {
                const latch = back.items[at][0];
                if (stamp[latch] == header) continue;
                stamp[latch] = header;
                depth[latch] +|= 1;
                try work.append(a, latch);
            }
            var rows = c.end[header] - c.first[header];
            var innermost = layout and header != 0;
            var leaf = innermost and rows <= max_aligned_loop_rows;
            var members: [max_aligned_loop_rows]u32 = undefined;
            var nm: usize = 0;
            while (work.pop()) |k| {
                innermost = innermost and state[k] == 0;
                if (leaf) {
                    rows += c.end[k] - c.first[k];
                    leaf = innermost and rows <= max_aligned_loop_rows;
                    if (leaf) {
                        members[nm] = k;
                        nm += 1;
                    }
                }
                for (preds[pred_start[k]..pred_start[k + 1]]) |p| {
                    if (stamp[p] == header) continue;
                    stamp[p] = header;
                    depth[p] +|= 1;
                    try work.append(a, p);
                }
            }
            if (!innermost) continue;
            var entry: LoopAlign = .{ .first = none, .skip = .none };
            if (leaf) leaf: {
                const tight = rows <= tight_loop_rows;
                const falls_through = c.hasFallthrough(header);
                const target = if (!falls_through or (tight and stamp[header - 1] != header))
                    header
                else
                    c.branchOnlyBody(header, stamp) orelse break :leaf;
                // A branch-only body can use the full skip when it always comes
                // back to the guard: it pays no executed padding and cannot exit
                // after the first probe down an early return or break path.
                const full_skip = tight or (target != header and c.onlyGuardExit(header, stamp, members[0..nm]));
                entry = .{ .first = c.first[target], .skip = if (full_skip) .full else .short };
            }
            // A loop of any size may run a short straight path each iteration.
            // Where it has one, that path's top is the one aligned: the
            // 16-byte rule's target is that top or nothing.
            if (c.straightRun(header, stamp)) |run| if (c.end[run[1]] - c.first[run[0]] <= max_aligned_loop_rows) {
                if (entry.first != c.first[run[0]]) entry = .{ .first = c.first[run[0]], .skip = .none };
                entry.run_end = c.end[run[1]];
            };
            if (entry.first != none) try inner_loops.append(a, entry);
        }
        std.mem.sort(LoopAlign, inner_loops.items, {}, struct {
            fn less(_: void, x: LoopAlign, y: LoopAlign) bool {
                return x.first < y.first;
            }
        }.less);
        return .{ .post = post, .depth = depth, .inner_loops = inner_loops.items, .preds = .{ .start = pred_start, .list = preds } };
    }

    /// The straight run an iteration of an innermost loop likely takes as
    /// release layout lays it out (`block_order.zig`): its top and its last
    /// block, each block between falling into the next and the last one
    /// branching back to the top. A rotated loop's run ends in its header, a
    /// loop tested inside starts with it.
    fn straightRun(c: *const Cfg, header: u32, stamp: []const u32) ?[2]u32 {
        var top = header;
        for (c.targets(header)) |to| if (to < header and stamp[to] == header) {
            top = to;
        };
        var k = top;
        while (true) : (k += 1) {
            if (k != top and (stamp[k] != header or !c.hasFallthrough(k))) return null;
            if (std.mem.indexOfScalar(u32, c.targets(k), top) != null) return if (k >= header or top == header) .{ top, k } else null;
            if (k + 1 == c.len()) return null;
        }
    }

    fn onlyGuardExit(c: *const Cfg, header: u32, stamp: []const u32, members: []const u32) bool {
        for (members) |k| for (c.targets(k)) |to| {
            if (stamp[to] != header) return false;
        };
        return true;
    }

    fn hasFallthrough(c: *const Cfg, block: u32) bool {
        return block != 0 and std.mem.indexOfScalar(u32, c.targets(block - 1), block) != null;
    }

    // On every continuing iteration, a loop guard's only in-loop successor
    // runs. Prefer this entry if it is reached by branches alone: no NOPs
    // execute on entry, and the repeated body starts at the aligned address.
    fn branchOnlyBody(c: *const Cfg, header: u32, stamp: []const u32) ?u32 {
        var body: ?u32 = null;
        for (c.targets(header)) |to| {
            if (stamp[to] != header) continue;
            if (body != null or to == header or to == 0 or c.hasFallthrough(to)) return null;
            body = to;
        }
        return body;
    }
};

test "layout keeps leaf loops, using the branch target of a rotated loop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Entry 0 -> outer 1, whose body is loop 2..3. Its latch 4 loops to 1.
    // At the outer exit, 7 is the header of loop 6..7, but 6 falls through
    // to 7 on every iteration. Use the backward branch target 6 instead.
    const cfg: Cfg = .{
        .ids = try a.alloc(G.Block, 9),
        .index = &.{},
        .first = try a.dupe(u32, &.{ 0, 1, 2, 4, 7, 8, 9, 10, 11 }),
        .end = try a.dupe(u32, &.{ 1, 2, 4, 7, 8, 9, 10, 11, 12 }),
        .succ_start = try a.dupe(u32, &.{ 0, 1, 3, 5, 6, 7, 8, 9, 11, 11 }),
        .term_start = try a.dupe(u32, &.{ 0, 1, 3, 5, 6, 7, 8, 9, 11 }),
        .succ = try a.dupe(u32, &.{ 1, 2, 5, 3, 4, 2, 1, 7, 7, 6, 8 }),
        .exit_at = &.{},
    };
    const shape = try cfg.order(a, true);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 2, 1, 0, 1, 1, 0 }, shape.depth);
    // The inner loop's exit 4 runs on every outer trip: though it calls, not a side.
    const calls = [_]bool{ false, false, false, false, true, false, false, false, false };
    const loops = try a.alloc(u64, shape.depth.len);
    for (loops, shape.depth) |*w, d| w.* = loopWeight(d);
    try std.testing.expectEqualSlices(u64, loops, try blockWeights(a, &cfg, shape.depth, shape.preds, shape.post, &calls));
    try std.testing.expectEqualSlices(LoopAlign, &.{
        .{ .first = 2, .skip = .full, .run_end = 7 },
        .{ .first = 9, .skip = .full, .run_end = 11 },
    }, shape.inner_loops);
}

test "the sides of a branch in a loop weigh half, a side that calls an eighth" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Loop 1..5 with exit 6: 2 branches to 3, back to the header, or to 4,
    // whose one successor 5 goes back too.
    const cfg: Cfg = .{
        .ids = try a.alloc(G.Block, 7),
        .index = &.{},
        .first = try a.dupe(u32, &.{ 0, 1, 2, 3, 4, 5, 6 }),
        .end = try a.dupe(u32, &.{ 1, 2, 3, 4, 5, 6, 7 }),
        .succ_start = try a.dupe(u32, &.{ 0, 1, 3, 5, 6, 7, 8, 8 }),
        .term_start = try a.dupe(u32, &.{ 0, 1, 3, 5, 6, 7, 8 }),
        .succ = try a.dupe(u32, &.{ 1, 2, 6, 3, 4, 1, 5, 1 }),
        .exit_at = &.{},
    };
    const shape = try cfg.order(a, false);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 1, 1, 1, 1, 0 }, shape.depth);
    const out = loopWeight(0);
    const loop = loopWeight(1);
    // 5 calls: its side is the rare one; the loop's test passes all.
    var calls = [_]bool{ false, false, false, false, false, true, false };
    try std.testing.expectEqualSlices(u64, &.{ out, loop, loop, loop - loop / 8, loop / 8, loop / 8, out }, try blockWeights(a, &cfg, shape.depth, shape.preds, shape.post, &calls));
    // Both sides call, or neither: half each.
    calls[3] = true;
    try std.testing.expectEqualSlices(u64, &.{ out, loop, loop, loop / 2, loop / 2, loop / 2, out }, try blockWeights(a, &cfg, shape.depth, shape.preds, shape.post, &calls));
    @memset(&calls, false);
    calls[2] = true;
    try std.testing.expectEqualSlices(u64, &.{ out, loop, loop, loop / 2, loop / 2, loop / 2, out }, try blockWeights(a, &cfg, shape.depth, shape.preds, shape.post, &calls));
}

test "outside loops only a side that calls weighs less" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 0 branches to 1 or to the join 3; 1 jumps to 2, which jumps to 3.
    const cfg: Cfg = .{
        .ids = try a.alloc(G.Block, 4),
        .index = &.{},
        .first = try a.dupe(u32, &.{ 0, 1, 2, 3 }),
        .end = try a.dupe(u32, &.{ 1, 2, 3, 4 }),
        .succ_start = try a.dupe(u32, &.{ 0, 2, 3, 4, 4 }),
        .term_start = try a.dupe(u32, &.{ 0, 2, 3, 4 }),
        .succ = try a.dupe(u32, &.{ 1, 3, 2, 3 }),
        .exit_at = &.{},
    };
    const shape = try cfg.order(a, false);
    const out = loopWeight(0);
    // No call: no share, every block runs once.
    var calls = [_]bool{ false, false, false, false };
    try std.testing.expectEqualSlices(u64, &.{ out, out, out, out }, try blockWeights(a, &cfg, shape.depth, shape.preds, shape.post, &calls));
    // 2 calls: its side, and what it alone reaches, weigh an eighth; the join all.
    calls[2] = true;
    try std.testing.expectEqualSlices(u64, &.{ out, out / 8, out / 8, out }, try blockWeights(a, &cfg, shape.depth, shape.preds, shape.post, &calls));
}

test "layout aligns a larger loop's branch-only body, not its fallthrough guard" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Entry falls through to guard 1. Exit 2 is laid out before body 3,
    // so every iteration reaches 3 by a taken branch over the exit.
    var cfg: Cfg = .{
        .ids = try a.alloc(G.Block, 4),
        .index = &.{},
        .first = try a.dupe(u32, &.{ 0, 1, 5, 6 }),
        .end = try a.dupe(u32, &.{ 1, 5, 6, 25 }),
        .succ_start = try a.dupe(u32, &.{ 0, 1, 3, 3, 4 }),
        .term_start = try a.dupe(u32, &.{ 0, 1, 3, 3 }),
        .succ = try a.dupe(u32, &.{ 1, 3, 2, 1 }),
        .exit_at = &.{},
    };
    const shape = try cfg.order(a, true);
    try std.testing.expectEqualSlices(LoopAlign, &.{.{ .first = 6, .skip = .full }}, shape.inner_loops);

    // An early exit from the body reduces the expected benefit. Keep the
    // body target but bound the skip.
    const repeat_only = cfg.succ;
    cfg.succ = try a.dupe(u32, &.{ 1, 3, 2, 1, 2 });
    cfg.succ_start[4] = 5;
    try std.testing.expectEqualSlices(LoopAlign, &.{.{ .first = 6, .skip = .short }}, (try cfg.order(a, true)).inner_loops);
    cfg.succ = repeat_only;
    cfg.succ_start[4] = 4;

    // If the body is laid out next instead, both the guard and the body
    // have incoming fallthroughs; neither gets 16-byte padding. The guard
    // starts a straight run instead, kept inside a fetch line if it fits.
    cfg.succ[1] = 2;
    cfg.succ[2] = 3;
    cfg.succ_start[3] = 4;
    cfg.term_start[3] = 4;
    cfg.first[3] = 25;
    cfg.end[2] = 25;
    cfg.end[3] = 26;
    try std.testing.expectEqualSlices(LoopAlign, &.{.{ .first = 1, .skip = .none, .run_end = 25 }}, (try cfg.order(a, true)).inner_loops);
}

/// A block's weight: 8 per loop level, up to 20 levels (`opt/promote.zig` too).
pub fn weight(depth: u16) u64 {
    // `@min` with 20 is a `u5`, too narrow for the shift.
    const levels: u6 = @min(depth, 20);
    return @as(u64, 1) << 3 * levels;
}

/// What a block in a loop weighs: 32 per level, as a loop that repeats until
/// one test of each trip leaves it runs about 32 trips (`blockWeights`).
/// Past 11 levels every loop weighs alike.
pub fn loopWeight(depth: u16) u64 {
    const levels: u6 = @intCast(@min(depth, 11));
    return @as(u64, 1) << 5 * levels + 6;
}

/// The block of one predecessor in `b`'s own loop (or outside loops), going up, or `none`.
fn up(depth: []const u8, preds: Preds, b: usize) u32 {
    const from = preds.of(b);
    return if (from.len == 1 and depth[from[0]] == depth[b]) from[0] else none;
}

/// The other side of the branch in its loop that `b` is a side of, or `none`.
fn otherSide(c: *const Cfg, depth: []const u8, preds: Preds, b: usize) u32 {
    const from = up(depth, preds, b);
    if (from == none) return none;
    const to = c.targets(from);
    if (to.len != 2 or to[0] == to[1]) return none;
    const o = if (to[0] == b) to[1] else to[0];
    return if (depth[o] >= depth[b]) o else none;
}

/// Each block's weight, by index: how often it runs, estimated from the
/// shape alone. A loop's header and what follows an inner loop weigh
/// `loopWeight`; another block weighs what its predecessors in the loop
/// pass it: all of a jump's weight, and a share of a branch's. A branch
/// whose other side leaves the loop (its test, an early return) passes it
/// all; between two sides in the loop, a side that calls (`calls`, by
/// block index) takes an eighth when the other doesn't, else each takes
/// half: the path a loop takes on every trip seldom calls, so the side that
/// calls to decode a character past ASCII, or that a scanner takes on a
/// state with work to do, is the rare one. A side calls when, going up from
/// a call through blocks of one predecessor in its loop, it is the first
/// side of such a branch. A block weighs no less than a 32nd of its loop:
/// what it would outside it. Outside loops a block weighs a run of the body
/// unless a calling side's share makes it less: a branch with no side that
/// calls passes all to each side, as nothing tells which side runs.
fn blockWeights(a: std.mem.Allocator, c: *const Cfg, depth: []const u8, preds: Preds, post: []const u32, calls: []const bool) ![]u64 {
    const n = depth.len;
    const w = try a.alloc(u64, n);
    for (w, depth) |*x, d| x.* = loopWeight(d);
    const side = try a.alloc(bool, n);
    @memset(side, false);
    for (calls, 0..) |yes, k| if (yes) {
        var b: u32 = @intCast(k);
        for (0..n) |_| {
            if (otherSide(c, depth, preds, b) != none) {
                side[b] = true;
                break;
            }
            b = up(depth, preds, b);
            if (b == none) break;
        }
    };
    // In reverse postorder every edge but a loop's back edge goes forward.
    const rank = try a.alloc(u32, n);
    for (post, 0..) |k, i| rank[k] = @intCast(n - 1 - i);
    var i = post.len;
    while (i != 0) {
        i -= 1;
        const k = post[i];
        const full = w[k];
        if (preds.of(k).len == 0) continue;
        var sum: u64 = 0;
        for (preds.of(k)) |p| {
            if (rank[p] >= rank[k]) continue;
            if (depth[p] != depth[k]) {
                sum = full;
                break;
            }
            const to = c.targets(p);
            if (to.len != 2) {
                sum +|= w[p];
                continue;
            }
            const o = if (to[0] == k) to[1] else to[0];
            sum +|= if (to[0] == to[1]) w[p] / 2 else if (depth[o] < depth[k]) w[p] else if (side[k] and !side[o]) w[p] / 8 else if (depth[k] == 0 and !side[k]) w[p] else if (side[o] and !side[k]) w[p] - w[p] / 8 else w[p] / 2;
        }
        w[k] = std.math.clamp(sum, full >> 5, full);
    }
    return w;
}

/// Loop depth by block id, for the spill report.
pub fn depths(a: std.mem.Allocator, m: *const M.Func) ![]u8 {
    const c = try Cfg.init(a, m);
    return byId(a, m, &c, (try c.order(a, false)).depth);
}

/// Loop depths by block index (`Cfg.order`) to loop depths by block id.
pub fn byId(a: std.mem.Allocator, m: *const M.Func, c: *const Cfg, depth: []const u8) ![]u8 {
    const out = try a.alloc(u8, m.blocks.len);
    @memset(out, 0);
    for (c.ids, depth) |id, d| out[@backingInt(id)] = d;
    return out;
}

/// A global's range in one block, closed, in positions: instruction i reads
/// at 4i and writes at 4i + 2. A range ends at 4i + 1 at a reused first input
/// (the result may take its register), at 4i + 2 at another read, and at
/// 4i + 3 when it stays live past i (into a successor, or into the failure
/// block of an exit at i).
pub const Segment = struct {
    g: u32,
    start: u32,
    end: u32,

    pub fn lastInst(s: Segment) u32 {
        return s.end / 4;
    }

    /// Live past its last instruction, not only read there.
    pub fn after(s: Segment) bool {
        return s.end % 4 == 3;
    }
};

pub fn readAt(at: usize) u32 {
    return @intCast(4 * at);
}
pub fn writeAt(at: usize) u32 {
    return @intCast(4 * at + 2);
}

pub const Live = struct {
    cfg: Cfg,
    depth: []u8,
    /// By block index: what a use there weighs (`blockWeights`, but a run of
    /// the body anywhere outside loops).
    block_weight: []u64,
    /// By block index: how often a call there runs (`blockWeights`): as
    /// `block_weight`, but outside loops a side that calls weighs less.
    call_weight: []u64,
    preds: Preds,
    inner_loops: []const LoopAlign,
    /// By value: its defining instruction, or `none` for a block parameter.
    def_at: []u32,
    /// By value: its block's index.
    def_block: []u32,
    /// By value: recomputable at each use in another block if not kept.
    remat: []bool,
    /// By value: its global number, or `none` for a value of one block.
    gid: []u32,
    /// By global number, in order of defining block: `def_start[k]..def_start[k + 1]` are block k's.
    globals: []G.Value,
    def_start: []u32,
    weight: []u64,
    words: usize,
    live_in: []u64,
    /// Grouped by block: block k's are `segs[seg_start[k]..seg_start[k + 1]]`.
    segs: []Segment,
    seg_start: []u32,

    pub fn liveIn(l: *const Live, k: usize) []u64 {
        return l.live_in[k * l.words ..][0..l.words];
    }
};

fn has(set: []const u64, g: u32) bool {
    return set[g / 64] & (@as(u64, 1) << @intCast(g % 64)) != 0;
}

fn put(set: []u64, g: u32) void {
    set[g / 64] |= @as(u64, 1) << @intCast(g % 64);
}

/// Whether a use ends where the result starts: the first input of a
/// two-address operation, read nowhere else by it.
pub fn reuseEnd(m: *const M.Func, i: M.Inst, j: usize) bool {
    const uses = m.uses(i);
    if (j != 0 or !M.reusesFirst(m, i.op) or uses[0].fixed != null) return false;
    for (uses[1..]) |u| if (u.value == uses[0].value) return false;
    return true;
}

/// A call: it writes every volatile general register (`volatile_gprs`).
pub fn isCall(volatile_gprs: R.RegSet, i: M.Inst) bool {
    return i.clobbers & volatile_gprs == volatile_gprs;
}

/// By block index: whether it calls.
fn callBlocks(a: std.mem.Allocator, m: *const M.Func, c: *const Cfg) ![]bool {
    const volatile_gprs = m.env.class(.gpr) & m.env.call_clobbers;
    const calls = try a.alloc(bool, c.len());
    for (calls, 0..) |*x, k| x.* = for (m.insts.items[c.first[k]..c.end[k]]) |i| {
        if (isCall(volatile_gprs, i)) break true;
    } else false;
    return calls;
}

/// Liveness of the values that cross blocks, or null past `budget` words
/// of live-in sets.
pub fn analyze(a: std.mem.Allocator, m: *const M.Func, budget: usize) !?Live {
    var c = try Cfg.init(a, m);
    const n = c.len();
    const shape = try c.order(a, m.sanitize == .none);
    c.post = shape.post;
    const values = m.types.items.len;
    const def_at = try a.alloc(u32, values);
    const def_block = try a.alloc(u32, values);
    const remat = try a.alloc(bool, values);
    const gid = try a.alloc(u32, values);
    @memset(def_at, none);
    @memset(def_block, none);
    @memset(remat, false);
    @memset(gid, none);
    for (m.params, 0..) |params, b| for (params.start..params.start + params.len) |v| {
        def_block[v] = c.index[b];
    };
    for (m.insts.items, 0..) |i, at| if (i.dst) |d| {
        const v = @backingInt(d.value);
        def_at[v] = @intCast(at);
        def_block[v] = c.index[@backingInt(i.block)];
        remat[v] = d.fixed == null and switch (i.op) {
            .imm => |bits| if (m.env.wide_constant) |wide| !wide(bits) else true,
            .address => true,
            else => false,
        };
    };
    // A parameter used anywhere is global: each jump writes it.
    const used = try a.alloc(bool, values);
    @memset(used, false);
    for (m.insts.items) |i| for (m.uses(i)) |u| {
        const v = @backingInt(u.value);
        used[v] = true;
        if (def_block[v] != c.index[@backingInt(i.block)] and !remat[v]) gid[v] = 0;
    };
    for (m.params) |params| for (params.start..params.start + params.len) |v| {
        if (used[v]) gid[v] = 0;
    };
    // Only hoisted literals compete for a spare register. An immediate
    // folded at every use has no definition in the selected body.
    for (m.spare_constants) |v| if (def_at[@backingInt(v)] != none) {
        gid[@backingInt(v)] = 0;
    };
    // Number the globals by defining block.
    const def_start = try a.alloc(u32, n + 1);
    @memset(def_start, 0);
    for (gid, def_block) |g, k| if (g != none) {
        def_start[k + 1] += 1;
    };
    for (1..n + 1) |k| def_start[k] += def_start[k - 1];
    const count = def_start[n];
    const words = (count + 63) / 64;
    if (n * words > budget) return null;
    const globals = try a.alloc(G.Value, count);
    const fill = try a.dupe(u32, def_start[0..n]);
    for (gid, def_block, 0..) |*g, k, v| if (g.* != none) {
        g.* = fill[k];
        globals[fill[k]] = @fromBackingInt(@intCast(v));
        fill[k] += 1;
    };
    // Weights: what keeping each in its slot would cost, by block weight: the
    // store after its definition (a parameter's are the jumps'), each use and
    // each argument store, but a parameter passed back to itself, which
    // stays in its slot (`allocate.passesItself`). So a value a scanner
    // reads on every trip outranks those its rare side reads.
    const call_weight = try blockWeights(a, &c, shape.depth, shape.preds, shape.post, try callBlocks(a, m, &c));
    // Uses outside loops weigh a run each, whichever side: the call heuristic
    // ranks calls, but taken for uses it put a dispatch's arms, which all
    // call, below the chain of tests between them (Lox's `execute` lost its
    // result's register to a value its arms pass on).
    var block_weight = call_weight;
    for (shape.depth, call_weight, 0..) |d, cw, k| if (d == 0 and cw != loopWeight(0)) {
        if (block_weight.ptr == call_weight.ptr) block_weight = try a.dupe(u64, call_weight);
        block_weight[k] = loopWeight(0);
    };
    const w = try a.alloc(u64, count);
    for (w, globals) |*x, v| x.* = if (def_at[@backingInt(v)] == none) 0 else block_weight[def_block[@backingInt(v)]];
    const gen = try a.alloc(u64, n * words);
    @memset(gen, 0);
    for (0..n) |k| {
        const bw = block_weight[k];
        for (m.insts.items[c.first[k]..c.end[k]]) |i| {
            const params: G.Range = if (i.op == .jump) m.params[@backingInt(i.op.jump)] else .{ .start = 0, .len = 0 };
            for (m.uses(i), 0..) |u, j| {
                const itself = j < params.len and @backingInt(u.value) == params.start + j;
                if (j < params.len and !itself and gid[params.start + j] != none) w[gid[params.start + j]] +|= bw;
                const g = gid[@backingInt(u.value)];
                if (g == none) continue;
                if (!itself) w[g] +|= bw;
                if (def_block[@backingInt(u.value)] != k) put(gen[k * words ..][0..words], g);
            }
        }
    }
    // Never displace a loop variable for a rematerializable literal.
    for (m.spare_constants) |v| {
        const g = gid[@backingInt(v)];
        if (g != none) w[g] = 0;
    }
    // Live-in sets to a fixed point, in postorder.
    const live_in = try a.alloc(u64, n * words);
    @memset(live_in, 0);
    const out = try a.alloc(u64, words);
    var changed = true;
    while (changed) {
        changed = false;
        for (shape.post) |k| {
            @memset(out, 0);
            for (c.successors(k)) |s| for (out, live_in[s * words ..][0..words]) |*o, x| {
                o.* |= x;
            };
            for (def_start[k]..def_start[k + 1]) |g| out[g / 64] &= ~(@as(u64, 1) << @intCast(g % 64));
            const in = live_in[k * words ..][0..words];
            for (out, gen[k * words ..][0..words], in) |o, x, *y| {
                const next = o | x;
                if (next != y.*) {
                    y.* = next;
                    changed = true;
                }
            }
        }
    }
    // Segments, block by block.
    var segs: std.ArrayList(Segment) = .empty;
    const seg_start = try a.alloc(u32, n + 1);
    const last = try a.alloc(u32, count);
    @memset(last, 0);
    const live_end = try a.alloc(u64, words);
    for (0..n) |k| {
        seg_start[k] = @intCast(segs.items.len);
        @memset(live_end, 0);
        for (c.targets(k)) |s| for (live_end, live_in[s * words ..][0..words]) |*o, x| {
            o.* |= x;
        };
        var exit = c.succ_start[k];
        for (c.first[k]..c.end[k]) |at| {
            const i = m.insts.items[at];
            for (m.uses(i), 0..) |u, j| {
                const g = gid[@backingInt(u.value)];
                if (g == none) continue;
                const pos: u32 = @intCast(4 * at + @as(u32, if (reuseEnd(m, i, j)) 1 else 2));
                last[g] = @max(last[g], pos);
            }
            while (exit < c.term_start[k] and c.exit_at[exit] == at) : (exit += 1) {
                const f = live_in[c.succ[exit] * words ..][0..words];
                for (f, 0..) |word, x| {
                    var bits = word;
                    while (bits != 0) : (bits &= bits - 1) {
                        const g: u32 = @intCast(x * 64 + @ctz(bits));
                        last[g] = @max(last[g], @as(u32, @intCast(4 * at + 3)));
                    }
                }
            }
        }
        const block_start = 4 * c.first[k];
        const block_end = 4 * c.end[k] - 1;
        const in = live_in[k * words ..][0..words];
        // The globals live into the block, then those it defines, each by number.
        for (in, 0..) |word, x| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) {
                const g: u32 = @intCast(x * 64 + @ctz(bits));
                const end = if (has(live_end, g)) block_end else @max(last[g], block_start);
                try segs.append(a, .{ .g = g, .start = block_start, .end = end });
                last[g] = 0;
            }
        }
        for (def_start[k]..def_start[k + 1]) |gi| {
            const g: u32 = @intCast(gi);
            const v = @backingInt(globals[g]);
            const start = if (def_at[v] == none) block_start else writeAt(def_at[v]);
            // A definition is written even where nothing reads it.
            const end = if (has(live_end, g)) block_end else @max(last[g], start);
            try segs.append(a, .{ .g = g, .start = start, .end = end });
            last[g] = 0;
        }
    }
    seg_start[n] = @intCast(segs.items.len);
    return .{
        .cfg = c,
        .depth = shape.depth,
        .block_weight = block_weight,
        .call_weight = call_weight,
        .preds = shape.preds,
        .inner_loops = shape.inner_loops,
        .def_at = def_at,
        .def_block = def_block,
        .remat = remat,
        .gid = gid,
        .globals = globals,
        .def_start = def_start,
        .weight = w,
        .words = words,
        .live_in = live_in,
        .segs = segs.items,
        .seg_start = seg_start,
    };
}
