//! A partial drop walks only the tracked paths. Intact subtrees use the
//! ordinary cleanup dispatcher, including its non-recursive runtime work list.
const declAt = @import("../checked.zig").declAt;
const std = @import("std");
const F = @import("../checked.zig").facts;
const G = @import("graph.zig");
const V = @import("values.zig");
const Part = @import("../checked.zig").Part;
const Error = std.mem.Allocator.Error;

pub const Key = struct { body: *const F.Body, root: F.PlaceId, site: F.OccId = .root };
pub const Path = struct { steps: []const Part, ordinal: u32 };

pub const Tree = struct {
    ty: F.ValueTypeId,
    shape: union(enum) {
        intact,
        optional: *const Tree,
        result: struct { ok: *const Tree, err: F.ValueTypeId },
        fields: []const Field,
        variants: []const []const Field,
    },
    const Field = struct { member: V.Member, subtree: *const Tree, flag: ?u32 };

    pub fn plan(p: anytype, ty: F.ValueTypeId, paths: []const Path) Error!?*const Tree {
        const types = p.module.typeDecls();
        // A split node needs realized member offsets or a sum tag. Check its
        // layout before walking fields, including on each descent into a box.
        if (paths.len != 0 and V.layout(types, ty) == null) return null;
        const tree = try p.a.create(Tree);
        tree.* = .{ .ty = ty, .shape = if (paths.len == 0) blk: {
            if (!try p.requireDrop(ty)) return null;
            break :blk .intact;
        } else switch (F.layout(types, ty)) {
            .optional => |opt| .{ .optional = try plan(p, opt.payload, paths) orelse return null },
            .result => |r| blk: {
                if (!try p.requireDrop(r.err)) return null;
                break :blk .{ .result = .{ .ok = try plan(p, r.ok, paths) orelse return null, .err = r.err } };
            },
            .object => |source| blk: {
                const d = declAt(types, source.namedIndex().?).*;
                if (d.drops or d.drop_storage != .none or d.array != null or V.list(types, ty) != null) return null;
                if (d.variants) |variants| {
                    const arms = try p.a.alloc([]const Field, variants.len);
                    for (variants, arms, 0..) |arm, *fields, i|
                        fields.* = try planFields(p, ty, @intCast(i), arm.fields.len, paths) orelse return null;
                    break :blk .{ .variants = arms };
                }
                break :blk .{ .fields = try planFields(p, ty, null, d.fields.len, paths) orelse return null };
            },
            else => return null,
        } };
        return tree;
    }

    fn planFields(p: anytype, ty: F.ValueTypeId, arm: ?u32, n: usize, paths: []const Path) Error!?[]const Field {
        var tree: std.ArrayList(Field) = .empty;
        for (0..n) |i| {
            const member = if (arm) |a| V.variantField(p.module.typeDecls(), ty, a, @intCast(i)) else V.field(p.module.typeDecls(), ty, @intCast(i));
            const child: F.ValueTypeId = .{ .source = member.source };
            if (!member.indirect and !child.needsDrop(p.module.typeDecls())) continue;
            var exact: ?u32 = null;
            var descendants: std.ArrayList(Path) = .empty;
            for (paths) |path| {
                if (!path.steps[0].eql(.{ .variant = arm, .field = @intCast(i) })) continue;
                if (path.steps.len == 1) exact = path.ordinal else try descendants.append(p.a, .{ .steps = path.steps[1..], .ordinal = path.ordinal });
            }
            try tree.append(p.a, .{ .member = member, .subtree = try plan(p, child, descendants.items) orelse return null, .flag = exact });
        }
        return tree.items;
    }

    pub fn emit(tree: Tree, p: anytype, g: *G.Graph, addr: G.Value, flags: []const G.Value) Error!void {
        const types = p.module.typeDecls();
        switch (tree.shape) {
            .intact => try p.drop(g, tree.ty, addr),
            .fields => |fields| try emitFields(fields, p, g, addr, flags),
            .optional => |payload| {
                const cond = try V.present(g, types, .{ .type = tree.ty, .repr = .{ .object = .{ .address = addr } } });
                const live = try g.block();
                const done = try g.block();
                g.end(.{ .branch = .{ .cond = cond, .yes = live, .no = done } });
                g.begin(live);
                try payload.emit(p, g, addr, flags);
                g.end(.{ .jump = .{ .to = done } });
                g.begin(done);
            },
            .result => |r| {
                const cond = try V.read(g, .bool_, try V.sumTag(g, types, tree.ty, addr));
                const bad = try g.block();
                const good = try g.block();
                const done = try g.block();
                g.end(.{ .branch = .{ .cond = cond, .yes = bad, .no = good } });
                g.begin(bad);
                try p.drop(g, r.err, addr);
                g.end(.{ .jump = .{ .to = done } });
                g.begin(good);
                try r.ok.emit(p, g, addr, flags);
                g.end(.{ .jump = .{ .to = done } });
                g.begin(done);
            },
            .variants => |arms| {
                const tag = try V.read(g, V.enum_tag, try V.sumTag(g, types, tree.ty, addr));
                const done = try g.block();
                for (arms, 0..) |fields, i| {
                    if (fields.len == 0) continue;
                    const hit = try g.block();
                    const next = try g.block();
                    const cond = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ tag, try g.emit(V.enum_tag, .{ .iconst = i }) } } });
                    g.end(.{ .branch = .{ .cond = cond, .yes = hit, .no = next } });
                    g.begin(hit);
                    try emitFields(fields, p, g, addr, flags);
                    g.end(.{ .jump = .{ .to = done } });
                    g.begin(next);
                }
                g.end(.{ .jump = .{ .to = done } });
                g.begin(done);
            },
        }
    }

    fn emitFields(fields: []const Field, p: anytype, g: *G.Graph, addr: G.Value, flags: []const G.Value) Error!void {
        for (fields) |f| {
            // A dead box must not be followed, even to find a live descendant.
            const done: ?G.Block = if (f.flag) |flag| try whenLive(g, flags[flag]) else null;
            const child = try f.member.address(g, addr);
            try f.subtree.emit(p, g, child, flags);
            if (f.member.indirect) try V.free(g, child);
            if (done) |end| finish(g, end);
        }
    }
};

pub fn whenLive(g: *G.Graph, flag: G.Value) Error!G.Block {
    const yes = try g.block();
    const done = try g.block();
    g.end(.{ .branch = .{ .cond = try V.read(g, .bool_, flag), .yes = yes, .no = done } });
    g.begin(yes);
    return done;
}

pub fn finish(g: *G.Graph, done: G.Block) void {
    g.end(.{ .jump = .{ .to = done } });
    g.begin(done);
}
