//! simplify: fold constants and identities, merge identical pure operations
//! over the dominator tree, reuse loads along single-predecessor chains,
//! resolve constant branches, thread known join tests, forward empty jumps,
//! merge single-predecessor blocks and delete dead operations, in one walk
//! over the input and one rebuild.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Bounds = @import("../bounds.zig");
const Verify = @import("../verify.zig");
const Name = @import("../../native/image.zig").Name;
const Places = @import("places.zig").Plan;
const Words = @import("../descriptor_words.zig");
const Rebuild = @import("rebuild.zig");
const V = @import("../values.zig");
const Action = Rebuild.Action;
const A = std.mem.Allocator;

pub const Counts = struct {
    folded: u32 = 0,
    merged: u32 = 0,
    reused: u32 = 0,
    dead: u32 = 0,
    resolved: u32 = 0,
    threaded: u32 = 0,
    forwarded: u32 = 0,
    joined: u32 = 0,
    hoisted: u32 = 0,
};

/// Which rules run, for measuring them apart (`KOVA_INTERNAL_OPT`).
pub const Parts = struct {
    fold: bool = true,
    merge: bool = true,
    reuse: bool = true,
    @"input-words": bool = true,
    branches: bool = true,
    switches: bool = false,
    bounds: bool = true,
    places: bool = true,
    thread: bool = true,
    @"branch-bools": bool = false,
    @"known-joins": bool = false,
    forward: bool = true,
    join: bool = true,
    dead: bool = true,
};

/// Chains followed upwards for a branch's condition or forwards through
/// empty blocks; the bound keeps a pass linear.
const max_steps = 8;
/// Loads and stores remembered along a single-predecessor chain.
const max_available = 32;

/// The simplified graph in `a`, or null when no rule applies to `g`.
pub fn run(a: A, g: *const G.Graph, ix: *Ix.Index, parts: Parts, counts: *Counts) A.Error!?G.Graph {
    return runNamed(a, g, ix, parts, counts, .init("core", "body"));
}

pub fn runNamed(a: A, g: *const G.Graph, ix: *Ix.Index, parts: Parts, counts: *Counts, name: Name) A.Error!?G.Graph {
    try ix.analyse(a);
    var s: Simplify = try .init(a, g, ix, parts);
    s.name = name;
    try s.inputWords();
    try s.values();
    try s.placeSeed();
    try s.terminators();
    const lay = try Rebuild.layout(a, s.terms, parts.join);
    if (parts.dead) try s.deadCode(lay);
    const changed = s.edits != 0 or lay.merges != 0 or lay.rpo.len != ix.rpo.len;
    s.counts.joined = lay.merges;
    if (!changed) return null;
    inline for (@typeInfo(Counts).@"struct".field_names) |f| @field(counts, f) += @field(s.counts, f);
    return try Rebuild.emit(a, g, s.terms, lay, s.acts, s.ops.items, s.places.dropped, s.seed_moves, s.placed_reads.items);
}

/// A value known to be in memory at `pointer`, whose access is rooted at `root`.
const Available = struct { pointer: G.Value, ty: G.Ty, value: G.Value, root: Root };
const Root = struct {
    /// A slot, or a value whose address the access is rooted in.
    slot: bool,
    id: u32,
    offset: i64,
    /// False past the walk's bound: the chain may still reach a slot, a
    /// closed one included, so the access may overlap anything.
    exact: bool = true,

    fn inSlot(r: Root, g: *const G.Graph, bytes: u32) bool {
        if (!r.slot or !r.exact or r.offset < 0) return false;
        const size = g.slots.items[r.id].size;
        return r.offset <= size and bytes <= size - r.offset;
    }
};

const Key = struct {
    tag: u8,
    sub: u8,
    ty: u16,
    operands: [3]u32,

    const Context = struct {
        pub fn hash(_: Context, k: Key) u64 {
            const head = @as(u64, k.tag) | @as(u64, k.sub) << 8 | @as(u64, k.ty) << 16 | @as(u64, k.operands[0]) << 32;
            const tail = @as(u64, k.operands[1]) | @as(u64, k.operands[2]) << 32;
            return std.hash.int(head ^ std.math.rotl(u64, tail, 29) *% 0x9e37_79b9_7f4a_7c15);
        }

        pub fn eql(_: Context, x: Key, y: Key) bool {
            return std.meta.eql(x, y);
        }
    };
};
const Candidate = struct { value: G.Value, next: u32 };

const Simplify = struct {
    a: A,
    name: Name = undefined,
    g: *const G.Graph,
    ix: *const Ix.Index,
    parts: Parts,
    counts: Counts = .{},
    edits: u32 = 0,
    rep: []G.Value,
    acts: []Action,
    /// The operations folding put in place of instructions.
    ops: std.ArrayList(G.Op) = .empty,
    /// Values a receipt names, which keep their own definition. A new
    /// representative is also pinned against threading: the input use
    /// counts don't include its substituted uses.
    pinned: []bool,
    terms: []?G.Term,
    // Original uses with terminator edits applied, built only for a potential
    // short-circuit join. Instruction substitutions still pin representatives.
    edge_uses: []u32 = &.{},
    /// Surviving checked operands, counted only for a proposed success edge.
    check_refs: []const u32 = &.{},
    /// Set only in bodies with a loop. One cached exactness verdict per guard.
    safe_fits: []?bool,
    /// Per fits check proved by one test far above it, that test's side.
    far_fits: []G.Block,
    /// Set only with `known-joins`. Whether a join may be skipped does not
    /// depend on the incoming edge: one verdict per block.
    skippable: []?Skip,
    /// Set only with `known-joins`, filled at the first join whose values
    /// are used past it: per value, where its uses outside its own block
    /// lie (`Under`).
    under: []Under,
    under_done: bool = false,
    /// A join's verdict is `blocked` (`resolveBlocked`).
    any_blocked: bool = false,
    places: Places,
    loads: std.ArrayList(PlaceLoad) = .empty,
    items: std.ArrayList(PlaceItem) = .empty,

    /// The loads and stores known at the end of each block.
    available: [][]const Available,
    table: std.HashMapUnmanaged(Key, u32, Key.Context, 80) = .empty,
    candidates: std.ArrayList(Candidate) = .empty,
    /// The first constant of each value and type.
    constants: std.AutoHashMapUnmanaged(struct { bits: u64, ty: u16 }, G.Value) = .empty,
    /// The hash seed's reads, in reverse postorder.
    seeds: std.ArrayList(u32) = .empty,
    /// The reads that move out of their loops.
    seed_moves: []const Rebuild.Moved = &.{},
    /// Reads of input words placed before the loops that read them.
    placed_reads: std.ArrayList(Rebuild.PlacedRead) = .empty,

    const PlaceLoad = struct { origin: Verify.Memory.Origin, value: G.Value };
    const PlaceItem = struct { address: Places.Address, value: G.Value };

    fn init(a: A, g: *const G.Graph, ix: *const Ix.Index, parts: Parts) A.Error!Simplify {
        const loop = (parts.bounds or parts.places) and parts.branches and std.mem.indexOfScalar(bool, ix.header, true) != null;
        const places = try Places.init(a, ix, loop and parts.places and parts.dead);
        const s: Simplify = .{
            .a = a,
            .g = g,
            .ix = ix,
            .parts = parts,
            .rep = try a.alloc(G.Value, g.types.items.len),
            .acts = try a.alloc(Action, g.insts.items.len),
            .pinned = try Ix.shapeUsesExcept(ix, a, places.dropped),
            .places = places,
            .terms = try a.alloc(?G.Term, g.blocks.items.len),
            .safe_fits = if (parts.bounds and loop)
                try a.alloc(?bool, g.blocks.items.len)
            else
                &.{},
            .far_fits = if (parts.bounds and loop)
                try a.alloc(G.Block, g.blocks.items.len)
            else
                &.{},
            .skippable = if (parts.@"known-joins") try a.alloc(?Skip, g.blocks.items.len) else &.{},
            .under = if (parts.@"known-joins") try a.alloc(Under, g.types.items.len) else &.{},
            .available = try a.alloc([]const Available, g.blocks.items.len),
        };
        for (s.rep, 0..) |*r, i| r.* = @fromBackingInt(@intCast(i));
        @memset(s.acts, .keep);
        @memset(s.terms, null);
        @memset(s.available, &.{});
        @memset(s.safe_fits, null);
        @memset(s.far_fits, @fromBackingInt(Ix.unset));
        @memset(s.skippable, null);
        return s;
    }

    pub fn value(s: *const Simplify, v: G.Value) G.Value {
        return s.rep[n(v)];
    }

    pub fn block(_: *const Simplify, b: G.Block) G.Block {
        return b;
    }

    fn instIndex(s: *const Simplify, v: G.Value) ?usize {
        const d = s.ix.def(v) orelse return null;
        if (d.order == 0) return null;
        return s.g.basic(d.block).start + d.order - 1;
    }

    /// The operation now defining a representative value.
    fn defOp(s: *const Simplify, v: G.Value) ?*const G.Op {
        return s.opAt(s.instIndex(v) orelse return null);
    }

    /// `defOp` as `V.widened` asks for it.
    const DefOps = struct {
        s: *const Simplify,
        g: *const G.Graph,

        pub fn op(d: DefOps, v: G.Value) ?*const G.Op {
            return d.s.defOp(v);
        }
    };

    /// The operation instruction `i` now has.
    fn opAt(s: *const Simplify, i: usize) *const G.Op {
        return switch (s.acts[i]) {
            .op => |k| &s.ops.items[k],
            else => &s.g.insts.items[i].op,
        };
    }

    /// The bits of a constant value (`iconst` or `fconst`).
    fn literal(s: *const Simplify, v: G.Value) ?u64 {
        const op = s.defOp(s.rep[n(v)]) orelse return null;
        return switch (op.*) {
            .iconst, .fconst => |bits| bits,
            else => null,
        };
    }

    fn isNull(s: *const Simplify, v: G.Value) bool {
        const op = s.defOp(s.rep[n(v)]) orelse return false;
        return op.* == .pnull;
    }

    fn replace(s: *Simplify, i: usize, result: G.Value, with: G.Value) void {
        s.acts[i] = .{ .value = with };
        s.rep[n(result)] = with;
        if (s.parts.@"known-joins" or s.parts.@"branch-bools" or s.parts.switches) s.pinned[n(with)] = true;
        s.edits += 1;
    }

    // ---- values: folding, merging and load reuse ----

    fn values(s: *Simplify) A.Error!void {
        var avail: std.ArrayList(Available) = try .initCapacity(s.a, max_available);
        for (s.ix.rpo) |b| {
            avail.clearRetainingCapacity();
            const preds = s.ix.preds(b);
            if (s.parts.reuse and preds.len == 1) try avail.appendSlice(s.a, s.available[n(preds[0])]);
            const basic = s.g.basic(b);
            for (s.g.insts.items[basic.start..][0..basic.count], basic.start..) |*inst, i| {
                const effect = G.effects(inst.op);
                // Calls and markers keep their operands as they are.
                const op = if (effect == .call or effect == .marker) undefined else try G.mapOp(inst.op, s, null);
                switch (effect) {
                    .pure => {
                        const r = inst.result.?;
                        if (op == .runtime_call) {
                            try s.seeds.append(s.a, @intCast(i));
                            continue;
                        }
                        if (s.places.addresses.len != 0 and !s.pinned[n(r)]) {
                            if (s.places.addresses[n(r)]) |address| {
                                if (try s.reuseItem(b, i, r, address)) continue;
                            }
                        }
                        try s.pure(b, i, r, op);
                    },
                    .read => {
                        // A read of an input word the entry's read serves.
                        if (s.acts[i] != .keep) continue;
                        const r = inst.result.?;
                        const ty = s.g.ty(r);
                        const at = s.root(op.load.pointer);
                        if (!s.pinned[n(r)]) {
                            if (s.places.dropped.len != 0 and try s.reuseWord(b, i, r)) continue;
                            // The same base value or slot at the same offset is the same
                            // address whatever chain of projections spells it, a slot whose
                            // address escapes included: what may write it (a call, a write
                            // through another root) forgets the entry, as for one pointer.
                            const lane = if (if (at.slot) at.inSlot(s.g, ty.bytes()) else at.exact) at else null;
                            if (s.parts.reuse) if (find(avail.items, op.load.pointer, lane, ty)) |v| {
                                s.replace(i, r, v);
                                s.counts.reused += 1;
                                continue;
                            };
                        }
                        try s.remember(&avail, .{ .pointer = op.load.pointer, .ty = ty, .value = r, .root = at });
                    },
                    .write => switch (op) {
                        .store => |st| {
                            const ty = s.g.ty(st.value);
                            const at = s.root(st.pointer);
                            s.clobber(&avail, at, ty.bytes());
                            try s.remember(&avail, .{ .pointer = st.pointer, .ty = ty, .value = st.value, .root = at });
                            // A narrow value stored over the padding after it
                            // reads back at its own width.
                            if (ty == .int and !ty.int.signed and ty.int.bits > 8) if (V.widened(DefOps{ .s = s, .g = s.g }, st.value)) |w| {
                                try s.remember(&avail, .{ .pointer = st.pointer, .ty = s.g.ty(w.bits), .value = w.bits, .root = at });
                                if (w.source) |x| try s.remember(&avail, .{ .pointer = st.pointer, .ty = s.g.ty(x), .value = x, .root = at });
                            };
                        },
                        .mem_copy => |c| s.clobber(&avail, s.root(c.dest), c.bytes),
                        .mem_fill => |f| s.clobber(&avail, s.root(f.dest), f.bytes),
                        else => unreachable,
                    },
                    // A marker begins or ends its slot's contents: a write of the whole slot.
                    .marker => {
                        const slot = inst.op.lifetime.slot;
                        s.clobber(&avail, .{ .slot = true, .id = n(slot), .offset = 0 }, @max(1, s.g.slots.items[n(slot)].size));
                    },
                    .call => {
                        // A call reaches every slot but a closed one.
                        var keep: usize = 0;
                        for (avail.items) |e| if (e.root.slot and s.privateSlot(e.root.id)) {
                            avail.items[keep] = e;
                            keep += 1;
                        };
                        avail.shrinkRetainingCapacity(keep);
                    },
                }
            }
            if (s.parts.reuse) s.available[n(b)] = try s.a.dupe(Available, avail.items);
        }
    }

    /// A read-only input home holds one value per word for the whole
    /// call and stays readable from entry to exit (`readOnlyInputs`). The
    /// reads of one of its words in a loop become one read at the end of the
    /// preheader of the innermost loop holding them, so the value lives no
    /// longer than that loop. A loop with a call keeps its reads: a value
    /// live across a call needs a callee-saved register, and the allocator,
    /// which spills a value whole, reloaded one at every use in an inner loop
    /// (sort's partition, spliced after this ran: +5% instructions). After
    /// splicing a loop may have none. A receipt's count and items may be such
    /// reads: the verifier accepts a stable home's words wherever they are read.
    fn inputWords(s: *Simplify) A.Error!void {
        const g = s.g;
        const ix = s.ix;
        if (!s.parts.@"input-words" or std.mem.indexOfScalar(bool, ix.header, true) == null) return;
        for (g.input_homes.items) |home| {
            if (home.slice or home.view) break;
        } else return;
        const read_only = try Words.readOnlyInputs(s.a, ix);
        if (std.mem.indexOfScalar(bool, read_only, true) == null) return;
        var left: usize = 16 * g.blocks.items.len + 4096;
        const nest = Ix.loopNest(ix, s.a, &left) catch |err| switch (err) {
            error.WorkLimit => return,
            error.OutOfMemory => |e| return e,
        };
        // Per loop header: where its reads go, decided on first need.
        const Place = enum(u8) { unknown, none, found };
        const places = try s.a.alloc(Place, g.blocks.items.len);
        @memset(places, .unknown);
        for (ix.rpo) |b| {
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count]) |row| if (G.effects(row.op) == .call) {
                // Each loop around the call keeps its reads.
                var header = nest.inner[n(b)];
                while (header != Ix.unset and places[header] != .none) {
                    places[header] = .none;
                    header = nest.inner[n(ix.idom[header])];
                }
                break;
            };
        }
        // A view's words that receipts read as a count or items; its other
        // words stay: hoisted, a record's float fields lost hoist-invariants'
        // reading them as floats (`raytrace`: +39% instructions).
        const descriptor = try s.a.alloc(bool, g.types.items.len);
        @memset(descriptor, false);
        for (g.item_bounds.items) |item| if (item.backing == .descriptor) {
            const term = g.basic(item.guard).term.?;
            if (term == .check and term.check.pred == .index) descriptor[n(term.check.pred.index[1])] = true;
            if (ix.op(item.pointer)) |op| if (op.* == .ptr_add) {
                descriptor[n(op.ptr_add[0])] = true;
            };
        };
        const at = try s.a.alloc(G.Block, g.blocks.items.len);
        const Group = struct { read: Rebuild.PlacedRead, ty: G.Ty, header: u32 };
        var groups: std.ArrayList(Group) = .empty;
        for (ix.rpo) |b| {
            const header = nest.inner[n(b)];
            if (header == Ix.unset) continue;
            const basic = g.basic(b);
            for (basic.start..basic.start + basic.count) |i| {
                const read = s.inputWord(read_only, descriptor, i) orelse continue;
                if (places[header] == .unknown) {
                    places[header] = .none;
                    if (s.preheader(@fromBackingInt(header), nest.inner)) |p| {
                        places[header] = .found;
                        at[header] = p;
                    }
                }
                if (places[header] == .none) continue;
                const ty = g.ty(read.result);
                for (groups.items) |x| {
                    if (x.header == header and x.read.home == read.home and x.read.offset == read.offset and std.meta.eql(x.ty, ty)) {
                        s.replace(i, read.result, x.read.result);
                        s.counts.hoisted += 1;
                        break;
                    }
                } else {
                    var placed = read;
                    placed.at = at[header];
                    try groups.append(s.a, .{ .read = placed, .ty = ty, .header = header });
                    s.acts[i] = .drop;
                    s.edits += 1;
                    s.counts.hoisted += 1;
                }
            }
        }
        for (groups.items) |x| try s.placed_reads.append(s.a, x.read);
    }

    /// Where a read before loop `header` goes: the end of the block its one
    /// entry edge leaves, or of the nearest dominator with one predecessor
    /// and instructions (threading and forwarding bypass only joins and
    /// empty blocks), still inside the loop around this one.
    fn preheader(s: *const Simplify, header: G.Block, inner: []const u32) ?G.Block {
        const ix = s.ix;
        var entry: ?G.Block = null;
        for (ix.preds(header)) |p| {
            if (ix.dominates(header, p)) continue;
            if (entry != null) return null;
            entry = p;
        }
        var out = entry orelse return null;
        const around = inner[n(out)];
        while (out != .entry and (ix.preds(out).len != 1 or s.g.basic(out).count == 0)) out = ix.idom[n(out)];
        return if (inner[n(out)] == around) out else null;
    }

    /// Instruction `i` as a read of a read-only input home's word, placed
    /// with its own address if that is defined at the entry, else with the
    /// address's base and constant offset if the base is and no receipt
    /// names the address (a receipt's base keeps its value). The address
    /// is a constant offset into the home, through addresses defined at the
    /// entry (where `Repoint` puts a receipt's base inside a home).
    fn inputWord(s: *const Simplify, read_only: []const bool, descriptor: []const bool, i: usize) ?Rebuild.PlacedRead {
        const ix = s.ix;
        const inst = s.g.insts.items[i];
        if (inst.op != .load) return null;
        var base = inst.op.load.pointer;
        var offset: u32 = 0;
        if (!atEntry(ix, base)) {
            const op = ix.op(base) orelse return null;
            if (op.* != .ptr_add or !atEntry(ix, op.ptr_add[0])) return null;
            for (s.g.item_bounds.items) |item| {
                if (item.backing == .descriptor and item.backing.descriptor.base == base) return null;
            }
            offset = std.math.cast(u32, ix.constant(op.ptr_add[1]) orelse return null) orelse return null;
            base = op.ptr_add[0];
        }
        var at = base;
        var total: u64 = offset;
        var steps: u32 = @intFromBool(offset != 0);
        while (ix.op(at)) |op| : (steps += 1) {
            if (op.* != .ptr_add) return null;
            total += ix.constant(op.ptr_add[1]) orelse return null;
            at = op.ptr_add[0];
        }
        const bytes = s.g.ty(inst.result.?).bytes();
        for (s.g.input_homes.items, read_only) |home, yes| {
            if (!yes or home.address != at or total + bytes > home.bytes) continue;
            // A slice copy's address is read only at itself and its count word.
            if (home.slice and (steps > 1 or (total != 0 and total != 8))) return null;
            if (home.view and !descriptor[n(inst.result.?)]) return null;
            return .{ .result = inst.result.?, .home = base, .offset = offset, .at = .entry };
        }
        return null;
    }

    fn atEntry(ix: *const Ix.Index, v: G.Value) bool {
        const def = ix.def(v) orelse return false;
        return def.block == .entry and (def.order == 0 or ix.op(v).?.* == .ptr_add);
    }

    /// The hash seed is the same word for the whole run, so a read that a
    /// read before it dominates takes its value. A read in a loop leaves the
    /// loop for the nearest block outside it, where an earlier read may serve
    /// it, when every loop it leaves runs at least once whenever entered (its
    /// first test is decided by literals): at most one read per entry of a
    /// loop that runs, never one for a loop that doesn't. A moved read's block
    /// has one predecessor and instructions (or is the entry): threading and
    /// forwarding bypass only joins and empty blocks, so it still dominates
    /// the reads it serves.
    fn placeSeed(s: *Simplify) A.Error!void {
        const reads = s.seeds.items;
        if (reads.len == 0 or !s.parts.merge) return;
        const ix = s.ix;
        var depth: []const u16 = &.{};
        if (std.mem.indexOfScalar(bool, ix.header, true) != null) {
            var left: usize = 16 * s.g.blocks.items.len + 4096;
            depth = Ix.loopDepth(ix, s.a, &left) catch |err| switch (err) {
                error.WorkLimit => &.{},
                error.OutOfMemory => |e| return e,
            };
        }
        // Where each read would go out of its loops, and whether it may.
        const Read = struct { inst: u32, in: G.Block, out: G.Block, entered: bool, key: u64 };
        const plan = try s.a.alloc(Read, reads.len);
        for (reads, plan) |i, *p| {
            const in = ix.def(s.g.insts.items[i].result.?).?.block;
            var out = in;
            var entered = true;
            if (depth.len != 0) while (depth[n(out)] != 0) {
                if (ix.header[n(out)] and s.firstTrip(out, depth) == null) entered = false;
                out = ix.idom[n(out)];
            };
            while (out != in and out != .entry and (ix.preds(out).len != 1 or s.g.basic(out).count == 0)) out = ix.idom[n(out)];
            const moves_out = entered and out != in;
            const at = if (moves_out) out else in;
            // Dominators first; in a block, the reads in it before one moved to its end.
            p.* = .{ .inst = i, .in = in, .out = out, .entered = moves_out, .key = @as(u64, ix.rank[n(at)]) << 33 | @as(u64, @intFromBool(moves_out)) << 32 | i };
        }
        std.mem.sortUnstable(Read, plan, {}, struct {
            fn lt(_: void, x: Read, y: Read) bool {
                return x.key < y.key;
            }
        }.lt);
        // Each read that serves later ones, and the block it is (or ends up) in.
        var served: std.ArrayList(struct { value: G.Value, at: G.Block }) = .empty;
        var moves: std.ArrayList(Rebuild.Moved) = .empty;
        next: for (plan) |p| {
            const r = s.g.insts.items[p.inst].result.?;
            if (!s.pinned[n(r)]) for (served.items) |e| if (ix.dominates(e.at, p.out) or ix.dominates(e.at, p.in)) {
                s.replace(p.inst, r, e.value);
                s.counts.merged += 1;
                continue :next;
            };
            if (p.entered) {
                try moves.append(s.a, .{ .inst = p.inst, .to = p.out });
                s.edits += 1;
            }
            try served.append(s.a, .{ .value = r, .at = if (p.entered) p.out else p.in });
        }
        s.seed_moves = moves.items;
    }

    /// Where a loop header `b` goes on its first test, if into the loop: an
    /// unconditional edge, or a branch on a comparison of literals and the
    /// values the loop's only entry passes.
    fn firstTrip(s: *const Simplify, b: G.Block, depth: []const u16) ?G.Block {
        const ix = s.ix;
        const basic = s.g.basic(b);
        const br = switch (basic.term.?) {
            .jump => |j| return j.to,
            .check => |c| return if (c.fatal) c.success else null,
            .branch => |br| br,
            else => return null,
        };
        var entry: ?G.Edge = null;
        for (ix.preds(b)) |p| {
            if (ix.dominates(b, p)) continue;
            if (entry != null) return null;
            entry = switch (s.g.basic(p).term.?) {
                .jump => |j| j,
                else => return null,
            };
        }
        const edge = entry orelse return null;
        const op = s.defOp(s.rep[n(br.cond)]) orelse return null;
        const c = switch (op.*) {
            .compare => |c| c,
            else => return null,
        };
        var bits: [2]u64 = undefined;
        for (c.operands, &bits) |v, *x| {
            const rep = s.rep[n(v)];
            x.* = s.literal(rep) orelse lit: {
                const params = basic.params;
                if (n(rep) < params.start or n(rep) >= params.start + params.len) return null;
                break :lit s.literal(edge.args[n(rep) - params.start]) orelse return null;
            };
        }
        const ty = s.g.ty(c.operands[0]);
        if (ty != .int) return null;
        const into = if (compareInts(ty, c.op, bits[0], bits[1])) br.yes else br.no;
        return if (depth[n(into)] >= depth[n(b)]) into else null;
    }

    fn reuseWord(s: *Simplify, b: G.Block, i: usize, result: G.Value) A.Error!bool {
        const ty = s.g.ty(result);
        if (ty.bytes() != 8 or s.loads.items.len >= 128) return false;
        const memory = s.places.memory.?.*;
        const origin = memory.origin(result);
        const other: ?G.Value = switch (origin) {
            .lane => |v| if (v == result) return false else if (std.meta.eql(s.g.ty(v), ty)) v else null,
            // A view's other words stay where they are read: reused across
            // calls, a record's fields lived longer and spilled (`map`, `set`).
            .input => |w| if (s.g.input_homes.items[w.home].slice) null else return false,
        };
        if (other) |v| {
            Verify.reuseWord(s.name, memory, result, v);
            s.replace(i, result, s.rep[n(v)]);
            s.counts.reused += 1;
            return true;
        }
        for (s.loads.items) |load| {
            if (std.meta.eql(load.origin, origin) and std.meta.eql(s.g.ty(load.value), ty) and
                s.ix.dominates(s.ix.def(load.value).?.block, b))
            {
                Verify.reuseWord(s.name, memory, result, load.value);
                s.replace(i, result, load.value);
                s.counts.reused += 1;
                return true;
            }
        }
        try s.loads.append(s.a, .{ .origin = origin, .value = result });
        return false;
    }

    fn reuseItem(s: *Simplify, b: G.Block, i: usize, result: G.Value, address: Places.Address) A.Error!bool {
        if (s.items.items.len >= 128) return false;
        for (s.items.items) |item| {
            if (std.meta.eql(item.address.base, address.base) and item.address.index == address.index and
                item.address.stride == address.stride and s.ix.dominates(s.ix.def(item.value).?.block, b))
            {
                Verify.reuseItem(s.name, s.places.memory.?.*, address.receipt.*, item.address.receipt.*);
                s.replace(i, result, s.rep[n(item.value)]);
                s.counts.merged += 1;
                return true;
            }
        }
        try s.items.append(s.a, .{ .address = address, .value = result });
        return false;
    }

    fn remember(s: *Simplify, avail: *std.ArrayList(Available), e: Available) A.Error!void {
        if (avail.items.len == max_available) _ = avail.orderedRemove(0);
        try avail.append(s.a, e);
    }

    fn find(avail: []const Available, pointer: G.Value, at: ?Root, ty: G.Ty) ?G.Value {
        var k = avail.len;
        while (k > 0) {
            k -= 1;
            const e = avail[k];
            const same = e.pointer == pointer or if (at) |r|
                e.root.slot == r.slot and e.root.exact and e.root.id == r.id and e.root.offset == r.offset
            else
                false;
            if (same and std.meta.eql(e.ty, ty)) return e.value;
        }
        return null;
    }

    /// Forget what a write of `bytes` at `pointer` may overwrite.
    fn clobber(s: *const Simplify, avail: *std.ArrayList(Available), at: Root, bytes: u32) void {
        if (bytes == 0) return;
        var keep: usize = 0;
        for (avail.items) |e| if (!s.mayAlias(at, bytes, e.root, e.ty.bytes())) {
            avail.items[keep] = e;
            keep += 1;
        };
        avail.shrinkRetainingCapacity(keep);
    }

    fn root(s: *const Simplify, pointer: G.Value) Root {
        var v = s.rep[n(pointer)];
        var offset: i64 = 0;
        for (0..16) |_| {
            const op = s.defOp(v) orelse break;
            switch (op.*) {
                .slot_addr => |slot| return .{ .slot = true, .id = n(slot), .offset = offset },
                .ptr_add => |p| {
                    const bits = s.literal(p[1]) orelse break;
                    offset +%= @bitCast(bits);
                    v = s.rep[n(p[0])];
                },
                else => break,
            }
        } else return .{ .slot = false, .id = n(v), .offset = offset, .exact = false };
        return .{ .slot = false, .id = n(v), .offset = offset };
    }

    fn privateSlot(s: *const Simplify, id: u32) bool {
        return s.ix.slot_use[id] != .escaping and !s.g.slots.items[id].exposed;
    }

    /// The alias query: storage identity only. Accesses rooted in different
    /// slots, or in disjoint ranges of one slot or one base address, are
    /// apart; a closed slot is apart from every access not rooted in it.
    fn mayAlias(s: *const Simplify, x: Root, p_bytes: u32, y: Root, q_bytes: u32) bool {
        if (!x.exact or !y.exact) return true;
        if (x.slot == y.slot and x.id == y.id) {
            const lo: i128 = x.offset;
            const other: i128 = y.offset;
            return lo < other + q_bytes and other < lo + p_bytes;
        }
        if (x.slot and y.slot) return false;
        if (x.slot and s.privateSlot(x.id)) return false;
        if (y.slot and s.privateSlot(y.id)) return false;
        return true;
    }

    fn pure(s: *Simplify, b: G.Block, i: usize, result: G.Value, op: G.Op) A.Error!void {
        if (s.pinned[n(result)]) return s.enter(b, result, op);
        const ty = s.g.ty(result);
        if (s.parts.fold) if (s.fold(op, ty)) |f| {
            s.counts.folded += 1;
            switch (f) {
                .value => |v| s.replace(i, result, v),
                .op => |new| {
                    try s.rewrite(i, new);
                },
            }
            return;
        };
        if (s.safe_fits.len != 0) switch (op) {
            .arithmetic => |x| if (x.checked_at) |at| {
                if (s.g.basic(at).term.?.check.pred == .fits and s.safeFits(at)) {
                    var total = x;
                    total.checked_at = null;
                    try s.rewrite(i, .{ .arithmetic = total });
                }
            },
            .numeric_convert => |c| if (ty.isFloat() and std.meta.eql(s.g.ty(c.value), G.word)) {
                const facts = Bounds.Facts.at(s.ix, b);
                if (facts.range(c.value).?.hi <= std.math.maxInt(i64)) {
                    Verify.signedFloat(s.name, s.ix, b, c.value, facts.edges());
                    s.acts[i] = .{ .signed_float = c.value };
                    s.edits += 1;
                }
            },
            else => {},
        };
        if (!s.parts.merge) return;
        if (op == .iconst or op == .fconst) {
            // The first constant of its bits and type stands for every other in keys.
            const gop = try s.constants.getOrPut(s.a, .{ .bits = if (op == .iconst) op.iconst else op.fconst, .ty = tyKey(ty) });
            if (!gop.found_existing) gop.value_ptr.* = result;
            return;
        }
        const key = keyOf(if (op == .arithmetic) try G.mapOp(op, Constants{ .s = s }, null) else op, ty) orelse return;
        const gop = try s.table.getOrPut(s.a, key);
        if (gop.found_existing) {
            var c = gop.value_ptr.*;
            var steps: usize = 0;
            while (c != Ix.unset and steps < max_steps) : (steps += 1) {
                const cand = s.candidates.items[c];
                const at = s.ix.def(cand.value).?.block;
                // One with its own constant only nearby: a value kept live
                // across a call or a body costs more than the operation.
                const near = op != .arithmetic or
                    std.meta.eql((try G.mapOp(s.defOp(cand.value).?.*, s, null)).arithmetic.operands, op.arithmetic.operands) or
                    s.callFreeFrom(cand.value, b, i);
                if (s.ix.dominates(at, b) and near) {
                    s.replace(i, result, cand.value);
                    s.counts.merged += 1;
                    return;
                }
                c = cand.next;
            }
        }
        try s.candidates.append(s.a, .{ .value = result, .next = if (gop.found_existing) gop.value_ptr.* else Ix.unset });
        gop.value_ptr.* = @intCast(s.candidates.items.len - 1);
    }

    /// No call between `v`'s definition and instruction `i` of `b`, in its
    /// own block or the one before, which immediately dominates `b`.
    fn callFreeFrom(s: *const Simplify, v: G.Value, b: G.Block, i: usize) bool {
        const at = s.ix.def(v).?;
        const from = s.g.basic(at.block).start + at.order;
        const here = s.g.basic(b);
        const ranges: [2][2]usize = if (at.block == b)
            .{ .{ from, i }, .{ 0, 0 } }
        else if (s.ix.idom[n(b)] == at.block and s.ix.preds(b).len == 1)
            .{ .{ from, s.g.basic(at.block).start + s.g.basic(at.block).count }, .{ here.start, i } }
        else
            return false;
        for (ranges) |r| for (s.g.insts.items[r[0]..r[1]]) |row| if (G.effects(row.op) == .call) return false;
        return true;
    }

    fn rewrite(s: *Simplify, i: usize, op: G.Op) A.Error!void {
        s.acts[i] = .{ .op = @intCast(s.ops.items.len) };
        try s.ops.append(s.a, op);
        s.edits += 1;
    }

    fn safeFits(s: *Simplify, at: G.Block) bool {
        if (s.safe_fits.len == 0) return false;
        const known = &s.safe_fits[n(at)];
        if (known.*) |holds| return holds;
        const pred = s.g.basic(at).term.?.check.pred.fits;
        const ty = s.g.ty(pred.operands[0]);
        if (ty.int.signed or pred.op == .div) {
            known.* = false;
            return false;
        }
        const holds = Bounds.Facts.at(s.ix, at).fits(pred.op, pred.operands) or s.farFits(at, pred.op, pred.operands);
        known.* = holds;
        return holds;
    }

    /// A loop's `i + 32 <= n` far above bounds `i += 32` below a long body:
    /// a sum of a constant, tested as a sum of a larger one.
    noinline fn farFits(s: *Simplify, at: G.Block, op: G.Arithmetic, operands: G.Pair) bool {
        if (op != .add or s.ix.constant(operands[1]) == null or s.ix.constant(operands[0]) != null) return false;
        const claim: FitsClaim = .{ .ix = s.ix, .op = op, .operands = operands };
        const found = Bounds.search(s.ix, at, claim) orelse return false;
        s.far_fits[n(at)] = found.side orelse return false; // the near walk saw every proof with no premise
        return true;
    }

    const FitsClaim = struct {
        ix: *const Ix.Index,
        op: G.Arithmetic,
        operands: G.Pair,

        pub fn holds(c: FitsClaim, facts: *const Bounds.Facts) bool {
            return facts.fits(c.op, c.operands);
        }

        pub fn bears(c: FitsClaim, t: Bounds.Facts.Test) bool {
            return Bounds.bears(c.ix, t, c.operands[0]);
        }
    };

    /// Enter a pinned value as a candidate for later identical operations.
    fn enter(s: *Simplify, b: G.Block, result: G.Value, op: G.Op) A.Error!void {
        _ = b;
        if (!s.parts.merge) return;
        const key = keyOf(if (op == .arithmetic) try G.mapOp(op, Constants{ .s = s }, null) else op, s.g.ty(result)) orelse return;
        const gop = try s.table.getOrPut(s.a, key);
        try s.candidates.append(s.a, .{ .value = result, .next = if (gop.found_existing) gop.value_ptr.* else Ix.unset });
        gop.value_ptr.* = @intCast(s.candidates.items.len - 1);
    }

    /// An operand as merging keys it: a constant as the first of its value,
    /// so `x -% 1` twice, each with its own `1`, is one operation.
    const Constants = struct {
        s: *const Simplify,

        pub fn value(c: Constants, v: G.Value) G.Value {
            const op = c.s.defOp(v) orelse return v;
            const bits = switch (op.*) {
                .iconst, .fconst => |bits| bits,
                else => return v,
            };
            return c.s.constants.get(.{ .bits = bits, .ty = tyKey(c.s.g.ty(v)) }) orelse v;
        }

        pub fn block(_: Constants, b: G.Block) G.Block {
            return b;
        }
    };

    /// Identical pure operations of one result type share a key. Constants
    /// and addresses are not merged: selection folds them into their uses.
    fn keyOf(op: G.Op, ty: G.Ty) ?Key {
        const t = tyKey(ty);
        return switch (op) {
            .ptr_add => |p| .{ .tag = 1, .sub = 0, .ty = t, .operands = .{ n(p[0]), n(p[1]), 0 } },
            .arithmetic => |x| blk: {
                var a = n(x.operands[0]);
                var b = n(x.operands[1]);
                switch (x.op) {
                    .add, .mul, .bit_and, .bit_or, .bit_xor => if (a > b) std.mem.swap(u32, &a, &b),
                    else => {},
                }
                break :blk .{ .tag = 2, .sub = @backingInt(x.op), .ty = t, .operands = .{ a, b, 0 } };
            },
            .compare => |c| blk: {
                var a = n(c.operands[0]);
                var b = n(c.operands[1]);
                if ((c.op == .eq or c.op == .ne) and a > b) std.mem.swap(u32, &a, &b);
                break :blk .{ .tag = 3, .sub = @backingInt(c.op), .ty = t, .operands = .{ a, b, 0 } };
            },
            .convert => |v| .{ .tag = 4, .sub = 0, .ty = t, .operands = .{ n(v), 0, 0 } },
            .numeric_convert => |c| .{ .tag = 5, .sub = 0, .ty = t, .operands = .{ n(c.value), 0, 0 } },
            .bitcast => |v| .{ .tag = 6, .sub = 0, .ty = t, .operands = .{ n(v), 0, 0 } },
            .select => |x| .{ .tag = 7, .sub = 0, .ty = t, .operands = .{ n(x.cond), n(x.yes), n(x.no) } },
            else => null,
        };
    }

    fn tyKey(ty: G.Ty) u16 {
        return switch (ty) {
            .bool_ => 1,
            .ptr => 2,
            .f32 => 3,
            .f64 => 4,
            .int => |i| 0x100 | @as(u16, i.bits) << 1 | @intFromBool(i.signed),
        };
    }

    // ---- folding ----

    /// The result of `op` at its operands where it is total there; never
    /// a division by zero, a signed `MIN / -1`, a shift by the width or
    /// more, or a conversion out of range: their checks fail at run time.
    fn fold(s: *const Simplify, op: G.Op, ty: G.Ty) ?Fold {
        switch (op) {
            .arithmetic => |x| {
                const l = s.literal(x.operands[0]);
                const r = s.literal(x.operands[1]);
                if (ty.isFloat()) {
                    if (l == null or r == null) return null;
                    return floatArithmetic(ty, x.op, l.?, r.?);
                }
                if (l != null and r != null) return intArithmetic(ty, x.op, l.?, r.?);
                if (x.op == .bit_or) if (s.rotation(x.operands, ty)) |rotl| return .{ .op = .{ .arithmetic = rotl } };
                return identity(ty, x.op, x.operands, l, r);
            },
            .compare => |c| {
                const t = s.g.ty(c.operands[0]);
                if (t.isFloat()) return null;
                if (c.operands[0] == c.operands[1]) return boolean(switch (c.op) {
                    .eq, .le, .ge => true,
                    .ne, .lt, .gt => false,
                });
                if (t == .ptr) {
                    // A frame slot's address, or one inside it, is never
                    // null: a cleanup's test of a result home it passed
                    // folds, and the home is left to loads and stores.
                    if ((c.op == .eq or c.op == .ne) and (s.isNull(c.operands[0]) and s.root(c.operands[1]).inSlot(s.g, 0) or
                        s.isNull(c.operands[1]) and s.root(c.operands[0]).inSlot(s.g, 0)))
                        return boolean(c.op == .ne);
                    if (!s.isNull(c.operands[0]) or !s.isNull(c.operands[1])) return null;
                    return boolean(c.op == .eq or c.op == .le or c.op == .ge);
                }
                return boolean(compareInts(t, c.op, s.literal(c.operands[0]) orelse return null, s.literal(c.operands[1]) orelse return null));
            },
            .convert => |v| {
                const from = s.g.ty(v);
                if (std.meta.eql(from, ty)) return .{ .value = v };
                return konst(ty, signedOf(from, s.literal(v) orelse return null));
            },
            .numeric_convert => |c| {
                const from = s.g.ty(c.value);
                if (ty != .int or from.isFloat()) return null;
                const x = signedOf(from, s.literal(c.value) orelse return null);
                if (x < ty.int.min() or x > ty.int.max()) return null;
                return konst(ty, x);
            },
            .bitcast => |v| {
                const bits = switch ((s.defOp(v) orelse return null).*) {
                    // A verified bitcast changes only the view of a word's bits; a
                    // second one back to the first type restores the value. One to
                    // a third type (`ptr` to `u64` to `f64`) stays.
                    .bitcast => |inner| return if (std.meta.eql(s.g.ty(inner), ty)) .{ .value = s.value(inner) } else null,
                    .iconst, .fconst => |raw| raw,
                    else => return null,
                };
                if (ty == .ptr) return null;
                const width = ty.bytes() * 8;
                const masked = if (width == 64) bits else bits & ((@as(u64, 1) << @intCast(width)) - 1);
                return .{ .op = if (ty.isFloat()) .{ .fconst = masked } else .{ .iconst = masked } };
            },
            .select => |x| {
                if (x.yes == x.no) return .{ .value = x.yes };
                const cond = s.literal(x.cond) orelse return null;
                return .{ .value = if (cond & 1 != 0) x.yes else x.no };
            },
            else => return null,
        }
    }

    /// `(x << k) | (x >> (w - k))` of an unsigned `x` is a rotation left by
    /// `k`: each shift's literal amount already passed its check.
    noinline fn rotation(s: *const Simplify, operands: G.Pair, ty: G.Ty) ?@FieldType(G.Op, "arithmetic") {
        if (ty != .int or ty.int.signed) return null;
        for (0..2) |k| {
            const left = s.defOp(s.rep[n(operands[k])]) orelse continue;
            const right = s.defOp(s.rep[n(operands[1 - k])]) orelse continue;
            if (left.* != .arithmetic or left.arithmetic.op != .shl or right.* != .arithmetic or right.arithmetic.op != .shr) continue;
            const x = left.arithmetic.operands[0];
            if (s.rep[n(x)] != s.rep[n(right.arithmetic.operands[0])]) continue;
            const a = s.literal(left.arithmetic.operands[1]) orelse continue;
            const b = s.literal(right.arithmetic.operands[1]) orelse continue;
            if (a == 0 or b == 0 or a + b != ty.int.bits) continue;
            return .{ .op = .rotl, .operands = .{ x, left.arithmetic.operands[1] } };
        }
        return null;
    }

    fn identity(ty: G.Ty, op: G.Arithmetic, operands: G.Pair, l: ?u64, r: ?u64) ?Fold {
        const a, const b = operands;
        const ones = canonical(ty, -1);
        if (r) |bits| {
            const zero = canonical(ty, 0) == bits;
            switch (op) {
                .add, .sub, .bit_or, .bit_xor, .shl, .shr => if (zero) return .{ .value = a },
                .rotl, .rotr => if (bits & (ty.int.bits - 1) == 0) return .{ .value = a },
                .mul, .div => if (canonical(ty, 1) == bits) return .{ .value = a },
                else => {},
            }
            if (zero and (op == .bit_and or op == .mul)) return konst(ty, 0);
            if (op == .bit_and and bits == ones) return .{ .value = a };
        }
        if (l) |bits| {
            const zero = canonical(ty, 0) == bits;
            switch (op) {
                .add, .bit_or, .bit_xor => if (zero) return .{ .value = b },
                .mul => if (canonical(ty, 1) == bits) return .{ .value = b },
                else => {},
            }
            if (zero and (op == .bit_and or op == .mul)) return konst(ty, 0);
            if (op == .bit_and and bits == ones) return .{ .value = b };
        }
        if (a == b) switch (op) {
            .sub, .bit_xor => return konst(ty, 0),
            .bit_and, .bit_or => return .{ .value = a },
            else => {},
        };
        return null;
    }

    // ---- terminators ----

    // Scan the decided instructions at most once, and only if a check
    // would otherwise become a jump to success.
    noinline fn countCheckRefs(s: *const Simplify) A.Error![]const u32 {
        const refs = try s.a.alloc(u32, s.g.blocks.items.len);
        @memset(refs, 0);
        for (s.g.insts.items, s.acts) |*inst, act| {
            const op = switch (act) {
                .keep => &inst.op,
                .op => |k| &s.ops.items[k],
                else => continue,
            };
            switch (op.*) {
                .arithmetic => |x| for ([_]?G.Block{ x.checked_at, x.overflow_at }) |at| if (at) |c| {
                    refs[n(c)] += 1;
                },
                .numeric_convert => |c| if (c.checked_at) |at| {
                    refs[n(at)] += 1;
                },
                else => {},
            }
        }
        return refs;
    }

    fn stillReferenced(s: *Simplify, b: G.Block) A.Error!bool {
        if (s.check_refs.len == 0) s.check_refs = try s.countCheckRefs();
        return s.check_refs[n(b)] != 0;
    }

    fn terminators(s: *Simplify) A.Error!void {
        for (s.ix.rpo) |b| s.terms[n(b)] = try s.decide(b, s.g.basic(b).term.?);
        // Forward again through what the first sweep decided for blocks
        // after each one: an edge it threaded may have left a block empty.
        var branches: u32 = 0;
        for (s.ix.rpo) |b| s.terms[n(b)] = switch (s.terms[n(b)].?) {
            .branch => |br| blk: {
                branches += 1;
                break :blk s.branchTo(b, br.cond, br.yes, br.no);
            },
            .jump => |e| s.jumpFrom(b, e.to, e.args),
            else => |term| term,
        };
        try s.resolveBlocked();
        const before = s.counts.threaded;
        if (s.parts.@"branch-bools") try s.threadBoolBranches();
        if (s.parts.switches and branches + (s.counts.threaded - before) >= min_switch_cases) try s.formSwitches();
        for (s.ix.rpo) |b| {
            if (!sameTerm(s.g.basic(b).term.?, s.terms[n(b)].?)) s.edits += 1;
        }
    }

    /// Walk backwards so forwarding a bool through successive short-circuit
    /// joins or an inlined return turns into a test at each original producer.
    /// Only ordinary jumps bind arguments; their operands are already evaluated.
    noinline fn threadBoolBranches(s: *Simplify) A.Error!void {
        var blocks = std.mem.reverseIterator(s.ix.rpo);
        const before = s.counts.threaded;
        while (blocks.next()) |b| {
            const term = s.terms[n(b)].?;
            if (term != .jump or term.jump.args.len == 0) continue;
            const edge = term.jump;
            const join = s.branchJoin(edge.to, s.terms[n(edge.to)].?) orelse continue;
            if (s.edge_uses.len == 0) try s.countEdgeUses();
            if (!s.branchOnly(edge.to, join.k, s.edge_uses)) continue;
            const arg = edge.args[join.k];
            const next = if (s.edgeLiteral(b, arg)) |yes|
                s.jumpFrom(b, if (yes) join.yes else join.no, &.{})
            else
                s.branchTo(b, arg, join.yes, join.no);
            s.countTermUses(term, false);
            s.countTermUses(next, true);
            s.terms[n(b)] = next;
            s.counts.threaded += 1;
        }
        if (s.counts.threaded == before) return;
        // Only a test's own edge carries this condition fact. A
        // forwarding block that has other work is not bypassed.
        for (s.ix.rpo) |b| {
            const term = s.terms[n(b)].?;
            if (term != .branch) continue;
            const br = term.branch;
            const yes = s.sameBoolEdge(br.yes, br.cond, true);
            const no = s.sameBoolEdge(br.no, br.cond, false);
            if (yes == br.yes and no == br.no) continue;
            const next = s.branchTo(b, br.cond, yes, no);
            s.countTermUses(term, false);
            s.countTermUses(next, true);
            s.terms[n(b)] = next;
        }
    }

    fn countTermUses(s: *const Simplify, term: G.Term, comptime add: bool) void {
        switch (term) {
            .branch => |br| bump(&s.edge_uses[n(br.cond)], add),
            .switch_ => |sw| bump(&s.edge_uses[n(sw.value)], add),
            .jump => |edge| for (edge.args) |arg| bump(&s.edge_uses[n(arg)], add),
            else => {},
        }
    }

    fn bump(use: *u32, comptime add: bool) void {
        if (add) use.* += 1 else use.* -= 1;
    }

    fn countEdgeUses(s: *Simplify) A.Error!void {
        s.edge_uses = try s.a.dupe(u32, s.ix.uses);
        for (s.ix.rpo) |b| {
            const old = s.g.basic(b).term.?;
            const next = s.terms[n(b)].?;
            if (sameTerm(old, next)) continue;
            s.countTermUses(old, false);
            s.countTermUses(next, true);
        }
    }

    fn sameBoolEdge(s: *const Simplify, to: G.Block, cond: G.Value, yes: bool) G.Block {
        const basic = s.g.basic(to);
        if (basic.count != 0 or basic.params.len != 0 or s.ix.header[n(to)]) return to;
        const term = s.terms[n(to)].?;
        if (term != .branch or s.value(term.branch.cond) != s.value(cond)) return to;
        return if (yes) term.branch.yes else term.branch.no;
    }

    const min_switch_cases = 4;
    const Equality = struct { value: G.Value, bits: u64, yes: G.Block, no: G.Block };

    fn equality(s: *const Simplify, b: G.Block) ?Equality {
        const term = s.terms[n(b)].?;
        if (term != .branch) return null;
        const br = term.branch;
        const op = s.defOp(s.value(br.cond)) orelse return null;
        if (op.* != .compare or (op.compare.op != .eq and op.compare.op != .ne)) return null;
        const x, const y = op.compare.operands;
        const subject, const bits = if (s.literal(y)) |k| .{ s.value(x), k } else .{ s.value(y), s.literal(x) orelse return null };
        const ty = s.g.ty(subject);
        if (ty != .int) return null;
        return if (op.compare.op == .eq)
            .{ .value = subject, .bits = bits & ty.int.mask(), .yes = br.yes, .no = br.no }
        else
            .{ .value = subject, .bits = bits & ty.int.mask(), .yes = br.no, .no = br.yes };
    }

    /// Bypass only a private block that computed one test and its literal.
    /// In particular no effects, proof metadata or definitions used outside
    /// it can be skipped, and a backedge never moves up to a different header.
    fn privateTest(s: *const Simplify, from: G.Block, to: G.Block) bool {
        if (s.ix.rank[n(to)] <= s.ix.rank[n(from)]) return false;
        const preds = s.ix.preds(to);
        if (preds.len != 1 or preds[0] != from) return false;
        const basic = s.g.basic(to);
        if (basic.params.len != 0 or basic.count > 2 or basic.term.? != .branch) return false;
        const cond = basic.term.?.branch.cond;
        const compare = s.ix.op(cond) orelse return false;
        if (compare.* != .compare) return false;
        for (s.g.insts.items[basic.start..][0..basic.count]) |inst| {
            const v = inst.result orelse return false;
            if (s.pinned[n(v)] or s.ix.uses[n(v)] != 1) return false;
            if (v != cond and (inst.op != .iconst or (v != compare.compare.operands[0] and v != compare.compare.operands[1]))) return false;
        }
        return true;
    }

    noinline fn formSwitches(s: *Simplify) A.Error!void {
        var incoming: []u32 = &.{};
        for (s.ix.rpo) |b| {
            // Shape screen: a chain head branches to a test block it alone enters.
            const term = s.terms[n(b)].?;
            if (term != .branch or !(s.testShaped(term.branch.yes) or s.testShaped(term.branch.no))) continue;
            if (s.equality(b)) |first| try s.formSwitch(b, first, &incoming);
        }
    }

    /// What `privateTest` needs of a block's own form, read without its definitions.
    fn testShaped(s: *const Simplify, b: G.Block) bool {
        const basic = s.g.basic(b);
        return basic.params.len == 0 and basic.count <= 2 and basic.term.? == .branch;
    }

    noinline fn formSwitch(s: *Simplify, head: G.Block, first: Equality, incoming: *[]u32) A.Error!void {
        if (incoming.*.len != 0 and incoming.*[n(head)] == 0 and head != .entry) return;
        if (!s.privateTest(head, first.no)) return;
        var keys: [64]u64 = undefined;
        var targets: [keys.len]G.Block = undefined;
        var blocks: [keys.len]G.Block = undefined;
        var count: usize = 0;
        var at = head;
        var eq = first;
        while (true) {
            // Moving an edge back into a loop could create another entry.
            if (s.ix.rank[n(eq.yes)] <= s.ix.rank[n(at)] or s.ix.rank[n(eq.no)] <= s.ix.rank[n(at)]) break;
            for (keys[0..count]) |key| {
                if (key == eq.bits) break;
            } else {
                blocks[count] = at;
                keys[count] = eq.bits;
                targets[count] = eq.yes;
                count += 1;
                const next = eq.no;
                if (count == keys.len or !s.privateTest(at, next) or (incoming.*.len != 0 and incoming.*[n(next)] != 1)) break;
                const after = s.equality(next) orelse break;
                if (after.value != first.value) break;
                at = next;
                eq = after;
                continue;
            }
            break;
        }
        const int = s.g.ty(first.value).int;
        if (count < min_switch_cases or !compactChain(int, keys[0..count], targets[0..count])) return;
        // Threading can add entries absent in the original index. Count
        // decided entries once, on demand, for a compact candidate.
        if (incoming.*.len == 0) {
            incoming.* = try s.a.alloc(u32, s.terms.len);
            @memset(incoming.*, 0);
            for (s.ix.rpo) |b| {
                var short: [2]G.Block = undefined;
                for (s.terms[n(b)].?.successors(&short)) |to| incoming.*[n(to)] += 1;
            }
            // A placement can write a definition into a block that held
            // only the test in the input. Treat it as an additional use of
            // that entry so we never bypass the new definition.
            for (s.seed_moves) |move| incoming.*[n(move.to)] += 1;
            for (s.placed_reads.items) |read| incoming.*[n(read.at)] += 1;
            for (blocks[1..count], 1..) |b, k| {
                if (incoming.*[n(b)] == 1) continue;
                count = k;
                break;
            }
            if (count < min_switch_cases or !compactChain(int, keys[0..count], targets[0..count])) return;
        }
        const default = s.equality(blocks[count - 1]).?.no;
        const out_keys = try s.a.dupe(u64, keys[0..count]);
        const out_targets = try s.a.alloc(G.Block, count + 1);
        @memcpy(out_targets[0..count], targets[0..count]);
        out_targets[count] = default;
        for (blocks[0..count]) |b| {
            const br = s.terms[n(b)].?.branch;
            incoming.*[n(br.yes)] -= 1;
            incoming.*[n(br.no)] -= 1;
        }
        for (out_targets) |to| incoming.*[n(to)] += 1;
        G.Switch.sort(out_keys, out_targets, int);
        s.terms[n(head)] = .{ .switch_ = .{ .value = first.value, .keys = out_keys, .targets = out_targets } };
    }

    /// Preserve the order of sparse tests: even a cold sparse tail can
    /// change the layout and allocation of the loop containing it. Nearby
    /// keys sharing a destination can justify more holes than distinct arms.
    fn compactChain(int: G.Ty.Int, keys: []const u64, targets: []const G.Block) bool {
        var low = int.orderKey(keys[0]);
        var high = low;
        for (keys[1..]) |key| {
            const at = int.orderKey(key);
            low = @min(low, at);
            high = @max(high, at);
        }
        if (high - low < keys.len * 5) return true;
        if (high - low >= keys.len * 16) return false;
        const first = targets[0];
        const other = for (targets[1..]) |to| {
            if (to != first) break to;
        } else first;
        for (targets) |to| if (to != first and to != other) return false;
        return true;
    }

    fn branchTo(s: *Simplify, b: G.Block, cond: G.Value, to_yes: G.Block, to_no: G.Block) G.Term {
        const yes = s.forward(to_yes);
        const no = s.forward(to_no);
        if (s.parts.branches and yes == no) {
            s.counts.resolved += 1;
            return s.jumpFrom(b, yes, &.{});
        }
        return .{ .branch = .{ .cond = cond, .yes = yes, .no = no } };
    }

    fn decide(s: *Simplify, b: G.Block, old: G.Term) A.Error!G.Term {
        switch (old) {
            .switch_ => |sw| {
                if (!s.parts.branches) return old;
                const bits = (s.literal(sw.value) orelse return old) & s.g.ty(sw.value).int.mask();
                const to = sw.targets[std.mem.indexOfScalar(u64, sw.keys, bits) orelse sw.keys.len];
                s.counts.resolved += 1;
                return s.jumpFrom(b, to, &.{});
            },
            .branch => |br| {
                if (s.parts.branches) {
                    if (s.literal(br.cond)) |bits| {
                        s.counts.resolved += 1;
                        return s.jumpFrom(b, if (bits & 1 != 0) br.yes else br.no, &.{});
                    }
                    if (br.yes == br.no) {
                        s.counts.resolved += 1;
                        return s.jumpFrom(b, br.yes, &.{});
                    }
                }
                if (s.parts.@"known-joins") {
                    const cond = s.value(br.cond);
                    const yes = s.threadTest(b, br.yes, &.{}, .{ .cond = cond, .yes = true });
                    const no = s.threadTest(b, br.no, &.{}, .{ .cond = cond, .yes = false });
                    return s.branchTo(b, br.cond, yes, no);
                }
                return s.branchTo(b, br.cond, br.yes, br.no);
            },
            .jump => |e| {
                if (s.parts.@"known-joins") {
                    const to = s.threadTest(b, e.to, e.args, null);
                    if (to != e.to) return s.jumpFrom(b, to, &.{});
                }
                return s.jumpFrom(b, e.to, e.args);
            },
            .check => |c| {
                if (!s.parts.branches) return old;
                if (c.fatal) {
                    if (s.safe_fits.len == 0 and s.places.dropped.len == 0) return old;
                    return s.discharge(b, old);
                }
                const holds = s.decideCheck(c.pred) orelse return old;
                if (holds and try s.stillReferenced(b)) return old;
                s.counts.resolved += 1;
                return .{ .jump = .{ .to = if (holds) c.success else c.failure } };
            },
            .ret, .ret_lanes, .panic => return old,
        }
    }

    /// The only path from a fatal check to a different terminator. Verify the
    /// actual replacement before forwarding can consume it.
    noinline fn discharge(s: *Simplify, b: G.Block, old: G.Term) A.Error!G.Term {
        const taken = s.places.edge(b) orelse if (old.check.pred == .slice) try s.sliceEdge(b, old.check.pred.slice) else null;
        if (taken == null and (old.check.pred != .fits or !s.safeFits(b))) return old;
        if (try s.stillReferenced(b)) return old;
        const proof: Verify.CheckWitness = if (taken) |edge|
            .{ .taken_bounds = edge.side }
        else if (s.far_fits.len != 0 and n(s.far_fits[n(b)]) != Ix.unset)
            .{ .unsigned_interval = one: {
                var edges: Bounds.Edges = .{ .len = 1 };
                edges.blocks[0] = s.far_fits[n(b)];
                break :one edges;
            } }
        else
            .{ .unsigned_interval = Bounds.Facts.at(s.ix, b).edges() };
        const next: G.Term = .{ .jump = .{ .to = old.check.success } };
        Verify.checkEdit(s.name, s.ix, b, next, proof, s.places.memory);
        s.counts.resolved += 1;
        return next;
    }

    /// A slice whose bounds its operands or one test prove, in a body
    /// whose index checks can go too.
    noinline fn sliceEdge(s: *Simplify, b: G.Block, slice: G.Slice) A.Error!?Places.CheckEdge {
        if (s.safe_fits.len == 0 or !s.parts.places) return null;
        try s.places.sliceWords(s.a, s.ix, slice);
        const found = if (s.places.memory) |memory|
            Bounds.search(s.ix, b, SliceClaim(Verify.Memory){ .slice = slice, .words = memory.* })
        else
            Bounds.search(s.ix, b, SliceClaim(Bounds.Values){ .slice = slice, .words = .{ .ix = s.ix } });
        return .{ .side = (found orelse return null).side };
    }

    fn SliceClaim(WordsOf: type) type {
        return struct {
            slice: G.Slice,
            words: WordsOf,

            pub fn holds(c: @This(), facts: *const Bounds.Facts) bool {
                return facts.slice(c.slice, c.words);
            }

            pub fn bears(c: @This(), t: Bounds.Facts.Test) bool {
                const ix = c.words.ix;
                const end = c.slice.end orelse return false;
                return Bounds.bears(ix, t, c.words.lane(end));
            }
        };
    }

    const EdgeTest = struct { cond: G.Value, yes: bool };
    /// May a known edge skip the join: `tests`, its test can be decided on
    /// an edge; `yes`/`no`, for that arm. `outside`: its definitions are
    /// used past it, `yes`/`no` set only once `sided`, at the first edge that
    /// decides the test. `blocked`: an edge knew an arm it could not skip to.
    const Skip = struct { tests: bool = false, yes: bool = false, no: bool = false, outside: bool = false, sided: bool = false, blocked: bool = false };
    /// Where the uses of a value outside its test lie (`Test`): `inside`,
    /// none there; `yes`/`no`, all under that arm of the test's branch.
    const Under = struct {
        inside: bool = true,
        yes: bool = true,
        no: bool = true,

        const nowhere: Under = .{ .inside = false, .yes = false, .no = false };

        fn within(x: Under, y: Under) Under {
            return .{ .inside = x.inside and y.inside, .yes = x.yes and y.yes, .no = x.no and y.no };
        }
    };
    const max_test_ops = 12;

    /// The blocks a test runs through from a block: it, then each block
    /// that only the one before enters, by a jump without arguments (a join
    /// promotion split from the test of its value), the last one ending in
    /// anything else.
    const Test = struct {
        blocks: [max_steps]G.Block = undefined,
        len: usize = 0,

        fn of(s: *const Simplify, from: G.Block) Test {
            var c: Test = .{};
            var at = from;
            while (true) {
                c.blocks[c.len] = at;
                c.len += 1;
                const term = s.g.basic(at).term.?;
                if (term != .jump or term.jump.args.len != 0 or c.len == max_steps) return c;
                at = term.jump.to;
                if (at == from or s.ix.preds(at).len != 1) return c;
            }
        }

        fn last(c: *const Test) G.Block {
            return c.blocks[c.len - 1];
        }

        fn find(c: *const Test, b: G.Block) ?usize {
            return std.mem.indexOfScalar(G.Block, c.blocks[0..c.len], b);
        }
    };

    /// Only thread original ordinary edges. Tests never create arguments or
    /// jump to a check successor; the chosen arm was already a branch target.
    fn threadTest(s: *Simplify, from: G.Block, to: G.Block, args: []const G.Value, taken: ?EdgeTest) G.Block {
        if (s.ix.header[n(to)] or s.ix.preds(to).len < 2) return to;
        return s.threadKnown(from, to, args, taken) orelse to;
    }

    noinline fn threadKnown(s: *Simplify, from: G.Block, to: G.Block, args: []const G.Value, taken: ?EdgeTest) ?G.Block {
        // Most joins define a value used after them: settle that once per
        // join before evaluating the test on each incoming edge.
        const known = &s.skippable[n(to)];
        if (known.* == null) known.* = s.skippableJoin(to, false);
        if (!known.*.?.tests) return null;
        const chain: Test = .of(s, to);
        const br = s.g.basic(chain.last()).term.?.branch;
        const query: Join = .{ .s = s, .from = from, .chain = &chain, .args = args, .taken = taken };
        const yes = (query.bits(br.cond, max_steps) orelse return null) & 1 != 0;
        // Where the values used past the join are used costs a walk of the
        // body: only once an edge decides its test.
        if (known.*.?.outside and !known.*.?.sided) known.* = s.skippableJoin(to, true);
        if (!(if (yes) known.*.?.yes else known.*.?.no)) {
            known.*.?.blocked = true;
            s.any_blocked = true;
            return null;
        }
        s.counts.threaded += 1;
        return if (yes) br.yes else br.no;
    }

    /// A join that edges reached knowing their arm but could not skip, its
    /// values being used under that arm, tests nothing when every edge
    /// still reaching it takes the same arm: the optional an inlined lookup
    /// returns, absent edges threaded past it, present ones left. Edges are
    /// the decided ones, from every input block: one from a block no longer
    /// reached only keeps the test.
    fn resolveBlocked(s: *Simplify) A.Error!void {
        if (!s.any_blocked) return;
        const Seen = enum(u8) { blocked, none, yes, no, mixed };
        const seen = try s.a.alloc(Seen, s.g.blocks.items.len);
        for (seen, s.skippable) |*at, known| at.* = if (known != null and known.?.blocked) .blocked else .none;
        for (s.ix.rpo) |b| {
            const term = s.terms[n(b)].?;
            var short: [2]G.Block = undefined;
            for (term.successors(&short)) |to| {
                const at = &seen[n(to)];
                if (at.* == .none or at.* == .mixed) continue;
                const chain: Test = .of(s, to);
                const query: Join = switch (term) {
                    .jump => |e| .{ .s = s, .from = b, .chain = &chain, .args = e.args, .taken = null },
                    .branch => |br| if (br.yes != br.no)
                        .{ .s = s, .from = b, .chain = &chain, .args = &.{}, .taken = .{ .cond = s.value(br.cond), .yes = to == br.yes } }
                    else {
                        at.* = .mixed;
                        continue;
                    },
                    else => {
                        at.* = .mixed;
                        continue;
                    },
                };
                const bits = query.bits(s.g.basic(chain.last()).term.?.branch.cond, max_steps) orelse {
                    at.* = .mixed;
                    continue;
                };
                const arm: Seen = if (bits & 1 != 0) .yes else .no;
                at.* = if (at.* == .blocked or at.* == arm) arm else .mixed;
            }
        }
        for (seen, 0..) |arm, k| {
            if (arm != .yes and arm != .no) continue;
            const last = Test.of(s, @fromBackingInt(@intCast(k))).last();
            const br = s.g.basic(last).term.?.branch;
            s.counts.resolved += 1;
            s.terms[n(last)] = s.jumpFrom(last, if (arm == .yes) br.yes else br.no, &.{});
        }
    }

    const Join = struct {
        s: *const Simplify,
        from: G.Block,
        chain: *const Test,
        args: []const G.Value,
        taken: ?EdgeTest,

        fn bits(j: Join, v: G.Value, fuel: usize) ?u64 {
            if (fuel == 0) return null;
            const s = j.s;
            const r = s.value(v);
            const ty = s.g.ty(r);
            if (ty != .bool_ and (ty != .int or ty.bytes() > 4)) return null;
            if (s.literal(r)) |k| return k;
            const d = s.ix.def(r).?;
            // Only the join has parameters: the blocks after it are entered without arguments.
            _ = j.chain.find(d.block) orelse return j.incoming(r);
            if (d.order == 0) return j.incoming(s.value(j.args[n(r) - s.g.basic(j.chain.blocks[0]).params.start]));
            return switch (s.defOp(r).?.*) {
                .compare => |c| blk: {
                    const t = s.g.ty(c.operands[0]);
                    if (t != .bool_ and (t != .int or t.bytes() > 4)) return null;
                    const x = j.bits(c.operands[0], fuel - 1) orelse return null;
                    const y = j.bits(c.operands[1], fuel - 1) orelse return null;
                    break :blk @intFromBool(compareInts(t, c.op, x, y));
                },
                .select => |x| j.bits(if ((j.bits(x.cond, fuel - 1) orelse return null) & 1 != 0) x.yes else x.no, fuel - 1),
                .convert => |x| canonical(ty, signedOf(s.g.ty(x), j.bits(x, fuel - 1) orelse return null)),
                .load => |l| j.load(l.pointer, ty),
                else => null,
            };
        }

        fn incoming(j: Join, r: G.Value) ?u64 {
            const s = j.s;
            if (s.literal(r)) |k| return k;
            if (j.taken) |t| if (s.testFact(r, t, true)) |k| return k;
            return s.edgeFact(j.from, r, true);
        }

        fn load(j: Join, pointer: G.Value, ty: G.Ty) ?u64 {
            const s = j.s;
            const lane = s.closedLane(pointer, ty.bytes()) orelse return null;
            // The join itself must contain no writes. From the incoming
            // edge, stop at the first possible clobber or an ambiguous path.
            var at = j.from;
            var fuel: usize = 24;
            for (0..max_steps) |_| {
                const basic = s.g.basic(at);
                var rows = std.mem.reverseIterator(s.g.insts.items[basic.start..][0..basic.count]);
                while (rows.next()) |row| {
                    if (fuel == 0) return null;
                    fuel -= 1;
                    switch (row.op) {
                        .store => |w| {
                            const dest = s.root(w.pointer);
                            const stored = s.g.ty(w.value);
                            if (!s.mayAlias(dest, stored.bytes(), lane, ty.bytes())) continue;
                            if (!std.meta.eql(stored, ty) or !dest.exact or !dest.slot or dest.offset != lane.offset) return null;
                            return s.literal(w.value);
                        },
                        .mem_copy => |w| if (s.mayAlias(s.root(w.dest), w.bytes, lane, ty.bytes())) return null,
                        .mem_fill => |w| {
                            const dest = s.root(w.dest);
                            if (!s.mayAlias(dest, w.bytes, lane, ty.bytes())) continue;
                            if (!dest.exact or !dest.slot or dest.offset > lane.offset or
                                lane.offset + ty.bytes() > @as(i128, dest.offset) + w.bytes) return null;
                            return if (s.literal(w.byte) == 0) 0 else null;
                        },
                        // A closed slot has no markers and cannot reach a call.
                        else => if (G.effects(row.op) == .write) return null,
                    }
                }
                const preds = s.ix.preds(at);
                if (preds.len != 1) break;
                at = preds[0];
            }
            return null;
        }
    };

    /// All skipped instructions must be harmless. An edge may skip the join
    /// for an arm when the test's definitions (including the join's
    /// parameters) are used only inside it or under the other arm, entered
    /// only from the test: every path to such a use still runs the test
    /// after the skipping edge.
    fn skippableJoin(s: *Simplify, to: G.Block, comptime sides: bool) Skip {
        const chain: Test = .of(s, to);
        const term = s.g.basic(chain.last()).term.?;
        if (term != .branch) return .{};
        var local: LocalUses = .{ .s = s, .chain = &chain };
        var total: u32 = 0;
        for (chain.blocks[0..chain.len], 0..) |b, k| {
            local.base[k] = total;
            total += s.g.basic(b).count;
        }
        if (total > max_test_ops) return .{};
        _ = G.mapTerm(term, &local, null) catch unreachable;
        var past: Under = .{};
        var k = chain.len;
        while (k > 0) {
            k -= 1;
            const basic = s.g.basic(chain.blocks[k]);
            var rows = std.mem.reverseIterator(s.g.insts.items[basic.start..][0..basic.count]);
            var index = local.base[k] + basic.count;
            while (rows.next()) |row| {
                index -= 1;
                const r = row.result orelse return .{};
                if (s.pinned[n(r)]) return .{};
                switch (row.op) {
                    .iconst, .slot_addr, .ptr_add, .convert, .select => {},
                    .compare => |c| if (s.g.ty(c.operands[0]).isFloat()) return .{},
                    .load => |l| if (s.closedLane(l.pointer, s.g.ty(r).bytes()) == null) return .{},
                    else => return .{},
                }
                if (local.ops[index] != s.ix.uses[n(r)]) past = past.within(if (sides) s.usedUnder(r) else .nowhere);
                _ = G.mapOp(row.op, &local, null) catch unreachable;
            }
        }
        const params = s.g.basic(to).params;
        for (params.start..params.start + params.len, 0..) |p, i| {
            if (s.pinned[p]) return .{};
            if (local.params[i] != s.ix.uses[p]) past = past.within(if (sides) s.usedUnder(@fromBackingInt(@intCast(p))) else .nowhere);
        }
        const br = term.branch;
        const alone = struct {
            fn arm(ix: *const Ix.Index, j: G.Block, b: G.Block) bool {
                return b != j and ix.preds(b).len == 1;
            }
        }.arm;
        return .{
            .tests = true,
            .yes = past.inside or (past.no and alone(s.ix, to, br.no)),
            .no = past.inside or (past.yes and alone(s.ix, to, br.yes)),
            .outside = !past.inside,
            .sided = sides,
        };
    }

    /// Where the uses of `v` outside the test from its block lie. One walk
    /// over the body, at the first need.
    fn usedUnder(s: *Simplify, v: G.Value) Under {
        if (!s.under_done) {
            s.under_done = true;
            @memset(s.under, .{});
            var walk: UnderWalk = .{ .s = s, .at = .entry };
            for (s.ix.rpo) |b| {
                walk.at = b;
                const basic = s.g.basic(b);
                for (s.g.insts.items[basic.start..][0..basic.count]) |*row| _ = G.mapOp(row.op, &walk, null) catch unreachable;
                _ = G.mapTerm(basic.term.?, &walk, null) catch unreachable;
            }
            // A receipt's use is in no block.
            for (s.g.item_bounds.items) |item| {
                s.under[n(item.pointer)] = .nowhere;
                if (item.backing == .descriptor) s.under[n(item.backing.descriptor.base)] = .nowhere;
            }
        }
        return s.under[n(v)];
    }

    const UnderWalk = struct {
        s: *Simplify,
        at: G.Block,

        pub fn value(w: *UnderWalk, v: G.Value) G.Value {
            const s = w.s;
            const d = s.ix.def(v) orelse return v;
            if (d.block == w.at) return v;
            const chain: Test = .of(s, d.block);
            if (chain.find(w.at) != null) return v;
            const u = &s.under[n(v)];
            u.inside = false;
            const term = s.g.basic(chain.last()).term.?;
            if (term == .branch) {
                u.yes = u.yes and s.ix.dominates(term.branch.yes, w.at);
                u.no = u.no and s.ix.dominates(term.branch.no, w.at);
            }
            return v;
        }

        pub fn block(_: *UnderWalk, b: G.Block) G.Block {
            return b;
        }
    };

    /// Uses inside a test, by its instructions' positions across its
    /// blocks and by the join's parameters.
    const LocalUses = struct {
        s: *const Simplify,
        chain: *const Test,
        base: [max_steps]u32 = undefined,
        ops: [max_test_ops]u32 = @splat(0),
        params: [G.max_params]u32 = @splat(0),

        pub fn value(u: *LocalUses, v: G.Value) G.Value {
            const d = u.s.ix.def(v).?;
            const k = u.chain.find(d.block) orelse return v;
            if (d.order != 0) u.ops[u.base[k] + d.order - 1] += 1 else u.params[n(v) - u.s.g.basic(d.block).params.start] += 1;
            return v;
        }

        pub fn block(_: *LocalUses, b: G.Block) G.Block {
            return b;
        }
    };

    fn closedLane(s: *const Simplify, p: G.Value, bytes: u32) ?Root {
        const lane = s.root(p);
        if (!lane.inSlot(s.g, bytes) or s.ix.slot_use[lane.id] != .closed or s.g.slots.items[lane.id].exposed) return null;
        return lane;
    }

    /// A block whose parameter `k` is only its own branch's condition: no
    /// instructions, not a loop header, every other parameter unused.
    const BoolJoin = struct { k: usize, yes: G.Block, no: G.Block };

    fn boolJoin(s: *const Simplify, j: G.Block) ?BoolJoin {
        const join = s.branchJoin(j, s.g.basic(j).term.?) orelse return null;
        return if (s.branchOnly(j, join.k, s.ix.uses)) join else null;
    }

    fn branchJoin(s: *const Simplify, j: G.Block, term: G.Term) ?BoolJoin {
        const basic = s.g.basic(j);
        if (basic.count != 0 or basic.params.len == 0 or s.ix.header[n(j)]) return null;
        if (term != .branch or term.branch.yes == term.branch.no) return null;
        const cond = n(term.branch.cond);
        if (cond < basic.params.start or cond >= basic.params.start + basic.params.len) return null;
        return .{ .k = cond - basic.params.start, .yes = term.branch.yes, .no = term.branch.no };
    }

    fn branchOnly(s: *const Simplify, j: G.Block, k: usize, uses: []const u32) bool {
        const params = s.g.basic(j).params;
        for (0..params.len) |i| {
            const p = params.start + i;
            if (s.pinned[p] or uses[p] != @intFromBool(i == k)) return false;
        }
        return true;
    }

    /// The jump that ends `b`, through `bool` joins its arguments decide
    /// and empty blocks.
    fn jumpFrom(s: *Simplify, b: G.Block, to: G.Block, args: []const G.Value) G.Term {
        var target = to;
        var passed = args;
        for (0..max_steps) |_| {
            if (s.parts.thread) if (s.boolJoin(target)) |join| {
                if (s.edgeLiteral(b, passed[join.k])) |yes| {
                    s.counts.threaded += 1;
                    target = if (yes) join.yes else join.no;
                    passed = &.{};
                    continue;
                }
            };
            const next = s.forwardOnce(target) orelse break;
            if (next.args.len != 0 and passed.len != 0) break;
            s.counts.forwarded += 1;
            target = next.to;
            passed = next.args;
            // The join an empty block passes values to, as from `b`.
            if (s.parts.@"known-joins" and passed.len != 0) {
                const known = s.threadTest(b, target, passed, null);
                if (known != target) {
                    target = known;
                    passed = &.{};
                }
            }
        }
        return .{ .jump = .{ .to = target, .args = passed } };
    }

    /// The jump of an empty block without parameters.
    fn forwardOnce(s: *const Simplify, e: G.Block) ?G.Edge {
        if (!s.parts.forward or e == .entry) return null;
        const basic = s.g.basic(e);
        if (basic.count != 0 or basic.params.len != 0) return null;
        const term = s.terms[n(e)] orelse basic.term.?;
        if (term != .jump or term.jump.to == e) return null;
        return term.jump;
    }

    /// A branch target through empty blocks that pass no arguments.
    fn forward(s: *Simplify, to: G.Block) G.Block {
        var target = to;
        for (0..max_steps) |_| {
            const next = s.forwardOnce(target) orelse break;
            if (next.args.len != 0) break;
            s.counts.forwarded += 1;
            target = next.to;
        }
        return target;
    }

    /// The value `v` has at the end of `b`, when it is a `bool` literal or
    /// the condition of a branch every path to `b` takes one way.
    fn edgeLiteral(s: *const Simplify, b: G.Block, v: G.Value) ?bool {
        const bits = s.literal(v) orelse s.edgeFact(b, s.value(v), false) orelse return null;
        return bits & 1 != 0;
    }

    fn edgeFact(s: *const Simplify, from: G.Block, v: G.Value, comptime exact: bool) ?u64 {
        var at = from;
        for (0..max_steps) |_| {
            const preds = s.ix.preds(at);
            if (preds.len != 1) return null;
            const p = preds[0];
            switch (s.g.basic(p).term.?) {
                .branch => |br| if (br.yes != br.no) {
                    if (s.testFact(v, .{ .cond = s.value(br.cond), .yes = at == br.yes }, exact)) |k| return k;
                },
                .jump, .check, .switch_ => {},
                .ret, .ret_lanes, .panic => unreachable,
            }
            at = p;
        }
        return null;
    }

    fn testFact(s: *const Simplify, v: G.Value, taken: EdgeTest, comptime exact: bool) ?u64 {
        if (taken.cond == v) return @intFromBool(taken.yes);
        if (!exact) return null;
        const op = s.defOp(taken.cond) orelse return null;
        if (op.* != .compare or op.compare.op != (if (taken.yes) G.Comparison.eq else .ne)) return null;
        const x, const y = op.compare.operands;
        if (s.value(x) == v) return s.literal(y);
        if (s.value(y) == v) return s.literal(x);
        return null;
    }

    fn decideCheck(s: *const Simplify, pred: G.Check) ?bool {
        switch (pred) {
            .fits => |f| {
                const ty = s.g.ty(f.operands[0]);
                const x = signedOf(ty, s.literal(f.operands[0]) orelse return null);
                const y = signedOf(ty, s.literal(f.operands[1]) orelse return null);
                const exact: i256 = switch (f.op) {
                    .add => x + y,
                    .sub => x - y,
                    .mul => x * y,
                    .div => if (y == 0) return null else @divTrunc(x, y),
                    else => return null,
                };
                return exact >= ty.int.min() and exact <= ty.int.max();
            },
            .nonzero => |v| return (s.literal(v) orelse return null) & mask(s.g.ty(v)) != 0,
            .conversion => |c| {
                const from = s.g.ty(c.value);
                if (c.to != .int or from.isFloat()) return null;
                const x = signedOf(from, s.literal(c.value) orelse return null);
                return x >= c.to.int.min() and x <= c.to.int.max();
            },
            .unsigned_limit => |l| return (s.literal(l.value) orelse return null) & mask(s.g.ty(l.value)) <= l.bound,
            .index => |p| return (s.literal(p[0]) orelse return null) < (s.literal(p[1]) orelse return null),
            .slice => return null,
            .byte_order => |b| return (s.literal(b.count) orelse return null) == b.width,
        }
    }

    // ---- dead code ----

    fn deadCode(s: *Simplify, lay: Rebuild.Layout) A.Error!void {
        const live = try s.a.alloc(bool, s.g.types.items.len);
        @memset(live, false);
        const mark: Mark = .{ .rep = s.rep, .live = live };
        const memory = if (s.places.dropped.len != 0) s.places.memory else null;
        const private_write = if (memory) |words| words.private_write else &.{};
        const reaching = if (memory) |words| words.reaching else &.{};
        const needed = try s.a.alloc(bool, private_write.len);
        @memset(needed, false);
        // A placed read uses its base, which may be an address at the entry.
        for (s.placed_reads.items) |read| _ = mark.value(read.home);
        // A use precedes its defining instruction in this walk. Even on a
        // back edge the jump reads an argument, not the target's parameter.
        var blocks = std.mem.reverseIterator(lay.rpo);
        while (blocks.next()) |b| {
            _ = G.mapTerm(s.terms[n(b)].?, mark, null) catch unreachable;
            const basic = s.g.basic(b);
            var i = basic.start + basic.count;
            while (i > basic.start) {
                i -= 1;
                const act = &s.acts[i];
                // A dropped read was placed before its loop by `inputWords`.
                if (act.* == .value or act.* == .drop) continue;
                const inst = &s.g.insts.items[i];
                const op = if (act.* == .op) &s.ops.items[act.op] else &inst.op;
                const dead = if (inst.result) |r|
                    !live[n(r)] and s.deletable(op, r)
                else
                    needed.len != 0 and private_write[i] and !needed[i];
                if (dead) {
                    act.* = .drop;
                    s.counts.dead += 1;
                    s.edits += 1;
                    continue;
                }
                if (needed.len != 0 and op.* == .load) {
                    const writer = reaching[i];
                    if (writer != Ix.unset) needed[writer] = true;
                }
                _ = G.mapOp(op.*, mark, null) catch unreachable;
            }
        }
    }

    /// Pure operations, reads of a slot and reads inside a static object
    /// go when unused.
    fn deletable(s: *const Simplify, op: *const G.Op, result: G.Value) bool {
        return switch (G.effects(op.*)) {
            .pure => true,
            .read => s.root(op.load.pointer).slot or s.ix.inStatic(op.load.pointer, s.g.ty(result).bytes()),
            else => false,
        };
    }
};

/// Marks the representatives of the values an operation names as live.
const Mark = struct {
    rep: []const G.Value,
    live: []bool,

    pub fn value(m: Mark, v: G.Value) G.Value {
        m.live[n(m.rep[n(v)])] = true;
        return v;
    }

    pub fn block(_: Mark, b: G.Block) G.Block {
        return b;
    }
};

fn sameTerm(x: G.Term, y: G.Term) bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    return switch (x) {
        .jump => |e| e.to == y.jump.to and std.mem.eql(G.Value, e.args, y.jump.args),
        .branch => |b| std.meta.eql(b, y.branch),
        else => true,
    };
}

fn mask(ty: G.Ty) u64 {
    const width = ty.bytes() * 8;
    return if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
}

/// A literal's value at its type: the low bits, sign- or zero-extended.
fn signedOf(ty: G.Ty, bits: u64) i256 {
    return switch (ty) {
        .int => |i| if (i.signed) blk: {
            const shift: u6 = @intCast(64 - @as(u7, @intCast(i.bits)));
            break :blk @as(i64, @bitCast(bits << shift)) >> shift;
        } else bits & mask(ty),
        else => bits & mask(ty),
    };
}

/// `v` wrapped to the type's width, as translation writes literals: signed
/// ones sign-extended to 64 bits, unsigned ones and `bool` zero-extended.
fn canonical(ty: G.Ty, v: i256) u64 {
    const bits: u64 = @truncate(@as(u256, @bitCast(v)));
    return @truncate(@as(u256, @bitCast(signedOf(ty, bits))));
}

fn compareInts(ty: G.Ty, op: G.Comparison, l: u64, r: u64) bool {
    const x = signedOf(ty, l);
    const y = signedOf(ty, r);
    return switch (op) {
        .eq => x == y,
        .ne => x != y,
        .lt => x < y,
        .le => x <= y,
        .gt => x > y,
        .ge => x >= y,
    };
}

fn intArithmetic(ty: G.Ty, op: G.Arithmetic, l: u64, r: u64) ?Fold {
    const x = signedOf(ty, l);
    const y = signedOf(ty, r);
    const width = ty.int.bits;
    return konst(ty, switch (op) {
        .add => x + y,
        .sub => x - y,
        .mul => x * y,
        .bit_and => x & y,
        .bit_or => x | y,
        .bit_xor => x ^ y,
        .div => if (y == 0 or (x == ty.int.min() and y == -1 and ty.int.signed)) return null else @divTrunc(x, y),
        .rem => if (y == 0 or (x == ty.int.min() and y == -1 and ty.int.signed)) return null else @rem(x, y),
        .shl => if (y < 0 or y >= width) return null else x << @intCast(y),
        .shr => if (y < 0 or y >= width) return null else x >> @intCast(y),
        .rotl, .rotr => rotate(ty, op == .rotl, l, r),
    });
}

/// `l`'s bits rotated by `r`'s modulo `ty`'s width, a power of two, so a negative `r`
/// rotates the other way.
fn rotate(ty: G.Ty, left: bool, l: u64, r: u64) i256 {
    const width: u7 = @intCast(ty.int.bits);
    const x = l & mask(ty);
    const k: u7 = @intCast(r % width);
    if (k == 0) return x;
    const up: u7 = if (left) k else width - k;
    return ((x << @intCast(up)) | (x >> @intCast(width - up))) & mask(ty);
}

fn floatArithmetic(ty: G.Ty, op: G.Arithmetic, l: u64, r: u64) ?Fold {
    @setFloatMode(.strict);
    return switch (ty) {
        .f32 => floatIn(f32, op, l, r),
        .f64 => floatIn(f64, op, l, r),
        else => null,
    };
}

/// Finite operands and a finite result only: no NaN payload is chosen.
fn floatIn(comptime F: type, op: G.Arithmetic, l: u64, r: u64) ?Fold {
    @setFloatMode(.strict);
    const Bits = if (F == f32) u32 else u64;
    const x: F = @bitCast(@as(Bits, @truncate(l)));
    const y: F = @bitCast(@as(Bits, @truncate(r)));
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return null;
    const z: F = switch (op) {
        .add => x + y,
        .sub => x - y,
        .mul => x * y,
        .div => if (y == 0) return null else x / y,
        else => return null,
    };
    if (!std.math.isFinite(z)) return null;
    return .{ .op = .{ .fconst = @as(Bits, @bitCast(z)) } };
}

const Fold = union(enum) { value: G.Value, op: G.Op };

fn konst(ty: G.Ty, v: i256) Fold {
    return .{ .op = .{ .iconst = canonical(ty, v) } };
}

fn boolean(b: bool) Fold {
    return .{ .op = .{ .iconst = @intFromBool(b) } };
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}

// ---- fixtures: each rule on a small body, its output verified ----

const testing = std.testing;
const verify = @import("../verify.zig");

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    counts: Counts = .{},
    parts: Parts = .{},

    fn init() Fixture {
        return .{ .arena = .init(testing.allocator) };
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
    }

    fn graph(f: *Fixture, params: []const G.Ty, result: ?G.Ty) !G.Graph {
        return G.Graph.init(f.arena.allocator(), .{ .params = params, .result = result });
    }

    /// The verified output, or null when simplify left `g` alone.
    fn simplified(f: *Fixture, g: *const G.Graph) !?G.Graph {
        try verify.body(g, &.{}, &.{}, 0, 0, 0);
        var fault: Ix.Fault = .{};
        var ix = try Ix.build(f.arena.allocator(), g, &fault);
        const out = try run(f.arena.allocator(), g, &ix, f.parts, &f.counts);
        if (out) |o| try verify.body(&o, &.{}, &.{}, 0, 0, 0);
        return out;
    }
};

fn word(g: *G.Graph, v: u64) !G.Value {
    return g.emit(G.word, .{ .iconst = v });
}

fn retConst(g: *const G.Graph) ?u64 {
    const ret = g.basic(.entry).term.?.ret.?;
    for (g.insts.items) |i| if (i.result == ret and i.op == .iconst) return i.op.iconst;
    return null;
}

test "folds literals and identities, drops what is unused" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{G.word}, G.word);
    const x: G.Value = @fromBackingInt(0);
    const two = try word(&g, 2);
    const three = try word(&g, 3);
    const five = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ two, three } } });
    _ = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ x, three } } });
    const zero = try word(&g, 0);
    const same = try g.emit(G.word, .{ .arithmetic = .{ .op = .bit_or, .operands = .{ five, zero } } });
    g.end(.{ .ret = same });
    const out = (try f.simplified(&g)).?;
    try testing.expectEqual(@as(?u64, 5), retConst(&out));
    try testing.expectEqual(@as(usize, 1), out.insts.items.len);
    try testing.expectEqual(@as(u32, 2), f.counts.folded);
}

test "integer folds wrap at the type's width and keep partial operations" {
    const i8_: G.Ty = .{ .int = .{ .bits = 8, .signed = true } };
    const u8_: G.Ty = .{ .int = .{ .bits = 8, .signed = false } };
    try testing.expectEqual(@as(u64, @bitCast(@as(i64, -128))), intArithmetic(i8_, .add, 127, 1).?.op.iconst);
    try testing.expectEqual(@as(u64, 0), intArithmetic(u8_, .add, 255, 1).?.op.iconst);
    try testing.expect(intArithmetic(i8_, .div, canonical(i8_, -128), canonical(i8_, -1)) == null);
    try testing.expect(intArithmetic(i8_, .rem, 5, 0) == null);
    try testing.expect(intArithmetic(u8_, .shl, 1, 8) == null);
    try testing.expectEqual(canonical(i8_, -2), intArithmetic(i8_, .shr, canonical(i8_, -3), 1).?.op.iconst);
    try testing.expectEqual(canonical(i8_, -1), intArithmetic(i8_, .rem, canonical(i8_, -7), 3).?.op.iconst);
    // A rotate's amount is taken modulo the width, so none fails.
    const u64_: G.Ty = .{ .int = .{ .bits = 64, .signed = false } };
    try testing.expectEqual(@as(u64, 0x03), intArithmetic(u8_, .rotl, 0x81, 1).?.op.iconst);
    try testing.expectEqual(@as(u64, 0x03), intArithmetic(u8_, .rotl, 0x81, 9).?.op.iconst);
    try testing.expectEqual(@as(u64, 0x81), intArithmetic(u8_, .rotr, 0x81, 8).?.op.iconst);
    try testing.expectEqual(@as(u64, 1) << 63, intArithmetic(u64_, .rotr, 1, 1).?.op.iconst);
    try testing.expectEqual(@as(u64, 1), intArithmetic(i8_, .rotl, canonical(i8_, -128), 1).?.op.iconst);
    try testing.expectEqual(canonical(i8_, -128), intArithmetic(i8_, .rotr, 1, canonical(i8_, -7)).?.op.iconst);
    try testing.expect(floatIn(f64, .div, @bitCast(@as(f64, 1)), @bitCast(@as(f64, 0))) == null);
    try testing.expectEqual(@as(u64, @as(u32, @bitCast(@as(f32, 16777216)))), floatIn(f32, .add, @as(u32, @bitCast(@as(f32, 16777216))), @as(u32, @bitCast(@as(f32, 1)))).?.op.fconst);
}

test "two bitcasts cancel only back to the first type" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{.ptr}, .f64);
    const bits = try g.emit(G.word, .{ .bitcast = @fromBackingInt(0) });
    g.end(.{ .ret = try g.emit(.f64, .{ .bitcast = bits }) });
    if (try f.simplified(&g)) |out| try testing.expect(out.ty(out.basic(.entry).term.?.ret.?) == .f64);
}

test "a division by a literal zero stays for its check to panic" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{}, G.word);
    const seven = try word(&g, 7);
    const zero = try word(&g, 0);
    const site: G.Site = .{ .file = "t.kova", .line = 1, .col = 1 };
    const at = try g.guard(.{ .nonzero = zero }, site);
    const q = try g.emit(G.word, .{ .arithmetic = .{ .op = .div, .operands = .{ seven, zero }, .checked_at = at } });
    g.end(.{ .ret = q });
    const out = (try f.simplified(&g)) orelse g;
    var divides = false;
    for (out.insts.items) |i| divides = divides or (i.op == .arithmetic and i.op.arithmetic.op == .div);
    try testing.expect(divides);
    try testing.expect(out.basic(.entry).term.? == .check);
}

test "the hash seed is read once, out of a loop that runs" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{}, G.word);
    const n_ = try word(&g, 10);
    const head = try g.blockWith(&.{ G.word, G.word });
    const body = try g.block();
    const exit = try g.block();
    const seed: G.Op = .{ .runtime_call = .{ .callee = .hash_seed, .args = &.{} } };
    const zero = try word(&g, 0);
    try g.jumpWith(head, &.{ zero, zero });
    g.begin(head);
    const i = g.param(head, 0);
    const sum = g.param(head, 1);
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, n_ } } });
    g.end(.{ .branch = .{ .cond = more, .yes = body, .no = exit } });
    g.begin(body);
    const s1 = try g.emit(G.word, seed);
    const mixed = try g.emit(G.word, .{ .arithmetic = .{ .op = .bit_xor, .operands = .{ sum, s1 } } });
    const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, try word(&g, 1) } } });
    try g.jumpWith(head, &.{ next, mixed });
    g.begin(exit);
    const s2 = try g.emit(G.word, seed);
    g.end(.{ .ret = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ sum, s2 } } }) });
    const out = (try f.simplified(&g)).?;
    var reads: usize = 0;
    for (out.insts.items) |inst| reads += @intFromBool(inst.op == .runtime_call);
    try testing.expectEqual(@as(usize, 1), reads);
    const entry = out.basic(.entry);
    var at_entry = false;
    for (out.insts.items[entry.start..][0..entry.count]) |inst| at_entry = at_entry or inst.op == .runtime_call;
    try testing.expect(at_entry);
}

/// `a && b` as lowering writes it, then a branch on the join.
fn shortCircuit(g: *G.Graph) !void {
    const a: G.Value = @fromBackingInt(0);
    const b: G.Value = @fromBackingInt(1);
    const head = try g.block();
    const more = try g.block();
    const short = try g.block();
    const done = try g.blockWith(&.{.bool_});
    const yes = try g.block();
    const no = try g.block();
    g.end(.{ .jump = .{ .to = head } });
    g.begin(head);
    g.end(.{ .branch = .{ .cond = a, .yes = more, .no = short } });
    g.begin(short);
    try g.jumpWith(done, &.{a});
    g.begin(more);
    try g.jumpWith(done, &.{b});
    g.begin(done);
    g.end(.{ .branch = .{ .cond = g.param(done, 0), .yes = yes, .no = no } });
    g.begin(yes);
    g.end(.{ .ret = try word(g, 1) });
    g.begin(no);
    g.end(.{ .ret = try word(g, 0) });
}

test "a branch's own condition on its edge threads the join" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{ .bool_, .bool_ }, G.word);
    try shortCircuit(&g);
    const out = (try f.simplified(&g)).?;
    try testing.expectEqual(@as(u32, 1), f.counts.threaded);
    // The short edge goes straight to `no`; the join merges into `more`.
    var branches: usize = 0;
    for (out.blocks.items) |b| branches += @intFromBool(b.term.? == .branch);
    try testing.expectEqual(@as(usize, 2), branches);
    try testing.expectEqual(@as(usize, 4), out.blocks.items.len);
}

test "threading the last bool join frees earlier short-circuit joins" {
    var f: Fixture = .init();
    defer f.deinit();
    f.parts.@"branch-bools" = true;
    var g = try f.graph(&.{ .bool_, .bool_, .bool_ }, G.word);
    const a: G.Value = @fromBackingInt(0);
    const b: G.Value = @fromBackingInt(1);
    const c: G.Value = @fromBackingInt(2);
    const more = try g.block();
    const short = try g.block();
    const both = try g.blockWith(&.{.bool_});
    const right = try g.block();
    const skip = try g.block();
    const either = try g.blockWith(&.{.bool_});
    const yes = try g.block();
    const no = try g.block();
    g.end(.{ .branch = .{ .cond = a, .yes = more, .no = short } });
    g.begin(more);
    try g.jumpWith(both, &.{b});
    g.begin(short);
    try g.jumpWith(both, &.{a});
    g.begin(both);
    const both_value = g.param(both, 0);
    g.end(.{ .branch = .{ .cond = both_value, .yes = skip, .no = right } });
    g.begin(skip);
    try g.jumpWith(either, &.{both_value});
    g.begin(right);
    try g.jumpWith(either, &.{c});
    g.begin(either);
    g.end(.{ .branch = .{ .cond = g.param(either, 0), .yes = yes, .no = no } });
    g.begin(yes);
    g.end(.{ .ret = try word(&g, 1) });
    g.begin(no);
    g.end(.{ .ret = try word(&g, 0) });

    const out = (try f.simplified(&g)).?;
    for (out.blocks.items) |block| try testing.expectEqual(0, block.params.len);
}

test "never threads into a loop header" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{G.word}, null);
    const head = try g.blockWith(&.{.bool_});
    const body = try g.block();
    const exit = try g.block();
    try g.jumpWith(head, &.{try g.emit(.bool_, .{ .iconst = 1 })});
    g.begin(head);
    g.end(.{ .branch = .{ .cond = g.param(head, 0), .yes = body, .no = exit } });
    g.begin(body);
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ @fromBackingInt(0), try word(&g, 9) } } });
    try g.jumpWith(head, &.{more});
    g.begin(exit);
    g.end(.{ .ret = null });
    try testing.expect(try f.simplified(&g) == null);
    try testing.expectEqual(@as(u32, 0), f.counts.threaded);
}

const Write = enum { none, same_type, narrower, copy_in, nonzero_fill, disjoint, deep, read_out, used_after };

/// A zero-filled closed home's tag tested at a join, with `write` after the
/// fill on that edge. The rule's answer: the arm it threads to (1 present,
/// 0 absent), or null when it leaves the edge alone.
fn knownTag(write: Write) !?u64 {
    var f: Fixture = .init();
    defer f.deinit();
    f.parts.@"known-joins" = true;
    var g = try f.graph(&.{.bool_}, G.word);
    const home = try g.slot(16, 8);
    const base = try g.emit(.ptr, .{ .slot_addr = home });
    const tag = try g.emit(.ptr, .{ .ptr_add = .{ base, try word(&g, 8) } });
    const other = try g.emit(.ptr, .{ .slot_addr = try g.slot(16, 8) });
    const miss = try g.block();
    const hit = try g.block();
    const join = try g.block();
    const present = try g.block();
    const absent = try g.block();
    g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = miss, .no = hit } });
    g.begin(miss);
    try g.effect(.{ .mem_fill = .{ .dest = base, .byte = try g.emit(.{ .int = .{ .bits = 8, .signed = false } }, .{ .iconst = 0 }), .bytes = 16 } });
    switch (write) {
        .none, .used_after => {},
        .same_type => try g.effect(.{ .store = .{ .pointer = tag, .value = try g.emit(.bool_, .{ .iconst = 1 }) } }),
        .narrower => try g.effect(.{ .store = .{ .pointer = tag, .value = try g.emit(.{ .int = .{ .bits = 8, .signed = false } }, .{ .iconst = 1 }) } }),
        .copy_in => try g.effect(.{ .mem_copy = .{ .dest = base, .src = other, .bytes = 16 } }),
        .nonzero_fill => try g.effect(.{ .mem_fill = .{ .dest = base, .byte = try g.emit(.{ .int = .{ .bits = 8, .signed = false } }, .{ .iconst = 1 }), .bytes = 16 } }),
        .disjoint => try g.effect(.{ .store = .{ .pointer = base, .value = try word(&g, 5) } }),
        .deep => {
            var deep = tag;
            for (0..20) |_| deep = try g.emit(.ptr, .{ .ptr_add = .{ deep, try word(&g, 0) } });
            try g.effect(.{ .store = .{ .pointer = deep, .value = try g.emit(.bool_, .{ .iconst = 1 }) } });
        },
        .read_out => try g.effect(.{ .mem_copy = .{ .dest = other, .src = base, .bytes = 16 } }),
    }
    g.end(.{ .jump = .{ .to = join } });
    g.begin(hit);
    try g.effect(.{ .store = .{ .pointer = tag, .value = try g.emit(.bool_, .{ .iconst = 1 }) } });
    g.end(.{ .jump = .{ .to = join } });
    g.begin(join);
    const loaded = try g.emit(.bool_, .{ .load = .{ .pointer = tag } });
    g.end(.{ .branch = .{ .cond = loaded, .yes = present, .no = absent } });
    g.begin(present);
    g.end(.{ .ret = if (write == .used_after) try g.emit(G.word, .{ .convert = loaded }) else try word(&g, 1) });
    g.begin(absent);
    g.end(.{ .ret = try word(&g, 0) });
    const out = (try f.simplified(&g)) orelse return null;
    // The miss block is the one with the fill. It jumps to the join, or to
    // an arm, or merged with that arm once the hit edge threaded too.
    for (out.blocks.items) |b| for (out.insts.items[b.start..][0..b.count]) |i| if (i.op == .mem_fill) {
        const to = if (b.term.? == .jump) out.basic(b.term.?.jump.to) else b;
        if (to.term.? == .branch) return null;
        for (out.insts.items[to.start..][0..to.count]) |r| if (r.result == to.term.?.ret.?) return r.op.iconst;
    };
    return error.TestUnexpectedResult;
}

test "a known tag threads its join only when nothing between may change it" {
    try testing.expectEqual(@as(?u64, 0), try knownTag(.none));
    try testing.expectEqual(@as(?u64, 1), try knownTag(.same_type));
    try testing.expectEqual(@as(?u64, 0), try knownTag(.disjoint));
    try testing.expectEqual(@as(?u64, 0), try knownTag(.read_out));
    try testing.expectEqual(@as(?u64, null), try knownTag(.narrower));
    try testing.expectEqual(@as(?u64, null), try knownTag(.copy_in));
    try testing.expectEqual(@as(?u64, null), try knownTag(.nonzero_fill));
    try testing.expectEqual(@as(?u64, null), try knownTag(.deep));
    // The tag read is used only under the present arm, which the absent edge skips.
    try testing.expectEqual(@as(?u64, 0), try knownTag(.used_after));
}

const Optional = enum { direct, split, used_after, mixed, shared };

/// An inlined lookup's result: a join of a value and a present flag, then
/// a branch on the flag, the value used under the present arm. `split`
/// tests the flag in a block of its own after the join, as promotion leaves
/// it; `used_after` uses the value after the arms meet again; `mixed`
/// passes an unknown flag on a third edge; `shared` enters the present arm
/// from the absent one too. The branches left.
fn optionalJoin(shape: Optional) !usize {
    var f: Fixture = .init();
    defer f.deinit();
    f.parts.@"known-joins" = true;
    var g = try f.graph(&.{ .bool_, G.word, .bool_ }, G.word);
    const x: G.Value = @fromBackingInt(1);
    const hit = try g.block();
    const miss = try g.block();
    const other = try g.block();
    const pick = try g.block();
    const join = try g.blockWith(&.{ G.word, .bool_ });
    const tested = if (shape == .split) try g.block() else join;
    const some = try g.block();
    const none = try g.block();
    const after = try g.blockWith(&.{G.word});
    g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = hit, .no = pick } });
    g.begin(pick);
    g.end(.{ .branch = .{ .cond = @fromBackingInt(2), .yes = miss, .no = other } });
    g.begin(hit);
    try g.jumpWith(join, &.{ x, try g.emit(.bool_, .{ .iconst = 1 }) });
    g.begin(miss);
    try g.jumpWith(join, &.{ try word(&g, 0), try g.emit(.bool_, .{ .iconst = 0 }) });
    g.begin(other);
    try g.jumpWith(join, &.{ try word(&g, 0), if (shape == .mixed) try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ x, try word(&g, 5) } } }) else try g.emit(.bool_, .{ .iconst = 0 }) });
    g.begin(join);
    const value = g.param(join, 0);
    const present = g.param(join, 1);
    if (shape == .split) {
        g.end(.{ .jump = .{ .to = tested } });
        g.begin(tested);
    }
    const flag = try g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ present, try g.emit(.bool_, .{ .iconst = 0 }) } } });
    g.end(.{ .branch = .{ .cond = flag, .yes = some, .no = none } });
    g.begin(some);
    const one = try word(&g, 1);
    try g.jumpWith(after, &.{if (shape == .used_after) one else try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ value, one } } })});
    g.begin(none);
    if (shape == .shared) {
        // Not empty, so not forwarded: the flag's branch keeps two targets.
        _ = try word(&g, 2);
        g.end(.{ .jump = .{ .to = some } });
    } else try g.jumpWith(after, &.{try word(&g, 0)});
    g.begin(after);
    const last = g.param(after, 0);
    g.end(.{ .ret = if (shape == .used_after) try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ value, last } } }) else last });
    const out = (try f.simplified(&g)) orelse g;
    var branches: usize = 0;
    for (out.blocks.items) |b| branches += @intFromBool(b.term != null and b.term.? == .branch);
    return branches;
}

test "absent edges skip an optional's join and the present one its test" {
    // The entry's and `pick`'s branches stay; the flag's goes.
    try testing.expectEqual(@as(usize, 2), try optionalJoin(.direct));
    try testing.expectEqual(@as(usize, 2), try optionalJoin(.split));
    // Skipping the join would leave the value undefined after the arms meet.
    try testing.expectEqual(@as(usize, 3), try optionalJoin(.used_after));
    // The absent edges still skip it; the unknown one keeps the test.
    try testing.expectEqual(@as(usize, 3), try optionalJoin(.mixed));
    // The value is used where the absent arm also leads: no edge skips the join.
    try testing.expectEqual(@as(usize, 3), try optionalJoin(.shared));
}

test "a closed slot's store reaches a load across a call; an open slot's does not" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{}, G.word);
    const closed = try g.emit(.ptr, .{ .slot_addr = try g.slot(8, 8) });
    const open = try g.emit(.ptr, .{ .slot_addr = try g.slot(8, 8) });
    const five = try word(&g, 5);
    try g.effect(.{ .store = .{ .pointer = closed, .value = five } });
    try g.effect(.{ .store = .{ .pointer = open, .value = five } });
    try g.effect(.{ .runtime_call = .{ .callee = .free, .args = try g.a.dupe(G.Value, &.{open}) } });
    const kept = try g.emit(G.word, .{ .load = .{ .pointer = closed } });
    const lost = try g.emit(G.word, .{ .load = .{ .pointer = open } });
    g.end(.{ .ret = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ kept, lost } } }) });
    const out = (try f.simplified(&g)).?;
    try testing.expectEqual(@as(u32, 1), f.counts.reused);
    var loads: usize = 0;
    for (out.insts.items) |i| loads += @intFromBool(i.op == .load);
    try testing.expectEqual(@as(usize, 1), loads);
}

test "two constant projections of one frame lane share the stored value" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{}, G.word);
    const base = try g.emit(.ptr, .{ .slot_addr = try g.slot(24, 8) });
    const low = try g.emit(.ptr, .{ .ptr_add = .{ base, try word(&g, 4) } });
    const a = try g.emit(.ptr, .{ .ptr_add = .{ base, try word(&g, 8) } });
    const b = try g.emit(.ptr, .{ .ptr_add = .{ low, try word(&g, 4) } });
    try g.effect(.{ .store = .{ .pointer = a, .value = try word(&g, 9) } });
    const forwarded = try g.emit(G.word, .{ .load = .{ .pointer = b } });
    const overlap = try g.emit(.ptr, .{ .ptr_add = .{ b, try word(&g, 4) } });
    try g.effect(.{ .store = .{ .pointer = overlap, .value = try g.emit(G.status, .{ .iconst = 1 }) } });
    const clobbered = try g.emit(G.word, .{ .load = .{ .pointer = b } });
    const sum = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ forwarded, clobbered } } });
    g.end(.{ .ret = sum });
    _ = (try f.simplified(&g)).?;
    try testing.expectEqual(@as(u32, 1), f.counts.reused);
}

test "two projections of an escaped slot's lane share a load until anything may write the lane" {
    const Case = enum { disjoint, partial, other_base, indexed, fill, copy, copy_in, call };
    for (std.enums.values(Case)) |scenario| {
        var f: Fixture = .init();
        defer f.deinit();
        var g = try f.graph(&.{ .ptr, G.word }, G.word);
        const q: G.Value = @fromBackingInt(0);
        const i: G.Value = @fromBackingInt(1);
        const base = try g.emit(.ptr, .{ .slot_addr = try g.slot(24, 8) });
        // `q` may hold the slot's address from here on.
        try g.effect(.{ .store = .{ .pointer = q, .value = base } });
        const a = try g.emit(.ptr, .{ .ptr_add = .{ base, try word(&g, 8) } });
        const low = try g.emit(.ptr, .{ .ptr_add = .{ base, try word(&g, 4) } });
        const b = try g.emit(.ptr, .{ .ptr_add = .{ low, try word(&g, 4) } });
        const first = try g.emit(G.word, .{ .load = .{ .pointer = a } });
        const shared = try g.emit(G.word, .{ .load = .{ .pointer = b } });
        const byte = try g.emit(G.status, .{ .iconst = 1 });
        switch (scenario) {
            .disjoint => try g.effect(.{ .store = .{ .pointer = try g.emit(.ptr, .{ .ptr_add = .{ low, try word(&g, 12) } }), .value = first } }),
            .partial => try g.effect(.{ .store = .{ .pointer = try g.emit(.ptr, .{ .ptr_add = .{ low, try word(&g, 11) } }), .value = byte } }),
            .other_base => try g.effect(.{ .store = .{ .pointer = q, .value = first } }),
            .indexed => try g.effect(.{ .store = .{ .pointer = try g.emit(.ptr, .{ .ptr_add = .{ base, i } }), .value = first } }),
            .fill => try g.effect(.{ .mem_fill = .{ .dest = q, .byte = byte, .bytes = 8 } }),
            .copy => try g.effect(.{ .mem_copy = .{ .dest = q, .src = a, .bytes = 8 } }),
            .copy_in => try g.effect(.{ .mem_copy = .{ .dest = base, .src = q, .bytes = 24 } }),
            .call => try g.effect(.{ .runtime_call = .{ .callee = .free, .args = try g.a.dupe(G.Value, &.{q}) } }),
        }
        const after = try g.emit(G.word, .{ .load = .{ .pointer = b } });
        const sum = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ shared, after } } });
        g.end(.{ .ret = sum });
        _ = (try f.simplified(&g)).?;
        try testing.expectEqual(@as(u32, if (scenario == .disjoint) 2 else 1), f.counts.reused);
    }
}

test "a store through another base forgets a load; a disjoint field keeps it" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{ .ptr, .ptr }, G.word);
    const p: G.Value = @fromBackingInt(0);
    const q: G.Value = @fromBackingInt(1);
    const first = try g.emit(G.word, .{ .load = .{ .pointer = p } });
    const field = try g.emit(.ptr, .{ .ptr_add = .{ p, try word(&g, 8) } });
    try g.effect(.{ .store = .{ .pointer = field, .value = first } });
    const again = try g.emit(G.word, .{ .load = .{ .pointer = p } });
    try g.effect(.{ .store = .{ .pointer = q, .value = first } });
    const after = try g.emit(G.word, .{ .load = .{ .pointer = p } });
    const sum = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ again, after } } });
    g.end(.{ .ret = sum });
    _ = (try f.simplified(&g)).?;
    try testing.expectEqual(@as(u32, 1), f.counts.reused);
}

test "a non-fatal check on literals resolves; a fatal one stays" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{}, G.word);
    const one = try word(&g, 1);
    const two = try word(&g, 2);
    const check = g.current.?;
    const success = try g.block();
    const failure = try g.block();
    g.end(.{ .check = .{ .pred = .{ .fits = .{ .op = .add, .operands = .{ one, two } } }, .success = success, .failure = failure, .fatal = false } });
    g.begin(failure);
    g.end(.{ .ret = try word(&g, 0) });
    g.begin(success);
    const sum = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ one, two }, .checked_at = check } });
    const site: G.Site = .{ .file = "t.kova", .line = 1, .col = 1 };
    const fatal = try g.guard(.{ .fits = .{ .op = .mul, .operands = .{ sum, two } } }, site);
    g.end(.{ .ret = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ sum, two }, .checked_at = fatal } }) });
    const out = (try f.simplified(&g)).?;
    try testing.expectEqual(@as(u32, 1), f.counts.resolved);
    var checks: usize = 0;
    for (out.blocks.items) |b| checks += @intFromBool(b.term.? == .check);
    try testing.expectEqual(@as(usize, 1), checks);
}

test "identical pure operations merge over the dominator tree, not across siblings" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{ G.word, .bool_ }, G.word);
    const x: G.Value = @fromBackingInt(0);
    const top = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ x, x } } });
    const yes = try g.block();
    const no = try g.block();
    const join = try g.blockWith(&.{G.word});
    g.end(.{ .branch = .{ .cond = @fromBackingInt(1), .yes = yes, .no = no } });
    g.begin(yes);
    const again = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ x, x } } });
    const arm = try g.emit(G.word, .{ .arithmetic = .{ .op = .sub, .operands = .{ again, x } } });
    try g.jumpWith(join, &.{arm});
    g.begin(no);
    const other = try g.emit(G.word, .{ .arithmetic = .{ .op = .sub, .operands = .{ top, x } } });
    try g.jumpWith(join, &.{other});
    g.begin(join);
    g.end(.{ .ret = g.param(join, 0) });
    _ = (try f.simplified(&g)).?;
    // `again` merges into `top`; the two subtractions sit in sibling arms.
    try testing.expectEqual(@as(u32, 1), f.counts.merged);
}

test "a body with nothing to simplify is its own output" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{G.word}, G.word);
    g.end(.{ .ret = @fromBackingInt(0) });
    try testing.expect(try f.simplified(&g) == null);
}

test "a store through a long constant-offset chain from a closed slot forgets its loads" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{}, G.word);
    const base = try g.emit(.ptr, .{ .slot_addr = try g.slot(8, 8) });
    const zero = try word(&g, 0);
    try g.effect(.{ .store = .{ .pointer = base, .value = zero } });
    const first = try g.emit(G.word, .{ .load = .{ .pointer = base } });
    var deep = base;
    for (0..20) |_| deep = try g.emit(.ptr, .{ .ptr_add = .{ deep, zero } });
    try g.effect(.{ .store = .{ .pointer = deep, .value = try word(&g, 5) } });
    const again = try g.emit(G.word, .{ .load = .{ .pointer = base } });
    g.end(.{ .ret = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ first, again } } }) });
    _ = try f.simplified(&g);
    // `first` reuses the stored zero; `again` must read the 5.
    try testing.expectEqual(@as(u32, 1), f.counts.reused);
}

test "taken counter test discharges only arithmetic within its bound" {
    var f: Fixture = .init();
    defer f.deinit();
    var g = try f.graph(&.{}, .f64);
    const head = try g.blockWith(&.{ G.word, .f64 });
    const body = try g.block();
    const done = try g.block();
    const zero = try word(&g, 0);
    const one = try word(&g, 1);
    const bound = try word(&g, 3200);
    const init = try g.emit(.f64, .{ .fconst = 0 });
    try g.jumpWith(head, &.{ zero, init });
    g.begin(head);
    const counter = g.param(head, 0);
    const cond = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ counter, bound } } });
    g.end(.{ .branch = .{ .cond = cond, .yes = body, .no = done } });
    const site: G.Site = .{ .file = "loop.kova", .line = 1, .col = 1 };
    g.begin(body);
    const next_pair = G.Pair{ counter, one };
    const safe = try g.guard(.{ .fits = .{ .op = .add, .operands = next_pair } }, site);
    const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = next_pair, .checked_at = safe } });
    const square_pair = G.Pair{ counter, next };
    const square_check = try g.guard(.{ .fits = .{ .op = .mul, .operands = square_pair } }, site);
    const square = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = square_pair, .checked_at = square_check } });
    const narrow = try g.emit(.f64, .{ .numeric_convert = .{ .value = square } });
    try g.jumpWith(head, &.{ next, narrow });
    g.begin(done);
    // The not-taken edge doesn't cap the counter. In particular it could
    // be a wrapping counter in a different graph with the same test.
    const unchecked_range = try g.guard(.{ .fits = .{ .op = .add, .operands = next_pair } }, .{ .file = "loop.kova", .line = 2, .col = 1 });
    const exit_value = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = next_pair, .checked_at = unchecked_range } });
    const wide = try g.emit(.f64, .{ .numeric_convert = .{ .value = exit_value } });
    g.end(.{ .ret = try g.emit(.f64, .{ .arithmetic = .{ .op = .add, .operands = .{ g.param(head, 1), wide } } }) });

    const out = (try f.simplified(&g)).?;
    var guards: usize = 0;
    var signed: usize = 0;
    var unsigned: usize = 0;
    for (out.blocks.items) |b| if (b.term.? == .check) {
        guards += 1;
        try testing.expectEqual(@as(u32, 2), out.basic(b.term.?.check.failure).term.?.panic.site.line);
    };
    for (out.insts.items) |i| if (i.op == .numeric_convert) {
        if (out.ty(i.op.numeric_convert.value).int.signed) signed += 1 else unsigned += 1;
    };
    try testing.expectEqual(@as(usize, 1), guards);
    try testing.expectEqual(@as(usize, 1), signed);
    try testing.expectEqual(@as(usize, 1), unsigned);
}

fn checkedWordItem(g: *G.Graph, header: G.Value, count_ptr: G.Value, index: G.Value) !G.Value {
    const count = try g.emit(G.word, .{ .load = .{ .pointer = count_ptr } });
    const check = try g.guard(.{ .index = .{ index, count } }, .{ .file = "items.kova", .line = 4, .col = 1 });
    const base = try g.emit(.ptr, .{ .load = .{ .pointer = header } });
    const stride = try word(g, 8);
    const offset = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ index, stride } } });
    const pointer = try g.emit(.ptr, .{ .ptr_add = .{ base, offset } });
    try g.item_bounds.append(g.a, .{
        .pointer = pointer,
        .guard = check,
        .stride = 8,
        .backing = .{ .descriptor = .{ .base = header, .items = 0, .count = 8 } },
    });
    return pointer;
}

test "bounded items reuse a private descriptor but not a changed or escaped one" {
    const Case = enum { stable, changed, escaped };
    for (std.enums.values(Case)) |scenario| {
        var f: Fixture = .init();
        defer f.deinit();
        var g = try f.graph(&.{ .ptr, .ptr }, G.word);
        const home = try g.emit(.ptr, .{ .slot_addr = try g.slot(16, 8) });
        const word_bytes = try word(&g, 8);
        const count_ptr = try g.emit(.ptr, .{ .ptr_add = .{ home, word_bytes } });
        const zero = try word(&g, 0);
        const limit = try word(&g, 3);
        const base: G.Value = @fromBackingInt(0);
        try g.effect(.{ .store = .{ .pointer = home, .value = base } });
        try g.effect(.{ .store = .{ .pointer = count_ptr, .value = limit } });
        if (scenario == .escaped) try g.effect(.{ .store = .{ .pointer = @fromBackingInt(1), .value = home } });
        const head = try g.blockWith(&.{ G.word, G.word });
        const body = try g.block();
        const done = try g.block();
        try g.jumpWith(head, &.{ zero, zero });
        g.begin(head);
        const index = g.param(head, 0);
        const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ index, limit } } });
        g.end(.{ .branch = .{ .cond = more, .yes = body, .no = done } });
        g.begin(body);
        const first = try checkedWordItem(&g, home, count_ptr, index);
        try g.effect(.{ .store = .{ .pointer = first, .value = index } });
        if (scenario == .changed) try g.effect(.{ .store = .{ .pointer = count_ptr, .value = zero } });
        const second = try checkedWordItem(&g, home, count_ptr, index);
        const value = try g.emit(G.word, .{ .load = .{ .pointer = second } });
        const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ index, try word(&g, 1) } } });
        try g.jumpWith(head, &.{ next, value });
        g.begin(done);
        g.end(.{ .ret = g.param(head, 1) });

        const out = (try f.simplified(&g)) orelse g;
        var checks: usize = 0;
        var offsets: usize = 0;
        for (out.blocks.items) |b| checks += @intFromBool(b.term.? == .check);
        for (out.insts.items) |i| {
            if (i.op == .arithmetic and i.op.arithmetic.op == .mul) offsets += 1;
        }
        if (scenario == .stable) {
            try testing.expectEqual(@as(usize, 0), checks);
            try testing.expectEqual(@as(usize, 0), out.item_bounds.items.len);
            try testing.expectEqual(@as(usize, 1), offsets);
        } else {
            try testing.expectEqual(@as(usize, 2), checks);
            try testing.expectEqual(@as(usize, 2), out.item_bounds.items.len);
        }
    }
}

test "a missed place proof leaves the fatal check and item receipt together" {
    const Case = enum { same_count, tighter_count, folded_count };
    for (std.enums.values(Case)) |scenario| {
        var f: Fixture = .init();
        defer f.deinit();
        var g = try f.graph(&.{.ptr}, G.word);
        const base: G.Value = @fromBackingInt(0);
        const count = try word(&g, 3);
        // Both alternatives imply index < count, but not by word identity
        // on the frozen graph: one needs a bound relation, the other folding.
        const bound = switch (scenario) {
            .same_count => count,
            .tighter_count => try word(&g, 2),
            .folded_count => try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ try word(&g, 2), try word(&g, 1) } } }),
        };
        const head = try g.blockWith(&.{ G.word, G.word });
        const body = try g.block();
        const done = try g.block();
        const zero = try word(&g, 0);
        try g.jumpWith(head, &.{ zero, zero });
        g.begin(head);
        const index = g.param(head, 0);
        const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ index, bound } } });
        g.end(.{ .branch = .{ .cond = more, .yes = body, .no = done } });
        g.begin(body);
        const guard = try g.guard(.{ .index = .{ index, count } }, .{ .file = "items.kova", .line = 4, .col = 1 });
        const offset = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ index, try word(&g, 8) } } });
        const pointer = try g.emit(.ptr, .{ .ptr_add = .{ base, offset } });
        try g.item_bounds.append(g.a, .{ .pointer = pointer, .guard = guard, .stride = 8, .backing = .{ .array = 3 } });
        const value = try g.emit(G.word, .{ .load = .{ .pointer = pointer } });
        const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ index, try word(&g, 1) } } });
        try g.jumpWith(head, &.{ next, value });
        g.begin(done);
        g.end(.{ .ret = g.param(head, 1) });

        const out = (try f.simplified(&g)) orelse g;
        const kept: usize = @intFromBool(scenario != .same_count);
        var checks: usize = 0;
        for (out.blocks.items) |b| checks += @intFromBool(b.term.? == .check);
        try testing.expectEqual(kept, checks);
        try testing.expectEqual(kept, out.item_bounds.items.len);

        if (scenario == .folded_count) {
            // A later pass sees the folded count on its own frozen input.
            const after_fold = (try f.simplified(&out)).?;
            for (after_fold.blocks.items) |b| try testing.expect(b.term.? != .check);
            try testing.expectEqual(@as(usize, 0), after_fold.item_bounds.items.len);
        }
    }
}
