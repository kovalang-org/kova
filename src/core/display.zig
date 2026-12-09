//! Type-planned display bodies. A helper borrows the stored representation;
//! it never acquires an owner or hands the address of a copy back to source code.
const std = @import("std");
const F = @import("../facts.zig");
const G = @import("graph.zig");
const V = @import("values.zig");
const D = @import("descriptor.zig");
const Text = @import("text.zig");
const Walk = @import("walk.zig");
const Error = std.mem.Allocator.Error;

pub const Key = struct { ty: F.ValueTypeId, literal: bool };
pub const Index = std.AutoHashMapUnmanaged(Key, u32);
pub const shape: G.Shape = .{ .params = &.{ .ptr, .ptr }, .result = null };

pub const Step = union(enum) {
    scalar: Text.Recipe,
    name: []const u8,
    address: Key,
    optional: Key,
    result: struct { ok: Key, err: Key },
    record: Arm,
    variants: []const Arm,
    run: struct { layout: D.Layout, item: Item },
    custom: struct { callee: G.Entry, formal: F.ValueTypeId },
    /// An interface value: its table's display word for this form.
    dynamic: usize,

    const Arm = struct { name: []const u8, fields: []const Field };
    /// A mask lane holds all ones or zero and is written as a bool.
    const Item = union(enum) { none, key: Key, mask: G.Ty };
    const Field = struct { label: []const u8, member: V.Member, key: Key };

    pub fn plan(a: std.mem.Allocator, types: V.Types, key: Key, how: Text.Recipe) Error!?Step {
        const ty = key.ty;
        if (V.layout(types, ty) == null) return null;
        const storage = F.layout(types, ty);
        if (storage == .address) return .{ .address = .{ .ty = storage.address, .literal = key.literal } };
        switch (how) {
            .custom => unreachable, // the image planner resolves the checked hook signature
            .optional => |payload| return .{ .optional = .{ .ty = payload, .literal = Text.payloadStyle(types, payload, .{ .literal = key.literal }).literal } },
            .aggregate_literal => {},
            else => return .{ .scalar = how },
        }
        if (storage == .raw_pointer) return .{ .name = "*" };
        if (storage == .result) return .{ .result = .{
            .ok = .{ .ty = storage.result.ok, .literal = true },
            .err = .{ .ty = storage.result.err, .literal = true },
        } };
        if (storage == .unit) return .{ .name = "()" };
        if (storage == .lane and storage.lane == .vector) {
            // Lanes are contiguous and scalar-aligned, in source order.
            const vector = V.lanes(storage.lane.vector).?;
            const layout: D.Layout = .{ .item = .{ .source = storage.lane.vector.lane() }, .stride = vector.lane.bytes(), .backing = .{ .inline_array = vector.count } };
            const item: Item = if (storage.lane.vector.isMask()) .{ .mask = vector.lane } else .{ .key = .{ .ty = layout.item, .literal = true } };
            return .{ .run = .{ .layout = layout, .item = item } };
        }
        const decl = types[ty.source.namedIndex() orelse return null];
        if (decl.interface) |iface| return .{ .dynamic = tableWord(iface, key.literal) };
        if (storage == .callback) return null;
        if (decl.c_record != null or decl.mutex or decl.func != null) return .{ .name = decl.name };
        if (D.layout(types, ty)) |run| {
            if (run.backing == .inline_array and run.backing.inline_array == 0)
                return .{ .run = .{ .layout = run, .item = .none } };
            if (run.stride == null) return null;
            return .{ .run = .{ .layout = run, .item = .{ .key = .{ .ty = run.item, .literal = true } } } };
        }
        if (decl.variants) |variants| {
            const arms = try a.alloc(Arm, variants.len);
            for (arms, variants) |*out, variant| {
                const name = try std.fmt.allocPrint(a, "{s}.{s}", .{ decl.name, variant.name });
                out.* = try planArm(a, types, ty, name, variant.fields);
            }
            return .{ .variants = arms };
        }
        return .{ .record = try planArm(a, types, ty, decl.name, decl.fields) };
    }

    fn planArm(a: std.mem.Allocator, types: V.Types, ty: F.ValueTypeId, name: []const u8, members: anytype) Error!Arm {
        const fields = try a.alloc(Field, members.len);
        var offsets: V.MemberCursor = .{};
        for (fields, members, 0..) |*field, decl, i| {
            const member = offsets.next(types, decl);
            field.* = .{
                .label = try std.fmt.allocPrint(a, "{s} {s}: ", .{ if (i == 0) "" else ",", decl.name }),
                .member = member,
                .key = .{ .ty = member.stored(types, ty), .literal = true },
            };
        }
        return .{ .name = name, .fields = fields };
    }

    pub fn dependencies(step: Step, a: std.mem.Allocator) Error![]const Key {
        switch (step) {
            .address, .optional => |child| return a.dupe(Key, &.{child}),
            .result => |r| return a.dupe(Key, &.{ r.ok, r.err }),
            .run => |r| return if (r.item == .key) a.dupe(Key, &.{r.item.key}) else &.{},
            .record, .variants => {
                const arms = if (step == .record) &.{step.record} else step.variants;
                var count: usize = 0;
                for (arms) |arm| count += arm.fields.len;
                const keys = try a.alloc(Key, count);
                var i: usize = 0;
                for (arms) |arm| for (arm.fields) |field| {
                    keys[i] = field.key;
                    i += 1;
                };
                return keys;
            },
            else => return &.{},
        }
    }
};

/// A witness table holds the interface's slots, then its ancestors' tables,
/// then the implementing type's text and literal display entries.
pub fn tableWord(iface: anytype, literal: bool) usize {
    return iface.slots.len + iface.ancestors.len + @intFromBool(literal);
}

pub const Emitter = struct {
    types: V.Types,
    index: *const Index,
    base: usize,

    pub fn render(e: Emitter, g: *G.Graph, out: G.Value, value: V.Value, literal: bool, site: ?G.Site) Error!void {
        if (value.repr == .absent) return Text.append(g, out, "null");
        const layout = V.layout(e.types, value.type).?;
        const address = if (layout.isHome()) V.address(value) else blk: {
            const cell = try V.reserve(g, layout);
            try V.install(g, e.types, value.type, cell, value);
            break :blk cell;
        };
        try e.call(g, out, address, .{ .ty = value.type, .literal = literal }, site);
    }

    fn call(e: Emitter, g: *G.Graph, out: G.Value, input: G.Value, key: Key, site: ?G.Site) Error!void {
        g.expose(out);
        g.expose(input);
        const callee: G.Entry = @fromBackingInt(@intCast(e.base + e.index.get(key).?));
        try g.effect(.{ .call = .{ .callee = callee, .args = try g.a.dupe(G.Value, &.{ out, input }), .site = site } });
    }

    /// A member inside a walk is walked when its recipe is recursive.
    fn child(e: Emitter, g: *G.Graph, out: G.Value, input: G.Value, key: Key, visit: ?*Walk.Visit) Error!void {
        if (visit) |v| {
            const id = e.index.get(key).?;
            if (v.walks(id)) return v.descend(id, out, input);
        }
        try e.call(g, out, input, key, null);
    }

    pub fn emit(e: Emitter, a: std.mem.Allocator, key: Key, step: Step, sanitize: G.Sanitizer) Error!G.Graph {
        var graph = try G.Graph.init(a, shape);
        graph.sanitize = sanitize;
        try e.body(&graph, @fromBackingInt(0), @fromBackingInt(1), key, step, null);
        graph.end(.{ .ret = null });
        return graph;
    }

    /// The runner for recursive recipes; `entries` holds each recipe's key and step.
    pub fn runner(e: Emitter, a: std.mem.Allocator, book: *const Walk.Book, entries: anytype, sanitize: G.Sanitizer) Error!G.Graph {
        const Visitor = struct {
            e: Emitter,
            entries: @TypeOf(entries),

            pub fn visit(w: @This(), v: *Walk.Visit, id: u32) Error!void {
                const entry = w.entries[id];
                try w.e.body(v.runner.g, v.runner.a, v.runner.b, entry.key, entry.step.?, v);
            }
        };
        return Walk.runnerGraph(a, .display, shape, book, sanitize, false, Visitor{ .e = e, .entries = entries });
    }

    /// Appends `input`'s text to `out`; the graph continues after it.
    fn body(e: Emitter, g: *G.Graph, out: G.Value, input: G.Value, key: Key, step: Step, visit: ?*Walk.Visit) Error!void {
        switch (step) {
            .scalar => |how| try Text.format(g, e.types, out, try e.read(g, key.ty, input), how, .{}),
            .name => |name| try Text.append(g, out, name),
            .address => |target| try e.child(g, out, try V.read(g, .ptr, input), target, visit),
            .dynamic => |word| try dynamic(g, out, input, word),
            .custom => |hook| {
                const self = if (V.layout(e.types, hook.formal).? == .address)
                    input // the formal borrows this exact stored type
                else
                    try V.readArgument(g, e.types, hook.formal, try e.read(g, key.ty, input), false);
                try g.effect(.{ .call = .{ .callee = hook.callee, .args = try g.a.dupe(G.Value, &.{ self, out }), .site = null } });
            },
            .optional, .result => {
                const present = try g.block();
                const other = try g.block();
                const done = try g.block();
                const yes = if (step == .optional)
                    try V.present(g, e.types, try e.read(g, key.ty, input))
                else
                    try V.read(g, .bool_, try V.sumTag(g, e.types, key.ty, input));
                g.end(.{ .branch = .{ .cond = yes, .yes = present, .no = other } });
                g.begin(present);
                if (step == .result) try Text.append(g, out, "error ");
                try e.child(g, out, input, if (step == .result) step.result.err else step.optional, visit);
                g.end(.{ .jump = .{ .to = done } });
                g.begin(other);
                if (step == .result) try e.child(g, out, input, step.result.ok, visit) else try Text.append(g, out, "null");
                g.end(.{ .jump = .{ .to = done } });
                g.begin(done);
            },
            .record => |arm| try e.emitArm(g, out, input, arm, true, visit),
            .variants => |arms| {
                const tag = try V.read(g, V.enum_tag, try V.sumTag(g, e.types, key.ty, input));
                const done = try g.block();
                for (arms, 0..) |arm, i| {
                    const choice = try g.emit(V.enum_tag, .{ .iconst = i });
                    const test_ = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ tag, choice } } });
                    const hit = try g.block();
                    const next = try g.block();
                    g.end(.{ .branch = .{ .cond = test_, .yes = hit, .no = next } });
                    g.begin(hit);
                    try e.emitArm(g, out, input, arm, false, visit);
                    g.end(.{ .jump = .{ .to = done } });
                    g.begin(next);
                }
                g.end(.{ .jump = .{ .to = done } });
                g.begin(done);
            },
            .run => |r| {
                const run = try r.layout.project(g, input);
                if (visit) |v| if (r.item == .key) if (v.walks(e.index.get(r.item.key).?))
                    return walkItems(g, v, out, run, e.index.get(r.item.key).?);
                try Text.append(g, out, "[");
                if (r.item != .none) try e.items(g, out, run, r.item);
                try Text.append(g, out, "]");
            },
        }
    }

    /// Calls the display entry a pair's table holds with the erased data
    /// pointer, which addresses the implementing type's stored bytes.
    pub fn dynamic(g: *G.Graph, out: G.Value, pair: G.Value, word: usize) Error!void {
        const data = try V.read(g, .ptr, pair);
        const table = try V.read(g, .ptr, try V.itemAddress(g, pair, 8));
        const code = try V.read(g, .ptr, try V.itemAddress(g, table, 8 * word));
        g.expose(out);
        try g.effect(.{ .call_indirect = .{ .code = code, .shape = shape, .args = try g.a.dupe(G.Value, &.{ out, data }), .site = null } });
    }

    fn read(e: Emitter, g: *G.Graph, ty: F.ValueTypeId, input: G.Value) Error!V.Value {
        if (V.layout(e.types, ty).?.isHome()) return .{ .type = ty, .repr = .{ .object = .{ .address = input } } };
        return V.snapshot(g, e.types, .{ .type = ty }, input);
    }

    fn emitArm(e: Emitter, g: *G.Graph, out: G.Value, input: G.Value, plan_: Step.Arm, record: bool, visit: ?*Walk.Visit) Error!void {
        try Text.append(g, out, plan_.name);
        if (plan_.fields.len == 0) {
            if (record) try Text.append(g, out, "{}");
            return;
        }
        try Text.append(g, out, "{");
        for (plan_.fields) |field| {
            try Text.append(g, out, field.label);
            try e.child(g, out, try field.member.address(g, input), field.key, visit);
        }
        try Text.append(g, out, " }");
    }

    fn items(e: Emitter, g: *G.Graph, out: G.Value, run: D.Run, each: Step.Item) Error!void {
        const zero = try g.emit(G.word, .{ .iconst = 0 });
        const one = try g.emit(G.word, .{ .iconst = 1 });
        const head = try g.blockWith(&.{G.word});
        const next = try g.block();
        const comma = try g.block();
        const item_block = try g.block();
        const done = try g.block();
        try g.jumpWith(head, &.{zero});
        g.begin(head);
        const i = g.param(head, 0);
        const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, run.count } } });
        g.end(.{ .branch = .{ .cond = more, .yes = next, .no = done } });
        g.begin(next);
        const first = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ i, zero } } });
        g.end(.{ .branch = .{ .cond = first, .yes = item_block, .no = comma } });
        g.begin(comma);
        try Text.append(g, out, ", ");
        g.end(.{ .jump = .{ .to = item_block } });
        g.begin(item_block);
        const at = try run.item(g, i);
        switch (each) {
            .none => unreachable,
            .key => |key| try e.call(g, out, at, key, null),
            .mask => |lane| {
                const set = try g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ try V.read(g, lane, at), try g.emit(lane, .{ .iconst = 0 }) } } });
                try Text.call(g, .text_bool, &.{ out, set });
            },
        }
        try g.jumpWith(head, &.{try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, one } } })});
        g.begin(done);
    }
};

/// One item per visit; the frame keeps the cursor, so nested runs each
/// resume at their own next item. The live count is read on each visit.
fn walkItems(g: *G.Graph, v: *Walk.Visit, out: G.Value, run: D.Run, item: u32) Error!void {
    const i = v.runner.item;
    const zero = try g.emit(G.word, .{ .iconst = 0 });
    const first = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ i, zero } } });
    const open = try g.block();
    const check = try g.block();
    g.end(.{ .branch = .{ .cond = first, .yes = open, .no = check } });
    g.begin(open);
    try Text.append(g, out, "[");
    g.end(.{ .jump = .{ .to = check } });
    g.begin(check);
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, run.count } } });
    const next = try g.block();
    const close = try g.block();
    g.end(.{ .branch = .{ .cond = more, .yes = next, .no = close } });
    g.begin(next);
    const comma = try g.block();
    const item_block = try g.block();
    g.end(.{ .branch = .{ .cond = first, .yes = item_block, .no = comma } });
    g.begin(comma);
    try Text.append(g, out, ", ");
    g.end(.{ .jump = .{ .to = item_block } });
    g.begin(item_block);
    const one = try g.emit(G.word, .{ .iconst = 1 });
    try v.item(item, out, try run.item(g, i), try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, one } } }));
    g.begin(close);
    try Text.append(g, out, "]");
}
