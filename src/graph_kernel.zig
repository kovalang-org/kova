//! Standalone driver for the recorded core graph kernels.
const std = @import("std");
const G = @import("core/graph.zig");
const Transport = @import("core/transport.zig");
const R = @import("core/opt/rebuild.zig");
const wire = @import("core/opt/kernel_wire.zig");
const Scratch = @import("scratch_arena.zig");
const A = std.mem.Allocator;
const retain = 128 * 1024; // pipeline.Work's pass-arena limit

const Body = struct {
    old: G.Graph,
    join: bool,
    terms: []?G.Term,
    acts: []R.Action,
    ops: []G.Op,
    discharged: []bool,
    moved: []R.Moved,

    fn read(a: A, in: *wire.Reader) !Body {
        const inputs = in.word();
        const join = in.word() != 0;
        var old = try readGraph(a, in);
        // Emit consults only the input lane prefix, not the ABI.
        old.shape.params = old.types.items[0..inputs];
        const terms = try a.alloc(?G.Term, old.blocks.items.len);
        for (terms, old.blocks.items) |*term, b| term.* = b.term;
        const insts = old.insts.items;
        const acts = try a.alloc(R.Action, insts.len);
        for (acts) |*act| {
            const kind = in.word();
            const arg = in.word();
            act.* = switch (kind) {
                0 => .keep,
                1 => .drop,
                2 => .{ .value = @fromBackingInt(arg) },
                3 => .{ .op = arg },
                4 => .{ .signed_float = @fromBackingInt(arg) },
                else => return error.UnknownGraphEdit,
            };
        }
        const ops = try a.alloc(G.Op, in.word());
        for (ops) |*op| op.* = try in.node(a, G.Op);
        const discharged = try a.alloc(bool, in.word());
        for (discharged) |*d| d.* = in.word() != 0;
        const moved = try a.alloc(R.Moved, in.word());
        for (moved) |*m| m.* = .{ .inst = in.word(), .to = @fromBackingInt(in.word()) };
        return .{
            .old = old,
            .join = join,
            .terms = terms,
            .acts = acts,
            .ops = ops,
            .discharged = discharged,
            .moved = moved,
        };
    }
};

fn readGraph(a: A, in: *wire.Reader) !G.Graph {
    const types = try a.alloc(G.Ty, in.word());
    const blocks = try a.alloc(G.Basic, in.word());
    const insts = try a.alloc(G.Inst, in.word());
    const slots = try a.alloc(G.Storage, in.word());
    const items = try a.alloc(G.ItemBounds, in.word());
    for (types) |*ty| ty.* = in.lane();
    for (blocks) |*b| {
        b.* = .{ .start = in.word(), .count = in.word(), .params = .{ .start = in.word(), .len = in.word() } };
        b.term = if (in.word() != 0) try in.node(a, G.Term) else null;
    }
    for (insts) |*i| {
        const result = in.word();
        i.* = .{ .result = if (result == wire.none) null else @fromBackingInt(result), .op = try in.node(a, G.Op) };
    }
    for (slots) |*s| s.* = in.storageRow();
    for (items) |*i| i.* = try in.node(a, G.ItemBounds);
    return .{
        .a = a,
        .shape = .{ .params = &.{}, .result = null, .foreign = true },
        .types = .fromOwnedSlice(types),
        .blocks = .fromOwnedSlice(blocks),
        .insts = .fromOwnedSlice(insts),
        .slots = .fromOwnedSlice(slots),
        .item_bounds = .fromOwnedSlice(items),
    };
}

fn readLeaves(in: *wire.Reader) ?G.Leaves {
    const n = in.word();
    if (n == 0) return null;
    // The calls-only kernel consults the lane offsets and types, not the
    // extent of the logical home (it does not allocate any slots).
    var p: G.Leaves = .{ .size = 0, .alignment = 0, .len = @intCast(n) };
    for (p.parts[0..n]) |*l| l.* = .{ .offset = in.word(), .ty = in.lane() };
    return p;
}

fn readShapes(a: A, in: *wire.Reader, old: *const G.Graph) ![]const G.Shape {
    const shapes = try a.alloc(G.Shape, in.word());
    for (old.insts.items) |*i| if (i.op == .call) {
        shapes[@backingInt(i.op.call.callee)] = .{ .params = &.{}, .result = null };
    };
    for (0..in.word()) |_| {
        const id = in.word();
        const result = readLeaves(in);
        const params = try a.alloc(?G.Leaves, in.word());
        for (params) |*p| p.* = readLeaves(in);
        const plan = try a.create(G.Transport);
        plan.* = .{ .params = params, .result = result };
        shapes[id].transport = plan;
    }
    return shapes;
}

pub fn main(init: std.process.Init) !void {
    const a = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or args.len > 4) return error.ExpectedTraceRepetitionsAndMode;
    const reps = if (args.len >= 3) try std.fmt.parseInt(usize, args[2], 10) else 1;
    if (reps == 0) return error.ExpectedPositiveRepetitions;
    const only_layout = args.len == 4 and std.mem.eql(u8, args[3], "layout");
    if (args.len == 4 and !only_layout) return error.UnknownReplayMode;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], a, .limited(wire.none));
    defer a.free(bytes);
    var in: wire.Reader = .{ .bytes = bytes };
    const transport = switch (in.word()) {
        wire.magic => false,
        wire.transport_magic => true,
        else => return error.UnknownGraphTrace,
    };
    if (transport) {
        if (only_layout) return error.UnknownReplayMode;
        for (0..8) |_| _ = in.word(); // Opcodes and lane constants for Kova's flat graph.
    } else {
        _ = try in.node(a, G.Op); // Synthetic emission templates for the flat graph.
        _ = try in.node(a, G.Op);
        _ = in.lane();
    }
    var decoded: Scratch = .{};
    defer decoded.deinit();
    var pass: Scratch = .{};
    defer pass.deinit();
    var out: wire.Tape = .{ .a = a };
    defer out.deinit();
    var buf: [65536]u8 = undefined;
    var file = std.Io.File.stdout().writerStreaming(init.io, &buf);
    while (true) {
        switch (in.word()) {
            0 => break,
            1 => {},
            else => return error.UnknownGraphEvent,
        }
        out.bytes.clearRetainingCapacity();
        if (transport) {
            const old = try readGraph(decoded.allocator(), &in);
            const shapes = try readShapes(decoded.allocator(), &in, &old);
            for (0..reps) |i| {
                const graph = (try Transport.rewrite(pass.allocator(), &old, shapes)) orelse return error.UneditedTransportBody;
                std.mem.doNotOptimizeAway(&graph);
                if (i + 1 == reps) try wire.graph(&out, &graph, &.{});
                pass.reset(retain);
            }
        } else {
            const b = try Body.read(decoded.allocator(), &in);
            for (0..reps) |i| {
                const lay = try R.layout(pass.allocator(), b.terms, b.join);
                if (only_layout) {
                    std.mem.doNotOptimizeAway(lay.rpo);
                    std.mem.doNotOptimizeAway(lay.merged);
                    if (i + 1 == reps) try wire.layout(&out, lay);
                } else {
                    const graph = try R.emit(pass.allocator(), &b.old, b.terms, lay, b.acts, b.ops, b.discharged, b.moved);
                    std.mem.doNotOptimizeAway(&graph);
                    if (i + 1 == reps) {
                        try wire.layout(&out, lay);
                        try wire.graph(&out, &graph, &.{});
                    }
                }
                pass.reset(retain);
            }
        }
        try file.interface.writeAll(out.bytes.items);
        if (out.bytes.capacity > retain) out.bytes.clearAndFree(a);
        decoded.reset(retain);
    }
    if (in.bytes.len != 0) return error.TrailingGraphEvents;
    try file.interface.flush();
}
