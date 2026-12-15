//! Write a pass's output: a new graph from the input and the edits the pass
//! decided on it. Blocks are created first, in reverse postorder of the
//! reachable ones with their final parameters, then filled with instructions
//! whose operands go through an old → new value map. Slots and item-bounds
//! receipts are carried over with remapped IDs.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const A = std.mem.Allocator;

/// What becomes of one instruction of the input.
pub const Action = union(enum) {
    keep,
    /// Not emitted: unused, or its block is gone.
    drop,
    /// Not emitted: its result is another value of the input, available
    /// wherever this one was used.
    value: G.Value,
    /// Emitted as another operation of the same result type, in input IDs:
    /// the one at this index of the pass's list.
    op: u32,
    /// Convert a u64 fitting in i64 to float via signed conversion.
    signed_float: G.Value,
};

/// The blocks of the output, from the terminators the pass decided.
pub const Layout = struct {
    /// Input blocks reachable through the decided terminators, in reverse postorder.
    rpo: []G.Block,
    /// Per input block: reached through the decided terminators.
    reached: []bool,
    /// Per input block: emitted at the end of its only predecessor, whose
    /// decided terminator is a jump to it.
    merged: []bool,
    merges: u32 = 0,
};

/// `terms` holds the decided terminator of every reachable input block in
/// input IDs; blocks the pass did not reach are null. With `merge`, a block
/// whose only predecessor jumps to it joins that predecessor.
pub fn layout(a: A, terms: []const ?G.Term, merge: bool) A.Error!Layout {
    const count = terms.len;
    const reached = try a.alloc(bool, count);
    @memset(reached, false);
    const post = try a.alloc(G.Block, count);
    const Frame = struct { block: G.Block, next: u32 = 0 };
    const stack = try a.alloc(Frame, count);
    var first = count;
    var depth: usize = 1;
    stack[0] = .{ .block = .entry };
    reached[0] = true;
    while (depth != 0) {
        const frame = &stack[depth - 1];
        if ((&terms[n(frame.block)].?).successorAt(frame.next)) |to| {
            frame.next += 1;
            if (reached[n(to)]) continue;
            reached[n(to)] = true;
            stack[depth] = .{ .block = to };
            depth += 1;
        } else {
            depth -= 1;
            first -= 1;
            post[first] = frame.block;
        }
    }
    var out: Layout = .{ .rpo = post[first..], .reached = reached, .merged = try a.alloc(bool, count) };
    @memset(out.merged, false);
    if (!merge) return out;
    const preds = try a.alloc(u32, count);
    @memset(preds, 0);
    for (out.rpo) |b| (&terms[n(b)].?).eachSuccessor(&CountPreds{ .preds = preds }) catch unreachable;
    for (out.rpo) |b| {
        const term = terms[n(b)].?;
        if (term != .jump) continue;
        const to = term.jump.to;
        if (to != b and to != .entry and preds[n(to)] == 1) {
            out.merged[n(to)] = true;
            out.merges += 1;
        }
    }
    return out;
}

pub const Map = struct {
    values: []G.Value,
    blocks: []G.Block,

    pub fn init(a: A, g: *const G.Graph) A.Error!Map {
        const m: Map = .{ .values = try a.alloc(G.Value, g.types.items.len), .blocks = try a.alloc(G.Block, g.blocks.items.len) };
        @memset(m.values, @fromBackingInt(Ix.unset));
        @memset(m.blocks, @fromBackingInt(Ix.unset));
        return m;
    }

    pub fn value(m: *Map, v: G.Value) G.Value {
        const out = m.values[n(v)];
        std.debug.assert(n(out) != Ix.unset);
        return out;
    }

    pub fn block(m: *Map, b: G.Block) G.Block {
        const out = m.blocks[n(b)];
        std.debug.assert(n(out) != Ix.unset);
        return out;
    }
};

const CountPreds = struct {
    preds: []u32,

    pub fn edge(c: *const CountPreds, to: G.Block) error{}!void {
        c.preds[n(to)] += 1;
    }
};

/// Shared emission: one value/block map for original IDs. A pass can also
/// introduce values (parameters or instructions) in output IDs directly.
pub const Writer = struct {
    g: G.Graph,
    old: *const G.Graph,
    m: Map,
    slots: []G.Slot = &.{},
    discharged_items: []const bool = &.{},

    pub fn init(a: A, old: *const G.Graph, blocks: usize, keep_slots: ?[]const bool) A.Error!Writer {
        var g = try G.Graph.init(a, old.shape);
        try g.types.ensureTotalCapacity(a, old.types.items.len);
        try g.insts.ensureTotalCapacity(a, old.insts.items.len);
        try g.blocks.ensureTotalCapacity(a, blocks);
        g.sanitize = old.sanitize;
        g.trace = old.trace;
        g.checks = old.checks;
        g.compact_copies = old.compact_copies;
        g.layout_types = old.layout_types;
        g.input_homes = old.input_homes;
        var slots: []G.Slot = &.{};
        if (keep_slots) |keep| {
            slots = try a.alloc(G.Slot, keep.len);
            for (keep, old.slots.items, slots) |yes, storage, *out| {
                out.* = @fromBackingInt(Ix.unset);
                if (!yes) continue;
                out.* = @fromBackingInt(@intCast(g.slots.items.len));
                try g.slots.append(a, storage);
            }
        } else try g.slots.appendSlice(a, old.slots.items);
        const m = try Map.init(a, old);
        for (0..old.shape.inputs()) |i| m.values[i] = @fromBackingInt(@intCast(i));
        return .{ .g = g, .old = old, .m = m, .slots = slots };
    }

    pub fn addBlock(w: *Writer, b: G.Block, extra: []const G.Ty) A.Error!void {
        const params = w.old.basic(b).params;
        var types: [G.max_params]G.Ty = undefined;
        @memcpy(types[0..params.len], w.old.types.items[params.start..][0..params.len]);
        @memcpy(types[params.len..][0..extra.len], extra);
        const block = if (b == .entry) .entry else try w.g.blockWith(types[0 .. params.len + extra.len]);
        w.m.blocks[n(b)] = block;
        for (0..params.len) |k| w.m.values[params.start + k] = w.g.param(block, k);
    }

    pub fn write(w: *Writer, result: ?G.Value, old_op: *const G.Op) A.Error!void {
        const row = try w.g.appendMapped(if (result) |r| w.old.ty(r) else null, old_op, &w.m);
        if (w.slots.len != 0) switch (row.op) {
            .slot_addr => |*s| s.* = w.slot(s.*),
            .lifetime => |*l| l.slot = w.slot(l.slot),
            else => {},
        };
        if (result) |r| w.bind(r, row.result.?);
    }

    fn slot(w: *const Writer, old: G.Slot) G.Slot {
        const out = w.slots[n(old)];
        std.debug.assert(n(out) != Ix.unset);
        return out;
    }

    pub fn bind(w: *Writer, old: G.Value, new: G.Value) void {
        w.m.values[n(old)] = new;
    }

    /// `args` are extra parameters' operands, in output IDs, by successor.
    /// Only a jump carries values; other edges with args get private jumps.
    pub fn end(w: *Writer, term: G.Term, args: []const []const G.Value) A.Error!void {
        var out = try G.mapTerm(term, &w.m, w.g.a);
        if (args.len == 0) {
            w.g.end(out);
            return;
        }
        if (out == .jump) {
            const j = &out.jump;
            const all = try w.g.a.alloc(G.Value, j.args.len + args[0].len);
            @memcpy(all[0..j.args.len], j.args);
            @memcpy(all[j.args.len..], args[0]);
            j.args = all;
            w.g.end(out);
            return;
        }
        for (args, 0..) |values, k| {
            if (values.len == 0) continue;
            const to = switch (out) {
                .branch => |*br| if (k == 0) &br.yes else &br.no,
                .switch_ => |sw| &@constCast(sw.targets)[k],
                else => unreachable,
            };
            to.* = try w.g.block();
        }
        w.g.end(out);
        var old_short: [2]G.Block = undefined;
        var new_short: [2]G.Block = undefined;
        const old_edges = term.successors(&old_short);
        const new_edges = out.successors(&new_short);
        for (args, old_edges[0..args.len], new_edges[0..args.len]) |values, to, via| {
            if (values.len == 0) continue;
            w.g.begin(via);
            try w.g.jumpWith(w.m.block(to), values);
        }
    }

    pub fn finish(w: *Writer) A.Error!G.Graph {
        for (w.old.item_bounds.items) |item| {
            if (w.discharged_items.len != 0 and w.discharged_items[n(item.guard)]) continue;
            if (n(w.m.values[n(item.pointer)]) == Ix.unset) continue;
            try w.g.item_bounds.append(w.g.a, G.mapItem(item, &w.m));
        }
        return w.g;
    }
};

/// An instruction without operands written at the end of a block that
/// dominates its uses and stays in the output, not where it was.
pub const Moved = struct { inst: u32, to: G.Block };

/// A read of an input home's word at the end of block `at`, which takes the
/// place of the input instruction `result` names (dropped there): `offset`
/// bytes past `home`, the home's address or an address into it that
/// dominates `at`.
pub const PlacedRead = struct { result: G.Value, home: G.Value, offset: u32, at: G.Block };

/// The output graph in `a`. `actions` has one entry per input instruction;
/// `ops` holds the operations they replace instructions with.
pub fn emit(a: A, old: *const G.Graph, terms: []const ?G.Term, lay: Layout, actions: []const Action, ops: []const G.Op, discharged_items: []const bool, moved: []const Moved, reads: []const PlacedRead) A.Error!G.Graph {
    var w = try Writer.init(a, old, lay.rpo.len, null);
    w.discharged_items = discharged_items;
    for (lay.rpo) |b| if (!lay.merged[n(b)]) try w.addBlock(b, &.{});
    for (lay.rpo) |head| {
        if (lay.merged[n(head)]) continue;
        const into = w.m.block(head);
        if (head != .entry) w.g.begin(into);
        var b = head;
        while (true) {
            w.m.blocks[n(b)] = into;
            const basic = old.basic(b);
            for (old.insts.items[basic.start..][0..basic.count], actions[basic.start..][0..basic.count], basic.start..) |*inst, act, i| switch (act) {
                .drop => {},
                .keep => if (!isMoved(moved, i)) try w.write(inst.result, &inst.op),
                // Unset when neither is used.
                .value => |v| w.bind(inst.result.?, w.m.values[n(v)]),
                .op => try w.write(inst.result, &ops[act.op]),
                .signed_float => |v| {
                    const signed = try w.g.emit(.{ .int = .{ .bits = 64, .signed = true } }, .{ .convert = w.m.value(v) });
                    const result = inst.result.?;
                    w.bind(result, try w.g.emit(old.ty(result), .{ .numeric_convert = .{ .value = signed } }));
                },
            };
            for (moved) |mv| if (mv.to == b and actions[mv.inst] != .drop) try w.write(old.insts.items[mv.inst].result, &old.insts.items[mv.inst].op);
            for (reads) |r| if (r.at == b) {
                const home = w.m.value(r.home);
                const pointer = if (r.offset == 0) home else try w.g.emit(.ptr, .{ .ptr_add = .{ home, try w.g.emit(G.word, .{ .iconst = r.offset }) } });
                w.bind(r.result, try w.g.emit(old.ty(r.result), .{ .load = .{ .pointer = pointer } }));
            };
            const term = terms[n(b)].?;
            if (term == .jump and lay.merged[n(term.jump.to)]) {
                const params = old.basic(term.jump.to).params;
                for (term.jump.args, 0..) |arg, k| w.bind(@fromBackingInt(params.start + @as(u32, @intCast(k))), w.m.value(arg));
                b = term.jump.to;
                continue;
            }
            try w.end(term, &.{});
            break;
        }
    }
    return w.finish();
}

fn isMoved(moved: []const Moved, i: usize) bool {
    for (moved) |mv| if (mv.inst == i) return true;
    return false;
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}

test "rebuilding keeps development word-copy selection" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try G.Graph.init(a, .{ .params = &.{}, .result = null });
    g.compact_copies = true;
    g.end(.{ .ret = null });
    const w = try Writer.init(a, &g, 1, null);
    try std.testing.expect(w.g.compactWordCopy(24));
}
