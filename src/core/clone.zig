//! Clone recipes borrow an evaluated value and initialize a distinct owner.
//! No partial owner escapes a recipe: only a fatal fault can leave it early.
const std = @import("std");
const F = @import("../facts.zig");
const G = @import("graph.zig");
const V = @import("values.zig");
const Walk = @import("walk.zig");
const E = std.mem.Allocator.Error;

pub const shape: G.Shape = .{ .params = &.{ .ptr, .ptr }, .result = null };

pub const Op = union(enum) {
    copy: V.Extent,
    text,
    written: struct { entry: G.Entry, formal: F.ValueTypeId },
    generated: usize,

    pub fn admits(op: Op, types: V.Types, dest: F.ValueTypeId, source: F.ValueTypeId, semantic_home: bool) bool {
        return if (op == .written) V.readArgumentCovered(types, op.written.formal, source, semantic_home) else V.installs(types, dest, source);
    }

    pub fn apply(op: Op, g: *G.Graph, types: V.Types, base: usize, dest: F.ValueTypeId, out: G.Value, in: V.KeyInput, loc: ?G.Site, site: G.Value) E!void {
        switch (op) {
            .written => |w| try call(g, w.entry, out, try V.readArgument(g, types, w.formal, in.value, in.semantic_home), loc),
            .copy => try V.install(g, types, dest, out, in.value),
            .text, .generated => try op.fromStorage(g, types, base, dest, out, try V.keyStorage(g, types, dest, in.value), loc, site),
        }
    }

    fn fromStorage(op: Op, g: *G.Graph, types: V.Types, base: usize, ty: F.ValueTypeId, out: G.Value, source: G.Value, loc: ?G.Site, site: G.Value) E!void {
        switch (op) {
            .copy => |extent| try V.copyBytes(g, out, source, extent),
            .text => try g.effect(.{ .runtime_call = .{ .callee = .clone_string, .args = try g.a.dupe(G.Value, &.{ out, source, site }) } }),
            .generated => |index| try call(g, @fromBackingInt(@intCast(base + index)), out, source, loc),
            .written => |w| {
                const v = try V.readStored(g, types, .{ .type = w.formal }, ty, source);
                const layout = V.layout(types, ty).?;
                const returned = try V.reserve(g, layout);
                try call(g, w.entry, returned, try V.readArgument(g, types, w.formal, v, false), loc);
                try V.copyBytes(g, out, returned, layout.bytes());
            },
        }
    }
};

pub const Member = struct { field: V.Member, op: Op, extent: V.Extent };
pub const Body = struct {
    stored: F.ValueTypeId,
    structure: union(enum) {
        fields: []const Member,
        variants: []const []const Member,
        optional: Op,
        result: struct { ok: Op, err: Op },
        array: struct { count: u32, stride: u32, item: F.ValueTypeId, op: Op },
        /// An owning List: a buffer of exactly its count, items cloned in
        /// order. `std_frames` is the hidden std calls an item's clone runs
        /// under in development, as `List.clone` calls `Slice.clone`.
        list: struct { header: Header, stride: u32, item: F.ValueTypeId, op: Op, std_frames: u32 = 0 },
    },

    /// Offsets of a List's words.
    pub const Header = struct { items: u32, count: u32, capacity: u32, gap: u32 };

    pub fn emit(body: Body, a: std.mem.Allocator, types: V.Types, base: usize, trace: bool) E!G.Graph {
        var g = try G.Graph.init(a, shape);
        try body.emitInto(.{ .g = &g, .types = types, .base = base, .out = @fromBackingInt(0), .source = @fromBackingInt(1), .site = @fromBackingInt(2), .trace = trace });
        return g;
    }

    /// The generated recipes this one applies, in any order.
    pub fn children(body: Body, a: std.mem.Allocator) E![]const u32 {
        var out: std.ArrayList(u32) = .empty;
        switch (body.structure) {
            .fields => |members| for (members) |m| try generatedChild(a, &out, m.op),
            .variants => |arms| for (arms) |members| for (members) |m| try generatedChild(a, &out, m.op),
            .optional => |op| try generatedChild(a, &out, op),
            .result => |ops| {
                try generatedChild(a, &out, ops.ok);
                try generatedChild(a, &out, ops.err);
            },
            .array => |run| try generatedChild(a, &out, run.op),
            .list => |run| try generatedChild(a, &out, run.op),
        }
        return out.items;
    }

    /// The clone runner for recursive recipes; `recipes[i].body` is recipe i's.
    pub fn runner(a: std.mem.Allocator, types: V.Types, base: usize, book: *const Walk.Book, recipes: anytype, sanitize: G.Sanitizer, trace: bool) E!G.Graph {
        const Visitor = struct {
            types: V.Types,
            base: usize,
            recipes: @TypeOf(recipes),
            trace: bool,

            pub fn visit(w: @This(), v: *Walk.Visit, id: u32) E!void {
                const r = v.runner;
                try w.recipes[id].body.?.emitInto(.{ .g = r.g, .types = w.types, .base = w.base, .out = r.a, .source = r.b, .site = r.site, .walk = v, .trace = w.trace });
            }
        };
        return Walk.runnerGraph(a, .clone, shape, book, sanitize, trace, Visitor{ .types = types, .base = base, .recipes = recipes, .trace = trace });
    }

    /// In a walk, a recursive member ends the visit: its box (if any) is
    /// allocated and installed first, and the walk fills it before resuming.
    fn emitInto(body: Body, r: Copy) E!void {
        const g = r.g;
        const types = r.types;
        switch (body.structure) {
            .fields => |members| try r.fields(members),
            .variants => |arms| {
                const tag = try V.read(g, V.enum_tag, try V.sumTag(g, types, body.stored, r.source));
                try V.write(g, try V.sumTag(g, types, body.stored, r.out), tag);
                for (arms, 0..) |members, i| {
                    const next = if (i + 1 < arms.len) try g.block() else null;
                    if (next) |no| {
                        const yes = try g.block();
                        const is_arm = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ tag, try g.emit(V.enum_tag, .{ .iconst = i }) } } });
                        g.end(.{ .branch = .{ .cond = is_arm, .yes = yes, .no = no } });
                        g.begin(yes);
                    }
                    try r.fields(members);
                    if (next) |no| {
                        r.finish();
                        g.begin(no);
                    }
                }
            },
            .optional => |op| {
                const o = F.layout(types, body.stored).optional;
                const has = try V.storedPresent(g, types, body.stored, r.source);
                const yes = try g.block();
                const no = try g.block();
                g.end(.{ .branch = .{ .cond = has, .yes = yes, .no = no } });
                g.begin(yes);
                // The flag first: a walked payload ends this visit.
                if (o.niche == .none) try V.write(g, try V.itemAddress(g, r.out, V.layout(types, o.payload).?.bytes().size), has);
                try r.init(op, o.payload, r.out, r.source, 0);
                r.finish();
                g.begin(no);
                try V.zeroBytes(g, r.out, V.layout(types, body.stored).?.bytes());
            },
            .result => |arms| {
                const layout = F.layout(types, body.stored).result;
                const tag = try V.read(g, .bool_, try V.sumTag(g, types, body.stored, r.source));
                const lane = V.resultTagLane(types);
                const stored = if (lane == .bool_) tag else try V.read(g, lane, try V.sumTag(g, types, body.stored, r.source));
                try V.write(g, try V.sumTag(g, types, body.stored, r.out), stored);
                const err = try g.block();
                const ok = try g.block();
                g.end(.{ .branch = .{ .cond = tag, .yes = err, .no = ok } });
                g.begin(err);
                try r.init(arms.err, layout.err, r.out, r.source, 0);
                r.finish();
                g.begin(ok);
                try r.init(arms.ok, layout.ok, r.out, r.source, 0);
            },
            .array => |run| {
                if (r.walk) |v| if (run.op == .generated and v.walks(@intCast(run.op.generated))) {
                    // The frame keeps the cursor: one item per visit, then the rest.
                    const i = v.runner.item;
                    const more = try g.block();
                    g.end(.{ .branch = .{ .cond = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, try g.emit(G.word, .{ .iconst = run.count }) } } }), .yes = more, .no = v.runner.head } });
                    g.begin(more);
                    const offset = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ i, try g.emit(G.word, .{ .iconst = run.stride }) } } });
                    const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, try g.emit(G.word, .{ .iconst = 1 }) } } });
                    return v.item(@intCast(run.op.generated), try g.emit(.ptr, .{ .ptr_add = .{ r.out, offset } }), try g.emit(.ptr, .{ .ptr_add = .{ r.source, offset } }), next);
                };
                const loop = try V.RunLoop.begin(g, try g.emit(G.word, .{ .iconst = run.count }));
                const offset = try loop.offset(g, run.stride);
                try r.init(run.op, run.item, try g.emit(.ptr, .{ .ptr_add = .{ r.out, offset } }), try g.emit(.ptr, .{ .ptr_add = .{ r.source, offset } }), 0);
                try loop.finish(g);
            },
            .list => |run| {
                const h = run.header;
                const from = try V.read(g, .ptr, try V.itemAddress(g, r.source, h.items));
                if (r.walk) |v| if (run.op == .generated and v.walks(@intCast(run.op.generated))) {
                    try v.run(run.std_frames);
                    // The header on the first visit; then one item per visit.
                    const i = v.runner.item;
                    const first = try g.block();
                    const items = try g.block();
                    g.end(.{ .branch = .{ .cond = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ i, try g.emit(G.word, .{ .iconst = 0 }) } } }), .yes = first, .no = items } });
                    g.begin(first);
                    try r.header(h, run.item, false);
                    g.end(.{ .jump = .{ .to = items } });
                    g.begin(items);
                    const count = try V.read(g, G.word, try V.itemAddress(g, r.out, h.count));
                    const more = try g.block();
                    g.end(.{ .branch = .{ .cond = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, count } } }), .yes = more, .no = v.runner.head } });
                    g.begin(more);
                    const to = try V.read(g, .ptr, try V.itemAddress(g, r.out, h.items));
                    const offset = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ i, try g.emit(G.word, .{ .iconst = run.stride }) } } });
                    const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, try g.emit(G.word, .{ .iconst = 1 }) } } });
                    return v.item(@intCast(run.op.generated), try g.emit(.ptr, .{ .ptr_add = .{ to, offset } }), try g.emit(.ptr, .{ .ptr_add = .{ from, offset } }), next);
                };
                // Plain items are copied whole with the buffer.
                try r.header(h, run.item, run.op == .copy);
                if (run.op != .copy) {
                    const to = try V.read(g, .ptr, try V.itemAddress(g, r.out, h.items));
                    const loop = try V.RunLoop.begin(g, try V.read(g, G.word, try V.itemAddress(g, r.out, h.count)));
                    const offset = try loop.offset(g, run.stride);
                    try r.init(run.op, run.item, try g.emit(.ptr, .{ .ptr_add = .{ to, offset } }), try g.emit(.ptr, .{ .ptr_add = .{ from, offset } }), if (r.trace) run.std_frames else 0);
                    try loop.finish(g);
                }
            },
        }
        r.finish();
    }
};

fn generatedChild(a: std.mem.Allocator, out: *std.ArrayList(u32), op: Op) E!void {
    if (op == .generated) try out.append(a, @intCast(op.generated));
}

const Copy = struct {
    g: *G.Graph,
    types: V.Types,
    base: usize,
    out: G.Value,
    source: G.Value,
    site: G.Value,
    walk: ?*Walk.Visit = null,
    /// Development: count hidden std frames.
    trace: bool = false,

    /// `own` is the hidden std calls of the run whose item this is.
    fn init(r: Copy, op: Op, ty: F.ValueTypeId, dest: G.Value, source: G.Value, own: u32) E!void {
        if (r.walk) |v| if (op == .generated and v.walks(@intCast(op.generated))) return v.descend(@intCast(op.generated), dest, source);
        // Only a call can reach a written hook.
        const link = if (op == .written or op == .generated) try Walk.linkStd(r.g, r.walk, own) else null;
        try op.fromStorage(r.g, r.types, r.base, ty, dest, source, null, r.site);
        try Walk.unlinkStd(r.g, link);
    }

    /// A List's header: no gap, a capacity of its count, and a buffer of
    /// that many items unless empty, as a new List holds. `copy` fills it
    /// with the source's bytes.
    fn header(r: Copy, h: Body.Header, item: F.ValueTypeId, copy: bool) E!void {
        const g = r.g;
        const extent = V.layout(r.types, item).?.bytes();
        const count = try V.read(g, G.word, try V.itemAddress(g, r.source, h.count));
        try V.write(g, try V.itemAddress(g, r.out, h.count), count);
        try V.write(g, try V.itemAddress(g, r.out, h.capacity), count);
        try V.write(g, try V.itemAddress(g, r.out, h.gap), try g.emit(G.word, .{ .iconst = 0 }));
        const items = try V.itemAddress(g, r.out, h.items);
        try V.write(g, items, try g.emit(.ptr, .pnull));
        const some = try g.block();
        const done = try g.block();
        g.end(.{ .branch = .{ .cond = try g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ count, try g.emit(G.word, .{ .iconst = 0 }) } } }), .yes = some, .no = done } });
        g.begin(some);
        const buffer = try V.resize(g, try g.emit(.ptr, .pnull), count, extent, r.site);
        try V.write(g, items, buffer);
        if (copy) {
            const from = try V.read(g, .ptr, try V.itemAddress(g, r.source, h.items));
            const bytes = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ count, try g.emit(G.word, .{ .iconst = extent.size }) } } });
            try g.effect(.{ .runtime_call = .{ .callee = .memmove, .args = try g.a.dupe(G.Value, &.{ buffer, from, bytes }) } });
        }
        g.end(.{ .jump = .{ .to = done } });
        g.begin(done);
    }

    /// Ends the open block: the recipe returns, or the walk goes on.
    fn finish(r: Copy) void {
        if (r.g.current == null) return;
        r.g.end(if (r.walk) |v| .{ .jump = .{ .to = v.runner.head } } else .{ .ret = null });
    }

    fn fields(r: Copy, members: []const Member) E!void {
        for (members) |m| {
            const dest = try V.itemAddress(r.g, r.out, m.field.offset);
            const source = try m.field.address(r.g, r.source);
            const target = if (m.field.indirect) blk: {
                const p = try V.resize(r.g, try r.g.emit(.ptr, .pnull), try r.g.emit(G.word, .{ .iconst = 1 }), m.extent, r.site);
                try V.write(r.g, dest, p);
                break :blk p;
            } else dest;
            try r.init(m.op, .{ .source = m.field.source }, target, source, 0);
        }
    }
};

fn call(g: *G.Graph, entry: G.Entry, out: G.Value, source: G.Value, loc: ?G.Site) E!void {
    try g.effect(.{ .call = .{ .callee = entry, .args = try g.a.dupe(G.Value, &.{ out, source }), .site = loc } });
}
