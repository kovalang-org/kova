//! Standalone driver for the recorded Simplify graph kernel.
const std = @import("std");
const G = @import("core/graph.zig");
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
        const types = try a.alloc(G.Ty, in.word());
        const blocks = try a.alloc(G.Basic, in.word());
        const insts = try a.alloc(G.Inst, in.word());
        const slots = try a.alloc(G.Storage, in.word());
        const items = try a.alloc(G.ItemBounds, in.word());
        const terms = try a.alloc(?G.Term, blocks.len);
        for (types) |*ty| ty.* = in.lane();
        for (blocks, terms) |*b, *term| {
            b.* = .{ .start = in.word(), .count = in.word(), .params = .{ .start = in.word(), .len = in.word() } };
            term.* = if (in.word() != 0) try in.node(a, G.Term) else null;
        }
        for (insts) |*i| {
            const result = in.word();
            i.* = .{ .result = if (result == wire.none) null else @fromBackingInt(result), .op = try in.node(a, G.Op) };
        }
        for (slots) |*s| s.* = in.storageRow();
        for (items) |*i| i.* = try in.node(a, G.ItemBounds);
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
            .old = .{
                .a = a,
                // Emit consults only the input lane prefix, not the ABI.
                .shape = .{ .params = types[0..inputs], .result = null, .foreign = true },
                .types = .fromOwnedSlice(types),
                .blocks = .fromOwnedSlice(blocks),
                .insts = .fromOwnedSlice(insts),
                .slots = .fromOwnedSlice(slots),
                .item_bounds = .fromOwnedSlice(items),
            },
            .join = join,
            .terms = terms,
            .acts = acts,
            .ops = ops,
            .discharged = discharged,
            .moved = moved,
        };
    }
};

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
    if (in.word() != wire.magic) return error.UnknownGraphTrace;
    _ = try in.node(a, G.Op); // Synthetic emission templates used by the flat graph.
    _ = try in.node(a, G.Op);
    _ = in.lane();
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
        const b = try Body.read(decoded.allocator(), &in);
        out.bytes.clearRetainingCapacity();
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
        try file.interface.writeAll(out.bytes.items);
        if (out.bytes.capacity > retain) out.bytes.clearAndFree(a);
        decoded.reset(retain);
    }
    if (in.bytes.len != 0) return error.TrailingGraphEvents;
    try file.interface.flush();
}
