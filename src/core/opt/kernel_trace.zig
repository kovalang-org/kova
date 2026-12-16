//! Observe Simplify's decided terms/edits and the graphs it actually emits.
const std = @import("std");
const G = @import("../graph.zig");
const Rebuild = @import("rebuild.zig");
const wire = @import("kernel_wire.zig");
const A = std.mem.Allocator;

// Leave the generic KOVA_INTERNAL_* test-cache exclusion untouched.
pub const env_name = "KOVA_GRAPH_KERNEL_TAPE";
pub threadlocal var active: ?*Trace = null;

pub const Trace = struct {
    input: wire.Tape,
    output: wire.Tape,
    failed: bool = false,

    pub fn init(a: A) Trace {
        var t: Trace = .{ .input = .{ .a = a }, .output = .{ .a = a } };
        t.input.word(wire.magic) catch {
            t.failed = true;
        };
        t.input.node(@as(G.Op, .{ .convert = @fromBackingInt(0) })) catch {
            t.failed = true;
        };
        t.input.node(@as(G.Op, .{ .numeric_convert = .{ .value = @fromBackingInt(0) } })) catch {
            t.failed = true;
        };
        t.input.lane(.{ .int = .{ .bits = 64, .signed = true } }) catch {
            t.failed = true;
        };
        return t;
    }

    pub fn deinit(t: *Trace) void {
        t.input.deinit();
        t.output.deinit();
    }

    pub noinline fn note(t: *Trace, g: *const G.Graph, terms: []const ?G.Term, join: bool, lay: Rebuild.Layout, acts: []const Rebuild.Action, ops: []const G.Op, discharged: []const bool, moved: []const Rebuild.Moved, out: *const G.Graph) void {
        if (t.failed) return;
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
