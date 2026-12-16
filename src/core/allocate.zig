//! Register allocation of selected instructions. Both modes end in one
//! backwards sweep over each block, the local pass: a value used in another
//! block has a stable slot unless full mode gave it a register for its whole
//! life (`assign.zig`). An eviction cuts a local's register segment, leaving
//! a reload after the cut and a store at its definition.
const std = @import("std");
const G = @import("graph.zig");
const M = @import("mir.zig");
const L = @import("liveness.zig");
const assign = @import("assign.zig");
const R = @import("regs.zig");
const X = @import("../native/x86_64/env.zig");
const Reg = R.PReg;
const Mask = R.RegSet;

inline fn bit(r: Reg) Mask {
    return r.bit();
}

pub const Mode = enum { fast, full };
const none_slot = std.math.maxInt(u32);

/// Edits can fall between a compare and its flags readers. Every encoding must preserve flags.
pub const Edit = union(enum) {
    move: struct { to: Reg, from: Reg },
    reload: struct { to: Reg, spill: u32 },
    spill: Store,
    /// Before a call: a register global's value into its own slot, which a
    /// reload after the call reads (`assign.Save`).
    save: Store,
    /// After a jump's arguments are in registers: one into its parameter's slot.
    argument: Store,
    /// Exchange two registers: a cycle in a jump's parallel move.
    swap: struct { a: Reg, b: Reg },
    /// Recompute instruction `inst`'s result (a constant or a slot address) into `to`.
    remat: struct { to: Reg, inst: u32 },

    pub const Store = struct { from: Reg, spill: u32 };
};
/// Where a block parameter lives: each jump to its block writes it there.
pub const Home = union(enum) { none, reg: Reg, slot: u32 };
pub const Point = struct {
    before: G.Range,
    after: G.Range,
    def: ?Reg,

    pub fn emits(p: Point, i: M.Inst) bool {
        return i.dst == null or p.def != null;
    }
};
pub const Plan = struct {
    points: []const Point,
    uses: []const Reg,
    edits: []const Edit,
    slots: []const G.Value,
    written: Mask,
    /// By value; set for block parameters.
    homes: []const Home,
    /// The mode it got: `fast` when asked, else `full`, or fast mode past
    /// full mode's `budget`, or after a `retreat` from a state it could not place.
    outcome: enum { fast, full, budget, retreat } = .fast,
    /// By block id, when full mode computed them: loop depth.
    depth: []const u8 = &.{},
    /// Full mode's control flow, for frame layout.
    cfg: ?*const L.Cfg = null,
    inner_loops: []const L.LoopAlign = &.{},
};
const Info = struct {
    block: G.Block,
    /// The defining instruction's index.
    at: u32 = 0,
    reg: ?Reg = null,
    spill: ?u32 = null,
    /// Full mode: recomputed at uses in another block.
    remat: bool = false,
};

const Scan = struct {
    a: std.mem.Allocator,
    info: []Info,
    pool: Mask,
    /// The environment's sets the pass reads at every operand, by value.
    banks: [2]Mask,
    call_clobbers: Mask,
    active: Mask = 0,
    /// The active registers of globals: never evicted.
    globals: Mask = 0,
    /// Registers some global of the current block takes: a local's last choice.
    avoid: Mask = 0,
    /// Whether the current block is a rare side outside loops (`L.Live.call_weight`):
    /// a local there takes no preserved register the prologue doesn't save already.
    rare: bool = false,
    /// The preserved registers globals take (`assign.Assigned.kept`).
    kept: Mask = 0,
    owners: [64]G.Value = undefined,
    slots: std.ArrayList(G.Value) = .empty,
    edits: std.ArrayList(Edit) = .empty,
    written: Mask = 0,
    restores: [64]Edit = undefined,
    n_restores: usize = 0,

    /// `R.RegEnv.first`.
    inline fn first(s: *const Scan, set: Mask) Reg {
        const caller_saved = set & s.call_clobbers;
        return .of(@intCast(@ctz(if (caller_saved != 0) caller_saved else set)));
    }

    inline fn bankOf(s: *const Scan, m: *const M.Func, v: G.Value) Mask {
        return s.banks[@backingInt(M.classOf(m.types.items[@backingInt(v)]))];
    }

    fn spill(s: *Scan, v: G.Value) !u32 {
        const info = &s.info[@backingInt(v)];
        if (info.spill) |slot| return slot;
        const slot: u32 = @intCast(s.slots.items.len);
        try s.slots.append(s.a, v);
        info.spill = slot;
        return slot;
    }

    fn cut(s: *Scan, r: Reg, comptime mode: Mode) !void {
        if (mode == .full and s.globals & bit(r) != 0) return error.Retreat;
        const v = s.owners[@backingInt(r)];
        s.restores[s.n_restores] = .{ .reload = .{ .to = r, .spill = try s.spill(v) } };
        s.n_restores += 1;
        s.info[@backingInt(v)].reg = null;
        s.active &= ~bit(r);
    }

    fn add(s: *Scan, edit: Edit) !void {
        switch (edit) {
            .move => |e| {
                if (e.to == e.from) return;
                s.written |= bit(e.to);
            },
            .reload => |e| s.written |= bit(e.to),
            .remat => |e| s.written |= bit(e.to),
            .swap => |e| s.written |= bit(e.a) | bit(e.b),
            .spill, .save, .argument => {},
        }
        try s.edits.append(s.a, edit);
    }

    /// The saves of the instruction `saves[at.*]` is at (`assign.Save`):
    /// each global's reload after it, queued with the cuts' reloads. Returns
    /// their registers, which the call's clobbers don't cut.
    noinline fn restoreSaved(s: *Scan, saves: []const assign.Save, at: *usize, operands: []const M.Operand, slots: []u32) !Mask {
        var saved: Mask = 0;
        const n = saves[at.*].at;
        while (at.* < saves.len and saves[at.*].at == n) : (at.* += 1) {
            const x = saves[at.*];
            if (s.active & bit(x.reg) == 0 or s.owners[@backingInt(x.reg)] != x.value) return error.Retreat;
            // Only its own operand may be in its register.
            for (operands) |u| if (u.fixed == x.reg and u.value != x.value) return error.Retreat;
            saved |= bit(x.reg);
            const slot = &slots[@backingInt(x.value)];
            if (slot.* == none_slot) {
                slot.* = @intCast(s.slots.items.len);
                try s.slots.append(s.a, x.value);
            }
            s.restores[s.n_restores] = .{ .reload = .{ .to = x.reg, .spill = slot.* } };
            s.n_restores += 1;
        }
        return saved;
    }

    /// Before the call, the stores of those saves that come first in their block.
    noinline fn storeSaved(s: *Scan, saves: []const assign.Save, slots: []const u32) !void {
        for (saves) |x| if (x.store) try s.add(.{ .save = .{ .from = x.reg, .spill = slots[@backingInt(x.value)] } });
    }

    fn restore(s: *Scan) !void {
        for (s.restores[0..s.n_restores]) |edit| try s.add(edit);
    }

    /// Remove registers occupied by globals from a set of local candidates.
    inline fn withoutGlobals(s: *const Scan, mask: Mask, comptime mode: Mode) Mask {
        return if (mode == .full) mask & ~s.globals else mask;
    }

    /// A register for a local live across a call (`crossed`): a free preserved one no global
    /// of the block takes, else as `choose`.
    fn chooseLocal(s: *Scan, bank: Mask, exclude: Mask, crossed: bool, comptime mode: Mode) !Reg {
        if (crossed) if (s.preserved(bank, exclude)) |r| return r;
        return s.choose(bank, exclude, mode);
    }

    /// A free preserved register of `bank` no global of the block takes.
    fn preserved(s: *const Scan, bank: Mask, exclude: Mask) ?Reg {
        var kept = s.pool & bank & ~exclude & ~s.active & ~s.call_clobbers & ~s.avoid;
        if (s.rare) kept &= s.kept | s.written;
        return if (kept != 0) .of(@intCast(@ctz(kept))) else null;
    }

    /// A register of `bank` for a value: a free one, else a local's, cut.
    fn choose(s: *Scan, bank: Mask, exclude: Mask, comptime mode: Mode) !Reg {
        const allowed = s.pool & bank & ~exclude;
        const free = allowed & ~s.active;
        if (free != 0) return s.first(if (mode == .full and free & ~s.avoid != 0) free & ~s.avoid else free);
        const victims = s.withoutGlobals(allowed, mode);
        if (victims == 0) return error.Retreat;
        const victim = s.first(victims);
        try s.cut(victim, mode);
        return victim;
    }

    /// A block's start: only globals live in or parameters remain active.
    fn blockDone(s: *Scan, comptime mode: Mode) !void {
        if (s.withoutGlobals(s.active, mode) != 0) {
            if (mode == .fast) unreachable;
            return error.Retreat;
        }
        s.active = 0;
        if (mode == .full) s.globals = 0;
    }

    fn bind(s: *Scan, v: G.Value, r: Reg) void {
        s.info[@backingInt(v)].reg = r;
        s.active |= bit(r);
        s.owners[@backingInt(r)] = v;
    }

    /// A global becomes live in its register; a local there is cut.
    fn activate(s: *Scan, v: G.Value, r: Reg) !void {
        if (s.active & bit(r) != 0) {
            if (s.owners[@backingInt(r)] == v) return;
            try s.cut(r, .full);
        }
        s.bind(v, r);
        s.globals |= bit(r);
    }
};

/// Full mode, unless the function is past its budget or the local pass
/// cannot place a value around the globals: then fast mode. `reserved`: the
/// allocatable registers this function keeps out of allocation.
pub fn allocate(m: *const M.Func, reserved: Mask, mode: Mode) !Plan {
    const pool = m.env.allocatable() & ~reserved;
    var outcome: @FieldType(Plan, "outcome") = .fast;
    if (mode == .full) {
        outcome = .budget;
        if (try assign.assign(m, pool)) |full| {
            if (local(m, pool, .full, &full, true)) |plan| return plan else |err| switch (err) {
                error.Retreat => outcome = .retreat,
                else => |e| return e,
            }
        }
    }
    var plan = local(m, pool, .fast, {}, mode == .full) catch |err| switch (err) {
        error.Retreat => unreachable,
        else => |e| return e,
    };
    plan.outcome = outcome;
    return plan;
}

// One constraint pass, instantiated per mode so fast carries no tests for
// live globals, edge register hints, or rematerialisation through the loop.
fn local(m: *const M.Func, pool: Mask, comptime mode: Mode, full: if (mode == .full) *const assign.Assigned else void, release: bool) !Plan {
    const a = m.a;
    const info = try a.alloc(Info, m.types.items.len);
    for (m.insts.items, 0..) |i, k| if (i.dst) |d| {
        info[@backingInt(d.value)] = .{ .block = i.block, .at = @intCast(k) };
    };
    // Full mode, where the target asks: by instruction, how many before it write a volatile
    // general register (calls), so a local's range from its definition to a use tells
    // whether it is live across one.
    const crossings: []const u32 = if (mode == .full and m.env.preserve_across_calls) c: {
        const counts = try a.alloc(u32, m.insts.items.len + 1);
        const volatile_gprs = m.env.classes[@backingInt(R.Class.gpr)] & m.env.call_clobbers;
        counts[0] = 0;
        for (m.insts.items, 0..) |i, k| counts[k + 1] = counts[k] + @intFromBool(i.clobbers & volatile_gprs != 0);
        break :c counts;
    } else &.{};
    var s: Scan = .{ .a = a, .pool = pool, .banks = m.env.classes, .call_clobbers = m.env.call_clobbers, .info = info };
    if (mode == .full) s.kept = full.kept;
    const two_address = m.env.two_address;
    const homes = try a.alloc(Home, m.types.items.len);
    @memset(homes, .none);
    for (m.params, 0..) |params, b| for (params.start..params.start + params.len) |v| {
        info[v] = .{ .block = @fromBackingInt(@intCast(b)) };
    };
    if (mode == .full) {
        for (info, full.live.remat) |*x, r| x.remat = r;
        for (full.live.globals) |v| {
            const x = &info[@backingInt(v)];
            if (full.home[@backingInt(v)]) |r| {
                x.reg = r;
                x.remat = false;
            } else if (!x.remat) _ = try s.spill(v);
        }
        for (m.params) |params| for (params.start..params.start + params.len) |v| {
            const x = info[v];
            homes[v] = if (x.reg) |r| .{ .reg = r } else if (x.spill) |slot| .{ .slot = slot } else .none;
        };
    } else {
        // A parameter is defined by its block's incoming jumps: it lives in its slot.
        for (m.params) |params| for (params.start..params.start + params.len) |v| {
            homes[v] = .{ .slot = try s.spill(@fromBackingInt(@intCast(v))) };
        };
        for (m.insts.items) |i| for (m.uses(i)) |u| {
            if (info[@backingInt(u.value)].block != i.block) _ = try s.spill(u.value);
        };
    }

    const points = try a.alloc(Point, m.insts.items.len);
    const uses = try a.alloc(Reg, m.operands.items.len);
    var act: usize = 0;
    var act_end: usize = 0;
    var save: usize = 0;
    // Full mode: by value, the slot a register global is saved in around calls.
    const save_slot: []u32 = if (mode == .full and full.saves.len != 0) slots: {
        const slots = try a.alloc(u32, m.types.items.len);
        @memset(slots, none_slot);
        break :slots slots;
    } else &.{};
    var end = points.len;
    var first_edit: usize = 0;
    var n = points.len;
    while (n != 0) {
        n -= 1;
        const i = m.insts.items[n];
        if (n + 1 == points.len or m.insts.items[n + 1].block != i.block) {
            // The block's last instruction: the previous block (the next one
            // in the layout) is done, and its globals live out are activated below.
            try s.blockDone(mode);
            if (release) {
                if (s.edits.items.len - first_edit >= 2)
                    forwardSpills(m.insts.items[n + 1 .. end], points[n + 1 .. end], s.edits.items, first_edit);
                end = n + 1;
                first_edit = s.edits.items.len;
            }
            if (mode == .full) {
                std.debug.assert(act == act_end);
                const k = full.live.cfg.index[@backingInt(i.block)];
                act = full.act_start[k];
                act_end = full.act_start[k + 1];
                s.avoid = full.block_regs[k];
                s.rare = full.live.call_weight[k] < L.loopWeight(0);
            }
        }
        const operands = m.uses(i);
        const regs = uses[i.src.start..][0..i.src.len];
        const p = &points[n];
        s.n_restores = 0;
        if (mode == .full) while (act < act_end and full.acts[act].at == n and !full.acts[act].late) : (act += 1) {
            try s.activate(full.acts[act].value, full.acts[act].reg);
        };
        var fixed: Mask = 0;
        for (operands) |u| if (u.fixed) |r| {
            fixed |= bit(r);
        };
        const dst_info = if (i.dst) |d| &info[@backingInt(d.value)] else null;
        const dst_home = if (dst_info) |d| d.reg else null;
        if (dst_home == null and dst_info != null and dst_info.?.spill == null) switch (i.op) {
            // These only materialize selection operands, or compute a result and do
            // nothing else: a folded address or immediate leaves the separate
            // materialization unused, and a whole record read for one field leaves the
            // other fields' loads.
            .imm, .address, .lea, .lea_disp, .compare, .mul, .mul_imm, .load, .alu, .alu_imm, .alu_shifted, .shift_imm, .canonical => {
                // Its inputs are not read, but their ranges still count it.
                // Keep any reloads from activating those ranges at this point.
                if (mode == .full) while (act < act_end and full.acts[act].at == n) : (act += 1) {
                    try s.activate(full.acts[act].value, full.acts[act].reg);
                };
                const start = s.edits.items.len;
                try s.restore();
                p.* = .{
                    .before = .{ .start = 0, .len = 0 },
                    .after = .{ .start = @intCast(start), .len = @intCast(s.edits.items.len - start) },
                    .def = null,
                };
                continue;
            },
            else => {},
        };
        if (dst_home) |r| {
            s.active &= ~bit(r);
            if (mode == .full) s.globals &= ~bit(r);
        }
        // Globals a call writes that assignment saves around it: reloaded
        // after it, stored before it (below).
        const saves_here = save;
        const saved: Mask = if (mode == .full and save < full.saves.len and full.saves[save].at == n)
            try s.restoreSaved(full.saves, &save, operands, save_slot)
        else
            0;
        // Fixed input assignments also overwrite registers. Evict before
        // assigning any inputs, so parallel copies cannot consume a new value.
        var conflicts = s.active & ~saved & (fixed | i.clobbers |
            (if (i.dst) |d| if (d.fixed) |r| bit(r) else 0 else 0));
        while (conflicts != 0) {
            const r = s.first(conflicts);
            try s.cut(r, mode);
            conflicts &= ~bit(r);
        }
        // Globals read here for the last time.
        if (mode == .full) while (act < act_end and full.acts[act].at == n) : (act += 1) {
            try s.activate(full.acts[act].value, full.acts[act].reg);
        };
        // Existing inputs are pinned while assigning scratch registers (including
        // a dead output). Existing local homes are never overwritten by edits.
        var pinned: Mask = fixed;
        for (operands) |u| if (home(&info[@backingInt(u.value)], i.block, mode)) |r| {
            pinned |= bit(r);
        };
        // The result's home may be a global input's last-use register. A
        // two-address instruction writes its destination before reading the
        // later inputs, so compute in scratch if that copy would erase one.
        const direct_dst = if (dst_home) |r| direct: {
            if (pinned & bit(r) != 0 and two_address and M.reusesFirstOp(i.op)) {
                for (operands[1..]) |u| if ((u.fixed orelse home(&info[@backingInt(u.value)], i.block, mode)) == r) break :direct null;
            }
            break :direct r;
        } else null;
        p.def = if (i.dst) |d| d.fixed orelse direct_dst orelse try s.choose(s.bankOf(m, d.value), pinned, mode) else null;
        if (p.def) |r| s.written |= bit(r);
        const dst_mask: Mask = if (p.def) |r| bit(r) else 0;
        p.before.start = @intCast(s.edits.items.len);
        if (saved != 0) try s.storeSaved(full.saves[saves_here..save], save_slot);
        var taken: Mask = pinned | dst_mask;
        const params: G.Range = if (i.op == .jump) m.params[@backingInt(i.op.jump)] else .{ .start = 0, .len = 0 };
        for (operands, regs, 0..) |u, *reg, j| {
            const v = &info[@backingInt(u.value)];
            // A spilled parameter passed back to itself is in its slot already:
            // it needs no register (a jump's emission reads none).
            if (passesItself(homes, params, u.value, j)) {
                reg.* = R.PReg.of(0);
                continue;
            }
            const v_home = home(v, i.block, mode);
            // Duplicate flexible operands can share their already assigned location.
            const dup: ?Reg = for (operands[0..j], regs[0..j], 0..) |prev, r, x| {
                if (prev.value == u.value and prev.fixed == null and !passesItself(homes, params, prev.value, x)) break r;
            } else null;
            const operand_bank = s.bankOf(m, u.value);
            const reuse = if (j == 0 and two_address and M.reusesFirstOp(i.op) and (dst_mask & pinned) == 0 and dst_mask & operand_bank != 0) p.def else null;
            // A jump's argument computed here goes straight to its parameter's register.
            const edge: ?Reg = if (mode == .full and j < params.len) switch (homes[params.start + j]) {
                .reg => |r| if ((taken | s.active) & bit(r) == 0) r else null,
                else => null,
            } else null;
            // A local first seen here, at its last use, live across a call since its definition.
            const crossed = crossings.len != 0 and v_home == null and v.spill == null and !(v.remat and v.block != i.block) and
                v.block == i.block and crossings[n] > crossings[v.at + 1];
            const r = u.fixed orelse dup orelse v_home orelse reuse orelse edge orelse try s.chooseLocal(operand_bank, taken, crossed, mode);
            reg.* = r;
            taken |= bit(r);
            if (dup == r) continue;
            if (v_home) |h| {
                try s.add(.{ .move = .{ .to = r, .from = h } });
            } else if (mode == .full and v.remat and v.block != i.block) {
                try s.add(.{ .remat = .{ .to = r, .inst = full.live.def_at[@backingInt(u.value)] } });
            } else if (v.spill) |slot| {
                try s.add(.{ .reload = .{ .to = r, .spill = slot } });
            } else {
                // Fixed operands are parallel destinations, not scratch homes.
                // When they and the existing homes leave no candidate, load this
                // operand directly from its own slot, seeded at the definition.
                if (u.fixed != null and s.withoutGlobals(s.pool & operand_bank & ~taken, mode) == 0) {
                    try s.add(.{ .reload = .{ .to = r, .spill = try s.spill(u.value) } });
                    continue;
                }
                // Full mode: a fixed operand read here last lives in its register.
                // Across a call, it waits in a preserved register and moves into the fixed one here.
                const h = if (u.fixed == null)
                    r
                else if (mode == .full and s.pool & operand_bank & bit(r) != 0)
                    (if (crossed) s.preserved(operand_bank, taken) orelse r else r)
                else
                    try s.choose(operand_bank, taken, mode);
                s.bind(u.value, h);
                taken |= bit(h);
                try s.add(.{ .move = .{ .to = r, .from = h } });
            }
        }
        p.before.len = @intCast(s.edits.items.len - p.before.start);
        p.after.start = @intCast(s.edits.items.len);
        // Every argument is read before any parameter is written: stores into
        // slots, then one parallel move into registers. Emitted before the jump.
        if (i.op == .jump) try transfer(&s, homes, params, operands, regs);
        if (p.def) |r| {
            if (dst_home) |h| try s.add(.{ .move = .{ .to = h, .from = r } });
            if (dst_info.?.spill) |slot| try s.add(.{ .spill = .{ .from = r, .spill = slot } });
        }
        try s.restore();
        p.after.len = @intCast(s.edits.items.len - p.after.start);
    }
    try s.blockDone(mode);
    if (release and s.edits.items.len - first_edit >= 2)
        forwardSpills(m.insts.items[0..end], points[0..end], s.edits.items, first_edit);
    return .{
        .points = points,
        .uses = uses,
        .edits = s.edits.items,
        .slots = s.slots.items,
        .written = s.written,
        .homes = homes,
        .outcome = if (mode == .full) .full else .fast,
        .depth = if (mode == .full) try L.byId(a, m, &full.live.cfg, full.live.depth) else &.{},
        .inner_loops = if (mode == .full) full.live.inner_loops else &.{},
        .cfg = if (mode == .full) &(try a.dupe(L.Cfg, &.{full.live.cfg}))[0] else null,
    };
}

/// Remember the slot whose bytes each register still holds. Allocation works
/// backwards; only afterwards do we know which earlier writes reach a reload.
/// Keep homes and their stores: successors are free to reload independently.
const SpillCopies = struct {
    live: Mask = 0,
    slots: [64]u32 = undefined,

    fn set(c: *SpillCopies, r: Reg, slot: u32) void {
        c.slots[@backingInt(r)] = slot;
        c.live |= bit(r);
    }

    fn find(c: *const SpillCopies, r: Reg, slot: u32) ?Reg {
        if (c.live & bit(r) != 0 and c.slots[@backingInt(r)] == slot) return r;
        var others = c.live & ~bit(r);
        while (others != 0) : (others &= others - 1) {
            const k: u6 = @intCast(@ctz(others));
            if (c.slots[k] == slot) return .of(k);
        }
        return null;
    }

    fn move(c: *SpillCopies, to: Reg, from: Reg) void {
        if (c.live & bit(from) != 0)
            c.set(to, c.slots[@backingInt(from)])
        else
            c.live &= ~bit(to);
    }

    // Spill and save slots are private, full-word homes for a single SSA
    // value, even if written more than once. Argument edits can change a
    // parameter's value, but only at a jump, where the block's facts end.
    fn edit(c: *SpillCopies, e: *Edit) void {
        switch (e.*) {
            .reload => |*r| {
                if (c.find(r.to, r.spill)) |from| {
                    c.set(r.to, r.spill);
                    e.* = .{ .move = .{ .to = r.to, .from = from } };
                } else c.set(r.to, r.spill);
            },
            .spill, .save => |s| c.set(s.from, s.spill),
            .argument => c.live = 0,
            .move => |v| c.move(v.to, v.from),
            .remat => |v| c.live &= ~bit(v.to),
            .swap => |v| {
                const both = bit(v.a) | bit(v.b);
                if (c.live & both == both) {
                    std.mem.swap(u32, &c.slots[@backingInt(v.a)], &c.slots[@backingInt(v.b)]);
                } else if (c.live & v.a.bit() != 0) {
                    c.move(v.b, v.a);
                    c.live &= ~v.a.bit();
                } else if (c.live & v.b.bit() != 0) {
                    c.move(v.a, v.b);
                    c.live &= ~v.b.bit();
                }
            },
        }
    }
};

// No scan of the instructions in a block unless at least one reload can
// see a spill, save or another reload in it. The ranges in the points are
// absolute, while the block's edits occupy the tail of the shared list.
noinline fn forwardSpills(insts: []const M.Inst, points: []const Point, edits: []Edit, first_edit: usize) void {
    var reloads: usize = 0;
    var stores: usize = 0;
    for (edits[first_edit..]) |edit| {
        switch (edit) {
            .reload => {
                reloads += 1;
                if (reloads + stores >= 2) break;
            },
            .spill, .save => {
                stores += 1;
                if (reloads != 0) break;
            },
            else => {},
        }
    } else return;

    var copies: SpillCopies = .{};
    for (insts, points) |i, p| {
        if (p.emits(i)) {
            for (edits[p.before.start..][0..p.before.len]) |*edit| copies.edit(edit);
            copies.live &= ~(i.clobbers | if (p.def) |r| bit(r) else 0);
        }
        // A jump emits its after-edits before the branch. It has no register
        // writes of its own, and no facts survive into the target block.
        for (edits[p.after.start..][0..p.after.len]) |*edit| copies.edit(edit);
    }
}

/// The register a value is in at a use in `block`, if any: a recomputed
/// value has none outside its own block.
inline fn home(x: *const Info, block: G.Block, comptime mode: Mode) ?Reg {
    if (mode == .full and x.remat and x.block != block) return null;
    return x.reg;
}

/// Whether a jump's argument `j`, `v`, is its own parameter, which lives in
/// its slot: each jump to the block writes the slot just before the block
/// redefines the parameter, so the slot holds it wherever it is live, and
/// passing it back needs neither a reload nor a store (a loop's value that
/// a hot path carries unchanged).
fn passesItself(homes: []const Home, params: G.Range, v: G.Value, j: usize) bool {
    return j < params.len and @backingInt(v) == params.start + j and homes[params.start + j] == .slot;
}

/// A jump's arguments, in `regs`, into its target's parameters.
fn transfer(s: *Scan, homes: []const Home, params: G.Range, args: []const M.Operand, regs: []const Reg) !void {
    var src: [G.max_params]Reg = undefined;
    var dst: [G.max_params]Reg = undefined;
    var count: usize = 0;
    for (regs[0..params.len], 0..) |r, k| switch (homes[params.start + k]) {
        .slot => |slot| if (!passesItself(homes, params, args[k].value, k)) try s.add(.{ .argument = .{ .from = r, .spill = slot } }),
        .reg => |h| if (h != r) {
            src[count] = r;
            dst[count] = h;
            count += 1;
        },
        .none => {},
    };
    while (count != 0) {
        // A move whose destination no other pending move reads, else a cycle.
        const j = for (0..count) |x| {
            for (0..count) |y| {
                if (y != x and src[y] == dst[x]) break;
            } else break x;
        } else null;
        if (j) |x| {
            try s.add(.{ .move = .{ .to = dst[x], .from = src[x] } });
            src[x] = src[count - 1];
            dst[x] = dst[count - 1];
            count -= 1;
            continue;
        }
        const from = src[0];
        const to = dst[0];
        try s.add(.{ .swap = .{ .a = from, .b = to } });
        for (src[1..count]) |*r| {
            if (r.* == from) r.* = to else if (r.* == to) r.* = from;
        }
        src[0] = src[count - 1];
        dst[0] = dst[count - 1];
        count -= 1;
    }
}

/// Replay fixed constraints, edits and clobbers. Register contents flow along
/// edges (exits included) to a fixed point; a jump renames each argument to
/// its parameter. A slot holds only its own value: a reload is checked against
/// the slot's one write by graph dominance.
/// `entry`: a parameter's slot, written by each jump to its block.
const SpillWrite = struct { inst: usize, edit: usize, entry: bool = false };
const State = [64]?G.Value;

/// What a register holds between a call and the definition of a later lane of its result.
const call_lane: G.Value = @fromBackingInt(std.math.maxInt(u32));

pub fn check(m: *const M.Func, p: Plan) error{ OutOfMemory, UnwrittenSpill, InvalidSpill, WrongArgument, WrongOperand, WrongResult, MissingCompareFlags }!void {
    const written = try m.a.alloc(?SpillWrite, p.slots.len);
    @memset(written, null);
    const param_block = try m.a.alloc(?G.Block, m.types.items.len);
    @memset(param_block, null);
    for (m.params, 0..) |params, b| for (params.start..params.start + params.len) |v| {
        param_block[v] = @fromBackingInt(@intCast(b));
    };
    for (p.slots, written) |v, *w| if (@backingInt(v) < param_block.len) if (param_block[@backingInt(v)]) |b| {
        w.* = .{ .inst = m.blocks[@backingInt(b)] orelse return error.InvalidSpill, .edit = 0, .entry = true };
    };
    // MIR block layout is not execution order. Index writes at the owning SSA
    // definition, then check local edit order and replay the writes themselves.
    var flags_block: ?G.Block = null;
    for (m.insts.items, p.points, 0..) |i, q, at| {
        // Only this compare/arm/select chain carries flags between MIR instructions.
        // Its producer must be emitted in this block. Only deferred materializations
        // and allocation edits can come between it and the readers; both preserve flags.
        const emitted = q.emits(i);
        switch (i.op) {
            .compare => |cmp| if (!cmp.again) {
                flags_block = if (emitted) i.block else null;
            } else if (emitted and flags_block != i.block) return error.MissingCompareFlags,
            .scalar_select => |s| {
                if (emitted and s.cond != null and flags_block != i.block) return error.MissingCompareFlags;
                flags_block = null;
            },
            .imm, .float_const, .address, .lea, .lea_disp => {},
            .shift_imm => if (!m.env.deferred_alu_preserves_flags) {
                flags_block = null;
            },
            .alu_imm => |alu| if (alu.op != .bit_xor or !m.env.deferred_alu_preserves_flags) {
                flags_block = null;
            },
            else => flags_block = null,
        }
        for (p.edits[q.after.start..][0..q.after.len], q.after.start..) |edit, j| {
            if (edit != .spill) continue;
            const slot = edit.spill.spill;
            const d = i.dst orelse return error.InvalidSpill;
            if (q.def == null or slot >= written.len or written[slot] != null or p.slots[slot] != d.value)
                return error.InvalidSpill;
            written[slot] = .{ .inst = at, .edit = j };
        }
    }
    const c = try L.Cfg.init(m.a, m);
    const states = try m.a.alloc(?State, c.len());
    @memset(states, null);
    const queued = try m.a.alloc(bool, c.len());
    @memset(queued, false);
    var queue: std.ArrayList(u32) = .empty;
    if (c.len() != 0) {
        states[0] = @splat(null);
        queued[0] = true;
        try queue.append(m.a, 0);
    }
    const Flow = struct {
        states: []?State,
        queued: []bool,
        queue: *std.ArrayList(u32),
        a: std.mem.Allocator,

        fn into(f: @This(), k: u32, regs: *const State) !void {
            var changed = false;
            if (f.states[k]) |*old| {
                for (old, regs) |*o, r| if (o.* != null and o.* != r) {
                    o.* = null;
                    changed = true;
                };
            } else {
                f.states[k] = regs.*;
                changed = true;
            }
            if (changed and !f.queued[k]) {
                f.queued[k] = true;
                try f.queue.append(f.a, k);
            }
        }
    };
    const flow: Flow = .{ .states = states, .queued = queued, .queue = &queue, .a = m.a };
    // The slots saved so far in the block being replayed (`Edit.save`).
    var saved: std.ArrayList(u32) = .empty;
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const k = queue.items[head];
        queued[k] = false;
        var regs = states[k].?;
        saved.clearRetainingCapacity();
        for (c.first[k]..c.end[k]) |at| {
            const i = m.insts.items[at];
            const q = p.points[at];
            var passed: u32 = 0;
            if (!q.emits(i)) {
                try checkEdits(m, p, &regs, written, &saved, at, q.after, true, &passed);
                continue;
            }
            try checkEdits(m, p, &regs, written, &saved, at, q.before, false, &passed);
            const inputs = p.uses[i.src.start..][0..i.src.len];
            const params: G.Range = if (i.op == .jump) m.params[@backingInt(i.op.jump)] else .{ .start = 0, .len = 0 };
            for (m.uses(i), inputs, 0..) |u, r, j| {
                if (passesItself(p.homes, params, u.value, j)) continue;
                if ((u.fixed != null and u.fixed != r) or regs[@backingInt(r)] != u.value) return error.WrongOperand;
            }
            var clobbers = i.clobbers;
            while (clobbers != 0) : (clobbers &= clobbers - 1) regs[@ctz(clobbers)] = null;
            // A call's later result lanes stay in their registers until each
            // is defined there: no edit may write one before.
            var part = at + 1;
            while (part < c.end[k] and m.insts.items[part].op == .call_part) : (part += 1) {
                regs[@backingInt(m.insts.items[part].dst.?.fixed.?)] = call_lane;
            }
            if (i.op == .call_part and regs[@backingInt(i.dst.?.fixed.?)] != call_lane) return error.WrongResult;
            if (q.def) |r| {
                const d = i.dst.?;
                if (d.fixed != null and d.fixed != q.def) return error.WrongResult;
                if (M.reusesFirst(m, i.op) and r != inputs[0] and std.mem.findScalar(Reg, inputs[1..], r) != null)
                    return error.WrongResult;
                regs[@backingInt(r)] = null;
                if (M.exitTarget(i.op)) |target| try flow.into(c.index[@backingInt(target)], &regs);
                regs[@backingInt(r)] = d.value;
            } else if (M.exitTarget(i.op)) |target| try flow.into(c.index[@backingInt(target)], &regs);
            try checkEdits(m, p, &regs, written, &saved, at, q.after, true, &passed);
            switch (i.op) {
                .jump => |target| {
                    // Each parameter in its home holds its argument; then it is the parameter.
                    const args = m.uses(i);
                    for (0..params.len) |x| switch (p.homes[params.start + x]) {
                        .slot => if (passed & (@as(u32, 1) << @intCast(x)) == 0 and !passesItself(p.homes, params, args[x].value, x))
                            return error.InvalidSpill,
                        .reg => |r| if (regs[@backingInt(r)] != args[x].value) return error.WrongArgument,
                        .none => {},
                    };
                    for (0..params.len) |x| switch (p.homes[params.start + x]) {
                        .reg => |r| regs[@backingInt(r)] = @fromBackingInt(@intCast(params.start + x)),
                        else => {},
                    };
                    try flow.into(c.index[@backingInt(target)], &regs);
                },
                .branch => |b| {
                    try flow.into(c.index[@backingInt(b.yes)], &regs);
                    try flow.into(c.index[@backingInt(b.no)], &regs);
                },
                .switch_ => |sw| {
                    for (sw.cases) |case| try flow.into(c.index[@backingInt(case.to)], &regs);
                    try flow.into(c.index[@backingInt(sw.default)], &regs);
                },
                else => {},
            }
        }
    }
}

/// `passed`: the parameters of a jump whose argument edits stored them.
/// `saved`: the slots a save earlier in the block wrote.
fn checkEdits(m: *const M.Func, p: Plan, regs: *State, written: []const ?SpillWrite, saved: *std.ArrayList(u32), at: usize, range: G.Range, after: bool, passed: *u32) error{ OutOfMemory, UnwrittenSpill, InvalidSpill }!void {
    const inst = m.insts.items[at];
    for (p.edits[range.start..][0..range.len], range.start..) |edit, j| switch (edit) {
        .move => |v| regs[@backingInt(v.to)] = regs[@backingInt(v.from)],
        .swap => |v| std.mem.swap(?G.Value, &regs[@backingInt(v.a)], &regs[@backingInt(v.b)]),
        .remat => |v| {
            const source = if (v.inst < m.insts.items.len) m.insts.items[v.inst] else return error.InvalidSpill;
            const d = source.dst orelse return error.InvalidSpill;
            if (d.fixed != null or (source.op != .imm and source.op != .address)) return error.InvalidSpill;
            regs[@backingInt(v.to)] = d.value;
        },
        .reload => |v| {
            if (v.spill >= written.len) return error.InvalidSpill;
            // A slot holds only its own value: once saved, the rest of the block reads it.
            if (std.mem.indexOfScalar(u32, saved.items, v.spill) != null) {
                regs[@backingInt(v.to)] = p.slots[v.spill];
                continue;
            }
            const write = written[v.spill] orelse return error.UnwrittenSpill;
            if (!write.entry and m.insts.items[write.inst].block == m.insts.items[at].block and
                (write.inst > at or (write.inst == at and (!after or write.edit >= j)))) return error.UnwrittenSpill;
            regs[@backingInt(v.to)] = p.slots[v.spill];
        },
        .spill => |v| {
            if (!after or v.spill >= p.slots.len or regs[@backingInt(v.from)] != p.slots[v.spill])
                return error.InvalidSpill;
        },
        .save => |v| {
            if (after or v.spill >= p.slots.len or regs[@backingInt(v.from)] != p.slots[v.spill])
                return error.InvalidSpill;
            try saved.append(m.a, v.spill);
        },
        .argument => |v| {
            if (!after or inst.op != .jump or v.spill >= p.slots.len) return error.InvalidSpill;
            const params = m.params[@backingInt(inst.op.jump)];
            const param = @backingInt(p.slots[v.spill]);
            if (param < params.start or param >= params.start + params.len) return error.InvalidSpill;
            const k = param - params.start;
            const once = @as(u32, 1) << @intCast(k);
            if (passed.* & once != 0 or p.homes[param] != .slot or p.homes[param].slot != v.spill or
                regs[@backingInt(v.from)] != m.uses(inst)[k].value) return error.InvalidSpill;
            passed.* |= once;
        },
    };
}

/// Every allocator fixture runs against each target's environment: x86-64's,
/// two-address with 14 allocatable general registers, and arm64's, three-address
/// with 26.
const test_envs = [_]*const R.RegEnv{ &X.env, &@import("../native/arm64/env.zig").env };

/// Two caller-saved general registers, the first argument register, the first
/// preserved general register and a caller-saved one apart from the first two.
const TestRegs = struct { r0: Reg, r1: Reg, arg0: Reg, saved: Reg, other: Reg };

fn testRegs(env: *const R.RegEnv) TestRegs {
    const volatile_gprs = env.class(.gpr) & env.call_clobbers;
    const r0 = env.first(volatile_gprs);
    const r1 = env.first(volatile_gprs & ~r0.bit());
    const arg0 = env.private.arg(.gpr, 0);
    const other = env.first(volatile_gprs & ~(r0.bit() | r1.bit() | arg0.bit()));
    return .{ .r0 = r0, .r1 = r1, .arg0 = arg0, .saved = env.first(env.preserved() & env.class(.gpr)), .other = other };
}

test "allocation rejects a reload without a preceding spill at the definition" {
    for (test_envs) |env| {
        const t = testRegs(env);
        const val: G.Value = @fromBackingInt(0);
        const empty: G.Range = .{ .start = 0, .len = 0 };
        const reload: Edit = .{ .reload = .{ .to = t.r0, .spill = 0 } };
        const spill: Edit = .{ .spill = .{ .from = t.r0, .spill = 0 } };
        const zero: G.Range = .{ .start = 0, .len = 1 };
        const one: G.Range = .{ .start = 1, .len = 1 };
        var insts = [_]M.Inst{
            .{ .block = .entry, .op = .{ .imm = 7 }, .src = empty, .dst = .{ .value = val } },
            .{ .block = .entry, .op = .{ .ret = null }, .src = zero, .dst = null },
        };
        var operands = [_]M.Operand{.{ .value = val }};
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var blocks = [_]?u32{0};
        const m: M.Func = .{ .env = env, .a = arena.allocator(), .blocks = &blocks, .types = .empty, .slots = &.{}, .insts = .fromOwnedSlice(&insts), .operands = .fromOwnedSlice(&operands) };
        var points = [_]Point{
            .{ .before = empty, .after = zero, .def = t.r0 },
            .{ .before = one, .after = empty, .def = null },
        };
        const p: Plan = .{ .points = &points, .edits = &.{ spill, reload }, .uses = &.{t.r0}, .slots = &.{val}, .written = bit(t.r0), .homes = &.{} };
        try check(&m, p);
        points[0].after = empty;
        try std.testing.expectError(error.UnwrittenSpill, check(&m, p));
        points[0].before = one;
        points[0].after = zero;
        try std.testing.expectError(error.UnwrittenSpill, check(&m, p));
    }
}

test "a spill forwards until its register is overwritten and still serves a successor" {
    for (test_envs) |env| {
        const t = testRegs(env);
        const value: G.Value = @fromBackingInt(0);
        const other: G.Value = @fromBackingInt(1);
        const next: G.Block = @fromBackingInt(1);
        const empty: G.Range = .{ .start = 0, .len = 0 };
        const compare: M.Op = .{ .compare = .{ .cond = .equal, .imm = 7 } };
        var insts = [_]M.Inst{
            .{ .block = .entry, .op = .{ .imm = 7 }, .src = empty, .dst = .{ .value = value } },
            .{ .block = .entry, .op = compare, .src = .{ .start = 0, .len = 1 }, .dst = null },
            .{ .block = .entry, .op = .{ .imm = 8 }, .src = empty, .dst = .{ .value = other } },
            .{ .block = .entry, .op = compare, .src = .{ .start = 1, .len = 1 }, .dst = null },
            .{ .block = .entry, .op = .{ .jump = next }, .src = empty, .dst = null },
            .{ .block = next, .op = .{ .ret = null }, .src = .{ .start = 2, .len = 1 }, .dst = null },
        };
        var operands: [3]M.Operand = @splat(.{ .value = value });
        var blocks = [_]?u32{ 0, 5 };
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const m: M.Func = .{
            .env = env,
            .a = arena.allocator(),
            .blocks = &blocks,
            .params = &.{ empty, empty },
            .types = .empty,
            .slots = &.{},
            .insts = .fromOwnedSlice(&insts),
            .operands = .fromOwnedSlice(&operands),
        };
        const reload: Edit = .{ .reload = .{ .to = t.r0, .spill = 0 } };
        const spill: Edit = .{ .spill = .{ .from = t.r0, .spill = 0 } };
        var edits = [_]Edit{ spill, reload, reload, reload };
        var points = [_]Point{
            .{ .before = empty, .after = .{ .start = 0, .len = 1 }, .def = t.r0 },
            .{ .before = .{ .start = 1, .len = 1 }, .after = empty, .def = null },
            .{ .before = empty, .after = empty, .def = t.r0 },
            .{ .before = .{ .start = 2, .len = 1 }, .after = empty, .def = null },
            .{ .before = empty, .after = empty, .def = null },
            .{ .before = .{ .start = 3, .len = 1 }, .after = empty, .def = null },
        };
        const p: Plan = .{ .points = &points, .edits = &edits, .uses = &.{ t.r0, t.r0, t.r0 }, .slots = &.{value}, .written = bit(t.r0), .homes = &.{} };
        for ([_]bool{ false, true }) |call| {
            if (call) {
                insts[2] = .{ .block = .entry, .op = .{ .call = .{ .entry = @fromBackingInt(0) } }, .src = empty, .dst = null, .clobbers = env.call_clobbers };
                points[2].def = null;
                edits[1] = reload;
            }
            try check(&m, p);
            forwardSpills(insts[0..5], p.points[0..5], edits[0..3], 0);
            try check(&m, p);
            try std.testing.expectEqual(spill, edits[0]);
            try std.testing.expectEqual(Edit{ .move = .{ .to = t.r0, .from = t.r0 } }, edits[1]);
            try std.testing.expectEqual(reload, edits[2]);
            try std.testing.expectEqual(reload, edits[3]);
        }
        points[0].after = empty;
        try std.testing.expectError(error.UnwrittenSpill, check(&m, p));
    }
}

test "allocation checks that a jump stores each argument into its parameter's slot" {
    for (test_envs) |env| {
        const t = testRegs(env);
        const arg: G.Value = @fromBackingInt(0);
        const param: G.Value = @fromBackingInt(1);
        const empty: G.Range = .{ .start = 0, .len = 0 };
        const target: G.Block = @fromBackingInt(1);
        var insts = [_]M.Inst{
            .{ .block = .entry, .op = .{ .imm = 7 }, .src = empty, .dst = .{ .value = arg } },
            .{ .block = .entry, .op = .{ .jump = target }, .src = .{ .start = 0, .len = 1 }, .dst = null },
            .{ .block = target, .op = .{ .ret = null }, .src = .{ .start = 1, .len = 1 }, .dst = null },
        };
        var operands = [_]M.Operand{ .{ .value = arg }, .{ .value = param } };
        var blocks = [_]?u32{ 0, 2 };
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const m: M.Func = .{
            .env = env,
            .a = arena.allocator(),
            .blocks = &blocks,
            .params = &.{ empty, .{ .start = 1, .len = 1 } },
            .types = .fromOwnedSlice(try arena.allocator().dupe(G.Ty, &.{ G.word, G.word })),
            .slots = &.{},
            .insts = .fromOwnedSlice(&insts),
            .operands = .fromOwnedSlice(&operands),
        };
        var edits = [_]Edit{ .{ .argument = .{ .from = t.r0, .spill = 0 } }, .{ .reload = .{ .to = t.r0, .spill = 0 } } };
        var points = [_]Point{
            .{ .before = empty, .after = empty, .def = t.r0 },
            .{ .before = empty, .after = .{ .start = 0, .len = 1 }, .def = null },
            .{ .before = .{ .start = 1, .len = 1 }, .after = empty, .def = null },
        };
        const p: Plan = .{ .points = &points, .edits = &edits, .uses = &.{ t.r0, t.r0 }, .slots = &.{param}, .written = bit(t.r0), .homes = &.{ .none, .{ .slot = 0 } } };
        try check(&m, p);
        // The argument comes from a register that does not hold it.
        edits[0].argument.from = t.r1;
        try std.testing.expectError(error.InvalidSpill, check(&m, p));
        edits[0].argument.from = t.r0;
        // The jump stores no argument.
        points[1].after = empty;
        try std.testing.expectError(error.InvalidSpill, check(&m, p));
    }
}

test "allocation checks that a jump passing a parameter in its slot back to itself needs no store" {
    for (test_envs) |env| {
        const t = testRegs(env);
        // entry: x = 7; jump loop(x). loop(p): jump loop(p), p in slot 0.
        const x: G.Value = @fromBackingInt(0);
        const param: G.Value = @fromBackingInt(1);
        const empty: G.Range = .{ .start = 0, .len = 0 };
        const loop: G.Block = @fromBackingInt(1);
        var insts = [_]M.Inst{
            .{ .block = .entry, .op = .{ .imm = 7 }, .src = empty, .dst = .{ .value = x } },
            .{ .block = .entry, .op = .{ .jump = loop }, .src = .{ .start = 0, .len = 1 }, .dst = null },
            .{ .block = loop, .op = .{ .jump = loop }, .src = .{ .start = 1, .len = 1 }, .dst = null },
        };
        var operands = [_]M.Operand{ .{ .value = x }, .{ .value = param } };
        var blocks = [_]?u32{ 0, 2 };
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const m: M.Func = .{
            .env = env,
            .a = arena.allocator(),
            .blocks = &blocks,
            .params = &.{ empty, .{ .start = 1, .len = 1 } },
            .types = .fromOwnedSlice(try arena.allocator().dupe(G.Ty, &.{ G.word, G.word })),
            .slots = &.{},
            .insts = .fromOwnedSlice(&insts),
            .operands = .fromOwnedSlice(&operands),
        };
        const edits = [_]Edit{.{ .argument = .{ .from = t.r0, .spill = 0 } }};
        const points = [_]Point{
            .{ .before = empty, .after = empty, .def = t.r0 },
            .{ .before = empty, .after = .{ .start = 0, .len = 1 }, .def = null },
            .{ .before = empty, .after = empty, .def = null },
        };
        const p: Plan = .{ .points = &points, .edits = &edits, .uses = &.{ t.r0, t.r0 }, .slots = &.{param}, .written = bit(t.r0), .homes = &.{ .none, .{ .slot = 0 } } };
        try check(&m, p);
        // Another value passed there is stored.
        operands[1].value = x;
        try std.testing.expectError(error.InvalidSpill, check(&m, p));
    }
}

test "allocation checks that a jump's parallel move renames arguments to parameters in registers" {
    for (test_envs) |env| {
        const t = testRegs(env);
        // entry: x = 1, y = 2; jump loop(x, y)
        // loop(a, b): jump loop(b, a), with a in r0 and b in r1: one swap.
        const empty: G.Range = .{ .start = 0, .len = 0 };
        const loop: G.Block = @fromBackingInt(1);
        const x: G.Value = @fromBackingInt(0);
        const y: G.Value = @fromBackingInt(1);
        const pa: G.Value = @fromBackingInt(2);
        const pb: G.Value = @fromBackingInt(3);
        var insts = [_]M.Inst{
            .{ .block = .entry, .op = .{ .imm = 1 }, .src = empty, .dst = .{ .value = x } },
            .{ .block = .entry, .op = .{ .imm = 2 }, .src = empty, .dst = .{ .value = y } },
            .{ .block = .entry, .op = .{ .jump = loop }, .src = .{ .start = 0, .len = 2 }, .dst = null },
            .{ .block = loop, .op = .{ .jump = loop }, .src = .{ .start = 2, .len = 2 }, .dst = null },
        };
        var operands = [_]M.Operand{ .{ .value = x }, .{ .value = y }, .{ .value = pb }, .{ .value = pa } };
        var blocks = [_]?u32{ 0, 3 };
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const m: M.Func = .{
            .env = env,
            .a = arena.allocator(),
            .blocks = &blocks,
            .params = &.{ empty, .{ .start = 2, .len = 2 } },
            .types = .fromOwnedSlice(try arena.allocator().dupe(G.Ty, &.{ G.word, G.word, G.word, G.word })),
            .slots = &.{},
            .insts = .fromOwnedSlice(&insts),
            .operands = .fromOwnedSlice(&operands),
        };
        var edits = [_]Edit{.{ .swap = .{ .a = t.r0, .b = t.r1 } }};
        var points = [_]Point{
            .{ .before = empty, .after = empty, .def = t.r0 },
            .{ .before = empty, .after = empty, .def = t.r1 },
            .{ .before = empty, .after = empty, .def = null },
            .{ .before = empty, .after = .{ .start = 0, .len = 1 }, .def = null },
        };
        const p: Plan = .{ .points = &points, .edits = &edits, .uses = &.{ t.r0, t.r1, t.r1, t.r0 }, .slots = &.{}, .written = bit(t.r0) | bit(t.r1), .homes = &.{ .none, .none, .{ .reg = t.r0 }, .{ .reg = t.r1 } } };
        try check(&m, p);
        // A move instead of the swap loses the first argument.
        edits[0] = .{ .move = .{ .to = t.r0, .from = t.r1 } };
        try std.testing.expectError(error.WrongArgument, check(&m, p));
    }
}

test "an elided address keeps the reload from a global's last use" {
    for (test_envs) |env| {
        const t = testRegs(env);
        // The unused lea still ends the global's range in r0. Scanning backwards
        // from ret, activating that range cuts the local in the same register.
        const empty: G.Range = .{ .start = 0, .len = 0 };
        const next: G.Block = @fromBackingInt(1);
        const base: G.Value = @fromBackingInt(0);
        const result: G.Value = @fromBackingInt(1);
        const unused: G.Value = @fromBackingInt(2);
        var insts = [_]M.Inst{
            .{ .block = .entry, .op = .parameter, .src = empty, .dst = .{ .value = base, .fixed = t.r0 } },
            .{ .block = .entry, .op = .{ .jump = next }, .src = empty, .dst = null },
            .{ .block = next, .op = .{ .imm = 42 }, .src = empty, .dst = .{ .value = result } },
            .{ .block = next, .op = .{ .lea_disp = 8 }, .src = .{ .start = 0, .len = 1 }, .dst = .{ .value = unused } },
            .{ .block = next, .op = .{ .ret = null }, .src = .{ .start = 1, .len = 1 }, .dst = null },
        };
        var operands = [_]M.Operand{ .{ .value = base }, .{ .value = result, .fixed = t.r0 } };
        var blocks = [_]?u32{ 0, 2 };
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const m: M.Func = .{
            .env = env,
            .a = a,
            .blocks = &blocks,
            .params = &.{ empty, empty },
            .types = .fromOwnedSlice(try a.dupe(G.Ty, &.{ .ptr, G.word, .ptr })),
            .slots = &.{},
            .insts = .fromOwnedSlice(&insts),
            .operands = .fromOwnedSlice(&operands),
        };
        const p = try allocate(&m, m.env.class(.vec), .full);
        try std.testing.expectEqual(.full, p.outcome);
        try std.testing.expectEqual(null, p.points[3].def);
        try check(&m, p);
    }
}

test {
    _ = @import("frame.zig");
}

test "a loop shares a wide multiplier, rematerializing a single instruction only under pressure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{G.word}, .result = G.word });
    const x: G.Value = @fromBackingInt(0);
    const pre = try g.block();
    const head = try g.blockWith(&.{G.word});
    const body = try g.block();
    const done = try g.block();
    const skip = try g.block();
    const zero = try g.emit(G.word, .{ .iconst = 0 });
    const run = try g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ x, zero } } });
    g.end(.{ .branch = .{ .cond = run, .yes = pre, .no = skip } });
    g.begin(skip);
    g.end(.{ .ret = x });
    g.begin(pre);
    try g.jumpWith(head, &.{x});
    g.begin(head);
    const acc = g.param(head, 0);
    const again = try g.emit(.bool_, .{ .compare = .{ .op = .le, .operands = .{ acc, x } } });
    g.end(.{ .branch = .{ .cond = again, .yes = body, .no = done } });
    g.begin(done);
    g.end(.{ .ret = acc });
    g.begin(body);
    const prime = 0x9e3779b97f4a7c15;
    var product = acc;
    for (0..4) |_| {
        const k = try g.emit(G.word, .{ .iconst = prime });
        product = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ product, k } } });
    }
    try g.jumpWith(head, &.{product});
    try @import("verify.zig").body(&g, &.{}, &.{}, 0, 0, 0);

    for ([_]*const M.Rules{ &X.rules, &@import("../native/arm64/env.zig").rules }) |rules| {
        const m = try M.select(&g, .{ .rules = rules, .block_layout = true });
        const p = try allocate(&m, 0, .full);
        try check(&m, p);
        try std.testing.expectEqual(.full, p.outcome);
        var definition: ?usize = null;
        var uses: usize = 0;
        for (m.insts.items, 0..) |i, at| switch (i.op) {
            .imm => |bits| if (bits == prime) {
                try std.testing.expect(definition == null);
                try std.testing.expectEqual(if (rules == &X.rules) pre else G.Block.entry, i.block);
                definition = at;
            },
            .mul => {
                try std.testing.expectEqual(p.points[definition.?].def.?, p.uses[i.src.start + 1]);
                uses += 1;
            },
            else => {},
        };
        try std.testing.expectEqual(4, uses);
        for (p.edits) |e| if (e == .remat) try std.testing.expect(e.remat.inst != definition.?);

        if (rules == &X.rules) {
            const t = testRegs(m.env);
            const tight = try allocate(&m, ~(t.r0.bit() | t.r1.bit() | t.arg0.bit()), .full);
            try check(&m, tight);
            try std.testing.expectEqual(.full, tight.outcome);
            try std.testing.expect(tight.points[definition.?].def == null);
            for (tight.slots) |v| try std.testing.expect(v != m.insts.items[definition.?].dst.?.value);
            for (tight.edits) |e| {
                if (e == .remat and e.remat.inst == definition.?) break;
            } else return error.MissingRematerialization;
        }
    }
}

test "full mode keeps a value read after calls in a loop in a preserved register, and the checker follows it" {
    for (test_envs) |env| {
        const t = testRegs(env);
        // entry(x in the first argument register): jump loop
        // loop: call; branch x ? loop : done
        // done: ret x
        const empty: G.Range = .{ .start = 0, .len = 0 };
        const x: G.Value = @fromBackingInt(0);
        const loop: G.Block = @fromBackingInt(1);
        const done: G.Block = @fromBackingInt(2);
        var insts = [_]M.Inst{
            .{ .block = .entry, .op = .parameter, .src = empty, .dst = .{ .value = x, .fixed = t.arg0 } },
            .{ .block = .entry, .op = .{ .jump = loop }, .src = empty, .dst = null },
            .{ .block = loop, .op = .{ .call = .{ .entry = @fromBackingInt(0) } }, .src = empty, .dst = null, .clobbers = env.call_clobbers },
            .{ .block = loop, .op = .{ .branch = .{ .yes = loop, .no = done } }, .src = .{ .start = 0, .len = 1 }, .dst = null },
            .{ .block = done, .op = .{ .ret = null }, .src = .{ .start = 1, .len = 1 }, .dst = null },
        };
        var operands = [_]M.Operand{ .{ .value = x }, .{ .value = x } };
        var blocks = [_]?u32{ 0, 2, 4 };
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const m: M.Func = .{
            .env = env,
            .a = a,
            .blocks = &blocks,
            .params = &.{ empty, empty, empty },
            .types = .fromOwnedSlice(try a.dupe(G.Ty, &.{G.word})),
            .slots = &.{},
            .insts = .fromOwnedSlice(&insts),
            .operands = .fromOwnedSlice(&operands),
        };
        const p = try allocate(&m, 0, .full);
        try std.testing.expectEqual(.full, p.outcome);
        try std.testing.expectEqual(t.saved, p.uses[0]);
        try check(&m, p);
        // The same plan with x in a register the call writes.
        const Swap = struct {
            fn reg(r: Reg, from: Reg, to: Reg) Reg {
                return if (r == from) to else r;
            }
        };
        const edits = try a.dupe(Edit, p.edits);
        for (edits) |*e| switch (e.*) {
            .move => |*v| {
                v.to = Swap.reg(v.to, t.saved, t.other);
                v.from = Swap.reg(v.from, t.saved, t.other);
            },
            else => {},
        };
        const uses = try a.dupe(Reg, p.uses);
        for (uses) |*r| r.* = Swap.reg(r.*, t.saved, t.other);
        var bad = p;
        bad.edits = edits;
        bad.uses = uses;
        try std.testing.expectError(error.WrongOperand, check(&m, bad));
    }
}

test "the checker clears exactly the registers a clobber mask names, its highest bit included" {
    for (test_envs) |env| {
        // x = 7 in the highest register a call writes; call; ret x
        const empty: G.Range = .{ .start = 0, .len = 0 };
        const x: G.Value = @fromBackingInt(0);
        const top: Reg = @fromBackingInt(@intCast(63 - @clz(env.call_clobbers)));
        var insts = [_]M.Inst{
            .{ .block = .entry, .op = .{ .imm = 7 }, .src = empty, .dst = .{ .value = x } },
            .{ .block = .entry, .op = .{ .call = .{ .entry = @fromBackingInt(0) } }, .src = empty, .dst = null },
            .{ .block = .entry, .op = .{ .ret = null }, .src = .{ .start = 0, .len = 1 }, .dst = null },
        };
        var operands = [_]M.Operand{.{ .value = x }};
        var blocks = [_]?u32{0};
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const m: M.Func = .{
            .env = env,
            .a = arena.allocator(),
            .blocks = &blocks,
            .params = &.{empty},
            .types = .empty,
            .slots = &.{},
            .insts = .fromOwnedSlice(&insts),
            .operands = .fromOwnedSlice(&operands),
        };
        var points = [_]Point{
            .{ .before = empty, .after = empty, .def = top },
            .{ .before = empty, .after = empty, .def = null },
            .{ .before = empty, .after = empty, .def = null },
        };
        const p: Plan = .{ .points = &points, .edits = &.{}, .uses = &.{top}, .slots = &.{}, .written = bit(top), .homes = &.{} };
        // An empty mask, and one naming every other register, keep x.
        try check(&m, p);
        insts[1].clobbers = env.call_clobbers & ~bit(top);
        try check(&m, p);
        // The highest bit alone, or with the rest, clears it.
        insts[1].clobbers = bit(top);
        try std.testing.expectError(error.WrongOperand, check(&m, p));
        insts[1].clobbers = env.call_clobbers;
        try std.testing.expectError(error.WrongOperand, check(&m, p));
    }
}

test "the checker reads a slot after a call only where its block saved it before" {
    for (test_envs) |env| {
        const t = testRegs(env);
        // entry: x = 7; call (save x, reload x); jump next
        // next: call (save x, reload x); ret x
        const empty: G.Range = .{ .start = 0, .len = 0 };
        const save: G.Range = .{ .start = 0, .len = 1 };
        const reload: G.Range = .{ .start = 1, .len = 1 };
        const x: G.Value = @fromBackingInt(0);
        const next: G.Block = @fromBackingInt(1);
        const call: M.Op = .{ .call = .{ .entry = @fromBackingInt(0) } };
        var insts = [_]M.Inst{
            .{ .block = .entry, .op = .{ .imm = 7 }, .src = empty, .dst = .{ .value = x } },
            .{ .block = .entry, .op = call, .src = empty, .dst = null, .clobbers = env.call_clobbers },
            .{ .block = .entry, .op = .{ .jump = next }, .src = empty, .dst = null },
            .{ .block = next, .op = call, .src = empty, .dst = null, .clobbers = env.call_clobbers },
            .{ .block = next, .op = .{ .ret = null }, .src = .{ .start = 0, .len = 1 }, .dst = null },
        };
        var operands = [_]M.Operand{.{ .value = x }};
        var blocks = [_]?u32{ 0, 3 };
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const m: M.Func = .{
            .env = env,
            .a = arena.allocator(),
            .blocks = &blocks,
            .params = &.{ empty, empty },
            .types = .empty,
            .slots = &.{},
            .insts = .fromOwnedSlice(&insts),
            .operands = .fromOwnedSlice(&operands),
        };
        var edits = [_]Edit{ .{ .save = .{ .from = t.r0, .spill = 0 } }, .{ .reload = .{ .to = t.r0, .spill = 0 } } };
        var points = [_]Point{
            .{ .before = empty, .after = empty, .def = t.r0 },
            .{ .before = save, .after = reload, .def = null },
            .{ .before = empty, .after = empty, .def = null },
            .{ .before = save, .after = reload, .def = null },
            .{ .before = empty, .after = empty, .def = null },
        };
        const p: Plan = .{ .points = &points, .edits = &edits, .uses = &.{t.r0}, .slots = &.{x}, .written = bit(t.r0), .homes = &.{} };
        try check(&m, p);
        // A save in an earlier block doesn't serve this one's reload.
        points[3].before = empty;
        try std.testing.expectError(error.UnwrittenSpill, check(&m, p));
        points[3].before = save;
        // Nor one after it.
        points[1] = .{ .before = empty, .after = .{ .start = 0, .len = 2 }, .def = null };
        try std.testing.expectError(error.InvalidSpill, check(&m, p));
        points[1] = .{ .before = reload, .after = empty, .def = null };
        points[2].before = save;
        try std.testing.expectError(error.UnwrittenSpill, check(&m, p));
        points[1] = .{ .before = save, .after = reload, .def = null };
        points[2].before = empty;
        // A save of a register that doesn't hold the value.
        edits[0].save.from = t.r1;
        try std.testing.expectError(error.InvalidSpill, check(&m, p));
    }
}
