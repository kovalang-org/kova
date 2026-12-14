//! Path leaves: read a snapshot's lanes from its unchanged source, and copy
//! only on the paths that need the copy. The candidate is a whole snapshot
//! copy into a slot nothing else writes. Walk the dominator tree from the
//! copy while the source cannot have changed (no call, possibly overlapping
//! write or lifetime marker since the copy); a read of the slot there reads
//! the source at the same offset instead. The copy moves to the top of the
//! first block of each path that lets the slot's address escape, reads it
//! after a possible change, or leaves the walk (a join or the work bound),
//! or onto the only edge into a loop. Where nothing below that point needs
//! the slot's bytes as a whole, the moved copy can instead load just the
//! lanes read there (lane loads). The source extent is the bytes the copy
//! reads, and each moved read still reads them unchanged. Runs after
//! splicing, so a spliced callee's reads count.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Rebuild = @import("rebuild.zig");
const V = @import("../values.zig");
const ForwardSnapshots = @import("forward_snapshots.zig");
const A = std.mem.Allocator;
const none = Ix.unset;

pub const Counts = struct { copies: u32 = 0, moved: u32 = 0, lanes: u32 = 0 };

pub fn run(a: A, ix: *Ix.Index, resolver: anytype, lane_loads: bool, counts: *Counts) !?G.Graph {
    const private = try ForwardSnapshots.privateSlots(a, ix, resolver);
    const s = try Paths.plan(a, ix, private, resolver, lane_loads);
    if (s.edits == 0) return null;
    counts.copies += s.edits;
    for (s.sinks.items) |sink| {
        if (sink.lanes.len == 0) counts.moved += 1 else counts.lanes += @intCast(sink.lanes.len);
    }
    const g = ix.g;
    var w = try Rebuild.Writer.init(a, g, ix.rpo.len, s.keep);
    for (ix.rpo) |b| try w.addBlock(b, &.{});
    for (ix.rpo) |b| {
        if (b != .entry) w.g.begin(w.m.block(b));
        try s.sinkInto(&w, b);
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count], basic.start..) |row, i| {
            if (row.result) |r| if (!s.kept(r)) continue;
            if (try s.rewrite(&w, row, i)) continue;
            try w.write(row.result, &row.op);
        }
        if (try s.endInto(&w, b, basic.term.?)) continue;
        try w.end(basic.term.?, &.{});
    }
    return try w.finish();
}

const Copy = @FieldType(G.Op, "mem_copy");
const Lane = struct { offset: u32, ty: G.Ty };

const Paths = struct {
    a: A,
    ix: *const Ix.Index,
    /// Frame slots no other pointer reaches.
    private: []const bool,
    /// The hidden result home is fresh caller storage that this body never
    /// hands out, so no other pointer reaches it.
    result: bool = false,
    lane_loads: bool,
    keep: []bool,
    children: []std.ArrayList(G.Block) = &.{},
    /// Per instruction: dropped, a read of the source, or a moved lane.
    actions: []Action,
    sinks: std.ArrayList(Sink) = .empty,
    sunk: []bool,
    /// Per sink, its lanes' values in the output while it is emitted.
    values: []?G.Value = &.{},
    /// Loads whose shape the verifier re-reads keep their address.
    pinned: []const bool = &.{},
    left: usize = max_scan,
    edits: u32 = 0,

    const max_scan = 4096;
    const max_lanes = 8;
    const Action = union(enum) { keep, drop, leaf: struct { source: G.Value, offset: u32 }, lane: struct { sink: u32, lane: u32 } };
    /// The top of `block`, or the edge from it to `to`.
    const Place = struct { block: G.Block, to: ?G.Block = null };
    /// A moved copy, or with lanes only those lanes' loads.
    const Sink = struct { at: Place, copy: Copy, lanes: []const Lane = &.{}, first: u32 = 0 };
    const Candidate = struct { slot: u32, at: u32 = none, block: G.Block = undefined, writes: u8 = 0, ok: bool = true };
    /// A use of a candidate slot's address: its instruction (`none` for a
    /// terminator) and the dominator interval position of its block.
    const Use = struct {
        candidate: u32,
        enter: u32,
        at: u32,
        fn less(_: void, x: Use, y: Use) bool {
            return x.candidate < y.candidate or (x.candidate == y.candidate and x.enter < y.enter);
        }
    };

    fn plan(a: A, ix: *Ix.Index, private: []const bool, resolver: anytype, lane_loads: bool) !Paths {
        const g = ix.g;
        var s: Paths = .{
            .a = a,
            .ix = ix,
            .private = private,
            .lane_loads = lane_loads,
            .keep = try a.alloc(bool, g.slots.items.len),
            .actions = try a.alloc(Action, g.insts.items.len),
            .sunk = try a.alloc(bool, g.blocks.items.len),
        };
        @memset(s.keep, true);
        @memset(s.actions, .keep);
        @memset(s.sunk, false);
        const of = try a.alloc(u32, g.slots.items.len);
        @memset(of, none);
        var candidates: std.ArrayList(Candidate) = .empty;
        // Every write to a slot, and the whole snapshot copy into it.
        for (ix.rpo) |b| {
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count], basic.start..) |row, i| {
                const dest = switch (row.op) {
                    .store => |x| x.pointer,
                    .mem_fill => |x| x.dest,
                    .mem_copy => |x| x.dest,
                    .lifetime => |l| {
                        const c = try s.candidate(&candidates, of, n(l.slot));
                        c.ok = false;
                        continue;
                    },
                    else => continue,
                };
                const slot = ix.slot_root[n(dest)];
                if (slot == none) continue;
                const c = try s.candidate(&candidates, of, slot);
                c.writes +|= 1;
                if (row.op != .mem_copy or !row.op.mem_copy.snapshot) continue;
                const copy = row.op.mem_copy;
                if (ix.op(copy.dest).?.* != .slot_addr or g.slots.items[slot].size != copy.bytes) continue;
                c.at = @intCast(i);
                c.block = b;
            }
        }
        var any = false;
        for (candidates.items) |*c| {
            c.ok = c.ok and c.writes == 1 and c.at != none;
            any = any or c.ok;
        }
        if (!any) return s;
        // A copy of another candidate reads bytes whose own copy may move.
        for (candidates.items) |*c| if (c.ok) {
            const from = ix.slot_root[n(g.insts.items[c.at].op.mem_copy.src)];
            if (from != none and of[from] != none and candidates.items[of[from]].ok) c.ok = false;
        };
        for (g.item_bounds.items) |item| {
            s.reject(&candidates, of, item.pointer);
            if (item.backing == .descriptor) s.reject(&candidates, of, item.backing.descriptor.base);
        }
        // Every use must follow the copy, so the walk below sees it.
        var uses: std.ArrayList(Use) = .empty;
        var visit: Visit = .{ .ix = ix, .of = of, .candidates = candidates.items, .uses = &uses, .a = a };
        for (ix.rpo) |b| {
            visit.in = b;
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count], basic.start..) |row, i| {
                visit.at = @intCast(i);
                if (row.op == .ptr_add and ix.constant(row.op.ptr_add[1]) != null) continue;
                _ = G.mapOp(row.op, &visit, null) catch unreachable;
            }
            visit.at = none;
            _ = G.mapTerm(basic.term.?, &visit, null) catch unreachable;
        }
        if (visit.failed) return error.OutOfMemory;
        std.mem.sortUnstable(Use, uses.items, {}, Use.less);
        s.result = resolver.ownResultHome() and try s.freshResult(resolver);
        s.pinned = try Ix.shapeUses(ix, a);
        s.children = try a.alloc(std.ArrayList(G.Block), g.blocks.items.len);
        @memset(s.children, .empty);
        for (ix.rpo[1..]) |b| try s.children[n(ix.idom[n(b)])].append(a, b);
        var start: usize = 0;
        for (candidates.items, 0..) |c, k| {
            var end = start;
            while (end < uses.items.len and uses.items[end].candidate == k) end += 1;
            defer start = end;
            if (c.ok) try s.place(c, uses.items[start..end]);
        }
        var lanes: usize = 0;
        for (s.sinks.items) |*sink| {
            sink.first = @intCast(lanes);
            lanes += sink.lanes.len;
        }
        s.values = try a.alloc(?G.Value, lanes);
        @memset(s.values, null);
        return s;
    }

    fn candidate(s: *const Paths, list: *std.ArrayList(Candidate), of: []u32, slot: u32) !*Candidate {
        if (of[slot] == none) {
            of[slot] = @intCast(list.items.len);
            try list.append(s.a, .{ .slot = slot });
        }
        return &list.items[of[slot]];
    }

    fn reject(s: *const Paths, list: *std.ArrayList(Candidate), of: []const u32, v: G.Value) void {
        const slot = s.ix.slot_root[n(v)];
        if (slot != none and of[slot] != none) list.items[of[slot]].ok = false;
    }

    const Visit = struct {
        ix: *const Ix.Index,
        of: []const u32,
        candidates: []Candidate,
        uses: *std.ArrayList(Use),
        a: A,
        in: G.Block = .entry,
        at: u32 = 0,
        failed: bool = false,

        pub fn value(v: *Visit, x: G.Value) G.Value {
            const slot = v.ix.slot_root[n(x)];
            if (slot == none or v.of[slot] == none) return x;
            const c = &v.candidates[v.of[slot]];
            if (!c.ok or v.at == c.at) return x;
            if (!v.ix.dominates(c.block, v.in) or (v.in == c.block and v.at < c.at)) {
                c.ok = false;
                return x;
            }
            v.uses.append(v.a, .{ .candidate = v.of[slot], .enter = v.ix.dom[n(v.in)].enter, .at = v.at }) catch {
                v.failed = true;
            };
            return x;
        }

        pub fn block(_: *Visit, b: G.Block) G.Block {
            return b;
        }
    };

    /// The hidden result pointer is input 0. Fresh when every use of an
    /// address based on it is a fixed projection, the address of a load or
    /// write, or the result lane of a direct call with a result home.
    fn freshResult(s: *const Paths, resolver: anytype) !bool {
        const ix = s.ix;
        const g = ix.g;
        const based = try s.a.alloc(bool, g.types.items.len);
        @memset(based, false);
        based[0] = true;
        var check: Based = .{ .based = based };
        for (ix.rpo) |b| {
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count]) |row| {
                switch (row.op) {
                    .ptr_add => |x| if (ix.constant(x[1]) != null) {
                        based[n(row.result.?)] = based[n(x[0])];
                        continue;
                    } else {
                        _ = check.value(x[0]);
                    },
                    .load, .mem_copy, .mem_fill => continue,
                    .store => |x| _ = check.value(x.value),
                    .call => |c| for (c.args, 0..) |arg, lane| {
                        if (lane != 0 or !resolver.resultHome(c.callee)) _ = check.value(arg);
                    },
                    else => _ = G.mapOp(row.op, &check, null) catch unreachable,
                }
                if (check.found) return false;
            }
            _ = G.mapTerm(basic.term.?, &check, null) catch unreachable;
            if (check.found) return false;
        }
        return true;
    }

    const Based = struct {
        based: []const bool,
        found: bool = false,

        pub fn value(c: *Based, v: G.Value) G.Value {
            if (c.based[n(v)]) c.found = true;
            return v;
        }

        pub fn block(_: *Based, b: G.Block) G.Block {
            return b;
        }
    };

    /// Accesses rooted in different slots are apart, and a private slot is
    /// apart from every access not rooted in it.
    fn apart(s: *const Paths, source: G.Value, dest: u32) bool {
        if (dest == none) return false;
        const from = s.ix.slot_root[n(source)];
        return if (from == none) s.private[dest] else from != dest;
    }

    /// Whether a write or marker may change the bytes at `source`.
    fn clobbers(s: *const Paths, source: G.Value, op: G.Op) bool {
        const dest = switch (op) {
            .store => |x| x.pointer,
            .mem_copy => |x| x.dest,
            .mem_fill => |x| x.dest,
            .lifetime => |l| return !s.apart(source, n(l.slot)),
            else => return G.effects(op) == .call,
        };
        if (s.apart(source, s.ix.slot_root[n(dest)])) return false;
        if (!s.result) return true;
        const to = ForwardSnapshots.addressRoot(s.ix, dest) orelse return true;
        const from = ForwardSnapshots.addressRoot(s.ix, source) orelse return true;
        return n(to) != 0 or n(from) == 0;
    }

    fn place(s: *Paths, c: Candidate, uses: []const Use) !void {
        const ix = s.ix;
        const g = ix.g;
        const copy = g.insts.items[c.at].op.mem_copy;
        const slot = c.slot;
        var leaves: std.ArrayList(struct { at: u32, offset: u32 }) = .empty;
        var sinks: std.ArrayList(Place) = .empty;
        var stack: std.ArrayList(G.Block) = .empty;
        try stack.append(s.a, c.block);
        while (stack.pop()) |b| {
            const basic = g.basic(b);
            const start = if (b == c.block) c.at + 1 else basic.start;
            const mark = leaves.items.len;
            var dirty = false;
            var need = basic.start + basic.count - start > s.left;
            if (!need) s.left -= basic.start + basic.count - start;
            for (g.insts.items[start .. basic.start + basic.count], start..) |row, i| {
                if (need) break;
                if (s.read(row, slot)) |offset| {
                    if (dirty) {
                        need = true;
                        break;
                    }
                    try leaves.append(s.a, .{ .at = @intCast(i), .offset = offset });
                } else if (usesSlot(ix, row.op, slot)) {
                    need = true;
                    break;
                }
                if (s.clobbers(copy.src, row.op)) dirty = true;
            }
            if (!need) need = usesSlotTerm(ix, basic.term.?, slot);
            // A child that follows a change needs the copy here if anything
            // below it uses the slot. So does a join, unless every other
            // way into it comes from below it, as into a loop: then the
            // copy goes on the edge from this block; or every way into it
            // comes from this block through blocks that leave the source
            // and the slot alone, as one arm's several keys reach its body:
            // then the copy goes at the join's top.
            const edges = sinks.items.len;
            if (!need) for (s.children[n(b)].items) |child| {
                if (!usedBelow(uses, ix.dom[n(child)])) continue;
                if (dirty) need = true else if (ix.preds(child).len != 1) {
                    if (entered(ix, b, child))
                        try sinks.append(s.a, .{ .block = b, .to = child })
                    else if (s.quietJoin(b, child, copy.src, slot))
                        try sinks.append(s.a, .{ .block = child })
                    else
                        need = true;
                }
            };
            if (need) {
                // At the copy itself the source may differ before it.
                if (b == c.block) return;
                leaves.shrinkRetainingCapacity(mark);
                sinks.shrinkRetainingCapacity(edges);
                try sinks.append(s.a, .{ .block = b });
                continue;
            }
            for (s.children[n(b)].items) |child| {
                if (ix.preds(child).len == 1 and usedBelow(uses, ix.dom[n(child)])) try stack.append(s.a, child);
            }
        }
        s.actions[c.at] = .drop;
        for (leaves.items) |leaf| s.actions[leaf.at] = .{ .leaf = .{ .source = copy.src, .offset = leaf.offset } };
        var whole = false;
        for (sinks.items) |at| {
            const lanes = if (s.lane_loads) try s.lanesBelow(slot, copy, below(uses, ix.dom[n(at.to orelse at.block)])) else null;
            const k: u32 = @intCast(s.sinks.items.len);
            try s.sinks.append(s.a, .{ .at = at, .copy = copy, .lanes = lanes orelse &.{} });
            s.sunk[n(at.block)] = true;
            if (lanes == null) {
                whole = true;
                continue;
            }
            for (below(uses, ix.dom[n(at.to orelse at.block)])) |use| {
                const load = g.insts.items[use.at];
                const lane: Lane = .{ .offset = @intCast(ix.slotOffset(load.op.load.pointer).?), .ty = g.ty(load.result.?) };
                const j = for (lanes.?, 0..) |x, j| {
                    if (x.offset == lane.offset and std.meta.eql(x.ty, lane.ty)) break j;
                } else unreachable;
                s.actions[use.at] = .{ .lane = .{ .sink = k, .lane = @intCast(j) } };
            }
        }
        // Nothing reads the slot's bytes any more: its address and
        // projections go too.
        if (!whole) s.keep[slot] = false;
        s.edits += 1;
    }

    /// The offset of a load from the slot or a whole copy out of it.
    fn read(s: *const Paths, row: G.Inst, slot: u32) ?u32 {
        const pointer = switch (row.op) {
            .load => |l| if (s.pinned[n(row.result.?)]) return null else l.pointer,
            .mem_copy => |x| x.src,
            else => return null,
        };
        if (s.ix.slot_root[n(pointer)] != slot) return null;
        return @intCast(s.ix.slotOffset(pointer) orelse return null);
    }

    /// The lanes the uses below a moved copy read, if they are only loads
    /// that cover at most half of the copy's bytes: denser reads keep one
    /// bulk move rather than many lanes live from that point on.
    fn lanesBelow(s: *const Paths, slot: u32, copy: Copy, uses: []const Use) !?[]const Lane {
        const g = s.ix.g;
        var lanes: std.ArrayList(Lane) = .empty;
        var bytes: u32 = 0;
        for (uses) |use| {
            if (use.at == none) return null;
            const row = g.insts.items[use.at];
            if (row.op != .load or s.read(row, slot) == null) return null;
            const lane: Lane = .{ .offset = s.read(row, slot).?, .ty = g.ty(row.result.?) };
            for (lanes.items) |x| {
                if (x.offset == lane.offset and std.meta.eql(x.ty, lane.ty)) break;
            } else {
                if (lanes.items.len == max_lanes) return null;
                try lanes.append(s.a, lane);
                bytes += lane.ty.bytes();
            }
        }
        if (bytes * 2 > copy.bytes) return null;
        return lanes.items;
    }

    /// The uses in a dominator subtree.
    fn below(uses: []const Use, range: Ix.Interval) []const Use {
        const lo = first(uses, range.enter);
        var hi = lo;
        while (hi < uses.len and uses[hi].enter <= range.leave) hi += 1;
        return uses[lo..hi];
    }

    fn usedBelow(uses: []const Use, range: Ix.Interval) bool {
        const lo = first(uses, range.enter);
        return lo < uses.len and uses[lo].enter <= range.leave;
    }

    /// The first use at or after a dominator interval position.
    fn first(uses: []const Use, enter: u32) usize {
        var lo: usize = 0;
        var hi = uses.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (uses[mid].enter < enter) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// The only way into `child` from outside its subtree is one edge from
    /// `b`, which ends in a jump or a branch.
    fn entered(ix: *const Ix.Index, b: G.Block, child: G.Block) bool {
        switch (ix.g.basic(b).term.?) {
            .jump, .branch => {},
            else => return false,
        }
        var from_b: u32 = 0;
        for (ix.preds(child)) |pred| {
            if (pred == b) from_b += 1 else if (!ix.dominates(child, pred)) return false;
        }
        return from_b == 1;
    }

    /// Every way into `join` comes from `b`, directly or through blocks
    /// below it, each entered only from the one above, whose instructions
    /// and terminators neither change the source nor use the slot.
    fn quietJoin(s: *const Paths, b: G.Block, join: G.Block, source: G.Value, slot: u32) bool {
        const ix = s.ix;
        for (ix.preds(join)) |pred| {
            var x = pred;
            var steps: usize = 0;
            while (x != b) : (steps += 1) {
                if (steps == 8 or !ix.dominates(b, x) or ix.preds(x).len != 1) return false;
                const basic = ix.g.basic(x);
                for (ix.g.insts.items[basic.start..][0..basic.count]) |row| {
                    if (usesSlot(ix, row.op, slot) or s.clobbers(source, row.op)) return false;
                }
                if (usesSlotTerm(ix, basic.term.?, slot)) return false;
                x = ix.preds(x)[0];
            }
        }
        return true;
    }

    fn kept(s: *const Paths, v: G.Value) bool {
        const slot = s.ix.slot_root[n(v)];
        return slot == none or s.keep[slot];
    }

    fn sinkInto(s: *const Paths, w: *Rebuild.Writer, b: G.Block) !void {
        if (!s.sunk[n(b)]) return;
        for (s.sinks.items) |sink| if (sink.at.block == b and sink.at.to == null) try s.emitSink(w, sink);
    }

    /// End `b`, with the copies on its edges; false if it has none.
    fn endInto(s: *const Paths, w: *Rebuild.Writer, b: G.Block, term: G.Term) !bool {
        if (!s.sunk[n(b)]) return false;
        var out = try G.mapTerm(term, &w.m, w.g.a);
        // A branch edge gets one block of its own, filled after this one
        // ends with every copy moved onto that edge.
        var edges: [2]?G.Block = .{ null, null };
        var edged = false;
        for (s.sinks.items) |sink| if (sink.at.block == b) if (sink.at.to) |to| {
            edged = true;
            switch (out) {
                .jump => try s.emitSink(w, sink),
                .branch => |*br| {
                    // `entered` admits only one edge from `b` to `to`.
                    const side: usize = if (term.branch.yes == to) 0 else 1;
                    if (edges[side] == null) edges[side] = try w.g.block();
                    if (side == 0) br.yes = edges[side].? else br.no = edges[side].?;
                },
                else => unreachable,
            }
        };
        if (!edged) return false;
        w.g.end(out);
        if (term != .branch) return true;
        for (edges, [2]G.Block{ term.branch.yes, term.branch.no }) |edge, to| if (edge) |block| {
            w.g.begin(block);
            for (s.sinks.items) |sink| if (sink.at.block == b and sink.at.to == to) try s.emitSink(w, sink);
            w.g.end(.{ .jump = .{ .to = w.m.block(to) } });
        };
        return true;
    }

    fn emitSink(s: *const Paths, w: *Rebuild.Writer, sink: Sink) !void {
        const src = w.m.value(sink.copy.src);
        if (sink.lanes.len == 0) {
            var moved = sink.copy;
            moved.dest = w.m.value(sink.copy.dest);
            moved.src = src;
            return w.g.effect(.{ .mem_copy = moved });
        }
        for (sink.lanes, s.values[sink.first..][0..sink.lanes.len]) |lane, *value| {
            value.* = try V.read(&w.g, lane.ty, try V.itemAddress(&w.g, src, lane.offset));
        }
    }

    /// Emit an edited instruction; false to emit it unchanged.
    fn rewrite(s: *const Paths, w: *Rebuild.Writer, row: G.Inst, i: usize) !bool {
        switch (s.actions[i]) {
            .keep => return false,
            .drop => return true,
            .lane => |lane| {
                w.bind(row.result.?, s.values[s.sinks.items[lane.sink].first + lane.lane].?);
                return true;
            },
            .leaf => |leaf| {
                const at = try V.itemAddress(&w.g, w.m.value(leaf.source), leaf.offset);
                switch (row.op) {
                    .load => w.bind(row.result.?, try V.read(&w.g, w.old.ty(row.result.?), at)),
                    .mem_copy => |c| try w.g.effect(.{ .mem_copy = .{ .dest = w.m.value(c.dest), .src = at, .bytes = c.bytes, .snapshot = c.snapshot } }),
                    else => unreachable,
                }
                return true;
            },
        }
    }
};

const SlotUse = struct {
    ix: *const Ix.Index,
    slot: u32,
    found: bool = false,

    pub fn value(u: *SlotUse, v: G.Value) G.Value {
        if (u.ix.slot_root[n(v)] == u.slot) u.found = true;
        return v;
    }

    pub fn block(_: *SlotUse, b: G.Block) G.Block {
        return b;
    }
};

fn usesSlot(ix: *const Ix.Index, op: G.Op, slot: u32) bool {
    var u: SlotUse = .{ .ix = ix, .slot = slot };
    _ = G.mapOp(op, &u, null) catch unreachable;
    return u.found;
}

fn usesSlotTerm(ix: *const Ix.Index, term: G.Term, slot: u32) bool {
    var u: SlotUse = .{ .ix = ix, .slot = slot };
    _ = G.mapTerm(term, &u, null) catch unreachable;
    return u.found;
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
