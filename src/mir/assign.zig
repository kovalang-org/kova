//! Full allocation's global registers: a value that crosses blocks keeps one
//! register for its whole life, or none and its slot. The local pass of
//! `allocate.zig` then allocates everything else around them.
const std = @import("std");
const G = @import("../core/graph.zig");
const M = @import("mir.zig");
const L = @import("liveness.zig");
const R = @import("../core/regs.zig");
const Reg = R.PReg;
const Mask = R.RegSet;

inline fn bit(r: Reg) Mask {
    return r.bit();
}

/// Live-in words (blocks × globals / 64) past which a function stays in fast mode.
const budget = 1 << 20;

/// A register global becomes live, scanning backwards, at instruction `at`:
/// before it when live past it, after its fixed conflicts when only read there.
pub const Act = struct { at: u32, late: bool, value: G.Value, reg: Reg };

/// A register global that a call writes is stored into its slot before the
/// call (`store`: the first such call of its block) and reloaded after it.
pub const Save = struct { at: u32, value: G.Value, reg: Reg, store: bool };

pub const Assigned = struct {
    live: L.Live,
    /// By value: the register a global keeps.
    home: []?Reg,
    /// By decreasing `at`.
    saves: []Save,
    /// Grouped by block index, by decreasing `at`, the early ones of an
    /// instruction first.
    acts: []Act,
    act_start: []u32,
    /// By block index: the registers globals take anywhere in it.
    block_regs: []Mask,
    /// The preserved registers globals take.
    kept: Mask,
};

fn fixedUses(m: *const M.Func, i: M.Inst, except: G.Value) Mask {
    var mask: Mask = 0;
    for (m.uses(i)) |u| if (u.fixed) |r| {
        if (u.value != except) mask |= bit(r);
    };
    return mask;
}

fn fixedDef(i: M.Inst) Mask {
    return if (i.dst) |d| if (d.fixed) |r| bit(r) else 0 else 0;
}

/// Whether `v` is a non-fixed operand or the result of `i`: the registers the
/// instruction needs anyway count it.
fn counted(m: *const M.Func, i: M.Inst, v: G.Value) bool {
    if (i.dst) |d| if (d.value == v) return true;
    for (m.uses(i)) |u| if (u.value == v and u.fixed == null) return true;
    return false;
}

fn bankIndex(m: *const M.Func, v: G.Value) usize {
    return @intFromBool(m.types.items[@backingInt(v)].isFloat());
}

/// Whether segment `s` lives across instruction `at`, a call: live past it, not defined by it.
fn crosses(volatile_gprs: Mask, i: M.Inst, s: L.Segment, at: usize) bool {
    return s.end > L.writeAt(at) and s.start < L.writeAt(at) and L.isCall(volatile_gprs, i);
}

/// The calls (instruction indices, ascending) segment `s` lives across.
fn crossings(calls: []const u32, s: L.Segment) []const u32 {
    // The first call written after the segment starts, then the first not written before it ends.
    var lo: usize = 0;
    var hi: usize = calls.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (L.writeAt(calls[mid]) > s.start) hi = mid else lo = mid + 1;
    }
    var end = lo;
    while (end < calls.len and L.writeAt(calls[end]) < s.end) end += 1;
    return calls[lo..end];
}

fn isLocal(l: *const L.Live, v: G.Value, block: usize) bool {
    return l.gid[@backingInt(v)] == L.none and l.def_block[@backingInt(v)] == block;
}

const Partial = struct { reg: Reg, start: u32, end: u32, next: u32 };

/// Per block: the least room any instruction leaves, the registers they
/// write, and the calls.
const Pressure = struct { slack: [2]i32 = @splat(std.math.maxInt(i32)), touched: Mask = 0, calls: u32 = 0 };

/// What a preserved register costs a body that saves none yet: the
/// prologue's save and the epilogue's restore, once a call (`Saver.place`).
const prologue_cost = 2 * L.loopWeight(0);

/// Placing a global in a volatile register saved around the calls it
/// crosses (`Save`), from the state of assignment.
const Saver = struct {
    m: *const M.Func,
    live: *const L.Live,
    pool: Mask,
    volatile_gprs: Mask,
    by_global: []const u32,
    by_global_start: []const u32,
    seg_block: []const u32,
    pressure: []Pressure,
    writes: []const Mask,
    room: [2][]i32,
    load: [2][]i32,
    through_count: [2][]i32,
    through_mask: []Mask,
    partial_mask: []Mask,
    partial_head: []u32,
    partials: *std.ArrayList(Partial),
    saves: *std.ArrayList(Save),
    home: []?Reg,
    hints: []const Hint,
    hint_start: []const u32,
    /// The calls, by instruction index (`findCalls`).
    calls: std.ArrayList(u32) = .empty,
    found: bool = false,
    /// The preserved registers globals take: the prologue saves them anyway.
    kept: Mask = 0,

    fn findCalls(s: *Saver) !void {
        if (s.found) return;
        s.found = true;
        const c = &s.live.cfg;
        for (0..c.len()) |k| if (s.pressure[k].calls != 0) for (c.first[k]..c.end[k]) |at| {
            if (L.isCall(s.volatile_gprs, s.m.insts.items[at])) try s.calls.append(s.m.a, @intCast(at));
        };
    }

    /// Gives global `g` a volatile register saved around the calls it
    /// crosses when that costs less than `limit` and one is free: a store
    /// before the first such call of each block and a load after each, by
    /// the block's weight. With `rare_only`, only when each such call is
    /// rare: its block weighs less than its loop, or than a run outside loops.
    fn place(s: *Saver, g: u32, limit: u64, rare_only: bool) !bool {
        const m = s.m;
        const live = s.live;
        const c = &live.cfg;
        const insts = m.insts.items;
        const v = live.globals[g];
        const segs = s.by_global[s.by_global_start[g]..s.by_global_start[g + 1]];
        const bi = bankIndex(m, v);
        // The cost first, from the calls each segment crosses: most globals
        // here cross none, or too many, and need no walk of their range.
        var cost: u64 = 0;
        for (segs) |x| {
            const k = s.seg_block[x];
            if (s.pressure[k].calls == 0) continue;
            const seg = live.segs[x];
            const crossed = if (isThrough(c, k, seg)) s.pressure[k].calls else crossings(s.calls.items, seg).len;
            if (crossed == 0) continue;
            if (rare_only and live.call_weight[k] >= L.loopWeight(live.depth[k])) return false;
            cost +|= live.call_weight[k] *| (crossed + 1);
            if (cost >= limit) return false;
        }
        if (cost == 0) return false;
        var candidates = s.pool & m.env.classes[bi] & m.env.call_clobbers;
        for (segs) |x| {
            const seg = live.segs[x];
            const k = s.seg_block[x];
            if (seg.end == seg.start) return false;
            candidates &= ~s.through_mask[k];
            for (seg.start / 4..seg.lastInst() + 1) |at| {
                const i = insts[at];
                if (crosses(s.volatile_gprs, i, seg, at)) {
                    // Not under another operand or the result: the save comes
                    // first, but the value's own move to its operand may follow.
                    candidates &= ~(fixedUses(m, i, v) | fixedDef(i));
                    continue;
                }
                if (s.through_count[bi][k] + s.load[bi][at] + @intFromBool(!counted(m, i, v)) > s.room[bi][at]) return false;
                candidates &= ~forbidden(m, i, v, seg, at, s.writes[at]);
            }
            var p = s.partial_head[k];
            while (p != L.none) : (p = s.partials.items[p].next) {
                const q = s.partials.items[p];
                if (q.start <= seg.end and seg.start <= q.end) candidates &= ~bit(q.reg);
            }
            if (candidates == 0) return false;
        }
        const r = hint(m, s.hints[s.hint_start[g]..s.hint_start[g + 1]], s.home, candidates);
        s.home[@backingInt(v)] = r;
        for (segs) |x| {
            const seg = live.segs[x];
            const k = s.seg_block[x];
            s.partial_mask[k] |= bit(r);
            try s.partials.append(m.a, .{ .reg = r, .start = seg.start, .end = seg.end, .next = s.partial_head[k] });
            s.partial_head[k] = @intCast(s.partials.items.len - 1);
            var stored = false;
            for (seg.start / 4..seg.lastInst() + 1) |at| {
                if (crosses(s.volatile_gprs, insts[at], seg, at)) {
                    try s.saves.append(m.a, .{ .at = @intCast(at), .value = v, .reg = r, .store = !stored });
                    stored = true;
                    continue;
                }
                s.load[bi][at] += @intFromBool(!counted(m, insts[at], v));
                s.pressure[k].slack[bi] = @min(s.pressure[k].slack[bi], s.room[bi][at] - s.load[bi][at]);
            }
        }
        return true;
    }
};

pub fn assign(m: *const M.Func, pool: Mask) !?Assigned {
    const a = m.a;
    const banks = m.env.classes;
    const live = (try L.analyze(a, m, budget)) orelse return null;
    const c = &live.cfg;
    const n = c.len();
    const count = live.globals.len;
    const insts = m.insts.items;

    // Room per instruction and bank: the registers its constraints leave,
    // less what the local pass needs there (the locals live across it that
    // it does not evict, its non-fixed operands and result). Keep each block's
    // minimum room and fixed writes during the same scan for through ranges.
    const volatile_gprs = m.env.class(.gpr) & m.env.call_clobbers;
    const pressure = try a.alloc(Pressure, n);
    const writes = try a.alloc(Mask, insts.len);
    var room: [2][]i32 = undefined;
    for (&room) |*r| r.* = try a.alloc(i32, insts.len);
    const local_live = try a.alloc(bool, m.types.items.len);
    @memset(local_live, false);
    for (0..n) |k| {
        var block: Pressure = .{};
        var across: [2]i32 = .{ 0, 0 };
        var at = c.end[k];
        while (at > c.first[k]) {
            at -= 1;
            const i = &insts[at];
            if (i.dst) |d| if (local_live[@backingInt(d.value)]) {
                local_live[@backingInt(d.value)] = false;
                across[bankIndex(m, d.value)] -= 1;
            };
            var blocked = fixedDef(i.*) | i.clobbers;
            const uses = m.uses(i.*);
            var need: [2]i32 = .{ 0, 0 };
            // A fixed operand read here last lives in its register (`allocate.zig`).
            for (uses, 0..) |u, j| {
                if (u.fixed) |r| {
                    blocked |= bit(r);
                    continue;
                }
                const dup = for (uses[0..j]) |prev| {
                    if (prev.value == u.value and prev.fixed == null) break true;
                } else false;
                if (dup) continue;
                if (!(isLocal(&live, u.value, k) and local_live[@backingInt(u.value)])) need[bankIndex(m, u.value)] += 1;
            }
            if (i.dst) |d| if (d.fixed == null) {
                need[bankIndex(m, d.value)] += 1;
            };
            writes[at] = blocked;
            block.touched |= blocked;
            block.calls += @intFromBool(L.isCall(volatile_gprs, i.*));
            for (room, banks, across, need, &block.slack) |r, bank, z, x, *slack| {
                const free: i32 = @popCount(pool & bank & ~blocked);
                const left = free - @min(z, free) - x;
                r[at] = left;
                slack.* = @min(slack.*, left);
            }
            for (uses) |u| if (isLocal(&live, u.value, k) and !local_live[@backingInt(u.value)]) {
                local_live[@backingInt(u.value)] = true;
                across[bankIndex(m, u.value)] += 1;
            };
        }
        pressure[k] = block;
    }
    var load: [2][]i32 = undefined;
    var through_count: [2][]i32 = undefined;
    for (&load, &through_count) |*l, *t| {
        l.* = try a.alloc(i32, insts.len);
        @memset(l.*, 0);
        t.* = try a.alloc(i32, n);
        @memset(t.*, 0);
    }
    const through_mask = try a.alloc(Mask, n);
    const partial_mask = try a.alloc(Mask, n);
    const partial_head = try a.alloc(u32, n);
    @memset(through_mask, 0);
    @memset(partial_mask, 0);
    @memset(partial_head, L.none);
    var partials: std.ArrayList(Partial) = .empty;

    // Each global's segments, and its block for each.
    const by_global_start = try a.alloc(u32, count + 1);
    @memset(by_global_start, 0);
    for (live.segs) |s| by_global_start[s.g + 1] += 1;
    for (1..count + 1) |g| by_global_start[g] += by_global_start[g - 1];
    const by_global = try a.alloc(u32, live.segs.len);
    const seg_block = try a.alloc(u32, live.segs.len);
    {
        const fill = try a.dupe(u32, by_global_start[0..count]);
        for (0..n) |k| for (live.seg_start[k]..live.seg_start[k + 1]) |x| {
            const g = live.segs[x].g;
            by_global[fill[g]] = @intCast(x);
            fill[g] += 1;
            seg_block[x] = @intCast(k);
        };
    }

    const order = try a.alloc(u32, count);
    for (order, 0..) |*o, g| o.* = @intCast(g);
    std.mem.sort(u32, order, live.weight, struct {
        fn more(w: []const u64, x: u32, y: u32) bool {
            return if (w[x] != w[y]) w[x] > w[y] else x < y;
        }
    }.more);

    const hint_start, const hints = try collectHints(m, &live);
    const home = try a.alloc(?Reg, m.types.items.len);
    @memset(home, null);
    var saves: std.ArrayList(Save) = .empty;
    var sv: Saver = .{
        .m = m,
        .live = &live,
        .pool = pool,
        .volatile_gprs = volatile_gprs,
        .by_global = by_global,
        .by_global_start = by_global_start,
        .seg_block = seg_block,
        .pressure = pressure,
        .writes = writes,
        .room = room,
        .load = load,
        .through_count = through_count,
        .through_mask = through_mask,
        .partial_mask = partial_mask,
        .partial_head = partial_head,
        .partials = &partials,
        .saves = &saves,
        .home = home,
        .hints = hints,
        .hint_start = hint_start,
    };
    // Globals no register fits over the whole range, for a second pass.
    var unfit: std.ArrayList(u32) = .empty;
    globals: for (order) |g| {
        const v = live.globals[g];
        const segs = by_global[by_global_start[g]..by_global_start[g + 1]];
        const bi = bankIndex(m, v);
        // Intersect the available register masks once for the whole range.
        // A failed hint must not send us back through all the segments.
        var candidates = pool & banks[bi];
        for (segs) |x| {
            const seg = live.segs[x];
            const k = seg_block[x];
            // A result nothing reads keeps its slot.
            if (seg.end == seg.start) continue :globals;
            candidates &= ~through_mask[k];
            if (isThrough(c, k, seg)) {
                if (through_count[bi][k] + 1 > pressure[k].slack[bi]) break;
                candidates &= ~(pressure[k].touched | partial_mask[k]);
            } else {
                const fixed = partialForbid(m, v, seg, through_count[bi][k], load[bi], room[bi], writes) orelse break;
                candidates &= ~fixed;
                if (candidates & partial_mask[k] != 0) {
                    var p = partial_head[k];
                    while (p != L.none) : (p = partials.items[p].next) {
                        const q = partials.items[p];
                        if (q.start <= seg.end and seg.start <= q.end) candidates &= ~bit(q.reg);
                    }
                }
            }
            if (candidates == 0) break;
        } else {
            // Only preserved registers left, none yet saved by the prologue,
            // and every call it crosses rare: saves around those calls may
            // cost less than the prologue's save and restore (`Saver.place`),
            // and a run that takes no such call pays nothing. A call every
            // run takes costs a save each run either way, and the volatile
            // register held pushes other values out.
            if (!live.remat[@backingInt(v)] and candidates & m.env.call_clobbers == 0 and candidates & sv.kept == 0) {
                try sv.findCalls();
                // A value written in a fixed register (a parameter, a call's
                // result), all volatile: a preserved one also costs a move there.
                const at = live.def_at[@backingInt(v)];
                const moved = at != L.none and insts[at].dst.?.fixed != null;
                if (try sv.place(g, prologue_cost + if (moved) live.block_weight[live.def_block[@backingInt(v)]] else 0, true)) continue;
            }
            const r = hint(m, hints[hint_start[g]..hint_start[g + 1]], home, candidates);
            home[@backingInt(v)] = r;
            sv.kept |= bit(r) & ~m.env.call_clobbers;
            for (segs) |x| {
                const seg = live.segs[x];
                const k = seg_block[x];
                if (isThrough(c, k, seg)) {
                    through_count[bi][k] += 1;
                    through_mask[k] |= bit(r);
                    continue;
                }
                partial_mask[k] |= bit(r);
                try partials.append(a, .{ .reg = r, .start = seg.start, .end = seg.end, .next = partial_head[k] });
                partial_head[k] = @intCast(partials.items.len - 1);
                for (seg.start / 4..seg.lastInst() + 1) |at| {
                    load[bi][at] += @intFromBool(!counted(m, insts[at], v));
                    pressure[k].slack[bi] = @min(pressure[k].slack[bi], room[bi][at] - load[bi][at]);
                }
            }
            continue;
        }
        if (!live.remat[@backingInt(v)]) try unfit.append(a, g);
    }

    // No register is free over the whole range of these. A volatile one that
    // only the calls it crosses write still serves, saved around each
    // (`Save`), when that traffic weighs less than the slot's: its definition
    // and every use. A call on a side that only some runs take counts less
    // often than the other blocks (`Live.call_weight`): such a call is mostly
    // a rare path (an error, a slow case, growth), and its own cost dwarfs a
    // store and a load beside it. This pass takes only what the first left:
    // a saved global never displaces one that fits without saves. Only a body
    // with such a call asks: elsewhere a save costs about what the slot does
    // (`sort`'s median of three, saving its two parameters around three
    // calls, ran 1.8% more cycles).
    var rare: []bool = &.{};
    if (unfit.items.len != 0) for (0..n) |k| {
        if (pressure[k].calls == 0 or live.call_weight[k] >= L.loopWeight(live.depth[k])) continue;
        if (rare.len == 0) {
            rare = try a.alloc(bool, n);
            @memset(rare, false);
        }
        rare[k] = true;
    };
    if (rare.len != 0) try sv.findCalls();
    // The globals that live across such a call: only they may gain.
    var asks: []bool = &.{};
    if (rare.len != 0) {
        asks = try a.alloc(bool, count);
        @memset(asks, false);
        for (rare, 0..) |yes, k| if (yes) for (live.segs[live.seg_start[k]..live.seg_start[k + 1]]) |seg| {
            if (asks[seg.g] or home[@backingInt(live.globals[seg.g])] != null) continue;
            if (isThrough(c, k, seg) or crossings(sv.calls.items, seg).len != 0) asks[seg.g] = true;
        };
    }
    if (rare.len != 0) for (unfit.items) |g| {
        if (asks[g]) _ = try sv.place(g, live.weight[g], false);
    };

    // Activations, block by block.
    var acts: std.ArrayList(Act) = .empty;
    const act_start = try a.alloc(u32, n + 1);
    const block_regs = try a.alloc(Mask, n);
    for (0..n) |k| {
        act_start[k] = @intCast(acts.items.len);
        block_regs[k] = through_mask[k] | partial_mask[k];
        for (live.segs[live.seg_start[k]..live.seg_start[k + 1]]) |s| {
            const v = live.globals[s.g];
            const r = home[@backingInt(v)] orelse continue;
            try acts.append(a, .{ .at = s.lastInst(), .late = !s.after(), .value = v, .reg = r });
        }
        std.mem.sort(Act, acts.items[act_start[k]..], {}, struct {
            fn before(_: void, x: Act, y: Act) bool {
                return if (x.at != y.at) x.at > y.at else !x.late and y.late;
            }
        }.before);
    }
    act_start[n] = @intCast(acts.items.len);
    std.mem.sort(Save, saves.items, {}, struct {
        fn later(_: void, x: Save, y: Save) bool {
            return x.at > y.at;
        }
    }.later);
    return .{ .live = live, .home = home, .saves = saves.items, .acts = acts.items, .act_start = act_start, .block_regs = block_regs, .kept = sv.kept };
}

/// Hinted registers first, then volatile before preserved.
fn hint(m: *const M.Func, hints: []const Hint, home: []const ?Reg, candidates: Mask) Reg {
    for (hints) |h| {
        const r = switch (h) {
            .reg => |r| r,
            .value => |other| home[@backingInt(other)] orelse continue,
        };
        if (candidates & bit(r) != 0) return r;
    }
    return m.env.first(candidates);
}

/// The registers a partial segment can't take, or null if the instructions
/// it spans have no room for it.
fn partialForbid(m: *const M.Func, v: G.Value, s: L.Segment, through: i32, load: []const i32, room: []const i32, writes: []const Mask) ?Mask {
    var f: Mask = 0;
    for (s.start / 4..s.lastInst() + 1) |at| {
        const i = m.insts.items[at];
        if (through + load[at] + @intFromBool(!counted(m, i, v)) > room[at]) return null;
        f |= forbidden(m, i, v, s, at, writes[at]);
    }
    return f;
}

const Hint = union(enum) { value: G.Value, reg: Reg };

/// Each global's hints, best first: the values a move would join it to (a
/// parameter and its arguments, a reused input and its result), then the
/// fixed registers it is defined in or read from.
fn collectHints(m: *const M.Func, live: *const L.Live) !struct { []u32, []Hint } {
    const a = m.a;
    const Pair = struct { g: u32, hint: Hint, rank: u8 };
    var pairs: std.ArrayList(Pair) = .empty;
    for (m.insts.items) |i| {
        const uses = m.uses(i);
        if (i.op == .jump) {
            const params = m.params[@backingInt(i.op.jump)];
            for (uses[0..params.len], 0..) |u, x| {
                const p: G.Value = @fromBackingInt(@intCast(params.start + x));
                const gp = live.gid[@backingInt(p)];
                const ga = live.gid[@backingInt(u.value)];
                if (gp != L.none) try pairs.append(a, .{ .g = gp, .hint = .{ .value = u.value }, .rank = 0 });
                if (ga != L.none) try pairs.append(a, .{ .g = ga, .hint = .{ .value = p }, .rank = 0 });
            }
        }
        const d = i.dst orelse continue;
        const gd = live.gid[@backingInt(d.value)];
        if (uses.len != 0 and M.reusesFirst(m, i.op) and uses[0].fixed == null) {
            const gu = live.gid[@backingInt(uses[0].value)];
            if (gd != L.none) try pairs.append(a, .{ .g = gd, .hint = .{ .value = uses[0].value }, .rank = 0 });
            if (gu != L.none) try pairs.append(a, .{ .g = gu, .hint = .{ .value = d.value }, .rank = 0 });
        }
        if (gd != L.none) if (d.fixed) |r| try pairs.append(a, .{ .g = gd, .hint = .{ .reg = r }, .rank = 1 });
        for (uses) |u| if (u.fixed) |r| {
            const gu = live.gid[@backingInt(u.value)];
            if (gu != L.none) try pairs.append(a, .{ .g = gu, .hint = .{ .reg = r }, .rank = 2 });
        };
    }
    // By global, then rank, in the order found: a counting sort.
    const count = live.globals.len;
    const start = try a.alloc(u32, count + 1);
    @memset(start, 0);
    for (pairs.items) |pair| start[pair.g + 1] += 1;
    for (1..count + 1) |g| start[g] += start[g - 1];
    const hints = try a.alloc(Hint, pairs.items.len);
    const fill = try a.dupe(u32, start[0..count]);
    for (0..3) |rank| for (pairs.items) |pair| if (pair.rank == rank) {
        hints[fill[pair.g]] = pair.hint;
        fill[pair.g] += 1;
    };
    return .{ start, hints };
}

fn isThrough(c: *const L.Cfg, k: usize, s: L.Segment) bool {
    return s.start == 4 * c.first[k] and s.end == 4 * c.end[k] - 1;
}

/// The registers instruction `at` writes or claims under global `v` in segment `s`.
fn forbidden(m: *const M.Func, i: M.Inst, v: G.Value, s: L.Segment, at: usize, writes: Mask) Mask {
    if (s.start == L.writeAt(at)) {
        // Its own definition: a non-fixed result is written where nothing
        // else is; a fixed one is moved to its register after.
        return if (i.dst.?.fixed == null) writes else 0;
    }
    if (s.end > L.writeAt(at)) return writes;
    // Read here for the last time.
    var mask = fixedUses(m, i, v);
    for (m.uses(i)) |u| if (u.value == v and u.fixed == null) {
        mask |= fixedDef(i);
    };
    return mask;
}
