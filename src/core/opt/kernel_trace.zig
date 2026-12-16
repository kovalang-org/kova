//! Observe the inputs and outputs of selected core graph rewrites.
const std = @import("std");
const G = @import("../graph.zig");
const Rebuild = @import("../rebuild.zig");
const wire = @import("kernel_wire.zig");
const A = std.mem.Allocator;

// Leave the generic KOVA_INTERNAL_* test-cache exclusion untouched.
pub const env_name = "KOVA_GRAPH_KERNEL_TAPE";
pub const mode_env = "KOVA_GRAPH_KERNEL_MODE";
pub threadlocal var active: ?*Trace = null;

pub const Trace = struct {
    input: wire.Tape,
    output: wire.Tape,
    failed: bool = false,

    transport: bool,

    pub fn init(a: A, transport: bool) Trace {
        var t: Trace = .{ .input = .{ .a = a }, .output = .{ .a = a }, .transport = transport };
        t.header() catch {
            t.failed = true;
        };
        return t;
    }

    fn header(t: *Trace) A.Error!void {
        const input = &t.input;
        if (t.transport) {
            try input.word(wire.transport_magic);
            const Tag = std.meta.Tag(G.Op);
            for ([_]Tag{ .call, .iconst, .ptr_add, .load, .store, .call_lane }) |tag| {
                try input.word(@backingInt(tag));
            }
            try input.lane(G.word);
            try input.lane(.ptr);
        } else {
            try input.word(wire.magic);
            try input.node(@as(G.Op, .{ .convert = @fromBackingInt(0) }));
            try input.node(@as(G.Op, .{ .numeric_convert = .{ .value = @fromBackingInt(0) } }));
            try input.lane(.{ .int = .{ .bits = 64, .signed = true } });
        }
    }

    pub fn deinit(t: *Trace) void {
        t.input.deinit();
        t.output.deinit();
    }

    pub noinline fn note(t: *Trace, g: *const G.Graph, terms: []const ?G.Term, join: bool, lay: Rebuild.Layout, acts: []const Rebuild.Action, ops: []const G.Op, discharged: []const bool, moved: []const Rebuild.Moved, out: *const G.Graph) void {
        if (t.failed or t.transport) return;
        t.record(g, terms, join, lay, acts, ops, discharged, moved, out) catch {
            t.failed = true;
        };
    }

    fn record(t: *Trace, g: *const G.Graph, terms: []const ?G.Term, join: bool, lay: Rebuild.Layout, acts: []const Rebuild.Action, ops: []const G.Op, discharged: []const bool, moved: []const Rebuild.Moved, out: *const G.Graph) A.Error!void {
        const input = &t.input;
        try input.word(1);
        try input.len(g.shape.inputs());
        try input.word(@intFromBool(join));
        try wire.graph(input, g, terms);
        for (acts) |act| {
            try input.word(switch (act) {
                .keep => 0,
                .drop => 1,
                .value => 2,
                .op => 3,
                .signed_float => 4,
            });
            try input.word(switch (act) {
                .keep, .drop => 0,
                .value, .signed_float => |v| @backingInt(v),
                .op => |i| i,
            });
        }
        try input.len(ops.len);
        for (ops) |op| try input.node(op);
        try input.len(discharged.len);
        for (discharged) |yes| try input.word(@intFromBool(yes));
        try input.len(moved.len);
        for (moved) |m| {
            try input.word(m.inst);
            try input.word(@backingInt(m.to));
        }
        try wire.layout(&t.output, lay);
        try wire.graph(&t.output, out, &.{});
    }

    pub noinline fn noteTransport(t: *Trace, g: *const G.Graph, shapes: []const G.Shape, out: *const G.Graph) void {
        if (t.failed or !t.transport or g.shape.transport != null) return;
        t.recordTransport(g, shapes, out) catch {
            t.failed = true;
        };
    }

    fn recordTransport(t: *Trace, g: *const G.Graph, shapes: []const G.Shape, out: *const G.Graph) A.Error!void {
        var plans: std.AutoArrayHashMapUnmanaged(u32, *const G.Transport) = .empty;
        defer plans.deinit(t.input.a);
        var shape_count: u32 = 0;
        var ordinary = false;
        for (g.blocks.items) |b| {
            if (b.term == null) continue;
            for (g.insts.items[b.start..][0..b.count]) |*i| if (i.op == .call) {
                const id = @backingInt(i.op.call.callee);
                if (shapes[id].transport) |plan| {
                    try plans.put(t.input.a, id, plan);
                } else ordinary = true;
            };
        }
        if (plans.count() == 0 or !ordinary) return;
        // The dispatch scans the whole instruction column, including rows
        // outside the terminated blocks. Size the reconstructed shape table
        // for every direct call; its query stops at the first transported one.
        for (g.insts.items) |*i| if (i.op == .call) {
            const id = @backingInt(i.op.call.callee);
            shape_count = @max(shape_count, id + 1);
            if (shapes[id].transport) |plan| try plans.put(t.input.a, id, plan);
        };
        const input = &t.input;
        try input.word(1);
        try wire.graph(input, g, &.{});
        try input.word(shape_count);
        try input.len(plans.count());
        for (plans.keys(), plans.values()) |id, plan| {
            try input.word(id);
            try leaves(input, plan.result);
            try input.len(plan.params.len);
            for (plan.params) |home| try leaves(input, home);
        }
        try wire.graph(&t.output, out, &.{});
    }

    fn leaves(input: *wire.Tape, home: ?G.Leaves) A.Error!void {
        try input.word(if (home) |p| p.len else 0);
        if (home) |p| for (p.lanes()) |part| {
            try input.word(part.offset);
            try input.lane(part.ty);
        };
    }

    pub fn write(t: *Trace, io: std.Io, path: []const u8) !void {
        if (t.failed or t.output.bytes.items.len == 0) return;
        try t.input.word(0);
        const out_path = try std.fmt.allocPrint(t.input.a, "{s}.out", .{path});
        defer t.input.a.free(out_path);
        const dir = std.Io.Dir.cwd();
        try dir.writeFile(io, .{ .sub_path = out_path, .data = t.output.bytes.items, .flags = .{ .exclusive = true } });
        try dir.writeFile(io, .{ .sub_path = path, .data = t.input.bytes.items, .flags = .{ .exclusive = true } });
    }
};
