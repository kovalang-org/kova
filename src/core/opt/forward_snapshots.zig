//! Forward a plain-data snapshot to a direct call without changing its ABI.
//! Prove the original bytes stay live and unchanged, and that the call only
//! reads that input and cannot observe or retain its address. A callee that
//! writes elsewhere may only receive a private frame slot.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Rebuild = @import("../rebuild.zig");
const CallAccess = @import("access.zig");
const A = std.mem.Allocator;
const none = Ix.unset;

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

/// The frame slots no call, store or terminator can hand out or write
/// through (`CallAccess.privateSlots`), each slot's address count, each
/// snapshot copy's position by its destination, and the callees such a copy
/// reaches built for their access summaries.
fn scanSlots(ix: *const Ix.Index, resolver: anytype, private: []bool, addresses: []u8, writes: []u32) !void {
    const g = ix.g;
    var uses: CallAccess.Uses = .{ .ix = ix, .private = private };
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count], basic.start..) |row, i| switch (row.op) {
            .slot_addr => |s| addresses[n(s)] +|= 1,
            .ptr_add => |args| if (ix.constant(args[1]) == null) uses.unknownUse(row.op),
            .load, .mem_fill => {},
            .mem_copy => |c| if (c.snapshot) {
                writes[n(c.dest)] = @intCast(i);
            },
            .store => |s| _ = uses.value(s.value),
            .call => |c| {
                // Forward before splicing takes away the call boundary. Build
                // a callee on demand only if an operand might be a snapshot.
                var access = resolver.access(c.callee);
                if (access.memory == .unknown and access.reads == 0) for (c.args) |arg| {
                    if (writes[n(arg)] == none) continue;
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
