//! The order release selection lays a body's blocks out in, which is the
//! emission order, for every target. It is the graph's order, except
//! that a loop whose header ends in the branch that leaves it is rotated: its
//! other blocks come first, its latch last among them, then the header, then
//! the header's exit. Each iteration then ends in one conditional branch back
//! to the loop's top, not a test at the top and an unconditional jump back to
//! it; entering the loop jumps to the test once. An innermost loop is laid
//! out along its likely path, so that path takes no branch but the one back
//! to its top (`Paths`). And a block that only jumps on is passed through
//! rather than laid out. Nothing is copied: the test keeps its instructions
//! and source line, and every check and effect stays as the graph has it, so
//! only the emitted jumps change (src/design/machine.md, "Code layout").
const std = @import("std");
const G = @import("../core/graph.zig");

const none = std.math.maxInt(u32);

pub const Layout = struct {
    /// The blocks to select, in emission order; the entry first.
    order: []u32,
    /// By block id: where a jump or branch to it goes. A block with no
    /// instructions or parameters that only jumps on, with no arguments, is
    /// passed through and not laid out: it has nothing to emit but a jump,
    /// and no edits, since its jump uses no value.
    forward: []G.Block,
    /// By block id: a straight-line loop's unique jump preheader,
    /// `none` otherwise. Empty if there are no such loops.
    hoist: []const u32 = &.{},
};

/// Lay out the blocks that start a machine block (`starts`, by block id,
/// cleared here for the blocks passed through). A machine block runs through
/// the success blocks of its checks; its successors are the failures of its
/// nonfatal checks and the targets of its last terminator.
pub fn layout(a: std.mem.Allocator, g: *const G.Graph, starts: []bool) !Layout {
    const blocks = g.blocks.items;
    const n = blocks.len;
    // One pass: the blocks that only jump on, the nonfatal checks' failures
    // (an exit's target, which isn't forwarded), and whether an edge goes to a
    // block numbered no higher than its own, which every cycle has.
    const forward = try a.alloc(G.Block, n);
    const exit = try a.alloc(bool, n);
    @memset(exit, false);
    var jumps_on: std.ArrayList(u32) = .empty;
    var cyclic = false;
    for (blocks, forward, 0..) |x, *f, b| {
        f.* = @fromBackingInt(@intCast(b));
        const term = x.term orelse continue;
        switch (term) {
            .jump => |j| {
                cyclic = cyclic or @backingInt(j.to) <= b;
                if (b != 0 and starts[b] and x.count == 0 and x.params.len == 0 and j.args.len == 0) try jumps_on.append(a, @intCast(b));
            },
            .branch => |br| cyclic = cyclic or @backingInt(br.yes) <= b or @backingInt(br.no) <= b,
            .switch_ => |sw| {
                if (cyclic) continue;
                for (sw.targets) |to| if (@backingInt(to) <= b) {
                    cyclic = true;
                    break;
                };
            },
            .check => |c| {
                if (!c.fatal) exit[@backingInt(c.failure)] = true;
                cyclic = cyclic or @backingInt(c.success) <= b or (!c.fatal and @backingInt(c.failure) <= b);
            },
            else => {},
        }
    }
    if (jumps_on.items.len != 0) {
        const passes = struct {
            fn through(bs: []const G.Basic, exits: []const bool, ss: []const bool, b: G.Block) ?G.Block {
                const k = @backingInt(b);
                const x = bs[k];
                if (k == 0 or !ss[k] or exits[k] or x.count != 0 or x.params.len != 0) return null;
                return switch (x.term.?) {
                    .jump => |j| if (j.args.len == 0) j.to else null,
                    else => null,
                };
            }
        }.through;
        // Follow at most a few in a row: a longer chain, or a cycle (`loop {}`), stays.
        for (jumps_on.items) |b| if (!exit[b]) {
            var to = blocks[b].term.?.jump.to;
            for (0..8) |_| to = passes(blocks, exit, starts, to) orelse break;
            if (passes(blocks, exit, starts, to) == null) forward[b] = to;
        };
        for (jumps_on.items) |b| if (@backingInt(forward[b]) != b) {
            starts[b] = false;
        };
    }
    var result: Layout = .{ .order = undefined, .forward = forward };
    result.order = try order(a, g, starts, forward, cyclic, &result.hoist);
    return result;
}

fn order(a: std.mem.Allocator, g: *const G.Graph, starts: []const bool, forward: []const G.Block, cyclic: bool, hoist: *[]const u32) ![]u32 {
    const blocks = g.blocks.items;
    const n = blocks.len;
    var count: usize = 0;
    for (starts) |s| count += @intFromBool(s);
    const out = try a.alloc(u32, count);
    const pos = try a.alloc(u32, n);
    @memset(pos, none);
    count = 0;
    for (starts, 0..) |s, b| if (s) {
        pos[b] = @intCast(count);
        out[count] = @intCast(b);
        count += 1;
    };
    if (!cyclic or count < 2 or !starts[0]) return out;

    // Successors by block id, and each machine block's last terminator.
    const succ_start = try a.alloc(u32, n + 1);
    const last = try a.alloc(u32, n);
    var succ: std.ArrayList(u32) = .empty;
    for (0..n) |b| {
        succ_start[b] = @intCast(succ.items.len);
        if (!starts[b]) continue;
        var at: u32 = @intCast(b);
        while (blocks[at].term.? == .check) {
            const c = blocks[at].term.?.check;
            if (!c.fatal) try addEdge(a, &succ, starts, c.failure);
            at = @backingInt(c.success);
        }
        last[b] = at;
        var short: [2]G.Block = undefined;
        for (blocks[at].term.?.successors(&short)) |to| try addEdge(a, &succ, starts, forward[@backingInt(to)]);
    }
    succ_start[n] = @intCast(succ.items.len);

    // Back edges of a depth-first walk from the entry.
    const state = try a.alloc(u8, n);
    @memset(state, 0);
    const Frame = struct { b: u32, next: u32 };
    var stack: std.ArrayList(Frame) = .empty;
    var back: std.ArrayList([2]u32) = .empty;
    state[0] = 1;
    try stack.append(a, .{ .b = 0, .next = succ_start[0] });
    while (stack.items.len != 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.next == succ_start[top.b + 1]) {
            state[top.b] = 2;
            _ = stack.pop();
            continue;
        }
        const s = succ.items[top.next];
        top.next += 1;
        if (state[s] == 0) {
            state[s] = 1;
            try stack.append(a, .{ .b = s, .next = succ_start[s] });
        } else if (state[s] == 1) try back.append(a, .{ top.b, s });
    }
    if (back.items.len == 0) return out;

    const pred_start = try a.alloc(u32, n + 1);
    @memset(pred_start, 0);
    for (succ.items) |s| pred_start[s + 1] += 1;
    for (1..n + 1) |b| pred_start[b] += pred_start[b - 1];
    const fill = try a.dupe(u32, pred_start[0..n]);
    const preds = try a.alloc(u32, succ.items.len);
    for (0..n) |b| for (succ.items[succ_start[b]..succ_start[b + 1]]) |s| {
        preds[fill[s]] = @intCast(b);
        fill[s] += 1;
    };

    // Reuse the predecessor cursors for each header's hoist point.
    const before = fill;
    var has_preheader = false;
    // Outer loops first: an outer header comes before its inner ones.
    std.mem.sort([2]u32, back.items, pos, struct {
        fn less(p: []const u32, x: [2]u32, y: [2]u32) bool {
            return p[x[1]] < p[y[1]];
        }
    }.less);
    const stamp = try a.alloc(u32, n);
    @memset(stamp, none);
    const is_header = try a.alloc(bool, n);
    @memset(is_header, false);
    for (back.items) |edge| is_header[edge[1]] = true;
    const buffer = try a.alloc(u32, count);
    var work: std.ArrayList(u32) = .empty;
    var paths: ?Paths = null;
    var i: usize = 0;
    while (i < back.items.len) {
        const header = back.items[i][1];
        const first = i;
        while (i < back.items.len and back.items[i][1] == header) i += 1;
        const latches = back.items[first..i];
        before[header] = none;
        var straight = latches.len == 1;
        if (header == 0) continue;
        const term = blocks[last[header]].term.?;

        // The natural loop: what reaches a latch without passing the header.
        stamp[header] = header;
        var lo = pos[header];
        var hi = pos[header];
        work.clearRetainingCapacity();
        for (latches) |edge| if (stamp[edge[0]] != header) {
            stamp[edge[0]] = header;
            try work.append(a, edge[0]);
        };
        const reducible = while (work.pop()) |b| {
            if (b == 0) break false;
            if (blocks[last[b]].term.? != .jump) straight = false;
            lo = @min(lo, pos[b]);
            hi = @max(hi, pos[b]);
            for (preds[pred_start[b]..pred_start[b + 1]]) |p| if (stamp[p] != header) {
                stamp[p] = header;
                try work.append(a, p);
            };
        } else true;
        if (!reducible) continue;

        // One back edge, one way in. A branch into the loop would
        // charge the other arm for work moved before the header.
        const incoming = preds[pred_start[header]..pred_start[header + 1]];
        if (straight and incoming.len == 2) {
            const p = if (incoming[0] == latches[0][0]) incoming[1] else incoming[0];
            if (stamp[p] != header and blocks[last[p]].term.? == .jump) {
                before[header] = p;
                has_preheader = true;
            }
        }

        // Rotated when the header's branch leaves the loop by one side.
        var exit: u32 = none;
        if (term == .branch) {
            const yes = @backingInt(forward[@backingInt(term.branch.yes)]);
            const no = @backingInt(forward[@backingInt(term.branch.no)]);
            if ((stamp[yes] == header) != (stamp[no] == header)) exit = if (stamp[yes] == header) no else yes;
        }
        const span = out[lo .. hi + 1];
        const innermost = for (span) |b| {
            if (b != header and stamp[b] == header and is_header[b]) break false;
        } else true;
        if (innermost) {
            if (paths == null) paths = try .init(a, n);
            const ctx: Loop = .{ .blocks = blocks, .insts = g.insts.items, .forward = forward, .last = last, .pred_start = pred_start, .succ_start = succ_start, .succ = succ.items, .stamp = stamp, .header = header };
            if (try paths.?.arrange(a, ctx, span, pos, exit)) {
                for (span, lo..) |b, p| pos[b] = @intCast(p);
                continue;
            }
        }
        if (exit == none) continue;

        // The latch that falls into the header: the last in the layout,
        // one that jumps rather than branches if there is one.
        var latch: u32 = none;
        for (latches) |edge| {
            const l = edge[0];
            if (l == header) continue;
            const jumps = blocks[last[l]].term.? == .jump;
            if (latch == none) {
                latch = l;
                continue;
            }
            const latch_jumps = blocks[last[latch]].term.? == .jump;
            if ((jumps and !latch_jumps) or (jumps == latch_jumps and pos[l] > pos[latch])) latch = l;
        }
        if (latch == none) continue;

        // Within the loop's span: its other blocks, the latch, the header,
        // the exit, then what else lay in the span, each in its order.
        var k: usize = 0;
        for (span) |b| if (stamp[b] == header and b != header and b != latch) {
            buffer[k] = b;
            k += 1;
        };
        buffer[k] = latch;
        buffer[k + 1] = header;
        k += 2;
        if (pos[exit] >= lo and pos[exit] <= hi) {
            buffer[k] = exit;
            k += 1;
        }
        for (span) |b| if (stamp[b] != header and b != exit) {
            buffer[k] = b;
            k += 1;
        };
        std.debug.assert(k == span.len);
        @memcpy(span, buffer[0..k]);
        for (span, lo..) |b, p| pos[b] = @intCast(p);
    }
    if (!has_preheader) return out;
    // Each block's last stamp names its innermost loop.
    for (stamp) |*h| if (h.* != none) {
        h.* = before[h.*];
    };
    hoist.* = stamp;
    return out;
}

/// One natural loop: its members are the blocks stamped with its header.
const Loop = struct {
    blocks: []const G.Basic,
    insts: []const G.Inst,
    forward: []const G.Block,
    last: []const u32,
    pred_start: []const u32,
    succ_start: []const u32,
    succ: []const u32,
    stamp: []const u32,
    header: u32,

    fn in(l: Loop, b: u32) bool {
        return l.stamp[b] == l.header;
    }

    fn to(l: Loop, b: G.Block) u32 {
        return @backingInt(l.forward[@backingInt(b)]);
    }

    fn successors(l: Loop, b: u32) []const u32 {
        return l.succ[l.succ_start[b]..l.succ_start[b + 1]];
    }
};

/// The likely path through an innermost loop, by the loop's shape alone,
/// much as register assignment weighs its blocks (`liveness.zig`,
/// `blockWeights`): a branch's side that stays in the loop over one that
/// leaves it, a side that doesn't call over one that calls on every way
/// through it, even past a join of its own (Ball and Larus's call heuristic:
/// the path a loop takes on every trip seldom calls), else the `yes` side,
/// the arm written first.
const Paths = struct {
    /// By block id, each stamped with the header of the loop it was set
    /// for: placed in the new order; looked at as a side, which `calls`
    /// then holds the answer of (`sideCalls`).
    placed: []u32,
    side: []u32,
    calls: []bool,
    /// `sideCalls`'s scratch, by block id, each stamped with its query:
    /// the side's own blocks, those reached so far and how often (then
    /// whether each calls on every way), and the own blocks in order.
    inside: []u32,
    seen: []u32,
    count: []u32,
    query: u32 = 0,
    region: std.ArrayList(u32) = .empty,
    hot: std.ArrayList(u32) = .empty,
    rest: std.ArrayList(u32) = .empty,

    fn init(a: std.mem.Allocator, n: usize) !Paths {
        const p: Paths = .{
            .placed = try a.alloc(u32, n),
            .side = try a.alloc(u32, n),
            .calls = try a.alloc(bool, n),
            .inside = try a.alloc(u32, n),
            .seen = try a.alloc(u32, n),
            .count = try a.alloc(u32, n),
        };
        @memset(p.placed, none);
        @memset(p.side, none);
        @memset(p.inside, 0);
        @memset(p.seen, 0);
        return p;
    }

    /// Whether `x`, a side of a two-way branch inside the loop, calls on
    /// every way through it: through the blocks it alone leads to (each of
    /// whose predecessors is one of them, from `x` on), every way calls before
    /// it leaves them, back to the header or to a block the other side reaches
    /// too. So a call after the arms of an `if` inside the side join counts;
    /// one after the side rejoins the other doesn't. An exit isn't a way
    /// through. Looked at only where a branch needs it, once per side; the
    /// loop is innermost, so its blocks short of the header form no cycle.
    fn sideCalls(p: *Paths, a: std.mem.Allocator, l: Loop, x: u32) !bool {
        if (p.side[x] == l.header) return p.calls[x];
        p.query += 1;
        const q = p.query;
        p.region.clearRetainingCapacity();
        try p.region.append(a, x);
        p.inside[x] = q;
        var i: usize = 0;
        while (i < p.region.items.len) : (i += 1) for (l.successors(p.region.items[i])) |t| {
            if (t == l.header or !l.in(t) or p.inside[t] == q) continue;
            if (p.seen[t] != q) {
                p.seen[t] = q;
                p.count[t] = 0;
            }
            p.count[t] += 1;
            if (p.count[t] == l.pred_start[t + 1] - l.pred_start[t]) {
                p.inside[t] = q;
                try p.region.append(a, t);
            }
        };
        // Last to first, so each block's successors inside are known.
        var k = p.region.items.len;
        while (k != 0) {
            k -= 1;
            const b = p.region.items[k];
            p.count[b] = @intFromBool(hasCall(l, b) or for (l.successors(b)) |t| {
                if (t == l.header or (l.in(t) and (p.inside[t] != q or p.count[t] == 0))) break false;
            } else for (l.successors(b)) |t| {
                if (l.in(t)) break true;
            } else false);
        }
        p.side[x] = l.header;
        p.calls[x] = p.count[x] != 0;
        return p.calls[x];
    }

    /// Whether the machine block `b` starts holds a call.
    fn hasCall(l: Loop, b: u32) bool {
        var at = b;
        while (true) {
            const x = l.blocks[at];
            for (l.insts[x.start .. x.start + x.count]) |inst| {
                if (G.effects(inst.op) == .call) return true;
            }
            if (x.term.? != .check) return false;
            at = @backingInt(x.term.?.check.success);
        }
    }

    /// The successor the path through `b` likely takes next, or `none`.
    fn likely(p: *Paths, a: std.mem.Allocator, l: Loop, b: u32) !u32 {
        return switch (l.blocks[l.last[b]].term.?) {
            .jump => |j| l.to(j.to),
            .branch => |br| {
                const yes = l.to(br.yes);
                const no = l.to(br.no);
                if (l.in(yes) != l.in(no)) return if (l.in(yes)) yes else no;
                if (!l.in(yes)) return none;
                if (yes != no and try p.sideCalls(a, l, yes) and !try p.sideCalls(a, l, no)) return no;
                return yes;
            },
            else => none,
        };
    }

    /// Appends the path from `from` through blocks of the loop not placed
    /// yet, short of the header; returns where it was going next.
    fn follow(p: *Paths, a: std.mem.Allocator, l: Loop, from: u32, out: *std.ArrayList(u32)) !u32 {
        var b = from;
        while (true) {
            p.placed[b] = l.header;
            try out.append(a, b);
            const next = try p.likely(a, l, b);
            if (next == none or next == l.header or !l.in(next) or p.placed[next] == l.header) return next;
            b = next;
        }
    }

    /// Lays the loop's span out along its likely path. A rotated loop
    /// (`exit` not `none`): the rest of its blocks, each run along its own
    /// likely path, then the path from the top to the latch, the header, the
    /// exit, then what else lay in the span. False, with `span` unchanged,
    /// when the path from the top doesn't end in a jump or likely branch back
    /// to the header. A loop not rotated keeps its header first: the path
    /// from it, the rest, then what else lay in the span.
    fn arrange(p: *Paths, a: std.mem.Allocator, l: Loop, span: []u32, pos: []const u32, exit: u32) !bool {
        const header = l.header;
        const term = l.blocks[l.last[header]].term.?;
        const top = if (exit == none) header else if (l.to(term.branch.yes) == exit) l.to(term.branch.no) else l.to(term.branch.yes);
        if (exit != none and top == header) return false;
        p.hot.clearRetainingCapacity();
        p.rest.clearRetainingCapacity();
        p.placed[header] = header;
        if (try p.follow(a, l, top, &p.hot) != header and exit != none) return false;
        for (span) |b| if (l.in(b) and p.placed[b] != header) {
            _ = try p.follow(a, l, b, &p.rest);
        };
        var laid = &p.hot;
        if (exit != none) {
            try p.rest.appendSlice(a, p.hot.items);
            try p.rest.append(a, header);
            laid = &p.rest;
        } else try p.hot.appendSlice(a, p.rest.items);
        const lo = pos[span[0]];
        const exit_in = exit != none and pos[exit] >= lo and pos[exit] < lo + span.len;
        if (exit_in) try laid.append(a, exit);
        for (span) |b| if (!l.in(b) and !(exit_in and b == exit)) try laid.append(a, b);
        std.debug.assert(laid.items.len == span.len);
        @memcpy(span, laid.items);
        return true;
    }
};

fn addEdge(a: std.mem.Allocator, succ: *std.ArrayList(u32), starts: []const bool, to: G.Block) !void {
    if (starts[@backingInt(to)]) try succ.append(a, @backingInt(to));
}

test "a header-tested loop is laid out with its test at the bottom" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try G.Graph.init(a, .{ .params = &.{G.word}, .result = null });
    // entry -> head(0); head(i): i < n ? body : done; body -> step; step -> head(i + 1)
    const head = try g.blockWith(&.{G.word});
    const done = try g.block();
    const body = try g.block();
    const step = try g.block();
    const zero = try g.emit(G.word, .{ .iconst = 0 });
    try g.jumpWith(head, &.{zero});
    g.begin(head);
    const i = g.param(head, 0);
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, @fromBackingInt(0) } } });
    g.end(.{ .branch = .{ .cond = more, .yes = body, .no = done } });
    g.begin(done);
    g.end(.{ .ret = null });
    g.begin(body);
    g.end(.{ .jump = .{ .to = step } });
    g.begin(step);
    const one = try g.emit(G.word, .{ .iconst = 1 });
    const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, one } } });
    try g.jumpWith(head, &.{next});
    var starts: [5]bool = @splat(true);
    const l = try layout(a, &g, &starts);
    // `body` only jumps on: a branch to it goes to `step`, and it isn't laid out.
    try std.testing.expectEqual(step, l.forward[@backingInt(body)]);
    try std.testing.expectEqualSlices(u32, &.{ 0, @backingInt(step), @backingInt(head), @backingInt(done) }, l.order);
}

test "nested loops rotate outer first, and a break leaves the inner one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try G.Graph.init(a, .{ .params = &.{ G.word, G.word }, .result = null });
    // outer(i): i < n ? enter : done; enter -> inner(0)
    // inner(j): j < n ? body : next; body: j == i ? next : step (a break)
    // step -> inner(j + 1); next -> outer(i + 1)
    const outer = try g.blockWith(&.{G.word});
    const done = try g.block();
    const enter = try g.block();
    const inner = try g.blockWith(&.{G.word});
    const body = try g.block();
    const step = try g.block();
    const next = try g.block();
    const n: G.Value = @fromBackingInt(0);
    const zero = try g.emit(G.word, .{ .iconst = 0 });
    try g.jumpWith(outer, &.{zero});
    g.begin(outer);
    const i = g.param(outer, 0);
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, n } } });
    g.end(.{ .branch = .{ .cond = more, .yes = enter, .no = done } });
    g.begin(done);
    g.end(.{ .ret = null });
    g.begin(enter);
    const start = try g.emit(G.word, .{ .iconst = 0 });
    try g.jumpWith(inner, &.{start});
    g.begin(inner);
    const j = g.param(inner, 0);
    const again = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ j, n } } });
    g.end(.{ .branch = .{ .cond = again, .yes = body, .no = next } });
    g.begin(body);
    const hit = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ j, i } } });
    g.end(.{ .branch = .{ .cond = hit, .yes = next, .no = step } });
    g.begin(step);
    const one = try g.emit(G.word, .{ .iconst = 1 });
    const step_j = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ j, one } } });
    try g.jumpWith(inner, &.{step_j});
    g.begin(next);
    const step_i = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, one } } });
    try g.jumpWith(outer, &.{step_i});
    var starts: [8]bool = @splat(true);
    const l = try layout(a, &g, &starts);
    // Outer: enter, its inner loop, then next (the latch), outer, done. Inner,
    // within it: body, step (the latch), inner; `next`, its exit, already follows.
    const id = struct {
        fn of(b: G.Block) u32 {
            return @backingInt(b);
        }
    }.of;
    try std.testing.expectEqualSlices(u32, &.{ 0, id(enter), id(body), id(step), id(inner), id(next), id(outer), id(done) }, l.order);
}

test "an innermost loop's likely path falls through to its latch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try G.Graph.init(a, .{ .params = &.{ G.word, G.word }, .result = null });
    // head(i): i < n ? body : done; body: i < k ? ascii : slow (slow calls);
    // ascii, slow -> join(c); join: c < k ? fast : rare; fast, rare -> head
    const head = try g.blockWith(&.{G.word});
    const done = try g.block();
    const body = try g.block();
    const slow = try g.block();
    const ascii = try g.block();
    const join = try g.blockWith(&.{G.word});
    const rare = try g.block();
    const fast = try g.block();
    const n: G.Value = @fromBackingInt(0);
    const k: G.Value = @fromBackingInt(1);
    const zero = try g.emit(G.word, .{ .iconst = 0 });
    try g.jumpWith(head, &.{zero});
    g.begin(head);
    const i = g.param(head, 0);
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, n } } });
    g.end(.{ .branch = .{ .cond = more, .yes = body, .no = done } });
    g.begin(done);
    g.end(.{ .ret = null });
    g.begin(body);
    const small = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, k } } });
    g.end(.{ .branch = .{ .cond = small, .yes = ascii, .no = slow } });
    g.begin(slow);
    const decoded = try g.emit(G.word, .{ .call = .{ .callee = @fromBackingInt(0), .args = &.{i}, .site = null } });
    try g.jumpWith(join, &.{decoded});
    g.begin(ascii);
    try g.jumpWith(join, &.{i});
    g.begin(join);
    const c = g.param(join, 0);
    const common = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ c, k } } });
    g.end(.{ .branch = .{ .cond = common, .yes = fast, .no = rare } });
    g.begin(rare);
    const two = try g.emit(G.word, .{ .iconst = 2 });
    try g.jumpWith(head, &.{try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, two } } })});
    g.begin(fast);
    const one = try g.emit(G.word, .{ .iconst = 1 });
    try g.jumpWith(head, &.{try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, one } } })});
    var starts: [9]bool = @splat(true);
    const l = try layout(a, &g, &starts);
    const id = struct {
        fn of(b: G.Block) u32 {
            return @backingInt(b);
        }
    }.of;
    // The side that calls and the rare latch first, then body, ascii, join,
    // fast, each falling into the next, the header, its exit.
    try std.testing.expectEqualSlices(u32, &.{ 0, id(slow), id(rare), id(body), id(ascii), id(join), id(fast), id(head), id(done) }, l.order);
}

test "a side whose arms join before a call is off the likely path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try G.Graph.init(a, .{ .params = &.{ G.word, G.word }, .result = null });
    // head(i): i < n ? body : done; body: i == k ? arm : step; arm: i < k ?
    // near : far; near, far -> join(c), which calls; join -> step -> head
    const head = try g.blockWith(&.{G.word});
    const done = try g.block();
    const body = try g.block();
    const arm = try g.block();
    const near = try g.block();
    const far = try g.block();
    const join = try g.blockWith(&.{G.word});
    const step = try g.block();
    const n: G.Value = @fromBackingInt(0);
    const k: G.Value = @fromBackingInt(1);
    const zero = try g.emit(G.word, .{ .iconst = 0 });
    try g.jumpWith(head, &.{zero});
    g.begin(head);
    const i = g.param(head, 0);
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, n } } });
    g.end(.{ .branch = .{ .cond = more, .yes = body, .no = done } });
    g.begin(done);
    g.end(.{ .ret = null });
    g.begin(body);
    const line = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ i, k } } });
    g.end(.{ .branch = .{ .cond = line, .yes = arm, .no = step } });
    g.begin(arm);
    const small = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, k } } });
    g.end(.{ .branch = .{ .cond = small, .yes = near, .no = far } });
    g.begin(near);
    try g.jumpWith(join, &.{i});
    g.begin(far);
    try g.jumpWith(join, &.{k});
    g.begin(join);
    _ = try g.emit(G.word, .{ .call = .{ .callee = @fromBackingInt(0), .args = &.{g.param(join, 0)}, .site = null } });
    try g.jumpWith(step, &.{});
    g.begin(step);
    const one = try g.emit(G.word, .{ .iconst = 1 });
    try g.jumpWith(head, &.{try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, one } } })});
    var starts: [9]bool = @splat(true);
    const l = try layout(a, &g, &starts);
    const id = struct {
        fn of(b: G.Block) u32 {
            return @backingInt(b);
        }
    }.of;
    // `arm` calls on every way back, though only after its arms join: the
    // path is body, step, the header; the arm's blocks come first.
    try std.testing.expectEqualSlices(u32, &.{ 0, id(arm), id(near), id(join), id(far), id(body), id(step), id(head), id(done) }, l.order);
}

test "a loop tested inside keeps its header first, then its likely path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try G.Graph.init(a, .{ .params = &.{G.word}, .result = null });
    // head(i): i < n ? slow : work (slow calls); slow -> head(i + 2);
    // work: i == n ? done : head(i + 1)
    const head = try g.blockWith(&.{G.word});
    const slow = try g.block();
    const work = try g.block();
    const done = try g.block();
    const step = try g.block();
    const n: G.Value = @fromBackingInt(0);
    const zero = try g.emit(G.word, .{ .iconst = 0 });
    try g.jumpWith(head, &.{zero});
    g.begin(head);
    const i = g.param(head, 0);
    const small = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, n } } });
    g.end(.{ .branch = .{ .cond = small, .yes = slow, .no = work } });
    g.begin(slow);
    const two = try g.emit(G.word, .{ .call = .{ .callee = @fromBackingInt(0), .args = &.{i}, .site = null } });
    try g.jumpWith(head, &.{try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, two } } })});
    g.begin(work);
    const end = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ i, n } } });
    g.end(.{ .branch = .{ .cond = end, .yes = done, .no = step } });
    g.begin(done);
    g.end(.{ .ret = null });
    g.begin(step);
    const one = try g.emit(G.word, .{ .iconst = 1 });
    try g.jumpWith(head, &.{try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, one } } })});
    var starts: [6]bool = @splat(true);
    const l = try layout(a, &g, &starts);
    const id = struct {
        fn of(b: G.Block) u32 {
            return @backingInt(b);
        }
    }.of;
    try std.testing.expectEqualSlices(u32, &.{ 0, id(head), id(work), id(step), id(slow), id(done) }, l.order);
}

test "an empty endless loop stays laid out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try G.Graph.init(a, .{ .params = &.{}, .result = null });
    const spin = try g.block();
    g.end(.{ .jump = .{ .to = spin } });
    g.begin(spin);
    g.end(.{ .jump = .{ .to = spin } });
    var starts: [2]bool = @splat(true);
    const l = try layout(a, &g, &starts);
    try std.testing.expectEqual(spin, l.forward[@backingInt(spin)]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, l.order);
}
