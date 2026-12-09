//! The order release selection lays a body's blocks out in, which is the
//! emission order, for every target. It is the graph's order, except
//! that a loop whose header ends in the branch that leaves it is rotated: its
//! other blocks come first, its latch last among them, then the header, then
//! the header's exit. Each iteration then ends in one conditional branch back
//! to the loop's top, not a test at the top and an unconditional jump back to
//! it; entering the loop jumps to the test once. And a block that only jumps
//! on is passed through rather than laid out. Nothing is copied: the test
//! keeps its instructions and source line, and every check and effect stays
//! as the graph has it, so only the emitted jumps change (src/design/machine.md,
//! "Code layout").
const std = @import("std");
const G = @import("graph.zig");

const none = std.math.maxInt(u32);

pub const Layout = struct {
    /// The blocks to select, in emission order; the entry first.
    order: []u32,
    /// By block id: where a jump or branch to it goes. A block with no
    /// instructions or parameters that only jumps on, with no arguments, is
    /// passed through and not laid out: it has nothing to emit but a jump,
    /// and no edits, since its jump uses no value.
    forward: []G.Block,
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
    return .{ .order = try order(a, g, starts, forward, cyclic), .forward = forward };
}

fn order(a: std.mem.Allocator, g: *const G.Graph, starts: []const bool, forward: []const G.Block, cyclic: bool) ![]u32 {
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
    if (!cyclic or count < 3 or !starts[0]) return out;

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
        switch (blocks[at].term.?) {
            .jump => |j| try addEdge(a, &succ, starts, forward[@backingInt(j.to)]),
            .branch => |br| for ([_]G.Block{ br.yes, br.no }) |to| try addEdge(a, &succ, starts, forward[@backingInt(to)]),
            else => {},
        }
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

    // Outer loops first: an outer header comes before its inner ones.
    std.mem.sort([2]u32, back.items, pos, struct {
        fn less(p: []const u32, x: [2]u32, y: [2]u32) bool {
            return p[x[1]] < p[y[1]];
        }
    }.less);
    const stamp = try a.alloc(u32, n);
    @memset(stamp, none);
    const buffer = try a.alloc(u32, count);
    var work: std.ArrayList(u32) = .empty;
    var i: usize = 0;
    while (i < back.items.len) {
        const header = back.items[i][1];
        const first = i;
        while (i < back.items.len and back.items[i][1] == header) i += 1;
        const latches = back.items[first..i];
        if (header == 0) continue;
        const term = blocks[last[header]].term.?;
        if (term != .branch) continue;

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
            lo = @min(lo, pos[b]);
            hi = @max(hi, pos[b]);
            for (preds[pred_start[b]..pred_start[b + 1]]) |p| if (stamp[p] != header) {
                stamp[p] = header;
                try work.append(a, p);
            };
        } else true;
        if (!reducible) continue;

        const yes = @backingInt(forward[@backingInt(term.branch.yes)]);
        const no = @backingInt(forward[@backingInt(term.branch.no)]);
        if ((stamp[yes] == header) == (stamp[no] == header)) continue;
        const exit = if (stamp[yes] == header) no else yes;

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
        const span = out[lo .. hi + 1];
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
    return out;
}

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
