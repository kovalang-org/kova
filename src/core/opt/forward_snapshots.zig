//! Forward a plain-data snapshot to a direct call without changing its ABI.
//! Prove the original bytes stay live and unchanged, and that the call only
//! reads that input and cannot observe or retain its address. A callee that
//! writes elsewhere may only receive a private frame slot.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Rebuild = @import("rebuild.zig");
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

pub fn hasCandidate(g: *const G.Graph) bool {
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

const Uses = struct {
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

    fn unknownUse(u: *Uses, op: G.Op) void {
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

const Copies = struct {
    ix: *const Ix.Index,
    private: []bool,
    // A removed slot must have exactly one address definition in the graph.
    addresses: []u8,
    writes: []u32,
    keep: []bool,
    forward: []?G.Value,

    fn apart(p: Copies, source: G.Value, dest: u32) bool {
        if (dest == none) return false;
        const from = p.ix.slot_root[n(source)];
        return if (from == none) p.private[dest] else from != dest;
    }

    fn unchanged(p: Copies, source: G.Value, first: u32, last: u32) bool {
        for (p.ix.g.insts.items[first + 1 .. last]) |row| {
            const dest = switch (row.op) {
                .store => |s| s.pointer,
                .mem_copy => |c| c.dest,
                .mem_fill => |f| f.dest,
                .lifetime => |l| {
                    if (!p.apart(source, n(l.slot))) return false;
                    continue;
                },
                else => if (G.effects(row.op) == .call) return false else continue,
            };
            if (!p.apart(source, p.ix.slot_root[n(dest)])) return false;
        }
        return true;
    }

    fn copy(p: Copies, v: G.Value, first: u32, last: u32) ?@FieldType(G.Op, "mem_copy") {
        const op = p.ix.op(v) orelse return null;
        if (op.* != .slot_addr or p.ix.uses[n(v)] != 2) return null;
        const slot = n(op.slot_addr);
        if (p.addresses[slot] != 1 or !p.private[slot]) return null;
        const at = p.writes[n(v)];
        if (at == none or at < first or at >= last) return null;
        const c = p.ix.g.insts.items[at].op.mem_copy;
        return if (c.bytes == p.ix.g.slots.items[slot].size) c else null;
    }

    fn privateSource(p: Copies, source: G.Value, bytes: u32) bool {
        const op = p.ix.op(source) orelse return false;
        if (op.* != .slot_addr) return false;
        const slot = n(op.slot_addr);
        return p.private[slot] and p.ix.g.slots.items[slot].size == bytes;
    }

    fn resolve(p: Copies, arg: G.Value, first: u32, call: u32, result: ?u32, private_only: bool) ?G.Value {
        const outer = p.copy(arg, first, call) orelse return null;
        var v = arg;
        var use = call;
        for (0..8) |_| {
            const c = p.copy(v, first, use) orelse break;
            const write = p.writes[n(v)];
            if (c.bytes != outer.bytes or (private_only and !p.privateSource(c.src, c.bytes))) break;
            if (!p.unchanged(c.src, write, call)) break;
            if (result) |r| if (!p.apart(c.src, r)) break;
            p.keep[n(p.ix.op(v).?.slot_addr)] = false;
            use = write;
            v = c.src;
        }
        return if (v == arg) null else v;
    }
};

/// Frame slots whose address no call, store or terminator can hand out or
/// write through, so no other pointer reaches them.
pub fn privateSlots(a: A, ix: *Ix.Index, resolver: anytype) ![]bool {
    try ix.analyse(a);
    const private = try a.alloc(bool, ix.g.slots.items.len);
    @memset(private, true);
    try scanSlots(ix, resolver, private, null, null);
    return private;
}

/// With `writes`, also each snapshot copy's position by its destination,
/// and the callees such a copy reaches built for their access summaries.
fn scanSlots(ix: *const Ix.Index, resolver: anytype, private: []bool, addresses: ?[]u8, writes: ?[]u32) !void {
    const g = ix.g;
    var uses: Uses = .{ .ix = ix, .private = private };
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count], basic.start..) |row, i| switch (row.op) {
            .slot_addr => |s| if (addresses) |count| {
                count[n(s)] +|= 1;
            },
            .ptr_add => |args| if (ix.constant(args[1]) == null) uses.unknownUse(row.op),
            .load, .mem_fill => {},
            .mem_copy => |c| if (c.snapshot) if (writes) |at| {
                at[n(c.dest)] = @intCast(i);
            },
            .store => |s| _ = uses.value(s.value),
            .call => |c| {
                // Forward before splicing takes away the call boundary. Build
                // a callee on demand only if an operand might be a snapshot.
                var access = resolver.access(c.callee);
                if (writes) |at| if (access.memory == .unknown and access.reads == 0) for (c.args) |arg| {
                    if (at[n(arg)] == none) continue;
                    _ = try resolver.resolve(.{ .entry = c.callee });
                    access = resolver.access(c.callee);
                    break;
                };
                // An opaque lane could hand out this slot's address or write
                // through it. This includes an effectful call's result lane.
                if (access.memory == .unknown) for (c.args, 0..) |arg, lane| {
                    if (!access.readsArg(lane)) _ = uses.value(arg);
                };
            },
            else => uses.unknownUse(row.op),
        };
        _ = G.mapTerm(basic.term.?, &uses, null) catch unreachable;
    }
}

pub fn run(a: A, ix: *Ix.Index, resolver: anytype, count: *u32) !?G.Graph {
    try ix.analyse(a);
    const g = ix.g;
    const p: Copies = .{
        .ix = ix,
        .private = try a.alloc(bool, g.slots.items.len),
        .addresses = try a.alloc(u8, g.slots.items.len),
        .writes = try a.alloc(u32, g.types.items.len),
        .keep = try a.alloc(bool, g.slots.items.len),
        .forward = try a.alloc(?G.Value, g.types.items.len),
    };
    @memset(p.addresses, 0);
    @memset(p.private, true);
    @memset(p.writes, none);
    @memset(p.keep, true);
    @memset(p.forward, null);
    try scanSlots(ix, resolver, p.private, p.addresses, p.writes);
    var edits: u32 = 0;
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count], basic.start..) |row, i| {
            if (row.op != .call) continue;
            const c = row.op.call;
            const access = resolver.access(c.callee);
            if (access.memory == .unknown and access.reads == 0) continue;
            const result = if (access.memory == .result) ix.slot_root[n(c.args[0])] else null;
            const limit = @max(basic.start, @as(u32, @intCast(i)) -| 64);
            for (c.args, 0..) |v, lane| {
                if (!access.readsArg(lane)) continue;
                const from = p.resolve(v, limit, @intCast(i), result, access.memory == .unknown) orelse continue;
                p.forward[n(v)] = from;
                edits += 1;
            }
        }
    }
    if (edits == 0) return null;
    count.* += edits;
    var w = try Rebuild.Writer.init(a, g, ix.rpo.len, p.keep);
    for (ix.rpo) |b| try w.addBlock(b, &.{});
    for (ix.rpo) |b| {
        if (b != .entry) w.g.begin(w.m.block(b));
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count]) |row| {
            switch (row.op) {
                .slot_addr => |s| if (!p.keep[n(s)]) continue,
                .lifetime => |l| if (!p.keep[n(l.slot)]) continue,
                .mem_copy => |c| if (!keepSlot(p, c.dest)) continue,
                .call => |c| for (c.args) |v| {
                    if (p.forward[n(v)]) |from| w.bind(v, w.m.value(from));
                },
                else => {},
            }
            try w.write(row.result, &row.op);
        }
        try w.end(basic.term.?, &.{});
    }
    return try w.finish();
}

fn keepSlot(p: Copies, ptr: G.Value) bool {
    const slot = p.ix.slot_root[n(ptr)];
    return slot == none or p.keep[slot];
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
