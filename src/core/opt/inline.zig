//! Splice a batch selected against the frozen caller. Visit loop blocks first,
//! then non-loop blocks, in block order. A claimed call's suffix goes to the
//! back of its queue. A copied call is reconsidered only if substituting
//! an actual for a formal revealed code at this site.
const std = @import("std");
const G = @import("../graph.zig");
const Receipts = @import("../graph_receipt.zig");
const Ix = @import("../index.zig");
const R = @import("../rebuild.zig");
const Verify = @import("../verify.zig");
const V = @import("variant.zig");
const Values = @import("../values.zig");
const A = std.mem.Allocator;

pub const Target = G.Code;
pub const Operators = std.AutoHashMapUnmanaged(G.Entry, *const V.Variant);

pub const Counts = struct {
    calls: usize = 0,
    spliced: usize = 0,
    placement: usize = 0,
    growth: usize = 0,
    blocks_added: usize = 0,
    insts_added: usize = 0,
    slot_bytes: usize = 0,
};

const Call = struct {
    target: Target,
    args: []const G.Value,
    site: ?G.Site,
    shape: ?G.Shape = null,

    fn at(op: G.Op, ix: *const Ix.Index) ?Call {
        return switch (op) {
            .call => |c| .{ .target = .{ .entry = c.callee }, .args = c.args, .site = c.site },
            .call_indirect => |c| if (!c.shape.foreign) .{
                .target = G.Code.of((ix.op(c.code) orelse return null).*) orelse return null,
                .args = c.args,
                .site = c.site,
                .shape = c.shape,
            } else null,
            else => null,
        };
    }
};

const Cut = struct {
    block: G.Block,
    inst: u32,
    variant: *const V.Variant,
    call: Call,
    entry: G.Block = undefined,
    suffix: G.Block = undefined,
    hot: bool = false,
    late: ?*LateEdits = null,

    fn less(ix: *const Ix.Index, a: Cut, b: Cut) bool {
        if (a.block != b.block) return ix.rank[n(a.block)] < ix.rank[n(b.block)];
        return a.inst < b.inst;
    }
};

const Redirect = struct { inst: u32, callee: G.Entry };
const LateEdits = struct { children: []Cut, redirects: []const Redirect };

const Budget = struct {
    insts: usize = V.splice_insts,
    blocks: usize = V.splice_blocks,
    slots: usize = 4096,

    fn claim(b: *Budget, v: *const V.Variant, site: ?G.Site, counts: *Counts) bool {
        const blocks = v.g.blocks.items.len + 1; // the suffix too
        const insts = v.g.insts.items.len + v.activation_homes.len + v.end_homes.len +
            @intFromBool(v.site_block != null and explicit(site));
        if (blocks > b.blocks or insts > b.insts or v.slot_bytes > b.slots) return false;
        b.blocks -= blocks;
        b.insts -= insts;
        b.slots -= v.slot_bytes;
        counts.blocks_added += blocks;
        counts.insts_added += insts;
        counts.slot_bytes += v.slot_bytes;
        return true;
    }
};

/// Operations copied from each large, whole-body variant in an image.
pub const Repeats = struct {
    a: A,
    used: std.AutoHashMapUnmanaged(*const V.Variant, u16) = .empty,

    fn account(r: *Repeats, v: *const V.Variant) !*u16 {
        const row = try r.used.getOrPut(r.a, v);
        if (!row.found_existing) row.value_ptr.* = 0;
        return row.value_ptr;
    }
};

const Heat = struct { rank: *LoopRank, block: G.Block, hot: bool };

fn claimRelease(b: *Budget, resolver: anytype, v: *const V.Variant, site: ?G.Site, growth: i64, heat: Heat, counts: *Counts) !bool {
    var used: ?*u16 = null;
    const ops = v.g.insts.items.len;
    const copied = @max(ops, v.g.blocks.items.len);
    if (comptime @hasDecl(@TypeOf(resolver.*), "repeats")) {
        if (!V.small(&v.g) and V.fits(&v.g)) {
            used = try resolver.repeats().account(v);
            // Only the sites that return more can spend past the first
            // band: deeper loops or sites that remove most of the copy.
            const credit: u3 = @as(u3, @intFromBool(heat.hot)) + @intFromBool(growth <= @as(i64, @intCast(ops / 2)));
            const limit = @as(usize, V.splice_insts) << credit;
            const next = @as(usize, used.?.*) + copied;
            if (next > limit and (!heat.hot or next > 2 * limit or !try heat.rank.nested(heat.block))) return false;
        }
    }
    if (!b.claim(v, site, counts)) return false;
    if (used) |u| u.* += @intCast(copied);
    return true;
}

/// Development uses only direct calls to prebuilt small operator leaves.
pub fn hasOperatorCandidate(g: *const G.Graph, variants: *const Operators) bool {
    if (variants.count() == 0 or g.trace == .none or g.shape.foreign or g.sanitize != .none) return false;
    // A later call (including a cleanup or iterator continuation) can panic
    // under a new frame without giving this frame a new line. Conservatively
    // keep the calls in such bodies rather than write trace sites on hot edges.
    var found = false;
    for (g.insts.items) |inst| {
        if (observesPriorSite(inst.op)) return false;
        if (!found and inst.op == .call) found = variants.contains(inst.op.call.callee);
    }
    return found;
}

/// Reuse the splice but skip loop placement and callback specialisation.
pub fn operators(a: A, strings: A, ix: *const Ix.Index, variants: *const Operators, counts: *Counts) !?G.Graph {
    const g = ix.g;
    var budget: Budget = .{};
    var cuts: std.ArrayList(Cut) = .empty;
    const inputs: Inputs = .{ .ix = ix };
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count], basic.start..) |inst, pos| {
            if (inst.op != .call) continue;
            const v = variants.get(inst.op.call.callee) orelse continue;
            const call = Call.at(inst.op, ix).?;
            counts.calls += 1;
            if (!fitsArguments(v, call.args, &inputs)) {
                if (Receipts.lane) |l| l.admission(.{ b, pos }, call.target, v, "arguments", .{});
                continue;
            }
            const claimed = budget.claim(v, call.site, counts);
            if (Receipts.lane) |l| l.admission(.{ b, pos }, call.target, v, if (claimed) "admitted" else "budget", budget);
            if (!claimed) {
                counts.growth += 1;
                continue;
            }
            try cuts.append(a, .{ .block = b, .inst = @intCast(pos), .variant = v, .call = call });
            counts.spliced += 1;
        }
    }
    if (cuts.items.len == 0) return null;
    return try emit(a, strings, ix, cuts.items);
}

fn observesPriorSite(op: G.Op) bool {
    return switch (op) {
        inline .call, .call_indirect, .foreign_call => |c| if (c.site) |site| !site.recordsFrame() else true,
        // Runtime entries that can call back into compiled code. A leaf
        // runtime panic uses its own site for the current trace frame.
        .runtime_call => |c| switch (c.callee) {
            .blocking_call, .task_enqueue, .group_wait, .group_publish, .group_close => true,
            else => false,
        },
        else => false,
    };
}

/// With `rules.recursive`, a body that calls itself directly also splices a large
/// callee at a call that passes a snapshot's address: its recursion is its
/// hot loop, and the memory pass can then read the lanes the callee reads
/// from the snapshot's source.
/// Placement rules a release build can turn off (`inline.recursive`,
/// `inline.called-once`).
pub const Rules = struct { recursive: bool = false, once: bool = false };

pub fn run(a: A, strings: A, g: *const G.Graph, ix: *const Ix.Index, resolver: anytype, rules: Rules, counts: *Counts) !?G.Graph {
    if (g.trace != .none or g.shape.foreign or g.sanitize != .none) return null;
    for (g.insts.items) |inst| {
        if (Call.at(inst.op, ix) != null) break;
    } else return null;
    const original: Inputs = .{ .ix = ix };
    const loops = try loopBlocks(a, ix);
    var rank: LoopRank = .{ .a = a, .ix = ix };
    const wrapper = V.small(g);
    var self: Recursion = .{ .on = rules.recursive };
    // A body spliced at its only call grows its caller without bound: only
    // into a caller no other call splices (one past the large size, or one
    // called once itself), so a small caller stays small for its callers.
    const alone = rules.once and (!V.fits(g) or ownOnce(resolver));
    // An iterator's producer between the small and large sizes keeps its
    // size for a large splice on a loop's rare side: its consumers splice
    // it so its loop and their body run as one, and past the large size it
    // would stay a call. A small one that refused would only become a
    // callee that splices anywhere, moving the growth to its callers; in
    // other callers the shape can't tell a side a loop seldom takes from
    // one it takes on most trips.
    const keeps = V.fits(g) and !wrapper and ownProducer(resolver);
    // Price every call, then let the cheapest draw on the caps first.
    const homes = try Homes.of(a, ix);
    var sites: std.ArrayList(Site) = .empty;
    // Sites a rare side would make keep the caller's size.
    var doubtful: std.ArrayList(u32) = .empty;
    for (ix.rpo) |b| {
        const hot = loops.len != 0 and loops[n(b)];
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count], basic.start..) |inst, at| {
            const call = Call.at(inst.op, ix) orelse continue;
            counts.calls += 1;
            if (comptime @hasDecl(@TypeOf(resolver.*), "spliceOnce")) resolver.spliceOnce(alone and hot);
            const callee = (try candidate(call, &original, resolver)) orelse {
                if (Receipts.lane) |l| l.admission(.{ b, at }, call.target, null, "candidate", .{});
                continue;
            };
            const price = Price.of(callee, call, &homes);
            const small = price.small(callee);
            const spliced_once = alone and hot and once(resolver, call, callee);
            const class: Class = if (price.insts <= 0 and callee.slot_bytes == 0) .shrinks else if (hot) .hot else .cold;
            if (!small and !spliced_once and !(price.large(callee) and (hot or (wrapper and b == .entry) or try self.admits(a, ix, resolver, call)))) {
                counts.placement += 1;
                if (Receipts.lane) |l| l.admission(.{ b, at }, call.target, callee, "placement", price.insts);
                continue;
            }
            if (keeps and hot and !small and !spliced_once) try doubtful.append(a, @intCast(sites.items.len));
            try sites.append(a, .{ .cut = .{ .block = b, .inst = @intCast(at), .variant = callee, .call = call, .hot = hot }, .class = class, .growth = price.insts, .rank = ix.rank[n(b)] });
        }
    }
    if (doubtful.items.len != 0) {
        const rare = rareBlocks(ix);
        for (doubtful.items) |k| {
            if (rare[n(sites.items[k].cut.block)]) sites.items[k].class = .keep;
        }
    }
    std.mem.sortUnstable(Site, sites.items, {}, Site.before);
    var budget: Budget = .{};
    var cuts: std.ArrayList(Cut) = .empty;
    // The caller's size once the claimed splices are in and the passes
    // after them have run: its instructions grow by each splice's price,
    // its blocks by the callee's less the one it continues in.
    var insts: i64 = @intCast(g.insts.items.len);
    var blocks: usize = g.blocks.items.len;
    for (sites.items) |site| {
        const v = site.cut.variant;
        const grown = blocks + v.g.blocks.items.len - 1;
        // These come last: a caller the others took past the large size
        // has nothing to keep.
        if (site.class == .keep and insts <= V.large_ops and blocks <= V.large_blocks and (insts + site.growth > V.large_ops or grown > V.large_blocks)) {
            counts.placement += 1;
            if (Receipts.lane) |l| l.admission(.{ site.cut.block, site.cut.inst }, site.cut.call.target, v, "placement", .{ site.class, site.rank, site.growth });
            continue;
        }
        const heat: Heat = .{ .rank = &rank, .block = site.cut.block, .hot = site.cut.hot and site.class != .keep };
        const claimed = try claimRelease(&budget, resolver, v, site.cut.call.site, site.growth, heat, counts);
        if (Receipts.lane) |l| l.admission(.{ site.cut.block, site.cut.inst }, site.cut.call.target, v, if (claimed) "admitted" else "budget", .{ site.class, site.rank, site.growth, budget });
        if (!claimed) {
            counts.growth += 1;
            continue;
        }
        try cuts.append(a, site.cut);
        counts.spliced += 1;
        insts += site.growth;
        blocks = grown;
    }
    if (cuts.items.len == 0) return null;
    std.mem.sortUnstable(Cut, cuts.items, ix, Cut.less);
    if (comptime @hasDecl(@TypeOf(resolver.*), "specialising")) {
        if (resolver.specialising()) for (cuts.items) |*cut| try reconsider(a, cut, &original, resolver, &budget, counts, 0);
    }
    return try emit(a, strings, ix, cuts.items);
}

/// A direct call to a body past the large size that the program calls
/// nowhere else: splicing it leaves the program's code the same size, and
/// closes its homes. A callee within the large size keeps the size rule,
/// so a small or large body stays one for its own callers.
fn once(resolver: anytype, call: Call, callee: *const V.Variant) bool {
    if (comptime !@hasDecl(@TypeOf(resolver.*), "calledOnce")) return false;
    return call.shape == null and call.target == .entry and !V.fits(&callee.g) and resolver.calledOnce(call.target.entry);
}

fn ownProducer(resolver: anytype) bool {
    if (comptime !@hasDecl(@TypeOf(resolver.*), "ownProducer")) return false;
    return resolver.ownProducer();
}

fn ownOnce(resolver: anytype) bool {
    if (comptime !@hasDecl(@TypeOf(resolver.*), "ownCalledOnce")) return false;
    return resolver.ownCalledOnce();
}

/// Cheapest class first (a splice that adds no instructions and no frame
/// bytes, then one in a loop), then the rest, then a large one on a loop's
/// rare side that must keep its caller's size; within one, the smallest
/// growth, then program order.
const Class = enum(u2) { shrinks, hot, cold, keep };

const Site = struct {
    cut: Cut,
    class: Class,
    growth: i64,
    rank: u32,

    fn before(_: void, x: Site, y: Site) bool {
        if (x.class != y.class) return @backingInt(x.class) < @backingInt(y.class);
        if (x.growth != y.growth) return x.growth < y.growth;
        if (x.rank != y.rank) return x.rank < y.rank;
        return x.cut.inst < y.cut.inst;
    }
};

/// What a splice leaves in the caller once the passes after it have run:
/// the variant's instructions less the call and its argument moves, and
/// less the words read and written through each argument or result home
/// the splice makes private, on both sides of the call.
const Price = struct {
    insts: i64,

    fn of(v: *const V.Variant, call: Call, homes: ?*const Homes) Price {
        var removed: i64 = @intCast(1 + call.args.len);
        if (homes) |h| for (call.args, 0..) |arg, i| {
            const slot = h.root(arg) orelse continue;
            if (i < v.homes.len) removed += v.homes[i];
            // The caller's own reads and writes go too once this call is
            // the slot's only other use.
            if (h.escapes[slot] == 1) removed += h.words[slot];
        };
        // Arms a literal actual decides go with their tests.
        if (homes) |h| for (v.tests) |t| {
            if (t.formal >= call.args.len) continue;
            if (h.literal(h.ix, t, call.args[t.formal])) |value| removed += t.removed(value);
        };
        return .{ .insts = @as(i64, @intCast(v.g.insts.items.len)) - removed };
    }

    fn small(p: Price, v: *const V.Variant) bool {
        return p.insts <= V.small_ops and v.g.blocks.items.len <= V.small_blocks;
    }

    fn large(p: Price, v: *const V.Variant) bool {
        return p.insts <= V.large_ops and v.g.blocks.items.len <= V.large_blocks;
    }
};

const Recursion = struct {
    on: bool,
    /// Snapshot slots, once the body is known to call itself.
    snapshots: ?[]const G.Slot = null,

    fn admits(r: *Recursion, a: A, ix: *const Ix.Index, resolver: anytype, call: Call) !bool {
        if (!r.on) return false;
        if (r.snapshots == null) {
            r.on = false;
            if (!@hasField(@TypeOf(resolver.*), "target") or resolver.target != .entry) return false;
            var slots: std.ArrayList(G.Slot) = .empty;
            for (ix.g.insts.items) |inst| switch (inst.op) {
                .call => |c| r.on = r.on or c.callee == resolver.target.entry,
                .mem_copy => |c| if (c.snapshot) {
                    const dest = ix.op(c.dest) orelse continue;
                    if (dest.* == .slot_addr) try slots.append(a, dest.slot_addr);
                },
                else => {},
            };
            if (!r.on) return false;
            r.snapshots = slots.items;
        }
        for (call.args) |arg| {
            const op = ix.op(arg) orelse continue;
            if (op.* == .slot_addr and std.mem.indexOfScalar(G.Slot, r.snapshots.?, op.slot_addr) != null) return true;
        }
        return false;
    }
};

/// The caller's frame slots: words read and written directly, and how many
/// other uses (call arguments, stored or returned addresses) each has.
const Homes = struct {
    ix: *const Ix.Index,
    roots: []u32,
    /// The byte offset into its slot of an address `roots` names, or `none`.
    offsets: []u32 = &.{},
    words: []u32,
    escapes: []u32,
    /// The literal a slot's bytes at an offset and width hold, where the
    /// caller writes them once, with a literal.
    literals: std.AutoHashMapUnmanaged(Place, ?u64) = .empty,

    const none = std.math.maxInt(u32);
    const Place = struct { slot: u32, offset: u32, width: u8 };

    fn of(a: A, ix: *const Ix.Index) A.Error!Homes {
        const g = ix.g;
        const slots = g.slots.items.len;
        var h: Homes = .{ .ix = ix, .roots = &.{}, .words = try a.alloc(u32, slots), .escapes = try a.alloc(u32, slots) };
        @memset(h.words, 0);
        @memset(h.escapes, 0);
        if (slots == 0) return h;
        h.roots = try a.alloc(u32, g.types.items.len);
        @memset(h.roots, none);
        h.offsets = try a.alloc(u32, g.types.items.len);
        var uses: Uses = .{ .h = &h };
        for (ix.rpo) |b| {
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count]) |inst| {
                switch (inst.op) {
                    .slot_addr => |slot| {
                        h.roots[n(inst.result.?)] = n(slot);
                        h.offsets[n(inst.result.?)] = 0;
                    },
                    .ptr_add => |p| if (ix.constant(p[1])) |k| {
                        const r = n(inst.result.?);
                        h.roots[r] = h.roots[n(p[0])];
                        if (h.roots[r] != none) h.offsets[r] = if (h.offsets[n(p[0])] != none) std.math.cast(u32, h.offsets[n(p[0])] +| k) orelse none else none;
                    } else uses.escape(p[0]),
                    .load => |l| h.access(l.pointer, 1),
                    .store => |st| {
                        h.access(st.pointer, 1);
                        uses.escape(st.value);
                        try h.written(a, ix, st.pointer, st.value);
                    },
                    .mem_fill => |f| h.access(f.dest, wordsOf(f.bytes)),
                    .mem_copy => |c| {
                        h.access(c.dest, wordsOf(c.bytes));
                        h.access(c.src, wordsOf(c.bytes));
                    },
                    .lifetime => {},
                    else => _ = G.mapOp(inst.op, &uses, null) catch unreachable,
                }
            }
            _ = G.mapTerm(basic.term.?, &uses, null) catch unreachable;
        }
        return h;
    }

    fn wordsOf(bytes: u32) u32 {
        return @max(1, (bytes + 7) / 8);
    }

    /// Records a slot's bytes a store writes, with the literal if it is one.
    fn written(h: *Homes, a: A, ix: *const Ix.Index, pointer: G.Value, value: G.Value) A.Error!void {
        const slot = h.root(pointer) orelse return;
        const offset = h.offsets[n(pointer)];
        const ty = ix.g.ty(value);
        if (offset == none or ty != .int) return;
        const entry = try h.literals.getOrPut(a, .{ .slot = slot, .offset = offset, .width = @intCast(ty.int.bits / 8) });
        entry.value_ptr.* = if (entry.found_existing) null else ix.constant(value);
    }

    /// The literal a test's subject holds at this call, if any.
    fn literal(h: *const Homes, ix: *const Ix.Index, t: V.Variant.Test, arg: G.Value) ?u64 {
        const offset = t.offset orelse return ix.constant(arg);
        const slot = h.root(arg) orelse return null;
        const base = h.offsets[n(arg)];
        if (base == none) return null;
        return (h.literals.get(.{ .slot = slot, .offset = std.math.cast(u32, @as(u64, base) + offset) orelse return null, .width = t.width }) orelse return null);
    }

    fn access(h: *Homes, pointer: G.Value, count: u32) void {
        if (h.root(pointer)) |slot| h.words[slot] += count;
    }

    fn root(h: *const Homes, v: G.Value) ?u32 {
        if (n(v) >= h.roots.len or h.roots[n(v)] == none) return null;
        return h.roots[n(v)];
    }

    const Uses = struct {
        h: *Homes,

        fn escape(u: *Uses, v: G.Value) void {
            if (u.h.root(v)) |slot| u.h.escapes[slot] += 1;
        }

        pub fn value(u: *Uses, v: G.Value) G.Value {
            u.escape(v);
            return v;
        }

        pub fn block(_: *Uses, b: G.Block) G.Block {
            return b;
        }
    };
};

/// The callee's variant if this call may splice it at all.
fn candidate(call: Call, inputs: *const Inputs, resolver: anytype) !?*const V.Variant {
    const callee = (try resolver.resolve(call.target)) orelse return null;
    // A variant on the splice path must not be grafted into itself.
    var parent: ?*const Inputs = inputs;
    while (parent) |p| : (parent = p.outer) if (p.variant == callee) return null;
    if (call.shape) |shape| if (!sameShape(shape, callee.g.shape)) return null;
    if (!fitsArguments(callee, call.args, inputs)) return null;
    return callee;
}

fn admit(call: Call, where: anytype, large: bool, heat: Heat, inputs: *const Inputs, resolver: anytype, budget: *Budget, counts: *Counts) !?*const V.Variant {
    counts.calls += 1;
    const callee = (try candidate(call, inputs, resolver)) orelse {
        if (Receipts.lane) |l| l.admission(where, call.target, null, "candidate", .{});
        return null;
    };
    const price = Price.of(callee, call, null);
    if (!price.small(callee) and !(large and price.large(callee))) {
        if (Receipts.lane) |l| l.admission(where, call.target, callee, "placement", price.insts);
        counts.placement += 1;
        return null;
    }
    const claimed = try claimRelease(budget, resolver, callee, call.site, price.insts, heat, counts);
    if (Receipts.lane) |l| l.admission(where, call.target, callee, if (claimed) "admitted" else "budget", .{ price.insts, budget.* });
    if (!claimed) {
        counts.growth += 1;
        return null;
    }
    return callee;
}

fn sameShape(a: G.Shape, b: G.Shape) bool {
    if (a.params.len != b.params.len or a.foreign or b.foreign or !std.meta.eql(a.result, b.result) or a.results.len != b.results.len) return false;
    for (a.params, b.params) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

/// A value in a copied graph still names its original definition, except
/// for a formal replaced by an actual in the enclosing graph.
const Inputs = struct {
    ix: *const Ix.Index,
    variant: ?*const V.Variant = null,
    outer: ?*const Inputs = null,
    args: []const G.Value = &.{},

    fn origin(s: *const Inputs, v: G.Value) struct { ix: *const Ix.Index, value: G.Value } {
        var input = s;
        var value = v;
        while (n(value) < input.args.len) {
            value = input.args[n(value)];
            input = input.outer.?;
        }
        return .{ .ix = input.ix, .value = value };
    }

    fn code(s: *const Inputs, v: G.Value) ?G.Code {
        const src = s.origin(v);
        return G.Code.of((src.ix.op(src.value) orelse return null).*);
    }
};

fn fitsArguments(v: *const V.Variant, args: []const G.Value, inputs: *const Inputs) bool {
    // A receipt on an incoming array is checked by its guard and operands.
    // Spliced onto a caller's slot, it must also match that slot's stored
    // layout: the slot may hold a record, a wider array or no record at all.
    for (v.arrays) |check| {
        const src = inputs.origin(args[check.formal]);
        const op = (src.ix.op(src.value) orelse continue).*;
        if (op == .slot_addr and !Verify.slotHoldsArray(src.ix.g, op.slot_addr, check.count, check.stride)) return false;
    }
    return true;
}

/// Plan newly enabled edits inside the splice, not a second walk of the
/// expanded caller. All cuts draw from the caller's existing growth budget.
fn reconsider(a: A, cut: *Cut, outer: *const Inputs, resolver: anytype, budget: *Budget, counts: *Counts, depth: usize) anyerror!void {
    if (depth == 32) return;
    for (cut.call.args) |arg| {
        if (outer.code(arg) != null) break;
    } else return;
    const v = cut.variant;
    const g = &v.g;
    var fault: Ix.Fault = .{};
    const ix = try Ix.build(a, g, &fault);
    const inputs: Inputs = .{ .ix = &ix, .variant = v, .outer = outer, .args = cut.call.args };
    const loops = if (cut.hot) &.{} else try loopBlocks(a, &ix);
    var rank: LoopRank = .{ .a = a, .ix = &ix, .outer_hot = cut.hot };
    const wrapper = V.small(g);
    var children: std.ArrayList(Cut) = .empty;
    var redirects: std.ArrayList(Redirect) = .empty;
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        const hot = cut.hot or (loops.len != 0 and loops[n(b)]);
        for (g.insts.items[basic.start..][0..basic.count], basic.start..) |inst, pos| {
            const call: Call = switch (inst.op) {
                .call_indirect => |c| call: {
                    if (c.shape.foreign or n(c.code) >= inputs.args.len) continue;
                    const code = inputs.code(c.code) orelse continue;
                    break :call .{ .target = code, .args = c.args, .site = composed(cut.call.site, c.site), .shape = c.shape };
                },
                .call => |c| call: {
                    for (resolver.codeParams(c.callee)) |lane| {
                        const arg = c.args[n(lane)];
                        if (n(arg) >= inputs.args.len) continue;
                        const code = inputs.code(arg) orelse continue;
                        const id = (try resolver.specialise(.{ .callee = c.callee, .lane = lane, .code = code })) orelse continue;
                        try redirects.append(a, .{ .inst = @intCast(pos), .callee = id });
                        break :call .{ .target = .{ .entry = id }, .args = c.args, .site = composed(cut.call.site, c.site) };
                    }
                    continue;
                },
                else => continue,
            };
            const heat: Heat = .{ .rank = &rank, .block = b, .hot = hot };
            const callee = (try admit(call, .{ cut.inst, depth, b, pos }, hot or (wrapper and b == .entry), heat, &inputs, resolver, budget, counts)) orelse continue;
            try children.append(a, .{ .block = b, .inst = @intCast(pos), .variant = callee, .call = call, .hot = hot });
            counts.spliced += 1;
        }
    }
    if (children.items.len == 0 and redirects.items.len == 0) return;
    const late = try a.create(LateEdits);
    late.* = .{ .children = children.items, .redirects = redirects.items };
    cut.late = late;
    for (late.children) |*child| try reconsider(a, child, &inputs, resolver, budget, counts, depth + 1);
}

/// Measure nesting only if it can admit a splice after its hot band fills.
const LoopRank = struct {
    a: A,
    ix: *const Ix.Index,
    outer_hot: bool = false,
    depths: ?[]const u16 = null,

    fn nested(r: *LoopRank, b: G.Block) A.Error!bool {
        const wanted: u16 = if (r.outer_hot) 1 else 2;
        if (r.depths == null) r.depths = try r.findDepths(wanted);
        const depths = r.depths.?;
        return depths.len != 0 and depths[n(b)] >= wanted;
    }

    fn findDepths(r: *const LoopRank, wanted: u16) A.Error![]const u16 {
        var ix = r.ix.*;
        if (ix.header.len == 0) {
            // Inline needs only headers, not the full use and escape index.
            ix.header = try r.a.alloc(bool, ix.g.blocks.items.len);
            @memset(ix.header, false);
            for (ix.rpo) |h| for (ix.preds(h)) |p| {
                if (ix.reachable(p) and ix.dominates(h, p)) {
                    ix.header[n(h)] = true;
                    break;
                }
            };
        }
        if (std.mem.countScalar(bool, ix.header, true) < wanted) return &.{};
        var left = 8 * (ix.rpo.len + ix.pred_list.len);
        return Ix.loopDepth(&ix, r.a, &left) catch |err| switch (err) {
            error.WorkLimit => &.{},
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
};

fn loopBlocks(a: A, ix: *const Ix.Index) A.Error![]const bool {
    const g = ix.g;
    var loops: []bool = &.{};
    var seen: []G.Block = &.{};
    var work: std.ArrayList(G.Block) = .empty;
    var left = 8 * (ix.rpo.len + ix.pred_list.len);
    for (ix.rpo) |tail| {
        var short: [2]G.Block = undefined;
        for ((g.basic(tail).term.?).successors(&short)) |head| {
            if (!ix.dominates(head, tail)) continue;
            if (loops.len == 0) {
                loops = try a.alloc(bool, g.blocks.items.len);
                @memset(loops, false);
                seen = try a.alloc(G.Block, g.blocks.items.len);
                @memset(seen, .entry); // the entry can't have a back edge
            }
            seen[n(head)] = head;
            loops[n(head)] = true;
            if (seen[n(tail)] == head) continue;
            seen[n(tail)] = head;
            try work.append(a, tail);
            while (work.pop()) |b| {
                loops[n(b)] = true;
                const preds = ix.preds(b);
                if (preds.len + 1 > left) return &.{}; // trade hot placement for bounded work
                left -= preds.len + 1;
                for (preds) |p| {
                    if (seen[n(p)] == head or !ix.dominates(head, p)) continue;
                    seen[n(p)] = head;
                    try work.append(a, p);
                }
            }
        }
    }
    return loops;
}

/// By block id, whether a block is on a loop's rare side, judged by the
/// loop's shape alone, as code layout and register assignment judge it
/// (`block_order.zig` `Paths`, `liveness.zig` `blockWeights`): of a
/// branch's two sides in a loop, the one that calls is rare when the other
/// doesn't (the path a loop takes on every trip seldom calls), and so is
/// what only rare blocks lead to, up to the next loop.
fn rareBlocks(ix: *const Ix.Index) [V.large_blocks]bool {
    const g = ix.g;
    // Only a caller within the large size asks: its blocks fit these.
    std.debug.assert(g.blocks.items.len <= V.large_blocks);
    // Loop depth: each loop's blocks, found from its back edges, count it.
    var depth: [V.large_blocks]u8 = @splat(0);
    var seen: [V.large_blocks]G.Block = @splat(.entry); // the entry can't have a back edge
    var work: [V.large_blocks]G.Block = undefined;
    for (ix.rpo) |head| for (ix.preds(head)) |tail| {
        if (!ix.reachable(tail) or !ix.dominates(head, tail)) continue;
        if (seen[n(head)] != head) {
            seen[n(head)] = head;
            depth[n(head)] +|= 1;
        }
        if (seen[n(tail)] == head) continue;
        seen[n(tail)] = head;
        // Each block goes on the list once per loop.
        work[0] = tail;
        var len: usize = 1;
        while (len != 0) {
            len -= 1;
            const b = work[len];
            depth[n(b)] +|= 1;
            for (ix.preds(b)) |p| {
                if (seen[n(p)] == head or !ix.reachable(p) or !ix.dominates(head, p)) continue;
                seen[n(p)] = head;
                work[len] = p;
                len += 1;
            }
        }
    };
    const Shape = struct {
        ix: *const Ix.Index,
        depth: []const u8,

        /// `b`'s one predecessor, in `b`'s loop, or null.
        fn up(s: @This(), b: G.Block) ?G.Block {
            const preds = s.ix.preds(b);
            if (preds.len != 1 or s.depth[n(preds[0])] != s.depth[n(b)]) return null;
            return preds[0];
        }

        /// The other side of the two-way branch in its loop that `b` is a
        /// side of, or null (a side that leaves the loop is no side).
        fn other(s: @This(), b: G.Block) ?G.Block {
            const p = s.up(b) orelse return null;
            const br = switch (s.ix.g.basic(p).term.?) {
                .branch => |br| br,
                else => return null,
            };
            if (br.yes == br.no) return null;
            const o = if (br.yes == b) br.no else br.yes;
            return if (s.depth[n(o)] >= s.depth[n(b)]) o else null;
        }
    };
    const shape: Shape = .{ .ix = ix, .depth = &depth };
    // The sides that call: going up from a call through blocks of one
    // predecessor in its loop, the first side of a branch.
    var calls: [V.large_blocks]bool = @splat(false);
    for (ix.rpo) |b| if (depth[n(b)] != 0 and hasCall(g, b)) {
        var at = b;
        while (true) {
            if (shape.other(at) != null) {
                calls[n(at)] = true;
                break;
            }
            const p = shape.up(at) orelse break;
            if (g.basic(p).term.? == .switch_) break; // no arm is the rare one
            at = p;
        }
    };
    // Rare: a calling side whose other side doesn't call, a side of a rare
    // block, or a block every way into which, in its loop, is rare. A loop's
    // header, and a block after an inner loop, are not.
    var rare: [V.large_blocks]bool = @splat(false);
    for (ix.rpo) |b| {
        if (depth[n(b)] == 0) continue;
        rare[n(b)] = if (shape.up(b)) |p| side: {
            const o = shape.other(b) orelse break :side rare[n(p)];
            break :side rare[n(p)] or (calls[n(b)] and !calls[n(o)]);
        } else for (ix.preds(b)) |p| {
            if (ix.rank[n(p)] >= ix.rank[n(b)] or depth[n(p)] != depth[n(b)] or !rare[n(p)]) break false;
        } else true;
    }
    return rare;
}

fn hasCall(g: *const G.Graph, b: G.Block) bool {
    const basic = g.basic(b);
    for (g.insts.items[basic.start..][0..basic.count]) |inst| {
        if (G.effects(inst.op) == .call) return true;
    }
    return false;
}

fn emit(a: A, strings: A, ix: *const Ix.Index, cuts: []Cut) A.Error!G.Graph {
    const old = ix.g;
    var w = try R.Writer.init(a, old, ix.rpo.len, null);
    const heads = w.m.blocks;
    const tails = try a.alloc(G.Block, heads.len);
    var pending: []Cut = cuts;
    // A spliced call's later result lanes are its suffix's later parameters.
    var lanes: Lanes = .{};
    for (ix.rpo) |b| {
        try w.addBlock(b, &.{});
        var tail = heads[n(b)];
        while (pending.len != 0 and pending[0].block == b) : (pending = pending[1..]) {
            const cut = &pending[0];
            const result = old.insts.items[cut.inst].result;
            try layoutCut(&w.g, cut, if (result) |r| old.ty(r) else null);
            tail = cut.suffix;
        }
        tails[n(b)] = tail;
    }
    pending = cuts;
    for (ix.rpo) |b| {
        if (b != .entry) w.g.begin(heads[n(b)]);
        const basic = old.basic(b);
        var i = basic.start;
        while (pending.len != 0 and pending[0].block == b) : (pending = pending[1..]) {
            const cut = pending[0];
            w.m.blocks = tails; // checked_at names the block still ending in the check
            for (old.insts.items[i..cut.inst]) |*inst| if (!lanes.bind(&w.m, &w.g, inst)) try w.write(inst.result, &inst.op);
            try splice(&w.g, &w.m, strings, cut);
            if (old.insts.items[cut.inst].result) |r| {
                w.bind(r, w.g.param(cut.suffix, 0));
                try lanes.put(a, r, cut.suffix);
            }
            i = cut.inst + 1;
        }
        w.m.blocks = tails;
        for (old.insts.items[i .. basic.start + basic.count]) |*inst| if (!lanes.bind(&w.m, &w.g, inst)) try w.write(inst.result, &inst.op);
        w.m.blocks = heads; // incoming edges go to the original block's head
        try w.end(basic.term.?, &.{});
    }
    w.m.blocks = tails;
    return w.finish();
}

fn layoutCut(g: *G.Graph, cut: *Cut, result: ?G.Ty) A.Error!void {
    const callee = &cut.variant.g;
    cut.entry = @fromBackingInt(@intCast(g.blocks.items.len));
    for (cut.variant.order) |cb| {
        const p = callee.basic(cb).params;
        _ = try g.blockWith(callee.types.items[p.start..][0..p.len]);
    }
    // Every result lane of the callee, the first the call's own.
    const lanes = callee.shape.results;
    var params: [G.Leaves.max]G.Ty = undefined;
    params[0] = result orelse callee.shape.result orelse undefined;
    @memcpy(params[1..][0..lanes.len], lanes);
    cut.suffix = if (result != null or lanes.len != 0) try g.blockWith(params[0 .. 1 + lanes.len]) else try g.block();
}

/// By spliced call, in the IDs of the body it was in: its suffix, whose
/// parameters are the result's lanes.
const Lanes = struct {
    suffixes: std.AutoHashMapUnmanaged(G.Value, G.Block) = .empty,

    fn put(l: *Lanes, a: A, call: G.Value, suffix: G.Block) A.Error!void {
        try l.suffixes.put(a, call, suffix);
    }

    /// A later lane of a spliced call: the suffix's parameter, bound in `m`.
    fn bind(l: *const Lanes, m: *R.Map, g: *const G.Graph, inst: *const G.Inst) bool {
        if (inst.op != .call_lane or l.suffixes.count() == 0) return false;
        const suffix = l.suffixes.get(inst.op.call_lane.call) orelse return false;
        m.values[n(inst.result.?)] = g.param(suffix, inst.op.call_lane.index);
        return true;
    }
};

fn splice(g: *G.Graph, parent: *R.Map, strings: A, cut: Cut) A.Error!void {
    const v = cut.variant;
    const callee = &v.g;
    g.checks = g.checks and callee.checks;
    const site = cut.call.site;
    const m = try R.Map.init(g.a, callee);
    var map = m;
    for (cut.call.args, 0..) |arg, i| map.values[i] = parent.value(arg);
    // The call's site text is made at the head of the block dominating its
    // uses, so a callee that passes it only on a rare path (a runtime call
    // that grows) doesn't make it on the common one.
    var site_text: ?[]const u8 = null;
    if (v.site_block != null) if (explicit(site)) {
        const loc = site.?;
        // Later rebuilds borrow text from body scratch, not this pass's arena.
        site_text = if (loc.line == 0) loc.file else try std.fmt.allocPrint(strings, "{s}:{d}:{d}", .{ loc.file, loc.line, loc.col });
    } else {
        map.values[callee.shape.params.len] = @fromBackingInt(@intCast(g.shape.params.len));
    };
    for (v.order, 0..) |b, i| {
        const into: G.Block = @fromBackingInt(n(cut.entry) + @as(u32, @intCast(i)));
        map.blocks[n(b)] = into;
        const p = callee.basic(b).params;
        for (0..p.len) |k| map.values[p.start + k] = g.param(into, k);
    }
    const heads = map.blocks;
    var lanes: Lanes = .{};
    var children: []Cut = if (cut.late) |late| late.children else &.{};
    var redirects = if (cut.late) |late| late.redirects else &.{};
    const tails = if (children.len == 0) heads else try g.a.dupe(G.Block, heads);
    for (children) |*child| {
        const result = callee.insts.items[child.inst].result;
        try layoutCut(g, child, if (result) |r| callee.ty(r) else null);
        tails[n(child.block)] = child.suffix;
    }
    const slots: u32 = @intCast(g.slots.items.len);
    try g.slots.appendSlice(g.a, callee.slots.items);
    // The original call bounded these private addresses by its activation.
    for (v.activation_homes) |s| {
        const id: G.Slot = @fromBackingInt(slots + n(s));
        g.slots.items[n(id)].bounded = true;
        try g.effect(.{ .lifetime = .{ .slot = id, .live = true } });
    }
    g.end(.{ .jump = .{ .to = cut.entry } });
    for (v.order) |b| {
        g.begin(heads[n(b)]);
        if (site_text) |text| if (b == v.site_block.?) {
            map.values[callee.shape.params.len] = try g.emit(.ptr, .{ .data_addr = text });
        };
        const basic = callee.basic(b);
        map.blocks = tails;
        for (callee.insts.items[basic.start..][0..basic.count], basic.start..) |inst, pos| {
            var op = inst.op;
            if (redirects.len != 0 and redirects[0].inst == pos) {
                op.call.callee = redirects[0].callee;
                redirects = redirects[1..];
            }
            if (children.len != 0 and children[0].inst == pos) {
                const child = children[0];
                children = children[1..];
                try splice(g, &map, strings, child);
                if (inst.result) |r| {
                    map.values[n(r)] = g.param(child.suffix, 0);
                    try lanes.put(g.a, r, child.suffix);
                }
                continue;
            }
            if (lanes.bind(&map, g, &inst)) continue;
            op = try G.mapOp(op, &map, g.a);
            switch (op) {
                .ptr_add => |*add| if (v.early_items.len != 0) if (earlyItems(v, inst.result.?)) |desc| {
                    add[0] = try g.emit(.ptr, .{ .load = .{ .pointer = try Values.itemAddress(g, map.value(desc.base), desc.items) } });
                },
                .slot_addr => |*s| s.* = @fromBackingInt(n(s.*) + slots),
                .lifetime => |*l| l.slot = @fromBackingInt(n(l.slot) + slots),
                inline .call, .call_indirect, .foreign_call => |*c| if (!explicit(c.site) and explicit(site)) {
                    c.site = site;
                },
                else => {},
            }
            if (inst.result) |r| map.values[n(r)] = try g.emit(callee.ty(r), op) else try g.effect(op);
        }
        map.blocks = heads;
        var term = try G.mapTerm(basic.term.?, &map, g.a);
        switch (term) {
            .ret => |r| {
                if (r) |value| try g.jumpWith(cut.suffix, &.{value}) else g.end(.{ .jump = .{ .to = cut.suffix } });
            },
            .ret_lanes => |values| try g.jumpWith(cut.suffix, values),
            else => {
                if (term == .panic) {
                    if (term.panic.site.inherited and explicit(site)) term.panic.site = site.?;
                    if (callee.trace == .linked) {
                        const frame = try strings.create(G.Panic.InlineMessage);
                        frame.* = .{
                            .message = term.panic.reason.message,
                            .name = callee.trace.linked.?,
                            .caller = site.?, // Development admission requires a recorded call site.
                        };
                        term.panic.reason = .{ .inline_message = frame };
                    }
                }
                g.end(term);
            },
        }
    }
    map.blocks = tails;
    for (callee.item_bounds.items) |item| try g.item_bounds.append(g.a, G.mapItem(item, &map));
    g.begin(cut.suffix);
    // After every normal return, even if a path skipped an explicit end.
    for (v.end_homes) |s| {
        try g.effect(.{ .lifetime = .{ .slot = @fromBackingInt(slots + n(s)), .live = false } });
    }
}

/// A receipt on the callee's read-only input may read its items word
/// before its check succeeds, as before a loop. The argument
/// home that input maps to is no input of the caller, so the splice reads
/// the word again at the item address, on the check's success, as lowering
/// does: nothing between the callee's reads writes its input.
fn earlyItems(v: *const V.Variant, pointer: G.Value) ?@FieldType(@FieldType(G.ItemBounds, "backing"), "descriptor") {
    if (std.mem.indexOfScalar(G.Value, v.early_items, pointer) == null) return null;
    for (v.g.item_bounds.items) |item| {
        if (item.pointer == pointer) return item.backing.descriptor;
    }
    unreachable;
}

fn composed(parent: ?G.Site, site: ?G.Site) ?G.Site {
    return if (explicit(site) or !explicit(parent)) site else parent;
}

fn explicit(site: ?G.Site) bool {
    return if (site) |s| s.passed() else false;
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
