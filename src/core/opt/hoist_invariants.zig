//! Hoist fixed scalar reads and their IEEE arithmetic out of a natural loop.
//! No check, call or write moves. Speculation (including on zero trips) is
//! limited to known-live storage and nontrapping operations in Kova images.
//! The byte extent doesn't imply an active payload: speculative bits can
//! feed only the original, still-guarded uses.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Rebuild = @import("rebuild.zig");
const A = std.mem.Allocator;

const max_blocks = 128;
const max_insts = 2048;
const max_slots = 128;
const max_moves = 64;
const dead = std.math.maxInt(u8);
const Blocks = std.bit_set.IntegerBitSet(max_blocks);
const Slots = std.bit_set.IntegerBitSet(max_slots);

pub const Counts = struct { loads: u32 = 0, arithmetic: u32 = 0, reused: u32 = 0 };

pub fn hasCandidate(g: *const G.Graph) bool {
    if (g.blocks.items.len < 3 or g.blocks.items.len > max_blocks or
        g.insts.items.len > max_insts or g.slots.items.len > max_slots) return false;
    for (g.insts.items) |row| switch (row.op) {
        .load => if (g.ty(row.result.?).isFloat()) return true,
        .bitcast => if (g.ty(row.result.?).isFloat()) return true,
        else => {},
    };
    return false;
}

const Base = union(enum) { slot: G.Slot, input: G.Value };
const Address = struct { base: Base, offset: u32 };

fn fixedAddress(ix: *const Ix.Index, pointer: G.Value, bytes: u32) ?Address {
    var base = pointer;
    var offset: u32 = 0;
    for (0..8) |_| {
        const op = ix.op(base) orelse {
            for (ix.g.input_homes.items) |home| {
                if (home.address == base and offset <= home.bytes and bytes <= home.bytes - offset)
                    return .{ .base = .{ .input = base }, .offset = offset };
            }
            return null;
        };
        switch (op.*) {
            .slot_addr => |slot| {
                const size = ix.g.slots.items[n(slot)].size;
                return if (offset <= size and bytes <= size - offset) .{ .base = .{ .slot = slot }, .offset = offset } else null;
            },
            .ptr_add => |p| {
                const step = std.math.cast(u32, ix.constant(p[1]) orelse return null) orelse return null;
                offset = std.math.add(u32, offset, step) catch return null;
                base = p[0];
            },
            else => return null,
        }
    }
    return null;
}

const Loop = struct {
    pre: G.Block,
    members: Blocks,
    writes: Slots = .empty,

    fn find(ix: *const Ix.Index, header: G.Block, left: *usize) error{WorkLimit}!?Loop {
        var pre: ?G.Block = null;
        var members: Blocks = .empty;
        var buffer: [max_blocks]G.Block = undefined;
        var work: std.ArrayList(G.Block) = .initBuffer(&buffer);
        members.set(n(header));
        try Ix.spend(left, ix.preds(header).len);
        var back_edge = false;
        for (ix.preds(header)) |p| {
            if (ix.dominates(header, p)) {
                back_edge = true;
                addBlock(&members, &work, p);
            } else {
                if (pre != null or ix.g.basic(p).term.? != .jump) return null;
                pre = p;
            }
        }
        if (!back_edge) return null;
        const preheader = pre orelse return null;
        while (work.pop()) |b| {
            try Ix.spend(left, ix.preds(b).len);
            for (ix.preds(b)) |p| {
                if (!ix.dominates(header, p)) return null;
                addBlock(&members, &work, p);
            }
        }
        var loop: Loop = .{ .pre = preheader, .members = members };
        var it = members.iterator(.{});
        while (it.next()) |i| {
            const block = ix.g.basic(@fromBackingInt(@as(u32, @intCast(i))));
            try Ix.spend(left, block.count);
            for (ix.g.insts.items[block.start..][0..block.count]) |row| {
                const dest, const size = switch (row.op) {
                    .store => |s| .{ s.pointer, @as(u32, ix.g.ty(s.value).bytes()) },
                    .mem_fill => |f| .{ f.dest, f.bytes },
                    .mem_copy => |c| .{ c.dest, c.bytes },
                    .lifetime => |l| {
                        loop.writes.set(n(l.slot));
                        continue;
                    },
                    else => switch (G.effects(row.op)) {
                        .pure, .read => continue,
                        .call, .write, .marker => return null,
                    },
                };
                const addr = fixedAddress(ix, dest, size) orelse return null;
                if (addr.base != .slot) return null;
                loop.writes.set(n(addr.base.slot));
            }
        }
        return loop;
    }

    fn addBlock(members: *Blocks, work: *std.ArrayList(G.Block), b: G.Block) void {
        if (members.isSet(n(b))) return;
        members.set(n(b));
        work.appendAssumeCapacity(b);
    }
};

const Move = struct {
    result: G.Value,
    kind: union(enum) { load: Address, op: *const G.Op, alias: G.Value },
};

const Plan = struct {
    ix: *const Ix.Index,
    loop: Loop,
    moves: std.ArrayList(Move),
    // Nonzero for a moved value or a dead input to one.
    map: []u8,

    fn append(p: *Plan, move: Move) void {
        p.moves.appendAssumeCapacity(move);
        p.map[n(move.result)] = 1;
    }

    fn invariant(p: Plan, v: G.Value) bool {
        return p.map[n(v)] != 0 or p.ix.dominates(p.ix.def(v).?.block, p.loop.pre);
    }

    fn floatInput(p: Plan, v: G.Value) bool {
        return p.invariant(v) or (p.loop.members.isSet(n(p.ix.def(v).?.block)) and p.ix.op(v) != null and p.ix.op(v).?.* == .fconst);
    }

    fn load(p: *Plan, r: G.Value, pointer: G.Value) void {
        const g = p.ix.g;
        const lane = g.ty(r);
        const addr = fixedAddress(p.ix, pointer, lane.bytes()) orelse return;
        // In-bounds writes to this frame cannot touch an incoming home,
        // which the ABI keeps live throughout the call. The entire frame
        // backs unbounded slots. No other writes or calls survived the scan.
        if (addr.base == .slot and (p.loop.writes.isSet(n(addr.base.slot)) or g.slots.items[n(addr.base.slot)].bounded)) return;
        for (p.moves.items) |m| {
            if (m.kind == .load and std.meta.eql(m.kind.load, addr) and std.meta.eql(g.ty(m.result), lane)) {
                p.append(.{ .result = r, .kind = .{ .alias = m.result } });
                return;
            }
        }
        p.append(.{ .result = r, .kind = .{ .load = addr } });
    }

    fn add(p: *Plan, row: *const G.Inst, r: G.Value) void {
        if (p.moves.items.len + 3 > max_moves) return;
        switch (row.op) {
            .load => |l| p.load(r, l.pointer),
            .bitcast => |v| {
                // Aggregate copies can spell a float read as an integer lane
                // plus a bitcast. A typed read of those same bytes is exact.
                if (!p.loop.members.isSet(n(p.ix.def(v).?.block))) return;
                const op = p.ix.op(v) orelse return;
                if (op.* == .load) p.load(r, op.load.pointer);
            },
            .arithmetic => |op| {
                if (op.checked_at != null or op.overflow_at != null) return;
                if (op.op != .add and op.op != .sub and op.op != .mul) return;
                const x, const y = op.operands;
                if (p.map[n(x)] == 0 and p.map[n(y)] == 0) return;
                if (!p.floatInput(x) or !p.floatInput(y)) return;
                for (op.operands) |v| if (!p.invariant(v)) p.append(.{ .result = v, .kind = .{ .op = p.ix.op(v).? } });
                p.append(.{ .result = r, .kind = .{ .op = &row.op } });
            },
            else => {},
        }
    }

    /// Removing a read may strand a fixed projection, or its old integer
    /// load. Reap just that chain; counts include checks and bounds receipts.
    fn discardUse(p: Plan, uses: []u32, v: G.Value, from_cast: bool) void {
        uses[n(v)] -= 1;
        if (uses[n(v)] != 0 or p.map[n(v)] != 0) return;
        const op = p.ix.op(v) orelse return;
        switch (op.*) {
            .load => |l| {
                if (!from_cast) return;
                p.discardUse(uses, l.pointer, false);
            },
            .ptr_add => |x| {
                p.discardUse(uses, x[0], false);
                p.discardUse(uses, x[1], false);
            },
            .iconst, .slot_addr => {},
            else => return,
        }
        p.map[n(v)] = dead;
    }

    fn discardOperands(p: Plan, uses: []u32) void {
        for (p.moves.items) |m| switch (p.ix.op(m.result).?.*) {
            .load => |l| p.discardUse(uses, l.pointer, false),
            .bitcast => |v| p.discardUse(uses, v, true),
            else => {},
        };
    }

    fn emit(p: Plan, a: A, counts: *Counts) A.Error!G.Graph {
        const ix = p.ix;
        var w = try Rebuild.Writer.init(a, ix.g, ix.rpo.len, null);
        for (ix.rpo) |b| try w.addBlock(b, &.{});
        for (ix.rpo) |b| {
            if (b != .entry) w.g.begin(w.m.block(b));
            const basic = ix.g.basic(b);
            for (ix.g.insts.items[basic.start..][0..basic.count]) |*row| {
                if (row.result) |r| if (p.map[n(r)] != 0) continue;
                try w.write(row.result, &row.op);
            }
            if (b == p.loop.pre) for (p.moves.items) |m| switch (m.kind) {
                .load => |l| {
                    const base = switch (l.base) {
                        .input => |v| w.m.value(v),
                        .slot => |s| try w.g.emit(.ptr, .{ .slot_addr = s }),
                    };
                    const ptr = if (l.offset == 0) base else try w.g.emit(.ptr, .{ .ptr_add = .{ base, try w.g.emit(G.word, .{ .iconst = l.offset }) } });
                    w.bind(m.result, try w.g.emit(ix.g.ty(m.result), .{ .load = .{ .pointer = ptr } }));
                    counts.loads += 1;
                },
                .op => |op| {
                    try w.write(m.result, op);
                    counts.arithmetic += @intFromBool(op.* == .arithmetic);
                },
                .alias => |v| {
                    w.bind(m.result, w.m.value(v));
                    counts.reused += 1;
                },
            };
            try w.end(basic.term.?, .{ &.{}, &.{} });
        }
        return w.finish();
    }
};

pub fn run(a: A, ix: *Ix.Index, counts: *Counts) A.Error!?G.Graph {
    const g = ix.g;
    var map: ?[]u8 = null;
    var left = 3 * (g.insts.items.len + g.blocks.items.len);
    for (ix.rpo) |header| {
        const loop = (Loop.find(ix, header, &left) catch return null) orelse continue;
        Ix.spend(&left, g.insts.items.len) catch return null;
        if (map == null) map = try a.alloc(u8, g.types.items.len);
        @memset(map.?, 0);
        var moves: [max_moves]Move = undefined;
        var p: Plan = .{ .ix = ix, .loop = loop, .moves = .initBuffer(&moves), .map = map.? };
        for (ix.rpo) |b| {
            if (!loop.members.isSet(n(b))) continue;
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count]) |*row| {
                const r = row.result orelse continue;
                if (g.ty(r).isFloat()) p.add(row, r);
            }
        }
        if (p.moves.items.len != 0) {
            try ix.analyse(a);
            p.discardOperands(try a.dupe(u32, ix.uses));
            return try p.emit(a, counts);
        }
    }
    return null;
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
