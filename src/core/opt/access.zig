//! Call access summaries: what a callee does with each pointer it is
//! passed (reads only, writes only its result home, keeps nothing), and
//! which frame slots no call, store or terminator can reach, so no other
//! pointer does. The memory pass asks them for its clobbers and private
//! slots, snapshot forwarding and path leaves for the lanes a callee only
//! reads, and home moves for the lanes a callee keeps nothing of.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const A = std.mem.Allocator;
const none = Ix.unset;

pub const Access = struct {
    memory: enum { unknown, read, result } = .unknown,
    /// Pointer lanes whose addresses can only be read through, not written,
    /// observed or retained. Useful even when the callee has other effects.
    reads: u64 = 0,
    /// Pointer lanes whose addresses the callee neither keeps nor hands
    /// back, though it may write through them: what a lane addresses is
    /// reached only during the call.
    free: u64 = 0,

    pub const unknown: Access = .{};

    pub fn freeArg(access: Access, i: usize) bool {
        return access.memory != .unknown or access.free & laneBit(i) != 0;
    }

    pub fn readsArg(access: Access, i: usize) bool {
        return switch (access.memory) {
            .read => true,
            .result => i != 0,
            .unknown => access.reads & laneBit(i) != 0,
        };
    }
};

fn laneBit(i: usize) u64 {
    return if (i < 64) @as(u64, 1) << @intCast(i) else 0;
}

pub fn hasSnapshot(g: *const G.Graph) bool {
    for (g.insts.items) |row| if (row.op == .mem_copy and row.op.mem_copy.snapshot) return true;
    return false;
}

// A slot is reached through a constant projection at most this deep for
// the summary. Bailing out cannot turn an unproved access into a read.
pub fn addressRoot(ix: *const Ix.Index, ptr: G.Value) ?G.Value {
    var v = ptr;
    for (0..16) |_| {
        const op = ix.op(v) orelse return v;
        if (op.* != .ptr_add) return v;
        v = op.ptr_add[0];
    }
    return null;
}

pub const Uses = struct {
    ix: *const Ix.Index,
    // With no slot table this visitor checks callee parameters and frame
    // addresses. With a table it only records potentially escaped slots.
    private: ?[]bool = null,
    access: Access = .unknown,

    pub fn value(u: *Uses, v: G.Value) G.Value {
        return u.lane(v, true);
    }

    /// A value used as data: `kept` when the address may outlive the use,
    /// else only written through, as by a callee that keeps nothing of it.
    fn lane(u: *Uses, v: G.Value, kept: bool) G.Value {
        const slot = u.ix.slot_root[n(v)];
        if (u.private) |p| {
            if (slot != none) p[slot] = false;
        } else if (u.ix.g.ty(v) == .ptr) {
            if (slot != none) {
                u.access.memory = .unknown;
            } else if (addressRoot(u.ix, v)) |root| {
                u.rejectInput(root, kept);
            } else u.access = .unknown;
        }
        return v;
    }

    pub fn block(_: *Uses, b: G.Block) G.Block {
        return b;
    }

    pub fn unknownUse(u: *Uses, op: G.Op) void {
        _ = G.mapOp(op, u, null) catch unreachable;
    }

    fn rejectInput(u: *Uses, root: G.Value, kept: bool) void {
        if (n(root) >= u.ix.g.shape.inputs()) return;
        u.access.memory = .unknown;
        u.access.reads &= ~laneBit(n(root));
        if (kept) u.access.free &= ~laneBit(n(root));
    }

    fn write(u: *Uses, dest: G.Value, result: bool) void {
        if (u.ix.slot_root[n(dest)] != none) return;
        const root = addressRoot(u.ix, dest) orelse {
            u.access = .unknown;
            return;
        };
        if (result and n(root) == 0) return;
        u.access.memory = .unknown;
        u.rejectInput(root, false);
    }
};

/// The summary is independent of the actual arguments and records no
/// no-alias promise. A write to the result is allowed only when the caller
/// can separately prove that its destination cannot alias a forwarded input.
pub fn summarise(a: A, ix: *Ix.Index, result: bool, resolver: anytype) A.Error!Access {
    try ix.analyse(a);
    var uses: Uses = .{ .ix = ix, .access = .{ .memory = if (result) .result else .read } };
    const first: usize = @intFromBool(result);
    const params = ix.g.shape.params;
    for (params[first..@min(params.len, 64)], first..) |ty, i| {
        if (ty == .ptr) uses.access.reads |= laneBit(i);
    }
    // The result lane is written, never kept.
    for (params[0..@min(params.len, 64)], 0..) |ty, i| {
        if (ty == .ptr) uses.access.free |= laneBit(i);
    }
    for (ix.rpo) |b| {
        const basic = ix.g.basic(b);
        for (ix.g.insts.items[basic.start..][0..basic.count]) |row| {
            switch (row.op) {
                .ptr_add => |p| if (ix.constant(p[1]) == null) {
                    // Only fixed projections may carry an input or frame
                    // address. In particular no loop-carried opaque pointer.
                    uses.unknownUse(row.op);
                },
                .load => {},
                .store => |s| {
                    uses.write(s.pointer, result);
                    _ = uses.value(s.value);
                },
                .mem_fill => |f| uses.write(f.dest, result),
                .mem_copy => |c| uses.write(c.dest, result),
                .call => |c| {
                    const access = resolver.access(c.callee);
                    switch (access.memory) {
                        .read => {},
                        .result => uses.write(c.args[0], result),
                        .unknown => {
                            uses.access.memory = .unknown;
                            for (c.args, 0..) |arg, i| if (!access.readsArg(i)) {
                                _ = uses.lane(arg, !access.freeArg(i));
                            };
                        },
                    }
                },
                .runtime_call, .call_indirect, .foreign_call => {
                    uses.access.memory = .unknown;
                    uses.unknownUse(row.op);
                },
                else => uses.unknownUse(row.op),
            }
            if (uses.access.memory == .unknown and uses.access.reads == 0 and uses.access.free == 0) return .unknown;
        }
        _ = G.mapTerm(basic.term.?, &uses, null) catch unreachable;
        if (uses.access.memory == .unknown and uses.access.reads == 0 and uses.access.free == 0) return .unknown;
    }
    return uses.access;
}

/// Frame slots no call, store or terminator can hand out or write
/// through, so no other pointer reaches them.
pub fn privateSlots(a: A, ix: *Ix.Index, resolver: anytype) ![]bool {
    try ix.analyse(a);
    const g = ix.g;
    const private = try a.alloc(bool, g.slots.items.len);
    @memset(private, true);
    var uses: Uses = .{ .ix = ix, .private = private };
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count]) |row| switch (row.op) {
            .slot_addr, .load, .mem_fill, .mem_copy => {},
            .ptr_add => |args| if (ix.constant(args[1]) == null) uses.unknownUse(row.op),
            .store => |s| _ = uses.value(s.value),
            // An opaque lane could hand out this slot's address or write
            // through it. This includes an effectful call's result lane.
            .call => |c| {
                const access = resolver.access(c.callee);
                if (access.memory == .unknown) for (c.args, 0..) |arg, lane| {
                    if (!access.readsArg(lane)) _ = uses.value(arg);
                };
            },
            else => uses.unknownUse(row.op),
        };
        _ = G.mapTerm(basic.term.?, &uses, null) catch unreachable;
    }
    return private;
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
