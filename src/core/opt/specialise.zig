//! Release copies for known callback or continuation code, never for context.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const R = @import("rebuild.zig");
const A = std.mem.Allocator;

pub const scope = "core specialisation";
pub const Key = struct { callee: G.Entry, lane: G.Value, code: G.Code };
pub const Counts = struct { redirected: usize = 0 };

pub const Copies = struct {
    pub const image_cap = 128;
    pub const callee_cap = 8;

    items: [image_cap]Key = undefined,
    len: usize = 0,
    refused: usize = 0,

    /// Return a stable ordinal, including after admission has hit either cap.
    pub fn claim(c: *Copies, key: Key) ?usize {
        var count: usize = 0;
        for (c.items[0..c.len], 0..) |k, i| {
            if (k.callee != key.callee) continue;
            if (k.lane == key.lane and std.meta.eql(k.code, key.code)) return i;
            count += 1;
        }
        const next = c.len;
        if (next == image_cap or count == callee_cap) {
            c.refused += 1;
            return null;
        }
        c.items[next] = key;
        c.len += 1;
        return next;
    }
};

/// Count policy-approved uses and compare with the exhaustive use counts:
/// a load/store, edge argument, receipt, return, or even an extra use as
/// context is not a code use. The checked ABI identifies forwarding lanes.
pub fn eligible(a: A, storage: A, ix: *Ix.Index, lanes: []const G.Value, resolver: anytype) A.Error![]const G.Value {
    if (lanes.len == 0) return &.{};
    try ix.analyse(a);
    const approved = try a.alloc(u32, ix.g.shape.params.len);
    @memset(approved, 0);
    for (ix.rpo) |b| {
        const block = ix.g.basic(b);
        for (ix.g.insts.items[block.start..][0..block.count]) |inst| switch (inst.op) {
            .call_indirect => |c| if (!c.shape.foreign and n(c.code) < approved.len) {
                approved[n(c.code)] += 1;
            },
            .call => |c| for (resolver.codeParams(c.callee)) |lane| {
                const v = n(c.args[n(lane)]);
                if (v < approved.len) approved[v] += 1;
            },
            else => {},
        };
    }
    var out: std.ArrayList(G.Value) = .empty;
    for (lanes) |lane| {
        const count = approved[n(lane)];
        if (count != 0 and count == ix.uses[n(lane)]) try out.append(storage, lane);
    }
    return out.items;
}

pub fn at(ix: *const Ix.Index, v: G.Value) ?G.Code {
    return G.Code.of((ix.op(v) orelse return null).*);
}

pub fn run(a: A, ix: *Ix.Index, resolver: anytype, counts: *Counts) !?G.Graph {
    const g = ix.g;
    if (g.trace != .none or g.shape.foreign or g.sanitize != .none) return null;
    const known: ?Key = try resolver.prepare(a, ix);
    const Edit = struct { inst: usize, callee: G.Entry };
    var edits: std.ArrayList(Edit) = .empty;
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count], basic.start..) |inst, pos| {
            if (inst.op != .call) continue;
            const c = inst.op.call;
            if (known) |k| {
                // Prefer the current key over another constant at this call
                // so recursive forwarding cannot toggle between copies.
                if (c.callee == k.callee and std.meta.eql(codeAt(ix, known, c.args[n(k.lane)]), @as(?G.Code, k.code))) {
                    const self = (try resolver.specialise(k)).?;
                    try edits.append(a, .{ .inst = pos, .callee = self });
                    continue;
                }
            }
            for (resolver.codeParams(c.callee)) |lane| {
                const code = codeAt(ix, known, c.args[n(lane)]) orelse continue;
                const copy = (try resolver.specialise(.{ .callee = c.callee, .lane = lane, .code = code })) orelse continue;
                try edits.append(a, .{ .inst = pos, .callee = copy });
                break;
            }
        }
    }
    if (edits.items.len == 0 and known == null) return null;
    counts.redirected += edits.items.len;
    var w = try R.Writer.init(a, g, ix.rpo.len, null);
    for (ix.rpo) |b| try w.addBlock(b, &.{});
    if (known) |k| w.bind(k.lane, try w.g.emit(.ptr, k.code.address()));
    var pending = edits.items;
    for (ix.rpo) |b| {
        if (b != .entry) w.g.begin(w.m.block(b));
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count], basic.start..) |*inst, pos| {
            if (pending.len != 0 and pending[0].inst == pos) {
                var op = inst.op;
                op.call.callee = pending[0].callee;
                pending = pending[1..];
                try w.write(inst.result, &op);
            } else try w.write(inst.result, &inst.op);
        }
        try w.end(basic.term.?, .{ &.{}, &.{} });
    }
    return try w.finish();
}

fn codeAt(ix: *const Ix.Index, known: ?Key, v: G.Value) ?G.Code {
    if (known) |k| if (k.lane == v) return k.code;
    return at(ix, v);
}

fn n(v: G.Value) u32 {
    return @backingInt(v);
}
