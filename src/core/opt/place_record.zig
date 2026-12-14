//! Place a private aggregate construction at its whole-value copies.
//! Private constructor writes can be deferred without moving their operands;
//! when lane forwarding leaves a constructor with no reads, drop the writes.
//! A snapshot of a closed slot can also be deferred to its one copy when
//! no intervening path can change the bytes.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const V = @import("../values.zig");
const A = std.mem.Allocator;
const none = Ix.unset;
const Bits = u512;
const Shift = std.math.Log2Int(Bits);
pub const max_bytes = @bitSizeOf(Bits);
const max_writes = 64;
const max_depth = 8;

pub fn hasCandidate(g: *const G.Graph) bool {
    if (g.slots.items.len == 0 or g.sanitize != .none) return false;
    for (g.insts.items) |inst| if (inst.op == .mem_copy and inst.op.mem_copy.bytes <= max_bytes) return true;
    return false;
}

const Slot = struct {
    block: ?G.Block = null,
    copy: u32 = none,
    copy_block: G.Block = undefined,
    other_copy: ?G.Block = null,
    snapshot: ?G.Value = null,
    head: u32 = none,
    tail: u32 = none,
    covered: Bits = 0,
    /// Bytes whose last write stores zero: a later write may replace them,
    /// as a literal's fields overwrite its home's clearing fill.
    zeros: Bits = 0,
    writes: u8 = 0,
    depth: u8 = 1,
    blocked: bool = false,
    placed: bool = false,
    /// The recipe, or a nested one, copies from another frame slot, which
    /// it reads at the install: that slot must keep its bytes until then.
    deferred: bool = false,

    fn sameBlock(s: *Slot, b: G.Block) bool {
        if (s.block == null) s.block = b;
        return s.block == b;
    }
};
const Write = struct { inst: u32, offset: u32, next: u32 = none };

const Plan = struct {
    a: A,
    g: *const G.Graph,
    ix: *const Ix.Index,
    slots: []Slot,
    writes: std.ArrayList(Write) = .empty,
    fuel: usize,

    fn root(p: *const Plan, ptr: G.Value) ?u32 {
        const id = p.ix.slot_root[n(ptr)];
        if (id == none or p.ix.slot_use[id] == .escaping) return null;
        const storage = p.g.slots.items[id];
        if (storage.exposed or storage.size == 0 or storage.size > max_bytes) return null;
        return id;
    }

    fn add(p: *Plan, b: G.Block, at: u32, dest: G.Value, bytes: u32, zero: bool) A.Error!void {
        const id = p.root(dest) orelse return;
        const s = &p.slots[id];
        if (s.blocked) return;
        const off = p.ix.slotOffset(dest) orelse max_bytes;
        if (!s.sameBlock(b) or s.copy != none or s.writes >= max_writes or bytes == 0 or off +| bytes > p.g.slots.items[id].size) {
            s.blocked = true;
            return;
        }
        const mask = bits(bytes) << @intCast(off);
        // Every byte is written, and a byte with a value is written once: a
        // hole would lose data and a store over a value would need a
        // last-writer recipe. Only zeros give way to a later write, so the
        // recipe writes each byte once, the zeros together.
        if (s.covered & mask != 0) {
            s.blocked = true;
            return;
        }
        if (zero) {
            s.zeros |= mask;
        } else {
            s.zeros &= ~mask;
            s.covered |= mask;
        }
        s.writes += 1;
        const next: u32 = @intCast(p.writes.items.len);
        try p.writes.append(p.a, .{ .inst = at, .offset = @intCast(off) });
        if (s.tail == none) s.head = next else p.writes.items[s.tail].next = next;
        s.tail = next;
    }

    fn collect(p: *Plan) A.Error!void {
        for (p.ix.rpo) |b| {
            const block = p.g.basic(b);
            for (p.g.insts.items[block.start..][0..block.count], block.start..) |inst, i| {
                const at: u32 = @intCast(i);
                switch (inst.op) {
                    .load => |l| if (p.root(l.pointer)) |id| {
                        p.slots[id].blocked = true;
                    },
                    .store => |s| try p.add(b, at, s.pointer, p.g.ty(s.value).bytes(), p.isZero(s.value)),
                    .mem_fill => |f| try p.add(b, at, f.dest, f.bytes, p.isZero(f.byte)),
                    .mem_copy => |c| {
                        if (p.root(c.src)) |id| {
                            const s = &p.slots[id];
                            if (c.bytes != p.g.slots.items[id].size or p.ix.slotOffset(c.src) != 0 or s.other_copy != null) {
                                s.blocked = true;
                            } else if (s.copy == none) {
                                s.copy = at;
                                s.copy_block = b;
                            } else if (s.copy_block != b) {
                                s.other_copy = b;
                            } else s.blocked = true;
                        }
                        try p.add(b, at, c.dest, c.bytes, false);
                    },
                    else => {},
                }
            }
        }
    }

    /// A copy can read its source slot at the final install when only a
    /// chain of single-predecessor blocks intervenes and none can write the
    /// source: no write rooted in it, and, unless it is closed, no call, no
    /// marker of it and no write through an address of unknown root. A frame
    /// slot is never freed, so this admits a destination check and cleanup
    /// of the old value without moving them or deferring a read of
    /// potentially freed backing.
    fn unchanged(p: *Plan, s: *const Slot, row: u32, from: G.Value, closed_only: bool, use_block: G.Block, use: usize) bool {
        const source = p.ix.slot_root[n(from)];
        if (source == none) return false;
        const closed = p.ix.slot_use[source] == .closed;
        if (closed_only and !closed) return false;
        const extent = p.g.slots.items[source].size;
        const offset = p.ix.slotOffset(from) orelse return false;
        const bytes = p.g.insts.items[row].op.mem_copy.bytes;
        if (offset > extent or bytes > extent - offset) return false;
        var b = use_block;
        var end = use;
        while (true) {
            const same = b == s.block.?;
            const start = if (same) row + 1 else p.g.basic(b).start;
            if (start > end or end - start >= p.fuel) return false;
            p.fuel -= end - start + 1;
            for (p.g.insts.items[start..end]) |inst| {
                const dest = switch (inst.op) {
                    .store => |x| x.pointer,
                    .mem_copy => |x| x.dest,
                    .mem_fill => |x| x.dest,
                    .lifetime => |l| if (n(l.slot) == source) return false else continue,
                    else => if (!closed and G.effects(inst.op) == .call) return false else continue,
                };
                const root_ = p.ix.slot_root[n(dest)];
                if (root_ == source or !closed and root_ == none) return false;
            }
            if (same) return true;
            const preds = p.ix.preds(b);
            if (preds.len != 1) return false;
            b = preds[0];
            const block = p.g.basic(b);
            end = block.start + block.count;
        }
    }

    fn canPlace(p: *Plan, id: u32, b: G.Block, at: usize) bool {
        const s = &p.slots[id];
        if (s.blocked or s.copy != at or s.covered | s.zeros != bits(p.g.slots.items[id].size) or s.writes > max_writes or s.depth > max_depth) return false;
        if (s.snapshot) |from| {
            return s.other_copy == null and p.ix.slot_use[id] == .closed and p.unchanged(s, p.writes.items[s.head].inst, from, true, b, at);
        }
        // All writes are in one dominating block; only those writes move.
        // A check or cleanup between construction and copy sees the old
        // destination, and cannot read this constructor's private slot.
        if (!p.ix.dominates(s.block.?, b)) return false;
        if (s.other_copy) |other| return !s.deferred and p.ix.dominates(s.block.?, other);
        return !s.deferred or p.sourcesKept(id, b, at, p.g.insts.items[at].op.mem_copy.dest);
    }

    /// Whether each slot the recipe copies from keeps its bytes from that
    /// copy to the install at `b`/`at`, nested recipes included, and lies
    /// apart from the install's destination `dest`, which the recipe's other
    /// writes change before or after the copy reads it.
    fn sourcesKept(p: *Plan, id: u32, b: G.Block, at: usize, dest: G.Value) bool {
        const s = &p.slots[id];
        var next = s.head;
        while (next != none) : (next = p.writes.items[next].next) {
            const write = p.writes.items[next];
            const op = p.g.insts.items[write.inst].op;
            if (op != .mem_copy) continue;
            if (p.placed(op.mem_copy.src)) |child| {
                if (p.slots[child].deferred and !p.sourcesKept(child, b, at, dest)) return false;
            } else if (!p.apart(op.mem_copy.src, dest) or !p.unchanged(s, write.inst, op.mem_copy.src, false, b, at)) return false;
        }
        return true;
    }

    /// Whether the frame slot `source` is in can't overlap `dest`: another
    /// slot, or, for a slot whose address stays private, an incoming
    /// address (an input, or a constant projection of one).
    fn apart(p: *const Plan, source: G.Value, dest: G.Value) bool {
        const from = p.ix.slot_root[n(source)];
        const to = p.ix.slot_root[n(dest)];
        if (to != none) return to != from;
        if (p.ix.slot_use[from] != .closed) return false;
        var v = dest;
        for (0..16) |_| {
            if (n(v) < p.g.shape.inputs()) return true;
            const op = p.ix.op(v) orelse return false;
            if (op.* != .ptr_add or p.ix.constant(op.ptr_add[1]) == null) return false;
            v = op.ptr_add[0];
        }
        return false;
    }

    /// Resolve in program order: a child's copy precedes any read of the
    /// containing construction. A snapshot can forward to another snapshot, which
    /// then also checks the intervening interval. Don't embed a deferred
    /// read into a construction that would move it past its proof.
    fn resolve(p: *Plan) u32 {
        var count: u32 = 0;
        for (p.ix.rpo) |b| {
            const block = p.g.basic(b);
            for (p.g.insts.items[block.start..][0..block.count], block.start..) |inst, at| {
                if (inst.op != .mem_copy) continue;
                const c = inst.op.mem_copy;
                const child = if (p.root(c.src)) |id| blk: {
                    const s = &p.slots[id];
                    if (!s.placed and p.canPlace(id, b, at)) {
                        s.placed = true;
                        count += 1;
                    }
                    break :blk if (s.placed) s else null;
                } else null;
                if (p.root(c.dest)) |id| {
                    const s = &p.slots[id];
                    if (child != null and child.?.snapshot == null) {
                        s.writes +|= child.?.writes;
                        s.depth = @max(s.depth, child.?.depth + 1);
                        s.deferred = s.deferred or child.?.deferred;
                    } else if (s.writes == 1 and p.fuel != 0) {
                        s.snapshot = if (child) |r| r.snapshot.? else c.src;
                    } else if (child == null and p.fuel != 0 and p.ix.slot_root[n(c.src)] != none and p.ix.slot_root[n(c.src)] != id) {
                        // Another frame slot's bytes, read again at the install.
                        s.deferred = true;
                    } else s.blocked = true;
                }
            }
        }
        // Lane forwarding can leave the old stores of an inner constructor
        // with no reader at all. Remove that home too. An unresolved copy
        // from memory is still a read, not a disposable store recipe.
        for (p.slots) |*s| if (!s.blocked and s.writes != 0 and s.copy == none and s.snapshot == null and !s.deferred) {
            s.placed = true;
            count += 1;
        };
        return count;
    }

    fn placed(p: *const Plan, ptr: G.Value) ?u32 {
        const id = p.ix.slot_root[n(ptr)];
        return if (id != none and p.slots[id].placed) id else null;
    }

    // Placement changes instruction ranges, not control flow or the identity
    // of surviving values. Keep the original payloads in their arena and
    // copy unchanged rows in runs, without visiting their operands.
    fn emit(p: *const Plan) A.Error!G.Graph {
        const old = p.g;
        const a = old.a;
        var out: G.Graph = .{
            .a = a,
            .shape = old.shape,
            .sanitize = old.sanitize,
            .trace = old.trace,
            .layout_types = old.layout_types,
            .input_homes = old.input_homes,
            // A bounds receipt counts as an escaping use of the address.
            .item_bounds = old.item_bounds,
        };
        try out.types.appendSlice(a, old.types.items);
        try out.blocks.appendSlice(a, old.blocks.items);
        try out.insts.ensureTotalCapacityPrecise(a, old.insts.items.len);
        const slots = try p.a.alloc(?G.Slot, p.slots.len);
        for (slots, p.slots, old.slots.items) |*to, s, storage| {
            to.* = null;
            if (s.placed) continue;
            to.* = @fromBackingInt(@intCast(out.slots.items.len));
            try out.slots.append(a, storage);
        }

        // Projection offsets with no other use disappear with the old slot.
        var dead_offsets = try std.DynamicBitSetUnmanaged.initEmpty(p.a, old.types.items.len);
        const insts: []const G.Inst = old.insts.items;
        for (insts) |*inst| {
            if (inst.op != .ptr_add or p.placed(inst.result.?) == null) continue;
            const offset = n(inst.op.ptr_add[1]);
            if (p.ix.uses[offset] == 1) dead_offsets.set(offset);
        }
        for (p.ix.rpo) |b| {
            const block = old.basic(b);
            out.blocks.items[n(b)].term = null;
            out.begin(b);
            var start: usize = block.start;
            const end = start + block.count;
            for (insts[start..end], start..) |*inst, at| {
                // Only rewritten rows interrupt the bulk copy.
                switch (inst.op) {
                    .iconst => if (!dead_offsets.isSet(n(inst.result.?))) continue,
                    .slot_addr => |s| if (slots[n(s)] == s) continue,
                    .ptr_add => if (p.placed(inst.result.?) == null) continue,
                    .lifetime => |l| if (slots[n(l.slot)] == l.slot) continue,
                    .store => |s| if (p.placed(s.pointer) == null) continue,
                    .mem_fill => |f| if (p.placed(f.dest) == null) continue,
                    .mem_copy => |c| if (p.placed(c.dest) == null and p.placed(c.src) == null) continue,
                    else => continue,
                }
                try out.insts.appendSlice(a, insts[start..at]);
                start = at + 1;
                switch (inst.op) {
                    .slot_addr => |s| if (slots[n(s)]) |slot| {
                        try out.insts.append(a, .{ .result = inst.result, .op = .{ .slot_addr = slot } });
                    },
                    .lifetime => |l| if (slots[n(l.slot)]) |slot| {
                        try out.effect(.{ .lifetime = .{ .slot = slot, .live = l.live } });
                    },
                    .mem_copy => |c| if (p.placed(c.dest) == null) {
                        var zero: Bits = 0;
                        try p.place(&out, p.placed(c.src).?, c.dest, 0, &zero);
                        // The recipe covers each byte once, so zero runs
                        // may combine leaves across member bounds.
                        while (zero != 0) {
                            const first: u32 = @ctz(zero);
                            const len: u32 = @ctz(~(zero >> @as(Shift, @intCast(first))));
                            try V.zeroPadding(&out, c.dest, first, first + len, G.word.bytes());
                            zero &= ~(bits(len) << @as(Shift, @intCast(first)));
                        }
                    },
                    else => {},
                }
            }
            try out.insts.appendSlice(a, insts[start..end]);
            out.end(block.term.?);
        }
        return out;
    }

    fn isZero(p: *const Plan, v: G.Value) bool {
        return switch ((p.ix.op(v) orelse return false).*) {
            .iconst, .fconst => |raw| raw == 0,
            .pnull => true,
            else => false,
        };
    }

    fn place(p: *const Plan, out: *G.Graph, id: u32, dest: G.Value, base: u32, zero: *Bits) A.Error!void {
        const recipe = p.slots[id];
        if (recipe.snapshot) |from| {
            std.debug.assert(base == 0); // a deferred read is never a member recipe
            return out.effect(.{ .mem_copy = .{ .dest = dest, .src = from, .bytes = p.g.slots.items[id].size } });
        }
        var next = recipe.head;
        while (next != none) {
            const write = p.writes.items[next];
            next = write.next;
            const off = base + write.offset;
            const op = p.g.insts.items[write.inst].op;
            if (op == .mem_copy) {
                if (p.placed(op.mem_copy.src)) |child| {
                    try p.place(out, child, dest, off, zero);
                } else {
                    // A deferred read of another frame slot: `sourcesKept`.
                    const ptr = if (off == 0) dest else try V.itemAddress(out, dest, off);
                    try out.effect(.{ .mem_copy = .{ .dest = ptr, .src = op.mem_copy.src, .bytes = op.mem_copy.bytes } });
                }
                continue;
            }
            // Zeros join the slot's surviving zero bytes, below.
            if (switch (op) {
                .store => |s| p.isZero(s.value),
                .mem_fill => |f| p.isZero(f.byte),
                else => unreachable,
            }) continue;
            const ptr = if (off == 0) dest else try V.itemAddress(out, dest, off);
            try out.effect(switch (op) {
                .store => |s| .{ .store = .{ .pointer = ptr, .value = s.value } },
                .mem_fill => |f| .{ .mem_fill = .{ .dest = ptr, .byte = f.byte, .bytes = f.bytes } },
                else => unreachable,
            });
        }
        zero.* |= recipe.zeros << @as(Shift, @intCast(base));
    }
};

/// Any edited graph shares the input arena; analysis lives in scratch `a`.
pub fn run(a: A, ix: *Ix.Index, defer_copy: bool, count: *u32) A.Error!?G.Graph {
    try ix.analyse(a);
    var p: Plan = .{
        .a = a,
        .g = ix.g,
        .ix = ix,
        .slots = try a.alloc(Slot, ix.g.slots.items.len),
        .fuel = if (defer_copy) ix.g.insts.items.len + ix.g.blocks.items.len else 0,
    };
    @memset(p.slots, .{});
    try p.collect();
    const placed = p.resolve();
    if (placed == 0) return null;
    count.* += placed;
    return try p.emit();
}

fn bits(len: u32) Bits {
    return @as(Bits, std.math.maxInt(Bits)) >> @as(Shift, @intCast(max_bytes - len));
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}

test "closed construction follows both installs but not an uninitialised path or an escape" {
    for ([_]enum { closed, no_domination, escapes, overlaps, readback }{ .closed, .no_domination, .escapes, .overlaps, .readback }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var g = try G.Graph.init(a, .{ .params = &.{ .ptr, .bool_ }, .result = null });
        const dest: G.Value = @fromBackingInt(0);
        const cond: G.Value = @fromBackingInt(1);
        const bytes = 80;
        g.bounding = true;
        const slot = try g.slot(bytes, 8);
        const home = try g.emit(.ptr, .{ .slot_addr = slot });
        g.bounding = false;
        const first = try g.block();
        const second = try g.block();
        if (case == .no_domination) {
            const init = try g.block();
            g.end(.{ .branch = .{ .cond = cond, .yes = init, .no = second } });
            g.begin(init);
        }
        const captured = try V.read(&g, G.word, dest);
        if (case == .closed) {
            const unread = try V.slot(&g, .{ .size = 8, .alignment = 8 });
            try V.write(&g, unread, captured);
        }
        const zero = try g.emit(G.status, .{ .iconst = 0 });
        try V.write(&g, home, captured);
        try g.effect(.{ .mem_fill = .{ .dest = try V.itemAddress(&g, home, 8), .bytes = bytes - 8, .byte = zero } });
        switch (case) {
            .overlaps => try V.write(&g, home, captured),
            .escapes => try V.write(&g, dest, home),
            .readback => try V.write(&g, dest, try V.read(&g, G.word, home)),
            else => {},
        }
        g.end(.{ .branch = .{ .cond = cond, .yes = first, .no = second } });
        for ([_]G.Block{ first, second }) |b| {
            g.begin(b);
            // An observable read and write of the destination before the
            // copy must stay before the relocated constructor writes.
            try V.write(&g, dest, try V.read(&g, G.status, dest));
            try V.copyBytes(&g, dest, home, .{ .size = bytes, .alignment = 8 });
            try g.effect(.{ .lifetime = .{ .slot = slot, .live = false } });
            g.end(.{ .ret = null });
        }

        var fault: Ix.Fault = .{};
        var ix = try Ix.build(a, &g, &fault);
        var placed: u32 = 0;
        const out = try run(a, &ix, true, &placed);
        if (case != .closed) {
            try std.testing.expect(out == null);
            continue;
        }
        const output = out.?;
        try std.testing.expectEqual(2, placed);
        try std.testing.expectEqual(0, output.slots.items.len);
        try @import("../verify.zig").body(&output, &.{}, &.{}, 0, 0, 0);
        const before = output.insts.items[output.basic(.entry).start].result.?;
        for (output.blocks.items[1..]) |b| {
            const ops = output.insts.items[b.start..][0..b.count];
            try std.testing.expectEqual(.load, std.meta.activeTag(ops[0].op));
            try std.testing.expectEqual(ops[0].result.?, ops[1].op.store.value);
            try std.testing.expectEqual(before, ops[2].op.store.value);
            try std.testing.expectEqual(bytes - 8, ops[ops.len - 1].op.mem_fill.bytes);
        }
    }
}

test "fields written over a clearing fill place it as zeros only around them" {
    for ([_]bool{ false, true }) |zero_after_value| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var g = try G.Graph.init(a, .{ .params = &.{ .ptr, G.word }, .result = null });
        const dest: G.Value = @fromBackingInt(0);
        const word: G.Value = @fromBackingInt(1);
        const home = try V.slot(&g, .{ .size = 32, .alignment = 8 });
        try g.effect(.{ .mem_fill = .{ .dest = home, .bytes = 32, .byte = try g.emit(G.status, .{ .iconst = 0 }) } });
        try V.write(&g, try V.itemAddress(&g, home, 8), word);
        const narrow: G.Ty = .{ .int = .{ .bits = 32, .signed = false } };
        try V.write(&g, try V.itemAddress(&g, home, 16), try g.emit(narrow, .{ .iconst = 5 }));
        // A zero over a written value would need the last writer's recipe.
        if (zero_after_value) try V.write(&g, try V.itemAddress(&g, home, 8), try g.emit(G.word, .{ .iconst = 0 }));
        try g.effect(.{ .mem_copy = .{ .dest = dest, .src = home, .bytes = 32 } });
        g.end(.{ .ret = null });

        var fault: Ix.Fault = .{};
        var ix = try Ix.build(a, &g, &fault);
        var placed: u32 = 0;
        const out = try run(a, &ix, true, &placed);
        if (zero_after_value) {
            try std.testing.expect(out == null);
            continue;
        }
        const output = out.?;
        try std.testing.expectEqual(1, placed);
        try std.testing.expectEqual(0, output.slots.items.len);
        try @import("../verify.zig").body(&output, &.{}, &.{}, 0, 0, 0);
        // The two values, then zeros for bytes 0..8 and 20..32 only.
        var out_ix = try Ix.build(a, &output, &fault);
        try out_ix.analyse(a);
        var stored: u32 = 0;
        var zeros: u32 = 0;
        for (output.insts.items) |inst| switch (inst.op) {
            .mem_fill => return error.TestUnexpectedResult,
            .store => |s| {
                const bytes = output.ty(s.value).bytes();
                const op = out_ix.op(s.value);
                if (op != null and op.?.* == .iconst and op.?.iconst == 0) zeros += bytes else stored += bytes;
            },
            else => {},
        };
        try std.testing.expectEqual(12, stored);
        try std.testing.expectEqual(20, zeros);
    }
}

test "placement reindexes rows without renaming receipt or edge operands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = arena.allocator();
    const tmp = scratch.allocator();
    const Verify = @import("../verify.zig");
    var g = try G.Graph.init(a, .{ .params = &.{ .ptr, G.word }, .result = G.word });
    const base: G.Value = @fromBackingInt(0);
    const index: G.Value = @fromBackingInt(1);
    const staged = try V.slot(&g, .{ .size = 16, .alignment = 8 });
    const staged_field = try V.itemAddress(&g, staged, 8);
    const dead_offset = g.insts.items[g.insts.items.len - 1].op.ptr_add[1];
    try V.write(&g, staged, index);
    try V.write(&g, staged_field, index);
    g.bounding = true;
    const slot = try g.slot(32, 8);
    g.bounding = false;
    const dest = try g.emit(.ptr, .{ .slot_addr = slot });
    try g.effect(.{ .mem_copy = .{ .dest = dest, .src = staged, .bytes = 16 } });
    const guard = try g.block();
    g.end(.{ .jump = .{ .to = guard } });
    g.begin(guard);
    const len = try g.emit(G.word, .{ .iconst = 4 });
    _ = try g.guard(.{ .index = .{ index, len } }, .{ .file = "test.kova", .line = 1, .col = 1 });
    const stride = try g.emit(G.word, .{ .iconst = 8 });
    const offset = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ index, stride } } });
    const item = try g.emit(.ptr, .{ .ptr_add = .{ base, offset } });
    try g.item_bounds.append(a, .{ .pointer = item, .guard = guard, .stride = 8, .backing = .{ .array = 4 } });
    const read = try V.read(&g, G.word, dest);
    try V.write(&g, item, read);
    const join = try g.blockWith(&.{G.word});
    const incoming = g.current.?;
    try g.jumpWith(join, &.{read});
    g.begin(join);
    try g.effect(.{ .lifetime = .{ .slot = slot, .live = false } });
    g.end(.{ .ret = g.param(join, 0) });

    var ix = try Verify.indexed(.init("test", "placement"), &g, &.{}, &.{}, 0, 0, 0, 0);
    var count: u32 = 0;
    const out = (try run(tmp, &ix, false, &count)).?;
    _ = scratch.reset(.free_all);
    const result = try Verify.indexed(.init("test", "placement"), &out, &.{}, &.{}, 0, 0, 0, 0);
    try std.testing.expectEqual(1, count);
    try std.testing.expectEqual(1, out.slots.items.len);
    try std.testing.expect(out.slots.items[0].bounded);
    try std.testing.expectEqual(@as(G.Slot, @fromBackingInt(0)), result.op(dest).?.slot_addr);
    try std.testing.expectEqual(@as(G.Slot, @fromBackingInt(0)), out.insts.items[out.basic(join).start].op.lifetime.slot);
    try std.testing.expectEqual(null, result.def(staged));
    try std.testing.expectEqual(null, result.def(dead_offset));
    try std.testing.expectEqual(g.item_bounds.items[0], out.item_bounds.items[0]);
    try std.testing.expectEqual(read, out.basic(incoming).term.?.jump.args[0]);
    try std.testing.expectEqual(g.param(join, 0), out.basic(join).term.?.ret.?);
    var at: usize = 0;
    for (result.rpo) |b| {
        try std.testing.expectEqual(at, out.basic(b).start);
        at += out.basic(b).count;
    }
    try std.testing.expectEqual(out.insts.items.len, at);
}
