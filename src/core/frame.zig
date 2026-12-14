//! Physical stack homes. Logical slots (including the allocator's spill ids)
//! stay distinct through allocation and its checker.
//!
//! Layout is target-neutral: a home's place is an unsigned position in the
//! frame's area, its lowest byte's distance down from the area's top, and each
//! target maps positions to a base register and displacement (x86-64: negative
//! from `rbp` at the area's top; arm64: positive from `x29` at its bottom, under
//! the frame record). A frame's shape beyond its homes, the registers it saves
//! and where, is a `Desc`, from which unwind information is a pure function.
const std = @import("std");
const G = @import("graph.zig");
const M = @import("mir.zig");
const A = @import("allocate.zig");
const L = @import("liveness.zig");
const X = @import("../native/x86_64/env.zig");

pub const Layout = struct {
    /// By slot: in the frame's area, its position; in an AddressSanitizer slab
    /// (`M.Func.inSlab`), its offset up from the slab's base.
    positions: []const u64,
    /// Spill `k` is at position `spill_base + 8 * (k + 1)`.
    spill_base: u64,
    spill_count: usize,
    /// The slab's bytes.
    slab: u64 = 0,
    /// With physical spill indices, for emission only. The checked allocation
    /// plan retains the original logical slot ids.
    edits: []const A.Edit,
};

/// Share storage whose entire lifetime is witnessed inside one machine block,
/// and bounded homes, live only between their verified `lifetime` markers,
/// whose envelopes are disjoint. Other physical addresses, cross-block homes,
/// and parameters stay fixed. The caller keeps sanitizer slabs and the ABI's
/// fixed areas out of this pool.
/// Place every slot and spill below `start`, the bytes the target keeps at the
/// area's top. Full mode without a sanitizer shares bytes (`pack`); otherwise
/// each home has its own, and slab slots go in the slab.
pub fn layout(m: *const M.Func, p: A.Plan, start: u64, mode: A.Mode) !Layout {
    const positions = try m.a.alloc(u64, m.slots.len);
    // Development does not pay for another walk over the instructions, and
    // sanitizer builds keep their original frame and slab layout.
    if (mode == .full and m.sanitize == .none and (m.slots.len > 1 or p.slots.len > 1)) return pack(m, p, start, positions);
    var slab: u64 = 0;
    var frame = start;
    for (m.slots, positions) |s, *at| {
        if (m.inSlab(s)) {
            slab = std.mem.alignForward(u64, slab, s.alignment);
            at.* = slab;
            slab += std.mem.alignForward(u64, @max(1, s.size), 8);
        } else {
            // An empty value needs an address, but its graph slot has zero bytes.
            frame = std.mem.alignForward(u64, frame + @max(1, s.size), s.alignment);
            at.* = frame;
        }
    }
    return .{ .positions = positions, .spill_base = std.mem.alignForward(u64, frame, 8), .spill_count = p.slots.len, .slab = slab, .edits = p.edits };
}

/// A frame's shape, as data: the bytes the prologue reserves below the frame
/// record, where the canonical frame address (the stack pointer before the
/// call) is from the frame pointer, and the registers it saves, each at an
/// offset from the frame pointer. Every frame keeps a frame pointer, with the
/// caller's frame pointer at offset 0 and the return address at 8.
pub const Desc = struct {
    size: u64,
    cfa: i64,
    saves: []const Save,

    pub const Save = struct { reg: M.Reg, offset: i32 };
};

fn pack(m: *const M.Func, p: A.Plan, start: u64, positions: []u64) !Layout {
    const slots = m.slots.len;
    const lives = try m.a.alloc(Life, slots + p.slots.len);
    @memset(lives, .{});
    try bounded(m, p, lives[0..slots]);
    for (m.insts.items, p.points, 0..) |i, point, n| {
        const at: u32 = @intCast(n);
        switch (i.op) {
            .address => |s| if (point.def != null and !m.slots[@backingInt(s)].bounded) {
                lives[@backingInt(s)].pinned = true;
            },
            .lifetime => |l| if (!m.slots[@backingInt(l.slot)].bounded) {
                lives[@backingInt(l.slot)].pinned = true;
            },
            .store, .load => |mem| if (mem.slot) |s| if (!m.slots[@backingInt(s)].bounded) {
                const k = @backingInt(s);
                // A whole write first means a loop revisit cannot read bytes
                // left there by an earlier visit. A partial write is not a kill.
                const initializes = i.op == .store and mem.offset == 0 and mem.ty.bytes() == m.slots[k].size;
                lives[k].record(i.block, at, initializes);
            },
            // A load another instruction reads in place (`M.memoryRead`).
            else => if (M.memoryRead(m, i.op)) |mem| if (mem.slot) |s| if (!m.slots[@backingInt(s)].bounded) {
                lives[@backingInt(s)].record(i.block, at, false);
            },
        }
        for ([_]G.Range{ point.before, point.after }) |span| {
            for (p.edits[span.start..][0..span.len]) |edit| recordEdit(lives, m, i.block, at, edit);
        }
    }
    // A parameter's slot holds it across blocks, written by jumps: a jump that
    // passes it back to itself writes nothing (`allocate.passesItself`).
    for (p.homes) |h| switch (h) {
        .slot => |s| lives[slots + s].pinned = true,
        else => {},
    };
    const range_layout = for (m.slots, lives[0..slots]) |s, life| {
        if (s.bounded and life.shareable()) break true;
    } else false;
    var pool: Pool = .{ .end = start };
    var extents: std.ArrayList(usize) = .empty;
    for (m.slots, lives[0..slots], positions, 0..) |s, life, *off, k| {
        if (range_layout and life.shareable()) {
            try extents.append(m.a, k);
        } else {
            off.* = pool.place(@max(1, s.size), s.alignment, life);
        }
    }
    // Sweep bounded homes in lifetime order, so an expiring wide home (or
    // multiple narrow ones) makes its entire byte range available again.
    std.mem.sortUnstable(usize, extents.items, @as([]const Life, lives), Life.earlier);
    var ranges: Ranges = .{ .floor = pool.end, .peak = pool.end };
    for (extents.items) |k| {
        const s = m.slots[k];
        positions[k] = ranges.place(@max(1, s.size), s.alignment, lives[k]);
    }
    // Keep the spill report's offsets reserved for actual allocator traffic.
    const spill_base = std.mem.alignForward(u64, ranges.peak, 8);
    pool = .{ .end = spill_base };
    const spills = try m.a.alloc(u32, p.slots.len);
    for (lives[slots..], spills) |life, *physical| physical.* = @intCast((pool.place(8, 8, life) - spill_base) / 8 - 1);
    const spill_count: usize = @intCast((pool.end - spill_base) / 8);
    var edits = p.edits;
    if (spill_count < p.slots.len) {
        const remapped = try m.a.dupe(A.Edit, edits);
        for (remapped) |*edit| switch (edit.*) {
            .spill, .save, .argument => |*s| s.spill = spills[s.spill],
            .reload => |*r| r.spill = spills[r.spill],
            else => {},
        };
        edits = remapped;
    }
    return .{ .positions = positions, .spill_base = spill_base, .spill_count = spill_count, .edits = edits };
}

fn recordEdit(lives: []Life, m: *const M.Func, block: G.Block, at: u32, edit: A.Edit) void {
    const slots = m.slots.len;
    switch (edit) {
        .spill, .save => |s| lives[slots + s.spill].record(block, at, true),
        .reload => |r| lives[slots + r.spill].record(block, at, false),
        .argument => |s| lives[slots + s.spill].pinned = true,
        // The original address instruction need not have emitted any code.
        .remat => |r| if (m.insts.items[r.inst].op == .address) {
            const s = m.insts.items[r.inst].op.address;
            if (!m.slots[@backingInt(s)].bounded) lives[@backingInt(s)].pinned = true;
        },
        else => {},
    }
}

/// The envelope of each bounded slot: the first and last instruction at
/// which it may be live, after its begin marker on some path and before
/// its end. A forward union over terminators and nonfatal side exits. A
/// panic reads only the values it reports and does not unwind, so a fatal
/// side exit is checked at the branch and never extends an envelope.
///
/// Sharing relies on every access to a bounded home lying inside its
/// envelope: each direct slot access, and each use of an address derived
/// from the slot, must be where the slot is live on every incoming path (design/facts.md,
/// Extents of compiler homes). A use outside is `error.OutsideExtent`, an
/// internal compiler error. Pin addresses crossing an opaque boundary.
/// A private temporary cleanup cell can carry an address too: follow its
/// loads, and pin if the live state depends on which path set the flag.
/// An out-of-order definition disables sharing of bounded homes.
fn bounded(m: *const M.Func, p: A.Plan, lives: []Life) !void {
    var count: u32 = 0;
    for (m.slots) |s| count += @intFromBool(s.bounded);
    // A lone bounded home stays fixed; there is no bounded peer to reuse it.
    if (count < 2) return;
    const bit = try m.a.alloc(u32, m.slots.len);
    const owner = try m.a.alloc(u32, count);
    count = 0;
    for (m.slots, bit, 0..) |s, *b, k| {
        b.* = if (s.bounded) count else L.none;
        if (s.bounded) {
            owner[count] = @intCast(k);
            count += 1;
        }
    }
    const cfg = if (p.cfg) |c| c.* else try L.Cfg.init(m.a, m);
    const words = (count + 63) / 64;
    const incoming = try m.a.alloc(Flow, cfg.len() * words);
    @memset(incoming, .{});
    // No slot is live on arrival at the function entry. Do not seed any
    // other block: the two independent unions track possible states.
    @memset(incoming[0..words], .{ .dead = ~@as(u64, 0) });
    const transfer = try m.a.alloc(Flow, incoming.len);
    @memset(transfer, .{});
    const root = try m.a.alloc(Origin, m.types.items.len);
    @memset(root, .{});
    const flag = try m.a.alloc(Origin, m.slots.len);
    @memset(flag, .{});
    const Side = struct { from: usize, to: u32, transfer: []const Flow };
    var sides: std.ArrayList(Side) = .empty;
    // Definitions before their uses: the layout need not run in that order
    // (a rotated loop's body comes before its header), reverse postorder does.
    const post = if (cfg.post.len != 0) cfg.post else (try cfg.order(m.a, false)).post;
    const rpo = try m.a.alloc(u32, post.len);
    for (rpo, 0..) |*k, at| k.* = post[post.len - 1 - at];
    for (rpo) |k| for (m.insts.items[cfg.first[k]..cfg.end[k]]) |i| switch (i.op) {
        .lifetime => mark(transfer[k * words ..][0..words], bit, i.op),
        .address => |s| if (i.dst) |d| {
            root[@backingInt(d.value)] = .{ .bit = bit[@backingInt(s)] };
        },
        .lea, .lea_disp, .canonical => propagate(m, i, root),
        // A store of a constant has no value operand.
        .store => |mem| if (flagSlot(m, mem)) if (M.memoryOperands(i.op, m.uses(i)).value) |stored| {
            const origin = root[@backingInt(stored.value)];
            if (origin.bit == L.none) continue;
            const cell = &flag[@backingInt(mem.slot.?)];
            if (cell.bit != L.none and cell.bit != origin.bit) {
                cell.pin(lives, owner);
                origin.pin(lives, owner);
            } else cell.* = .{ .bit = origin.bit, .guarded = true };
        },
        else => if (M.exitTarget(i.op)) |exit| {
            const target = cfg.index[@backingInt(exit)];
            if (m.insts.items[cfg.first[target]].op != .panic) {
                // The rest of this block runs only on success. Keep the
                // transfer at this instruction for the failure successor.
                try sides.append(m.a, .{ .from = k, .to = target, .transfer = try m.a.dupe(Flow, transfer[k * words ..][0..words]) });
            }
        },
    };
    for (p.edits) |edit| if (edit == .remat) {
        const op = m.insts.items[edit.remat.inst].op;
        if (op == .address) flag[@backingInt(op.address)].pin(lives, owner);
    };
    var changed = true;
    while (changed) {
        changed = false;
        for (0..cfg.len()) |k| {
            const entry = incoming[k * words ..][0..words];
            const change = transfer[k * words ..][0..words];
            for (cfg.targets(k)) |target| changed = merge(incoming[target * words ..][0..words], entry, change) or changed;
        }
        for (sides.items) |side| changed = merge(incoming[side.to * words ..][0..words], incoming[side.from * words ..][0..words], side.transfer) or changed;
    }
    const live = try m.a.alloc(Flow, words);
    var defined = try std.DynamicBitSetUnmanaged.initEmpty(m.a, m.types.items.len);
    var ordered = true;
    for (rpo) |k| {
        @memcpy(live, incoming[k * words ..][0..words]);
        // Panic side exits are checked at their branch, not in the cold
        // report block laid out beyond all normal code.
        if ((live[0].live | live[0].dead) == 0) continue;
        cover(lives, owner, live, cfg.first[k]);
        if (@backingInt(cfg.ids[k]) < m.params.len) {
            const params = m.params[@backingInt(cfg.ids[k])];
            for (params.start..params.start + params.len) |v| defined.set(v);
        }
        for (cfg.first[k]..cfg.end[k]) |at| {
            const i = m.insts.items[at];
            const uses = m.uses(i);
            try checkUses(uses, live, root, defined, &ordered, lives, owner);
            if (M.exitTarget(i.op)) |exit| {
                const report = m.insts.items[cfg.first[cfg.index[@backingInt(exit)]]];
                if (report.op == .panic) try checkUses(m.uses(report), live, root, defined, &ordered, lives, owner);
            }
            switch (i.op) {
                .lifetime => |l| if (bit[@backingInt(l.slot)] != L.none) {
                    lives[@backingInt(l.slot)].cover(@intCast(at));
                    mark(live, bit, i.op);
                },
                .load, .store => |mem| {
                    if (mem.slot) |slot| {
                        const n = @backingInt(slot);
                        if (bit[n] != L.none and !isLive(live, bit[n])) return error.OutsideExtent;
                        if (flag[n].bit != L.none) {
                            if (!flagSlot(m, mem)) flag[n].pin(lives, owner);
                            if (i.dst) |d| root[@backingInt(d.value)] = flag[n];
                        }
                    }
                    // A load and a store of a constant have no value operand.
                    if (M.memoryOperands(i.op, uses).value) |stored| {
                        const origin = root[@backingInt(stored.value)];
                        if (!flagSlot(m, mem) or flag[@backingInt(mem.slot.?)].bit != origin.bit)
                            origin.pin(lives, owner);
                    }
                },
                .address => |slot| if (p.points[at].def != null) flag[@backingInt(slot)].pin(lives, owner),
                .lea, .lea_disp, .canonical => if (i.op == .canonical and i.op.canonical != .ptr) {
                    root[@backingInt(uses[0].value)].pin(lives, owner);
                } else propagate(m, i, root),
                .jump, .ret, .foreign_call, .call_indirect, .stack_arg, .scalar_select => for (uses) |o| root[@backingInt(o.value)].pin(lives, owner),
                // A load another instruction reads in place, as `.load` above: no result
                // holds what it read, so a flag slot it reads keeps its bytes.
                else => if (M.memoryRead(m, i.op)) |mem| if (mem.slot) |slot| {
                    const n = @backingInt(slot);
                    if (bit[n] != L.none and !isLive(live, bit[n])) return error.OutsideExtent;
                    flag[n].pin(lives, owner);
                },
            }
            if (i.dst) |d| defined.set(@backingInt(d.value));
        }
        cover(lives, owner, live, cfg.end[k] - 1);
    }
    if (!ordered) for (owner) |s| {
        lives[s].pinned = true;
    };
}

const Flow = struct { live: u64 = 0, dead: u64 = 0 };

fn merge(into: []Flow, entry: []const Flow, transfer: []const Flow) bool {
    if ((entry[0].live | entry[0].dead) == 0) return false;
    var changed = false;
    for (into, entry, transfer) |*dest, from, writes| {
        const live = dest.live | writes.live | (from.live & ~writes.dead);
        const dead = dest.dead | writes.dead | (from.dead & ~writes.live);
        if (live == dest.live and dead == dest.dead) continue;
        dest.* = .{ .live = live, .dead = dead };
        changed = true;
    }
    return changed;
}

const Origin = struct {
    bit: u32 = L.none,
    guarded: bool = false,

    fn pin(r: Origin, lives: []Life, owner: []const u32) void {
        if (r.bit != L.none) lives[owner[r.bit]].pinned = true;
    }
};

fn flagSlot(m: *const M.Func, mem: @FieldType(M.Op, "store")) bool {
    const slot = mem.slot orelse return false;
    return mem.offset == 0 and mem.ty == .ptr and m.slots[@backingInt(slot)].temporary_flag;
}

fn propagate(m: *const M.Func, i: M.Inst, root: []Origin) void {
    if (i.op == .canonical and i.op.canonical != .ptr) return;
    root[@backingInt(i.dst.?.value)] = root[@backingInt(m.uses(i)[0].value)];
}

fn checkUses(uses: []const M.Operand, live: []const Flow, root: []const Origin, defined: std.DynamicBitSetUnmanaged, ordered: *bool, lives: []Life, owner: []const u32) !void {
    for (uses) |o| {
        const v = @backingInt(o.value);
        if (!defined.isSet(v)) ordered.* = false;
        const origin = root[v];
        if (origin.bit == L.none or isLive(live, origin.bit)) continue;
        // Where a cleanup flag can be null, the CFG alone does not tell us
        // whether this instruction receives an address at all.
        if (origin.guarded) origin.pin(lives, owner) else return error.OutsideExtent;
    }
}

fn isLive(live: []const Flow, k: u32) bool {
    const mask = @as(u64, 1) << @intCast(k % 64);
    const word = live[k / 64];
    return word.dead & mask == 0 and word.live & mask != 0;
}

fn mark(live: []Flow, bit: []const u32, op: M.Op) void {
    if (op != .lifetime) return;
    const k = bit[@backingInt(op.lifetime.slot)];
    if (k == L.none) return;
    const mask = @as(u64, 1) << @intCast(k % 64);
    const word = &live[k / 64];
    if (op.lifetime.live) {
        word.live |= mask;
        word.dead &= ~mask;
    } else {
        word.live &= ~mask;
        word.dead |= mask;
    }
}

/// Each slot that may be live at `at` interferes, even if some incoming
/// path already ended its lifetime.
fn cover(lives: []Life, owner: []const u32, live: []const Flow, at: u32) void {
    for (live, 0..) |word, w| {
        var rest = word.live;
        while (rest != 0) : (rest &= rest - 1) lives[owner[w * 64 + @ctz(rest)]].cover(at);
    }
}

const Life = struct {
    first: u32 = std.math.maxInt(u32),
    last: u32 = 0,
    block: G.Block = .entry,
    pinned: bool = false,

    fn record(life: *Life, block: G.Block, at: u32, initializes: bool) void {
        if (life.pinned) return;
        if (life.first == std.math.maxInt(u32)) {
            life.first = at;
            life.block = block;
            life.pinned = !initializes;
        }
        life.last = at;
        life.pinned = life.pinned or life.block != block;
    }

    /// A bounded slot may be live at `at`.
    fn cover(life: *Life, at: u32) void {
        life.first = @min(life.first, at);
        life.last = @max(life.last, at);
    }

    fn earlier(lives: []const Life, a: usize, b: usize) bool {
        return if (lives[a].first == lives[b].first) a < b else lives[a].first < lives[b].first;
    }

    fn shareable(life: Life) bool {
        return !life.pinned and life.first <= life.last;
    }
};

const Ranges = struct {
    const Span = struct { start: u64, end: u64, last: u32 };
    active: [16]Span = undefined, // ordered by byte offset
    len: usize = 0,
    floor: u64,
    peak: u64,

    fn place(r: *Ranges, size: u32, alignment: u32, life: Life) u64 {
        var len: usize = 0;
        for (r.active[0..r.len]) |span| {
            if (span.last < life.first) continue;
            r.active[len] = span;
            len += 1;
        }
        if (len == r.active.len) {
            // Bound the scan without losing reuse after this group dies.
            var last: u32 = 0;
            for (r.active) |span| last = @max(last, span.last);
            r.active[0] = .{ .start = r.floor, .end = r.peak, .last = last };
            len = 1;
        }
        var end = std.mem.alignForward(u64, r.floor + size, alignment);
        var i: usize = 0;
        while (i < len and end > r.active[i].start) : (i += 1) {
            end = std.mem.alignForward(u64, r.active[i].end + size, alignment);
        }
        std.mem.copyBackwards(Span, r.active[i + 1 .. len + 1], r.active[i..len]);
        r.active[i] = .{ .start = end - size, .end = end, .last = life.last };
        r.len = len + 1;
        r.peak = @max(r.peak, end);
        return end;
    }
};

const Pool = struct {
    const Home = struct { end: u64, size: u32, first: u32, last: u32 };
    // A bounded scan, even for a straight-line body with thousands of homes.
    homes: [16]Home = undefined,
    count: usize = 0,
    next: u4 = 0,
    end: u64,

    fn place(pool: *Pool, size: u32, alignment: u32, life: Life) u64 {
        if (life.shareable()) for (pool.homes[0..pool.count]) |*home| {
            if (size > home.size or home.end & (alignment - 1) != 0) continue;
            // Include all edits of an instruction in the same point. Keep
            // the union's envelope, not a list of holes to search or split.
            if (life.first <= home.last and life.last >= home.first) continue;
            home.first = @min(home.first, life.first);
            home.last = @max(home.last, life.last);
            return home.end;
        };
        pool.end = std.mem.alignForward(u64, pool.end + size, alignment);
        if (life.shareable()) {
            pool.homes[pool.next] = .{ .end = pool.end, .size = size, .first = life.first, .last = life.last };
            pool.next +%= 1;
            pool.count = @min(pool.count + 1, pool.homes.len);
        }
        return pool.end;
    }
};

/// Frame and slab offsets must fit the target's signed displacement.
pub fn offset(bytes: u64) error{FrameLimit}!i32 {
    return std.math.cast(i32, bytes) orelse error.FrameLimit;
}

test "only disjoint initialized local homes overlap" {
    var pool: Pool = .{ .end = 40 };
    var first: Life = .{};
    first.record(.entry, 1, true);
    first.record(.entry, 4, false);
    try std.testing.expectEqual(@as(u64, 48), pool.place(8, 8, first));

    // Beginning at another slot's last instruction still interferes.
    var overlap: Life = .{};
    overlap.record(.entry, 4, true);
    try std.testing.expectEqual(@as(u64, 56), pool.place(8, 8, overlap));

    var next: Life = .{};
    next.record(.entry, 5, true);
    next.record(.entry, 9, false);
    try std.testing.expectEqual(@as(u64, 48), pool.place(8, 8, next));

    var loop_carried: Life = .{};
    loop_carried.record(@fromBackingInt(1), 10, false);
    loop_carried.record(@fromBackingInt(1), 11, true);
    try std.testing.expectEqual(@as(u64, 64), pool.place(8, 8, loop_carried));

    var crosses: Life = .{};
    crosses.record(.entry, 13, true);
    crosses.record(@fromBackingInt(1), 14, false);
    try std.testing.expectEqual(@as(u64, 72), pool.place(8, 8, crosses));
}

test "a wide home can reuse adjacent expired narrow ranges" {
    var ranges: Ranges = .{ .floor = 40, .peak = 40 };
    try std.testing.expectEqual(64, ranges.place(24, 8, .{ .first = 1, .last = 4 }));
    // This lifetime overlaps the first at instruction 4.
    try std.testing.expectEqual(88, ranges.place(24, 8, .{ .first = 4, .last = 6 }));
    try std.testing.expectEqual(96, ranges.place(56, 8, .{ .first = 7, .last = 11 }));
    try std.testing.expectEqual(64, ranges.place(24, 8, .{ .first = 12, .last = 15 }));
    try std.testing.expectEqual(96, ranges.peak);
}

test "ranges remain reusable after exceeding the active span budget" {
    var ranges: Ranges = .{ .floor = 0, .peak = 0 };
    for (0..ranges.active.len + 1) |k| {
        try std.testing.expectEqual(8 * (k + 1), ranges.place(8, 8, .{ .first = 1, .last = 5 }));
    }
    try std.testing.expectEqual(8, ranges.place(8, 8, .{ .first = 6, .last = 8 }));
}

test "emitted and rematerialized addresses reserve distinct homes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const zero: G.Range = .{ .start = 0, .len = 0 };
    const Addr = struct {
        fn store(slot: u32) M.Inst {
            return .{ .block = .entry, .src = zero, .dst = null, .op = .{ .store = .{ .slot = @fromBackingInt(slot), .ty = G.word } } };
        }
        fn lea(slot: u32) M.Inst {
            return .{ .block = .entry, .src = zero, .dst = .{ .value = @fromBackingInt(slot) }, .op = .{ .address = @fromBackingInt(slot) } };
        }
    };
    var insts = [_]M.Inst{ Addr.store(0), Addr.lea(0), Addr.store(1), Addr.lea(1), Addr.store(2), Addr.lea(2), Addr.store(3) };
    const m: M.Func = .{
        .env = &X.env,
        .a = arena.allocator(),
        .types = .empty,
        .blocks = &.{},
        .slots = &(@as([4]G.Storage, @splat(.{ .size = 8, .alignment = 8 }))),
        .insts = .fromOwnedSlice(&insts),
    };
    var points: [insts.len]A.Point = @splat(.{ .before = zero, .after = zero, .def = null });
    points[1].def = X.rax;
    // The dead LEA at 3 need not pin slot 1. The equally dead original at
    // 5 does pin slot 2 through the rematerialization at a later instruction.
    points[6].before = .{ .start = 0, .len = 1 };
    const p: A.Plan = .{
        .points = &points,
        .edits = &.{.{ .remat = .{ .to = X.rax, .inst = 5 } }},
        .uses = &.{},
        .slots = &.{},
        .written = 0,
        .homes = &.{},
    };
    var offsets: [4]u64 = undefined;
    const packed_layout = try pack(&m, p, 40, &offsets);
    try std.testing.expectEqual(@as(u64, 64), packed_layout.spill_base);
    try std.testing.expectEqualSlices(u64, &.{ 48, 56, 64, 56 }, &offsets);
}

test "bounded homes share bytes only where their extents are disjoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const zero: G.Range = .{ .start = 0, .len = 0 };
    const b0: G.Block = .entry;
    const b1: G.Block = @fromBackingInt(1);
    const b2: G.Block = @fromBackingInt(2);
    const At = struct {
        fn life(block: G.Block, slot: u32, live: bool) M.Inst {
            return .{ .block = block, .src = zero, .dst = null, .op = .{ .lifetime = .{ .slot = @fromBackingInt(slot), .live = live } } };
        }
        fn store(block: G.Block, slot: u32) M.Inst {
            return .{ .block = block, .src = zero, .dst = null, .op = .{ .store = .{ .slot = @fromBackingInt(slot), .ty = G.word } } };
        }
        fn op(block: G.Block, o: M.Op) M.Inst {
            return .{ .block = block, .src = zero, .dst = null, .op = o };
        }
    };
    // Slot 0 is live through the loop, slot 1 inside one pass of it, slot 2
    // after it: only slot 2 may reuse another's bytes.
    var insts = [_]M.Inst{
        At.life(b0, 0, true),
        At.op(b0, .{ .jump = b1 }),
        At.store(b1, 0),
        At.life(b1, 1, true),
        At.store(b1, 1),
        At.life(b1, 1, false),
        At.op(b1, .{ .branch = .{ .yes = b1, .no = b2 } }),
        At.life(b2, 0, false),
        At.life(b2, 2, true),
        At.store(b2, 2),
        At.life(b2, 2, false),
    };
    const m: M.Func = .{
        .env = &X.env,
        .a = arena.allocator(),
        .types = .empty,
        .blocks = try arena.allocator().alloc(?u32, 3),
        .slots = &(@as([3]G.Storage, @splat(.{ .size = 8, .alignment = 8, .bounded = true }))),
        .insts = .fromOwnedSlice(&insts),
    };
    var points: [insts.len]A.Point = @splat(.{ .before = zero, .after = zero, .def = null });
    const p: A.Plan = .{ .points = &points, .edits = &.{}, .uses = &.{}, .slots = &.{}, .written = 0, .homes = &.{} };
    var offsets: [3]u64 = undefined;
    _ = try pack(&m, p, 40, &offsets);
    try std.testing.expectEqualSlices(u64, &.{ 48, 56, 48 }, &offsets);
    // Slot 2 read after its end: the order its markers claim is false.
    insts[9] = At.life(b2, 2, false);
    insts[10] = At.store(b2, 2);
    try std.testing.expectError(error.OutsideExtent, pack(&m, p, 40, &offsets));
    // Slot 1's address derived inside the loop, used in it before its begin.
    insts[9] = At.life(b2, 2, true);
    insts[10] = At.life(b2, 2, false);
    insts[3] = At.store(b1, 1);
    insts[4] = At.life(b1, 1, true);
    try std.testing.expectError(error.OutsideExtent, pack(&m, p, 40, &offsets));

    // At the join slot 0 is live on the direct edge but dead via b1.
    insts[1] = At.op(b0, .{ .branch = .{ .yes = b1, .no = b2 } });
    insts[3] = At.life(b1, 1, true);
    insts[4] = At.store(b1, 1);
    insts[6] = At.life(b1, 0, false);
    insts[7] = At.op(b1, .{ .jump = b2 });
    insts[8] = At.store(b2, 0);
    try std.testing.expectError(error.OutsideExtent, pack(&m, p, 40, &offsets));

    // A nonfatal check branches before the rest of the machine block.
    // These blocks are reachable only through its failure edge.
    insts[0] = At.life(b0, 0, true);
    insts[1] = At.op(b0, .{ .exit_nonzero = b1 });
    insts[2] = At.life(b0, 0, false);
    insts[3] = At.op(b0, .{ .ret = null });
    insts[4] = At.life(b1, 1, true);
    insts[5] = At.store(b1, 1);
    insts[6] = At.life(b1, 1, false);
    insts[7] = At.op(b1, .{ .jump = b2 });
    insts[8] = At.store(b2, 0);
    insts[9] = At.life(b2, 0, false);
    insts[10] = At.op(b2, .{ .ret = null });
    _ = try pack(&m, p, 40, &offsets);
    try std.testing.expect(offsets[0] != offsets[1]);
    insts[8] = At.life(b2, 0, false);
    insts[9] = At.store(b2, 0);
    try std.testing.expectError(error.OutsideExtent, pack(&m, p, 40, &offsets));
}

/// Selected and allocated for each target: layout reads no target's registers.
fn packTestGraph(g: *const G.Graph, offsets: []u64) !void {
    for ([_]*const M.Rules{ &X.rules, &@import("../native/arm64/env.zig").rules }) |rules| {
        const m = try M.select(g, .{ .rules = rules });
        const p = try A.allocate(&m, 0, .full);
        _ = try pack(&m, p, 0, offsets);
    }
}

test "building a record at its copy removes the private home and keeps other extents" {
    const Ix = @import("index.zig");
    const V = @import("values.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try G.Graph.init(a, .{ .params = &.{}, .result = G.word });
    const bytes = 72;
    const temporary = try g.emit(.ptr, .{ .slot_addr = try g.slot(bytes, 8) });
    g.bounding = true;
    const dest_slot = try g.slot(bytes, 8);
    const dest = try g.emit(.ptr, .{ .slot_addr = dest_slot });
    // What the destination holds is seen outside the body.
    g.slots.items[@backingInt(dest_slot)].exposed = true;
    const peer_slot = try g.slot(bytes, 8);
    const peer = try g.emit(.ptr, .{ .slot_addr = peer_slot });
    g.bounding = false;
    const word = try g.emit(G.word, .{ .iconst = 42 });
    // The second home's last word is unknown: it is read outside its copy
    // and keeps its extent.
    for ([_]G.Value{ temporary, peer }, [_]usize{ bytes / 8, bytes / 8 - 1 }) |record, words| {
        for (0..words) |i| {
            const field = if (i == 0) record else try V.itemAddress(&g, record, i * 8);
            try g.effect(.{ .store = .{ .pointer = field, .value = word } });
        }
    }
    try V.copyBytes(&g, dest, temporary, .{ .size = bytes, .alignment = 8 });
    const last = try V.read(&g, G.word, try V.itemAddress(&g, peer, bytes - 8));
    try V.copyBytes(&g, dest, peer, .{ .size = bytes, .alignment = 8 });
    try g.effect(.{ .lifetime = .{ .slot = peer_slot, .live = false } });
    try g.effect(.{ .lifetime = .{ .slot = dest_slot, .live = false } });
    g.end(.{ .ret = last });

    var fault: Ix.Fault = .{};
    var ix = try Ix.build(a, &g, &fault);
    var counts: @import("opt/memory.zig").Counts = .{};
    const output = (try @import("opt/memory.zig").run(a, &ix, {}, false, &counts)).?;
    try std.testing.expectEqual(1, counts.built);
    try std.testing.expectEqual(2, output.slots.items.len);
    try @import("verify.zig").body(&output, &.{}, &.{}, 0, 0, 0);
    var offsets: [2]u64 = undefined;
    try packTestGraph(&output, &offsets);
    try std.testing.expect(offsets[0] != offsets[1]);
}

test "extent checks see direct and projected addresses in compact copies" {
    const V = @import("values.zig");
    // Real bodies enable compact copies and bounded homes in different
    // tiers. Combine them here to exercise the selection/layout contract.
    const Case = struct { offset: u32, ended: ?G.Slot = null };
    for ([_]Case{
        .{ .offset = 0 },
        .{ .offset = 0, .ended = @fromBackingInt(1) },
        .{ .offset = 8 },
        .{ .offset = 8, .ended = @fromBackingInt(0) },
        .{ .offset = 8, .ended = @fromBackingInt(1) },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{}, .result = null });
        g.compact_copies = true;
        g.bounding = true;
        const src_slot = try g.slot(32, 8);
        const src = try g.emit(.ptr, .{ .slot_addr = src_slot });
        const dest_slot = try g.slot(40, 8);
        const base = try g.emit(.ptr, .{ .slot_addr = dest_slot });
        const dest = try V.itemAddress(&g, base, case.offset);
        if (case.ended) |slot| try g.effect(.{ .lifetime = .{ .slot = slot, .live = false } });
        try V.copyBytes(&g, dest, src, .{ .size = 32, .alignment = 8 });
        g.end(.{ .ret = null });
        try std.testing.expectEqual(.mem_copy, std.meta.activeTag(g.insts.items[g.insts.items.len - 1].op));
        var offsets: [2]u64 = undefined;
        if (case.ended != null) {
            try std.testing.expectError(error.OutsideExtent, packTestGraph(&g, &offsets));
        } else try packTestGraph(&g, &offsets);
    }
}

test "an address stored in an opaque cell keeps its original frame bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const zero: G.Range = .{ .start = 0, .len = 0 };
    const ptr: G.Value = @fromBackingInt(0);
    var operands: [1]M.Operand = .{.{ .value = ptr }};
    var types: [1]G.Ty = .{.ptr};
    var insts = [_]M.Inst{
        .{ .block = .entry, .src = zero, .dst = null, .op = .{ .lifetime = .{ .slot = @fromBackingInt(0), .live = true } } },
        .{ .block = .entry, .src = zero, .dst = .{ .value = ptr }, .op = .{ .address = @fromBackingInt(0) } },
        .{ .block = .entry, .src = .{ .start = 0, .len = 1 }, .dst = null, .op = .{ .store = .{ .slot = @fromBackingInt(2), .ty = .ptr } } },
        .{ .block = .entry, .src = zero, .dst = null, .op = .{ .lifetime = .{ .slot = @fromBackingInt(0), .live = false } } },
        .{ .block = .entry, .src = zero, .dst = null, .op = .{ .lifetime = .{ .slot = @fromBackingInt(1), .live = true } } },
        .{ .block = .entry, .src = zero, .dst = null, .op = .{ .lifetime = .{ .slot = @fromBackingInt(1), .live = false } } },
    };
    const blocks = try arena.allocator().alloc(?u32, 1);
    blocks[0] = 0;
    const m: M.Func = .{
        .env = &X.env,
        .a = arena.allocator(),
        .types = .fromOwnedSlice(&types),
        .operands = .fromOwnedSlice(&operands),
        .blocks = blocks,
        .slots = &.{ .{ .size = 32, .alignment = 8, .bounded = true }, .{ .size = 32, .alignment = 8, .bounded = true }, .{ .size = 8, .alignment = 8 } },
        .insts = .fromOwnedSlice(&insts),
    };
    var points: [insts.len]A.Point = @splat(.{ .before = zero, .after = zero, .def = null });
    points[1].def = X.rax;
    const p: A.Plan = .{ .points = &points, .edits = &.{}, .uses = &.{}, .slots = &.{}, .written = 0, .homes = &.{} };
    var offsets: [3]u64 = undefined;
    _ = try pack(&m, p, 40, &offsets);
    try std.testing.expect(offsets[0] != offsets[1]);
}
