//! Narrow a closed wide optional's absent fill to a tag store, or remove
//! it entirely when threading has left no observer at all.
const std = @import("std");
const F = @import("../../facts.zig");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const V = @import("../values.zig");
const Rebuild = @import("rebuild.zig");
const A = std.mem.Allocator;

const Edit = struct { block: G.Block, tag: ?u32 };

pub fn run(a: A, ix: *Ix.Index, count: *u32) A.Error!?G.Graph {
    const g = ix.g;
    const types = g.layout_types orelse return null;
    if (g.slots.items.len == 0) return null;
    var edits: std.ArrayList(Edit) = .empty;
    var walk: ?Walk = null;
    // Bound total proof work even if a large body has many eligible exits.
    var fuel: usize = 8192;
    for (ix.rpo, 1..) |b, stamp| {
        if (fuel == 0) break;
        const block = g.basic(b);
        if (block.count == 0 or block.term.? != .jump) continue;
        const last = g.insts.items[block.start + block.count - 1].op;
        if (last != .mem_fill or ix.constant(last.mem_fill.byte) != 0) continue;
        const fill = last.mem_fill;
        const next = block.term.?.jump.to;
        // The result home is a slot address after grafting, not the callee's
        // hidden result pointer. Refuse projections even at offset zero.
        const dest = ix.op(fill.dest) orelse continue;
        if (dest.* != .slot_addr) continue;
        const slot = n(dest.slot_addr);
        const home = g.slots.items[slot];
        if (home.exposed or home.size != fill.bytes or !V.wideRecordOptional(types, home.stored)) continue;
        const tag = V.layout(types, F.layout(types, home.stored).optional.payload).?.bytes().size;
        try ix.analyse(a);
        if (ix.slot_use[slot] != .closed) continue;
        const miss = tagMiss(ix, next, slot, tag, &fuel);
        if (walk == null) walk = try Walk.init(a, g.blocks.items.len);
        // When the tag branch is gone, there is no distinguished read to
        // keep: the walk must prove all bytes unobserved on every path.
        if (walk.?.safe(ix, slot, miss orelse next, stamp, &fuel)) {
            try edits.append(a, .{ .block = b, .tag = if (miss != null) tag else null });
        }
    }
    if (edits.items.len == 0) return null;
    count.* += @intCast(edits.items.len);
    return try rewrite(a, ix, edits.items);
}

/// The next block reads only this fill's tag, and takes the absent arm.
fn tagMiss(ix: *const Ix.Index, b: G.Block, slot: u32, offset: u32, fuel: *usize) ?G.Block {
    const basic = ix.g.basic(b);
    if (basic.term.? != .branch) return null;
    const tag, const miss = tagTest(ix, b) orelse return null;
    const pointer = ix.op(tag).?.load.pointer;
    if (ix.slot_root[n(pointer)] != slot or ix.slotOffset(pointer) != offset) return null;
    if (basic.count > fuel.*) return null;
    fuel.* -= basic.count;
    for (ix.g.insts.items[basic.start..][0..basic.count]) |inst| {
        if (inst.result == tag) continue;
        if (access(ix, slot, inst.op) != .none) return null;
    }
    return miss;
}

/// Lowering branches on the bool load or on its comparison with false.
fn tagTest(ix: *const Ix.Index, b: G.Block) ?struct { G.Value, G.Block } {
    const br = ix.g.basic(b).term.?.branch;
    var tag = br.cond;
    var miss = br.no;
    const cond = ix.op(tag) orelse return null;
    if (cond.* == .compare) {
        const cmp = cond.compare;
        if (cmp.op != .eq and cmp.op != .ne) return null;
        const x, const y = cmp.operands;
        tag = if (ix.constant(y) == 0) x else if (ix.constant(x) == 0) y else return null;
        if (cmp.op == .eq) miss = br.yes;
    }
    if (ix.def(tag).?.block != b or ix.g.ty(tag) != .bool_) return null;
    const op = ix.op(tag) orelse return null;
    return if (op.* == .load) .{ tag, miss } else null;
}

const Access = enum { none, read, write, overwrite };

fn access(ix: *const Ix.Index, slot: u32, op: G.Op) Access {
    const dest, const bytes = switch (op) {
        .load => |l| return if (ix.slot_root[n(l.pointer)] == slot) .read else .none,
        // Check the source before treating the destination as a kill.
        .mem_copy => |c| if (ix.slot_root[n(c.src)] == slot) return .read else .{ c.dest, c.bytes },
        .mem_fill => |f| .{ f.dest, f.bytes },
        .store => |s| return if (ix.slot_root[n(s.pointer)] == slot) .write else .none,
        // The closed-slot check rules out reads through calls, escaped
        // pointers and address expressions we cannot identify here.
        else => return .none,
    };
    if (ix.slot_root[n(dest)] != slot) return .none;
    return if (bytes == ix.g.slots.items[slot].size and ix.slotOffset(dest) == 0) .overwrite else .write;
}

const Walk = struct {
    seen: []usize,
    queue: []G.Block,

    fn init(a: A, blocks: usize) A.Error!Walk {
        const seen = try a.alloc(usize, blocks);
        @memset(seen, 0);
        return .{ .seen = seen, .queue = try a.alloc(G.Block, blocks) };
    }

    /// Visit every path from the miss edge until a whole overwrite or exit.
    /// A later narrowed fill is also a valid stopping point: its own proof
    /// takes over there, and until then this walk permits no reads at all.
    fn safe(w: *Walk, ix: *const Ix.Index, slot: u32, miss: G.Block, stamp: usize, fuel: *usize) bool {
        w.seen[n(miss)] = stamp;
        w.queue[0] = miss;
        var len: usize = 1;
        var head: usize = 0;
        next: while (head < len) : (head += 1) {
            const block = ix.g.basic(w.queue[head]);
            if (block.count >= fuel.*) return false;
            fuel.* -= block.count + 1;
            for (ix.g.insts.items[block.start..][0..block.count]) |inst| switch (access(ix, slot, inst.op)) {
                .read => return false,
                .overwrite => continue :next,
                .none, .write => {},
            };
            var buf: [2]G.Block = undefined;
            for (Ix.successors(block.term.?, &buf)) |to| {
                if (w.seen[n(to)] == stamp) continue;
                w.seen[n(to)] = stamp;
                w.queue[len] = to;
                len += 1;
            }
        }
        return true;
    }
};

fn rewrite(a: A, ix: *const Ix.Index, edits: []const Edit) A.Error!G.Graph {
    var w = try Rebuild.Writer.init(a, ix.g, ix.rpo.len, null);
    for (ix.rpo) |b| try w.addBlock(b, &.{});
    var next: usize = 0;
    for (ix.rpo) |b| {
        if (b != .entry) w.g.begin(w.m.block(b));
        const block = ix.g.basic(b);
        var insts = ix.g.insts.items[block.start..][0..block.count];
        const edit = next < edits.len and edits[next].block == b;
        if (edit) insts = insts[0 .. insts.len - 1];
        for (insts) |*inst| try w.write(inst.result, &inst.op);
        if (edit) {
            if (edits[next].tag) |offset| {
                const fill = ix.g.insts.items[block.start + block.count - 1].op.mem_fill;
                const tag = try V.itemAddress(&w.g, w.m.value(fill.dest), offset);
                try V.write(&w.g, tag, try w.g.emit(.bool_, .{ .iconst = 0 }));
            }
            next += 1;
        }
        try w.end(block.term.?, .{ &.{}, &.{} });
    }
    return w.finish();
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
