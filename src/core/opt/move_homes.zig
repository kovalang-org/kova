//! Move a home: a whole copy out of a frame slot that nothing reaches again
//! makes the copy's destination that slot's storage, as a value moved through
//! a local (a `try` result bound, then passed as an owned argument) keeps the
//! bytes its call wrote.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const CallAccess = @import("access.zig");
const A = std.mem.Allocator;
const none = Ix.unset;

pub fn hasCandidate(g: *const G.Graph) bool {
    if (g.slots.items.len < 2 or g.sanitize != .none) return false;
    for (g.insts.items) |inst| if (inst.op == .mem_copy) return true;
    return false;
}

/// One instruction or terminator (`at` past the block's last instruction)
/// naming an address rooted in a slot. `def` counts the bytes it writes
/// from the slot's start before reading any: a whole copy or fill.
const Use = struct { block: G.Block, at: u32, def: u32 = 0, next: u32 = none };

const Kind = enum { access, call, escape };

const Slot = struct {
    head: u32 = none,
    tail: u32 = none,
    /// The slot this one is now part of, at the same offset.
    into: u32 = none,
    /// Its address is a value: stored, joined, compared or passed where the
    /// callee may keep it or hand back a view of it. Nothing that follows
    /// the use list sees every access then.
    escapes: bool = false,
    /// Passed to a call that may write it or keep a view for its result. A
    /// destination may be (its uses all follow the copy); a source may not.
    called: bool = false,
    /// A copy out of it was moved, or it was moved into another: its
    /// lifetime markers no longer bound its uses.
    merged: bool = false,
    /// A bounds receipt is rooted in it, which the verifier checks against
    /// its own stored layout.
    receipts: bool = false,
};

const Plan = struct {
    a: A,
    g: *const G.Graph,
    ix: *const Ix.Index,
    slots: []Slot,
    uses: std.ArrayList(Use) = .empty,
    /// Copies the move deletes, by instruction row.
    moved: std.DynamicBitSetUnmanaged,
    /// Per block: the first of its events, valid where `seen` holds the
    /// walk's stamp, and the walk's visits before and after the source is
    /// written again.
    first: []u32,
    seen: []u32,
    clean_seen: []u32,
    redefined_seen: []u32,
    stamp: u32 = 0,
    events: std.ArrayList(Event) = .empty,
    stack: std.ArrayList(struct { block: G.Block, from: u32, redefined: bool }) = .empty,
    fuel: usize,

    fn find(p: *const Plan, id: u32) u32 {
        var s = id;
        while (p.slots[s].into != none) s = p.slots[s].into;
        return s;
    }

    fn note(p: *Plan, v: G.Value, b: G.Block, at: u32, kind: Kind) A.Error!void {
        return p.noteDef(v, b, at, kind, 0);
    }

    fn noteDef(p: *Plan, v: G.Value, b: G.Block, at: u32, kind: Kind, bytes: u32) A.Error!void {
        const id = p.ix.slot_root[n(v)];
        if (id == none) return;
        const s = &p.slots[id];
        switch (kind) {
            .access => {},
            .call => s.called = true,
            .escape => s.escapes = true,
        }
        const next: u32 = @intCast(p.uses.items.len);
        const def = if (bytes != 0 and p.ix.slotOffset(v) == 0) bytes else 0;
        try p.uses.append(p.a, .{ .block = b, .at = at, .def = def });
        if (s.tail == none) s.head = next else p.uses.items[s.tail].next = next;
        s.tail = next;
    }

    fn collect(p: *Plan, resolver: anytype) A.Error!void {
        const g = p.g;
        for (p.ix.rpo) |b| {
            const block = g.basic(b);
            for (g.insts.items[block.start..][0..block.count], 0..) |inst, i| {
                const at: u32 = @intCast(i);
                switch (inst.op) {
                    .ptr_add => |add| if (p.ix.constant(add[1]) == null) try p.note(add[0], b, at, .escape),
                    .load => |l| try p.note(l.pointer, b, at, .access),
                    .store => |s| {
                        try p.note(s.pointer, b, at, .access);
                        try p.note(s.value, b, at, .escape);
                    },
                    .mem_copy => |c| {
                        // A copy within one slot reads what it writes: no def.
                        const within = p.ix.slot_root[n(c.dest)] == p.ix.slot_root[n(c.src)];
                        try p.noteDef(c.dest, b, at, .access, if (within) 0 else c.bytes);
                        try p.note(c.src, b, at, .access);
                    },
                    .mem_fill => |f| try p.noteDef(f.dest, b, at, .access, f.bytes),
                    .call => |c| {
                        // A result home and a read-only lane are used for
                        // the call alone: neither is kept nor handed back.
                        const access = resolver.access(c.callee);
                        for (c.args, 0..) |arg, k| {
                            const home = k == 0 and resolver.resultHome(c.callee);
                            try p.note(arg, b, at, if (home or access.freeArg(k)) .access else .call);
                        }
                    },
                    else => {
                        var visit: Visit = .{ .p = p, .b = b, .at = at };
                        _ = try G.mapOp(inst.op, &visit, null);
                        if (visit.failed) |e| return e;
                    },
                }
            }
            var visit: Visit = .{ .p = p, .b = b, .at = block.count };
            _ = try G.mapTerm(block.term.?, &visit, null);
            if (visit.failed) |e| return e;
        }
        for (g.item_bounds.items) |item| {
            p.receipt(item.pointer);
            if (item.backing == .descriptor) p.receipt(item.backing.descriptor.base);
        }
    }

    /// Mark the slot a receipt's address is in: an item of an inline array
    /// is the slot's address plus a computed offset.
    fn receipt(p: *Plan, pointer: G.Value) void {
        var v = pointer;
        for (0..8) |_| {
            const id = p.ix.slot_root[n(v)];
            if (id != none) {
                p.slots[id].receipts = true;
                return;
            }
            const op = p.ix.op(v) orelse return;
            if (op.* != .ptr_add) return;
            v = op.ptr_add[0];
        }
    }

    const Visit = struct {
        p: *Plan,
        b: G.Block,
        at: u32,
        failed: ?A.Error = null,

        pub fn value(v: *Visit, x: G.Value) G.Value {
            v.p.note(x, v.b, v.at, .escape) catch |e| {
                v.failed = e;
            };
            return x;
        }

        pub fn block(_: *Visit, b: G.Block) G.Block {
            return b;
        }
    };

    const Event = struct { block: u32, at: u32, dest: bool, def: bool };

    fn byPlace(_: void, x: Event, y: Event) bool {
        return if (x.block != y.block) x.block < y.block else x.at < y.at;
    }

    /// Whether the instruction of event `k` names neither slot again.
    fn alone(p: *const Plan, k: usize) bool {
        const e = p.events.items[k];
        const same = struct {
            fn at(x: Event, y: Event) bool {
                return x.block == y.block and x.at == y.at;
            }
        };
        return !(k > 0 and same.at(p.events.items[k - 1], e)) and
            !(k + 1 < p.events.items.len and same.at(p.events.items[k + 1], e));
    }

    /// Whether the two homes are never both live after the copy at
    /// `b`/`at`, so one slot serves both. Along every path from the copy,
    /// the source is untouched while the destination may be used, as it
    /// still holds the bytes the destination's writes now change; the
    /// first touch must write all of it (a whole copy or fill), and the
    /// destination is not used after that. Reaching this copy again before
    /// that reads the source. With `strict`, the destination's uses may be
    /// out of sight (its address escaped): the source is never touched.
    fn apartAfter(p: *Plan, b: G.Block, at: u32, source: u32, dest: u32, strict: bool) A.Error!bool {
        p.events.clearRetainingCapacity();
        const whole = p.g.slots.items[source].size;
        for ([_]u32{ source, dest }, [_]bool{ false, true }) |id, is_dest| {
            var next = p.slots[id].head;
            while (next != none) : (next = p.uses.items[next].next) {
                const u = p.uses.items[next];
                if (u.block == b and u.at == at) continue;
                try p.events.append(p.a, .{ .block = n(u.block), .at = u.at, .dest = is_dest, .def = u.def >= whole });
            }
        }
        if (p.events.items.len > p.fuel) return false;
        p.fuel -= p.events.items.len;
        std.mem.sort(Event, p.events.items, {}, byPlace);
        p.stamp += 1;
        const listed = p.stamp;
        for (p.events.items, 0..) |e, i| if (i == 0 or p.events.items[i - 1].block != e.block) {
            p.first[e.block] = @intCast(i);
            p.seen[e.block] = listed;
        };
        // Visit each block at most once before the source is written again
        // and once after.
        p.stamp += 1;
        const fresh = p.stamp;
        p.stack.clearRetainingCapacity();
        try p.stack.append(p.a, .{ .block = b, .from = at + 1, .redefined = false });
        while (p.stack.pop()) |visit| {
            if (p.fuel == 0) return false;
            p.fuel -= 1;
            var redefined = visit.redefined;
            const block = n(visit.block);
            const stop: u32 = if (visit.block == b and visit.from <= at) at else std.math.maxInt(u32);
            if (p.seen[block] == listed) {
                var k: usize = p.first[block];
                while (k < p.events.items.len and p.events.items[k].block == block) : (k += 1) {
                    const e = p.events.items[k];
                    if (e.at < visit.from) continue;
                    if (e.at >= stop) break;
                    if (redefined) {
                        if (e.dest) return false;
                    } else if (!e.dest) {
                        // A copy that also reads either slot reads what the
                        // destination wrote.
                        if (strict or !e.def or !p.alone(k)) return false;
                        redefined = true;
                    }
                }
            }
            if (stop != std.math.maxInt(u32)) {
                if (!redefined) return false;
                continue;
            }
            var short: [2]G.Block = undefined;
            for (p.g.basic(visit.block).term.?.successors(&short)) |to| {
                const mark = if (redefined) &p.redefined_seen[n(to)] else &p.clean_seen[n(to)];
                if (mark.* == fresh) continue;
                mark.* = fresh;
                try p.stack.append(p.a, .{ .block = to, .from = 0, .redefined = redefined });
            }
        }
        return true;
    }

    /// Whether the copy at `b`/`at` from `src` to `dest` can move the
    /// source's home into the destination's.
    fn movable(p: *Plan, b: G.Block, at: u32, c: @FieldType(G.Op, "mem_copy")) A.Error!?[2]u32 {
        const dest = p.ix.slot_root[n(c.dest)];
        const src = p.ix.slot_root[n(c.src)];
        if (dest == none or src == none) return null;
        const into = p.find(src);
        const d = &p.slots[dest];
        // A destination that was already moved, or took another's home, has
        // uses before this copy.
        if (into == dest or d.into != none or d.merged) return null;
        const s = &p.slots[into];
        if (s.escapes or s.called or s.receipts or d.receipts) return null;
        const to = p.g.slots.items[dest];
        const from = p.g.slots.items[into];
        if (to.exposed or from.exposed or c.bytes != to.size or to.size > from.size or to.alignment > from.alignment) return null;
        if (p.ix.slotOffset(c.dest) != 0 or p.ix.slotOffset(c.src) != 0) return null;
        // Every other use of the destination follows the copy.
        var next = d.head;
        while (next != none) : (next = p.uses.items[next].next) {
            const u = p.uses.items[next];
            if (u.block == b) {
                if (u.at < at) return null;
            } else if (!p.ix.dominates(b, u.block)) return null;
        }
        if (!try p.apartAfter(b, at, into, dest, d.escapes or d.called)) return null;
        return .{ dest, into };
    }

    fn merge(p: *Plan, dest: u32, into: u32) void {
        const d = &p.slots[dest];
        const s = &p.slots[into];
        d.into = into;
        d.merged = true;
        s.merged = true;
        s.escapes = s.escapes or d.escapes;
        s.called = s.called or d.called;
        s.receipts = s.receipts or d.receipts;
        if (d.head != none) {
            if (s.tail == none) s.head = d.head else p.uses.items[s.tail].next = d.head;
            s.tail = d.tail;
        }
    }

    fn resolve(p: *Plan) A.Error!u32 {
        var count: u32 = 0;
        for (p.ix.rpo) |b| {
            const block = p.g.basic(b);
            for (p.g.insts.items[block.start..][0..block.count], block.start.., 0..) |inst, row, i| {
                if (inst.op != .mem_copy) continue;
                const pair = try p.movable(b, @intCast(i), inst.op.mem_copy) orelse continue;
                p.merge(pair[0], pair[1]);
                p.moved.set(row);
                count += 1;
            }
        }
        return count;
    }

    // Moving changes slot numbers and deletes rows, not control flow or the
    // identity of surviving values. As placement does, keep the payloads in
    // their arena and copy unchanged rows in runs.
    fn emit(p: *const Plan) A.Error!G.Graph {
        const old = p.g;
        const a = old.a;
        var out: G.Graph = .{
            .a = a,
            .shape = old.shape,
            .sanitize = old.sanitize,
            .trace = old.trace,
            .checks = old.checks,
            .layout_types = old.layout_types,
            .input_homes = old.input_homes,
            .item_bounds = old.item_bounds,
            .compact_copies = old.compact_copies,
            .snapshot_copies = old.snapshot_copies,
        };
        try out.types.appendSlice(a, old.types.items);
        try out.blocks.appendSlice(a, old.blocks.items);
        try out.insts.ensureTotalCapacityPrecise(a, old.insts.items.len);
        const renamed = try p.a.alloc(G.Slot, p.slots.len);
        for (p.slots, old.slots.items, 0..) |s, storage, i| {
            if (s.into != none) continue;
            renamed[i] = @fromBackingInt(@intCast(out.slots.items.len));
            var kept = storage;
            // A moved home lives for the whole frame: its markers go.
            if (s.merged) kept.bounded = false;
            try out.slots.append(a, kept);
        }
        for (p.slots, 0..) |s, i| {
            if (s.into == none) continue;
            const root = p.find(@intCast(i));
            renamed[i] = renamed[root];
            const kept = &out.slots.items[n(renamed[root])];
            kept.source = kept.source or old.slots.items[i].source;
        }
        const insts: []const G.Inst = old.insts.items;
        for (p.ix.rpo) |b| {
            const block = old.basic(b);
            out.blocks.items[n(b)].term = null;
            out.begin(b);
            var start: usize = block.start;
            const end = start + block.count;
            for (insts[start..end], start..) |*inst, row| {
                switch (inst.op) {
                    .slot_addr => |s| if (renamed[n(s)] == s) continue,
                    .lifetime => |l| if (renamed[n(l.slot)] == l.slot and !p.slots[n(l.slot)].merged) continue,
                    .mem_copy => if (!p.moved.isSet(row)) continue,
                    else => continue,
                }
                try out.insts.appendSlice(a, insts[start..row]);
                start = row + 1;
                switch (inst.op) {
                    .slot_addr => |s| try out.insts.append(a, .{ .result = inst.result, .op = .{ .slot_addr = renamed[n(s)] } }),
                    .lifetime => |l| if (!p.slots[n(l.slot)].merged) {
                        try out.effect(.{ .lifetime = .{ .slot = renamed[n(l.slot)], .live = l.live } });
                    },
                    else => {},
                }
            }
            try out.insts.appendSlice(a, insts[start..end]);
            out.end(block.term.?);
        }
        return out;
    }
};

/// Any edited graph shares the input arena; analysis lives in scratch `a`.
pub fn run(a: A, ix: *Ix.Index, resolver: anytype, count: *u32) A.Error!?G.Graph {
    try ix.analyse(a);
    const g = ix.g;
    var p: Plan = .{
        .a = a,
        .g = g,
        .ix = ix,
        .slots = try a.alloc(Slot, g.slots.items.len),
        .moved = try .initEmpty(a, g.insts.items.len),
        .first = try a.alloc(u32, g.blocks.items.len),
        .seen = try a.alloc(u32, g.blocks.items.len),
        .clean_seen = try a.alloc(u32, g.blocks.items.len),
        .redefined_seen = try a.alloc(u32, g.blocks.items.len),
        // Each candidate walks the blocks after it: a bounded total.
        .fuel = 4 * (g.blocks.items.len + g.insts.items.len),
    };
    @memset(p.slots, .{});
    @memset(p.seen, 0);
    @memset(p.clean_seen, 0);
    @memset(p.redefined_seen, 0);
    try p.collect(resolver);
    const moved = try p.resolve();
    if (moved == 0) return null;
    count.* += moved;
    return try p.emit();
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}

test "a copy moves its source's home only when nothing reaches the source again" {
    const V = @import("../values.zig");
    const Stub = struct {
        pub fn access(_: @This(), _: G.Entry) CallAccess.Access {
            return .unknown;
        }
        pub fn resultHome(_: @This(), _: G.Entry) bool {
            return false;
        }
    };
    // `refilled`: each pass writes the whole source again before its copy.
    for ([_]enum { moved, reread, looped, refilled, escapes }{ .moved, .reread, .looped, .refilled, .escapes }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var g = try G.Graph.init(a, .{ .params = &.{ .ptr, G.word }, .result = G.word });
        const out: G.Value = @fromBackingInt(0);
        const word: G.Value = @fromBackingInt(1);
        const source = try V.slot(&g, .{ .size = 96, .alignment = 8 });
        const dest = try V.slot(&g, .{ .size = 96, .alignment = 8 });
        if (case == .escapes) try V.write(&g, out, source);
        const body = if (case == .looped or case == .refilled) blk: {
            const b = try g.block();
            g.end(.{ .jump = .{ .to = b } });
            g.begin(b);
            break :blk b;
        } else null;
        if (case == .refilled) try g.effect(.{ .mem_fill = .{ .dest = source, .bytes = 96, .byte = try g.emit(G.status, .{ .iconst = 0 }) } });
        try V.write(&g, try V.itemAddress(&g, source, 8), word);
        try g.effect(.{ .mem_copy = .{ .dest = dest, .src = source, .bytes = 96 } });
        try V.write(&g, try V.itemAddress(&g, dest, 16), word);
        var result = try V.read(&g, G.word, try V.itemAddress(&g, dest, 8));
        if (case == .reread) result = try V.read(&g, G.word, source);
        if (body) |b| {
            const exit = try g.block();
            g.end(.{ .branch = .{ .cond = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ result, word } } }), .yes = b, .no = exit } });
            g.begin(exit);
        }
        g.end(.{ .ret = result });

        var fault: Ix.Fault = .{};
        var ix = try Ix.build(a, &g, &fault);
        var count: u32 = 0;
        const moved = try run(a, &ix, Stub{}, &count);
        if (case != .moved and case != .refilled) {
            try std.testing.expect(moved == null);
            continue;
        }
        const output = moved.?;
        try std.testing.expectEqual(1, count);
        try std.testing.expectEqual(1, output.slots.items.len);
        try @import("../verify.zig").body(&output, &.{}, &.{}, 0, 0, 0);
        for (output.insts.items) |inst| try std.testing.expect(inst.op != .mem_copy);
    }
}
