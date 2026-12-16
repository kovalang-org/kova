//! A large callee's cheap entry paths. The slow edge calls the original
//! body, with the original arguments and site, and repeats the tests.
const std = @import("std");
const F = @import("../../checked.zig").facts;
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const V = @import("../values.zig");
const A = std.mem.Allocator;
const max_blocks = 8;
const max_ops = 8;
const max_scanned = 64;

pub fn build(a: A, ix: *const Ix.Index, callee: G.Entry, facts: *const F.Body, types: V.Types) A.Error!?G.Graph {
    const old = ix.g;
    if (old.shape.foreign or old.trace != .none or old.sanitize != .none or (old.shape.result orelse G.word) == .ptr) return null;
    const params = facts.template.signature.formals.len;
    if (old.shape.params.len != params or old.basic(.entry).term.? != .branch) return null;
    for (0..params) |i| {
        const ty = facts.binding(facts.formal(@intCast(i))).type;
        if (ty.mode == .callback or ty.mode == .item_run or ty.needsDrop(types)) return null;
        if ((V.layout(types, ty) orelse return null) == .nullable_address) return null;
    }
    var blocks: [max_blocks]G.Block = undefined;
    var needed: [max_ops]G.Value = undefined;
    var p: Prefix = .{ .ix = ix, .facts = facts, .types = types, .blocks = .initBuffer(&blocks), .needed = .initBuffer(&needed) };
    if (!p.add(.entry)) return null;
    var at: usize = 0;
    var slow = false;
    var cheap = false;
    while (at < p.blocks.items.len) : (at += 1) {
        const b = p.blocks.items[at];
        const term = old.basic(b).term.?;
        cheap = cheap or term == .ret;
        var short: [2]G.Block = undefined;
        for (term.successors(&short)) |to| {
            if (ix.rank[n(to)] <= ix.rank[n(b)]) return null;
            if (std.mem.indexOfScalar(G.Block, p.blocks.items, to) != null) continue;
            if (!p.add(to)) slow = true;
        }
    }
    if (!cheap or !slow) return null;
    for (p.blocks.items) |b| switch (old.basic(b).term.?) {
        .branch => |br| if (!p.need(br.cond, false)) return null,
        .ret => |ret| if (ret) |v| if (!p.need(v, false)) return null,
        .jump => {},
        else => unreachable,
    };
    return try p.emit(a, callee);
}

const Prefix = struct {
    ix: *const Ix.Index,
    facts: *const F.Body,
    types: V.Types,
    scanned: usize = 0,
    blocks: std.ArrayList(G.Block),
    needed: std.ArrayList(G.Value),
    mapped: [max_ops]G.Value = undefined,
    fallback: G.Block = undefined,

    fn root(p: *const Prefix, pointer: G.Value) ?struct { base: G.Value, offset: u64 } {
        var base = pointer;
        var offset: u64 = 0;
        for (0..max_ops) |_| {
            const op = p.ix.op(base) orelse break;
            if (op.* != .ptr_add) break;
            offset = std.math.add(u64, offset, p.ix.constant(op.ptr_add[1]) orelse return null) catch return null;
            base = op.ptr_add[0];
        } else return null;
        return .{ .base = base, .offset = offset };
    }

    fn formalRead(p: *const Prefix, pointer: G.Value, lane: G.Ty) bool {
        if (lane == .ptr) return false;
        const addr = p.root(pointer) orelse return false;
        if (n(addr.base) >= p.ix.g.shape.params.len) return false;
        const ty = p.facts.binding(p.facts.formal(n(addr.base))).type;
        const types = p.types;
        const layout = V.layout(types, ty) orelse return false;
        const extent = switch (layout) {
            .address => |inner| (V.layout(types, inner) orelse return false).bytes().size,
            .object, .array => layout.bytes().size,
            else => return false,
        };
        return addr.offset <= extent and lane.bytes() <= extent - addr.offset;
    }

    fn add(p: *Prefix, b: G.Block) bool {
        const g = p.ix.g;
        const basic = g.basic(b);
        if (p.blocks.items.len == max_blocks or basic.params.len != 0) return false;
        switch (basic.term.?) {
            .branch, .ret => {},
            .jump => |edge| if (edge.args.len != 0) return false,
            else => return false,
        }
        for (g.insts.items[basic.start..][0..basic.count]) |inst| {
            if (p.scanned == max_scanned) return false;
            p.scanned += 1;
            switch (inst.op) {
                .load => |l| if (!p.formalRead(l.pointer, g.ty(inst.result.?))) return false,
                .store => |s| {
                    const addr = p.root(s.pointer) orelse return false;
                    const op = p.ix.op(addr.base) orelse return false;
                    if (op.* != .slot_addr) return false;
                    const size = g.slots.items[n(op.slot_addr)].size;
                    if (addr.offset > size or g.ty(s.value).bytes() > size - addr.offset) return false;
                },
                .lifetime => {},
                else => if (!checkFree(inst.op)) return false,
            }
        }
        p.blocks.appendAssumeCapacity(b);
        return true;
    }

    fn need(p: *Prefix, v: G.Value, address: bool) bool {
        // The dependency cone uses addresses only as paths of formal reads,
        // never as data in the test or its return value.
        const pointer = p.ix.g.ty(v) == .ptr;
        if (pointer and !address) return false;
        if (n(v) < p.ix.g.shape.params.len or std.mem.indexOfScalar(G.Value, p.needed.items, v) != null) return true;
        const def = p.ix.def(v) orelse return false;
        const op = p.ix.op(v) orelse return false;
        if (std.mem.indexOfScalar(G.Block, p.blocks.items, def.block) == null or p.needed.items.len == max_ops or (pointer and op.* != .ptr_add)) return false;
        p.needed.appendAssumeCapacity(v);
        var visitor: Need = .{ .prefix = p, .address = op.* == .load or op.* == .ptr_add };
        _ = G.mapOp(op.*, &visitor, null) catch unreachable;
        return visitor.ok;
    }

    const Need = struct {
        prefix: *Prefix,
        address: bool,
        ok: bool = true,

        pub fn value(m: *Need, v: G.Value) G.Value {
            m.ok = m.ok and m.prefix.need(v, m.address);
            return v;
        }
        pub fn block(_: *Need, b: G.Block) G.Block {
            return b;
        }
    };

    pub fn value(p: *const Prefix, v: G.Value) G.Value {
        if (n(v) < p.ix.g.shape.params.len) return v;
        return p.mapped[std.mem.indexOfScalar(G.Value, p.needed.items, v).?];
    }
    pub fn block(p: *const Prefix, b: G.Block) G.Block {
        const i = std.mem.indexOfScalar(G.Block, p.blocks.items, b) orelse return p.fallback;
        return @fromBackingInt(@as(u32, @intCast(i)));
    }

    fn emit(p: *Prefix, a: A, callee: G.Entry) A.Error!G.Graph {
        const old = p.ix.g;
        std.mem.sortUnstable(G.Block, p.blocks.items, p.ix.rank, struct {
            fn less(rank: []const u32, l: G.Block, r: G.Block) bool {
                return rank[n(l)] < rank[n(r)];
            }
        }.less);
        var g = try G.Graph.init(a, old.shape);
        g.checks = old.checks;
        for (p.blocks.items[1..]) |_| _ = try g.block();
        p.fallback = try g.block();
        for (p.blocks.items) |b| {
            if (b != .entry) g.begin(p.block(b));
            const basic = old.basic(b);
            for (old.insts.items[basic.start..][0..basic.count]) |inst| {
                const v = inst.result orelse continue;
                const i = std.mem.indexOfScalar(G.Value, p.needed.items, v) orelse continue;
                p.mapped[i] = try g.emit(old.ty(v), try G.mapOp(inst.op, p, null));
            }
            g.end(try G.mapTerm(basic.term.?, p, a));
        }
        g.begin(p.fallback);
        const args = try a.alloc(G.Value, old.shape.params.len);
        for (args, 0..) |*arg, i| arg.* = @fromBackingInt(@as(u32, @intCast(i)));
        const call: G.Op = .{ .call = .{ .callee = callee, .args = args, .site = null } };
        if (old.shape.result) |ty| {
            g.end(.{ .ret = try g.emit(ty, call) });
        } else {
            try g.effect(call);
            g.end(.{ .ret = null });
        }
        return g;
    }
};

fn checkFree(op: G.Op) bool {
    return switch (op) {
        .iconst, .fconst, .pnull, .slot_addr, .ptr_add, .compare, .convert, .bitcast, .select => true,
        .numeric_convert => |c| c.checked_at == null,
        .arithmetic => |x| x.checked_at == null and x.overflow_at == null and switch (x.op) {
            .div, .rem, .shl, .shr => false,
            else => true,
        },
        else => false,
    };
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
