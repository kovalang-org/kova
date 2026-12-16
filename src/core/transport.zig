//! Small values in registers (src/design/core-lowering.md): in an unsanitized
//! release image, the homes a private prototype's plan names travel as lanes.
//! Translation writes homes; this rewrite, run once on each translated body
//! before any pass, turns a transported entry's destination and argument
//! homes into slots of its own and each call of a transported entry into
//! lane loads before it and lane stores after it.
const std = @import("std");
const G = @import("graph.zig");
const V = @import("values.zig");
const F = @import("../checked.zig").facts;
const declAt = @import("../checked.zig").declAt;
const Rebuild = @import("opt/rebuild.zig");
const A = std.mem.Allocator;

const max_payload = 16;

/// How a value of `ty` travels when its layout is a home: its scalar leaves,
/// or null where it stays in its home. Leaves of a sum's arms that share
/// bytes must agree on their offsets and widths: there one lane carries
/// either arm's.
pub fn leaves(types: V.Types, ty: F.ValueTypeId) ?G.Leaves {
    const extent = switch (V.layout(types, ty) orelse return null) {
        .object => |x| x,
        else => return null,
    };
    if (extent.size == 0) return null;
    const payload = switch (F.layout(types, ty)) {
        .optional => |o| if (o.niche == .none) V.sumTagOffset(extent) else extent.size,
        .result => V.sumTagOffset(extent),
        .object => |t| if (declAt(types, t.namedIndex() orelse return null).variants != null) V.sumTagOffset(extent) else extent.size,
        else => extent.size,
    };
    if (payload > max_payload) return null;
    var out: G.Leaves = .{ .size = extent.size, .alignment = extent.alignment };
    var list: List = .{};
    if (!collect(types, ty, 0, &list)) return null;
    if (list.len > G.Leaves.max) return null;
    for (list.items[0..list.len]) |leaf| {
        out.parts[out.len] = leaf;
        out.len += 1;
    }
    return out;
}

const List = struct {
    items: [8]G.Leaves.Leaf = undefined,
    len: u8 = 0,

    fn add(l: *List, offset: u32, ty: G.Ty) bool {
        if (l.len == l.items.len) return false;
        l.items[l.len] = .{ .offset = offset, .ty = ty };
        l.len += 1;
        return true;
    }

    /// Another arm's leaves over the same bytes: equal places, or apart.
    fn merge(l: *List, arm: *const List) bool {
        outer: for (arm.items[0..arm.len]) |x| {
            for (l.items[0..l.len]) |*y| {
                const xe = x.offset + x.ty.bytes();
                const ye = y.offset + y.ty.bytes();
                if (xe <= y.offset or ye <= x.offset) continue;
                if (x.offset != y.offset or x.ty.bytes() != y.ty.bytes()) return false;
                if (!std.meta.eql(x.ty, y.ty)) y.ty = unsigned(x.ty.bytes());
                continue :outer;
            }
            if (!l.add(x.offset, x.ty)) return false;
        }
        return true;
    }

    fn sort(l: *List) void {
        std.mem.sort(G.Leaves.Leaf, l.items[0..l.len], {}, struct {
            fn less(_: void, a: G.Leaves.Leaf, b: G.Leaves.Leaf) bool {
                return a.offset < b.offset;
            }
        }.less);
    }
};

fn collect(types: V.Types, ty: F.ValueTypeId, base: u32, out: *List) bool {
    const l = V.layout(types, ty) orelse return false;
    switch (l) {
        .unit => return true,
        .lane => |t| return out.add(base, t),
        .address, .nullable_address => return out.add(base, .ptr),
        .array, .callback => return false,
        .object => |extent| {
            // A sum's tag sits in its last alignment unit.
            const tag = base + extent.size -| extent.alignment;
            switch (F.layout(types, ty)) {
                .slice => return out.add(base, .ptr) and out.add(base + 8, G.word),
                .interface => return out.add(base, .ptr) and out.add(base + 8, .ptr),
                .raw_pointer, .function => return out.add(base, .ptr),
                .optional => |o| {
                    if (o.niche != .none) return collect(types, o.payload, base, out);
                    var arm: List = .{};
                    if (!collect(types, o.payload, base, &arm) or !out.merge(&arm)) return false;
                    return out.add(tag, .bool_);
                },
                .result => |r| {
                    var ok: List = .{};
                    var err: List = .{};
                    if (!collect(types, r.ok, base, &ok) or !collect(types, r.err, base, &err)) return false;
                    if (!out.merge(&ok) or !out.merge(&err)) return false;
                    return out.add(tag, V.resultTagLane(types));
                },
                .object, .copy_view => |t| {
                    const d = declAt(types, t.namedIndex() orelse return false).*;
                    if (d.c_record != null or d.array != null) return false;
                    if (d.variants) |variants| {
                        for (variants, 0..) |variant, arm_index| {
                            var arm: List = .{};
                            for (variant.fields, 0..) |_, i| {
                                const m = V.variantField(types, ty, @intCast(arm_index), @intCast(i));
                                if (!member(types, ty, m, base, &arm)) return false;
                            }
                            if (!out.merge(&arm)) return false;
                        }
                        if (!out.add(tag, V.enum_tag)) return false;
                        out.sort();
                        return true;
                    }
                    var cursor: V.MemberCursor = .{};
                    for (d.fields) |f| if (!member(types, ty, cursor.next(types, f), base, out)) return false;
                    return true;
                },
                // Strings, C storage, vectors and item runs (whose
                // consumption the caller's cleanup follows) keep their homes.
                else => return false,
            }
        },
    }
}

fn member(types: V.Types, object: F.ValueTypeId, m: V.Member, base: u32, out: *List) bool {
    if (m.foreign) return false;
    if (m.indirect) return out.add(base + m.offset, .ptr);
    return collect(types, m.stored(types, object), base + m.offset, out);
}

fn unsigned(bytes: u32) G.Ty {
    return .{ .int = .{ .bits = @intCast(bytes * 8), .signed = false } };
}

fn at(g: *G.Graph, base: G.Value, offset: u32) !G.Value {
    if (offset == 0) return base;
    return g.emit(.ptr, .{ .ptr_add = .{ base, try g.emit(G.word, .{ .iconst = offset }) } });
}

fn loadLane(g: *G.Graph, base: G.Value, leaf: G.Leaves.Leaf) !G.Value {
    return g.emit(leaf.ty, .{ .load = .{ .pointer = try at(g, base, leaf.offset) } });
}

fn storeLane(g: *G.Graph, base: G.Value, leaf: G.Leaves.Leaf, value: G.Value) !void {
    try g.effect(.{ .store = .{ .pointer = try at(g, base, leaf.offset), .value = value } });
}

fn slotFor(g: *G.Graph, p: G.Leaves) !G.Value {
    const id = try g.addSlot(.{ .size = p.size, .alignment = p.alignment });
    return g.emit(.ptr, .{ .slot_addr = id });
}

/// The body with its own and its calls' transported homes as lanes, or null
/// when it has neither. `shapes`: each private entry's translated shape.
pub fn rewrite(a: A, old: *const G.Graph, shapes: []const G.Shape) A.Error!?G.Graph {
    const t = old.shape.transport orelse return if (callsTransported(old, shapes)) try calls(a, old, shapes) else null;
    const shape = try t.physical(a, old.shape);
    var w: Rebuild.Writer = .{ .g = try G.Graph.init(a, shape), .old = old, .m = try Rebuild.Map.init(a, old) };
    const g = &w.g;
    g.sanitize = old.sanitize;
    g.trace = old.trace;
    g.checks = old.checks;
    g.compact_copies = old.compact_copies;
    g.snapshot_copies = old.snapshot_copies;
    g.layout_types = old.layout_types;
    try g.slots.appendSlice(a, old.slots.items);
    // The inputs: lanes stored into a home of the body's own.
    var result_home: ?G.Value = null;
    var homes: std.ArrayList(G.Value) = .empty;
    var next: u32 = 0;
    for (t.params, 0..) |home, i| {
        if (i == 0 and t.result != null) {
            result_home = try slotFor(g, t.result.?);
            w.m.values[i] = result_home.?;
            continue;
        }
        const p = home orelse {
            w.m.values[i] = @fromBackingInt(next);
            next += 1;
            continue;
        };
        const base = try slotFor(g, p);
        for (p.lanes()) |part| {
            try storeLane(g, base, part, @fromBackingInt(next));
            next += 1;
        }
        w.m.values[i] = base;
        try homes.append(a, @fromBackingInt(@intCast(i)));
    }
    std.debug.assert(next == shape.params.len);
    if (!old.shape.foreign) w.m.values[old.shape.params.len] = @fromBackingInt(@intCast(shape.params.len));
    for (old.input_homes.items) |h| {
        if (std.mem.indexOfScalar(G.Value, homes.items, h.address) != null) continue;
        var kept = h;
        kept.address = w.m.value(h.address);
        try g.input_homes.append(a, kept);
    }
    const terms = try a.alloc(?G.Term, old.blocks.items.len);
    for (terms, old.blocks.items) |*term, b| term.* = b.term;
    const lay = try Rebuild.layout(a, terms, false);
    for (lay.rpo) |b| try w.addBlock(b, &.{});
    for (lay.rpo) |b| {
        if (b != .entry) g.begin(w.m.block(b));
        const basic = old.basic(b);
        for (old.insts.items[basic.start..][0..basic.count]) |*inst| {
            if (inst.op == .call) {
                const callee = shapes[@backingInt(inst.op.call.callee)];
                if (callee.transport) |plan| {
                    const args = try a.alloc(G.Value, inst.op.call.args.len);
                    for (args, inst.op.call.args) |*to, from| to.* = w.m.value(from);
                    if (try call(g, inst, args, plan, callee, null)) |r| w.bind(inst.result.?, r);
                    continue;
                }
            }
            try w.write(inst.result, &inst.op);
        }
        const term = basic.term.?;
        if (term == .ret and t.result != null) {
            const p = t.result.?;
            std.debug.assert(term.ret == null);
            const lanes = try a.alloc(G.Value, p.len);
            for (lanes, p.lanes()) |*lane, leaf| lane.* = try loadLane(g, result_home.?, leaf);
            g.end(if (lanes.len == 1) .{ .ret = lanes[0] } else .{ .ret_lanes = lanes });
        } else try w.end(term, &.{});
    }
    return try w.finish();
}

fn callsTransported(g: *const G.Graph, shapes: []const G.Shape) bool {
    for (g.insts.items) |inst| if (inst.op == .call) {
        if (shapes[@backingInt(inst.op.call.callee)].transport != null) return true;
    };
    return false;
}

/// A body that only calls transported entries: the same values, each
/// such call's lanes loaded and stored around it, every other row copied.
fn calls(a: A, old: *const G.Graph, shapes: []const G.Shape) A.Error!G.Graph {
    var g = old.*;
    g.a = a;
    g.reused_rows = false;
    g.types = .empty;
    try g.types.appendSlice(a, old.types.items);
    g.insts = .empty;
    try g.insts.ensureTotalCapacity(a, old.insts.items.len + old.insts.items.len / 4);
    g.blocks = .empty;
    try g.blocks.appendSlice(a, old.blocks.items);
    g.current = null;
    for (old.blocks.items, 0..) |basic, b| {
        g.blocks.items[b].start = @intCast(g.insts.items.len);
        if (basic.term == null) continue;
        g.current = @fromBackingInt(@intCast(b));
        for (old.insts.items[basic.start..][0..basic.count]) |*inst| {
            if (inst.op == .call) if (shapes[@backingInt(inst.op.call.callee)].transport) |t| {
                // A call's scalar result keeps its value.
                _ = try call(&g, inst, inst.op.call.args, t, shapes[@backingInt(inst.op.call.callee)], inst.result);
                continue;
            };
            try g.insts.append(a, inst.*);
        }
        g.blocks.items[b].count = @intCast(g.insts.items.len - g.blocks.items[b].start);
        g.current = null;
    }
    return g;
}

/// A transported call of `args` (output IDs): the lanes loaded from the
/// homes, the call, its result lanes stored into its destination. Its
/// scalar result, where the callee has one: `keep`, or a new value.
fn call(g: *G.Graph, inst: *const G.Inst, args_in: []const G.Value, t: *const G.Transport, logical: G.Shape, keep: ?G.Value) A.Error!?G.Value {
    const c = inst.op.call;
    var args: std.ArrayList(G.Value) = .empty;
    var dest: ?G.Value = null;
    for (args_in, t.params, 0..) |v, home, i| {
        if (i == 0 and t.result != null) {
            dest = v;
            continue;
        }
        const p = home orelse {
            try args.append(g.a, v);
            continue;
        };
        for (p.lanes()) |part| try args.append(g.a, try loadLane(g, v, part));
    }
    const op: G.Op = .{ .call = .{ .callee = c.callee, .args = args.items, .site = c.site } };
    if (t.result) |p| {
        std.debug.assert(inst.result == null);
        const first = try g.emit(p.parts[0].ty, op);
        for (p.lanes(), 0..) |leaf, i| {
            const lane = if (i == 0) first else try g.emit(leaf.ty, .{ .call_lane = .{ .call = first, .index = @intCast(i) } });
            try storeLane(g, dest.?, leaf, lane);
        }
    } else if (inst.result != null) {
        if (keep) |r| {
            try g.insts.append(g.a, .{ .result = r, .op = op });
            return r;
        }
        return try g.emit(logical.result.?, op);
    } else try g.effect(op);
    return null;
}
