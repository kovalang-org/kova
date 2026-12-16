//! The verifier's inputs a graph-row fixture records after each pre-opt
//! frame's graph rows, and the existing verifier run over a fixture's frames
//! with them (`--internal-verify-graph-rows`). Observation only: recording
//! reads what the verifier already read.

const std = @import("std");
const G = @import("graph.zig");
const C = @import("../checked.zig");
const F = C.facts;
const Ix = @import("index.zig");
const RowTape = @import("opt/kernel_wire.zig").Tape;
const Verify = @import("verify.zig");
const A = std.mem.Allocator;
const Io = std.Io;
pub const Bindings = @import("bindings.zig").Set;

/// What the verifier of a pre-opt graph read beyond its rows.
pub const Of = struct {
    /// The verified index, whose graph the frame's rows hold.
    ix: *const Ix.Index,
    /// The entry shapes it verified calls against, and whether it verified
    /// the graph as a pass's output (transport), which keeps no projections.
    shapes: []const G.Shape,
    pass: bool,
    bindings: *const Bindings,
};

/// The verifier's inputs, after the graph rows: whether this compiler
/// applies the trace-line rule and verified after a pass, Plan's binding
/// counts, the prototypes of the entries, imports and runtime functions the
/// graph calls (each once, in first-call order), and the checked layout
/// answers its array receipts' base walks read.
pub fn write(t: *RowTape, inputs: Of) !void {
    const g = inputs.ix.g;
    const set = inputs.bindings;
    try t.word(@as(u32, @intFromBool(Verify.trace_lines)) | @as(u32, @intFromBool(inputs.pass)) << 1);
    for ([_]usize{ inputs.shapes.len, set.import_shapes.len, set.callbacks.len, set.outlines.len, set.closures.len, set.witnesses.len }) |count| try t.len(count);
    var seen: [3]std.AutoArrayHashMapUnmanaged(u32, void) = @splat(.empty);
    defer for (&seen) |*s| s.deinit(t.a);
    for (g.insts.items) |row| switch (row.op) {
        .call => |c| try seen[0].put(t.a, @backingInt(c.callee), {}),
        .foreign_call => |c| try seen[1].put(t.a, @backingInt(c.callee), {}),
        .runtime_call => |c| try seen[2].put(t.a, @backingInt(c.callee), {}),
        else => {},
    };
    for (seen, 0..) |s, space| {
        try t.len(s.count());
        for (s.keys()) |k| {
            try t.word(k);
            try t.flat(switch (space) {
                0 => inputs.shapes[k],
                1 => set.import_shapes[k],
                else => @import("runtime.zig").shape(@fromBackingInt(@intCast(k))),
            });
        }
    }
    try layoutAnswers(t, inputs.ix);
}

const Step = struct { parent: F.ValueTypeId, offset: u32, projection: ?G.Projection, stored: ?F.ValueTypeId };

/// For each array receipt whose base is a constant walk from a slot, each
/// member step from the slot's stored type and the array its last type
/// holds, as `Verify.projectedLayout` and `Verify.arrayLayout` answer them.
fn layoutAnswers(t: *RowTape, ix: *const Ix.Index) !void {
    const g = ix.g;
    const types: C.Decls = g.layout_types orelse .{};
    var steps: std.ArrayList(Step) = .empty;
    defer steps.deinit(t.a);
    var arrays: std.ArrayList(F.ValueTypeId) = .empty;
    defer arrays.deinit(t.a);
    var chain: std.ArrayList(G.Value) = .empty;
    defer chain.deinit(t.a);
    for (g.item_bounds.items) |item| {
        if (item.backing != .array) continue;
        const add = ix.op(item.pointer) orelse continue;
        if (add.* != .ptr_add) continue;
        chain.clearRetainingCapacity();
        var at = add.ptr_add[0];
        const found: ?G.Slot = while (chain.items.len < 64) {
            const op = ix.op(at) orelse break null;
            switch (op.*) {
                .slot_addr => |s| break if (@backingInt(s) < g.slots.items.len) s else null,
                .ptr_add => |p| {
                    try chain.append(t.a, at);
                    at = p[0];
                },
                else => break null,
            }
        } else null;
        const slot = found orelse continue;
        var ty = g.slots.items[@backingInt(slot)].stored;
        var room = g.slots.items[@backingInt(slot)].size;
        var complete = true;
        var i = chain.items.len;
        while (i > 0) {
            i -= 1;
            const v = chain.items[i];
            const bytes = ix.constant(ix.op(v).?.ptr_add[1]) orelse 1 << 32;
            if (bytes > room) {
                complete = false;
                break;
            }
            const step: Step = .{ .parent = ty, .offset = @intCast(bytes), .projection = g.projections.get(v), .stored = null };
            const stored = Verify.projectedLayout(types, ty, step.offset, step.projection);
            for (steps.items) |s| {
                if (std.meta.eql(s.parent, step.parent) and s.offset == step.offset and std.meta.eql(s.projection, step.projection)) break;
            } else {
                var row = step;
                row.stored = stored;
                try steps.append(t.a, row);
            }
            ty = stored orelse {
                complete = false;
                break;
            };
            room -= step.offset;
        }
        if (!complete) continue;
        for (arrays.items) |x| {
            if (std.meta.eql(x, ty)) break;
        } else try arrays.append(t.a, ty);
    }
    try t.len(steps.items.len);
    for (steps.items) |s| try t.flat(.{ s.parent, s.offset, s.projection, s.stored });
    try t.len(arrays.items.len);
    for (arrays.items) |ty| try t.flat(.{ ty, Verify.arrayLayout(types, ty) });
}

/// Verify each pre-opt graph of a graph-row fixture with the inputs its frame
/// recorded, as the compiler verified it: a refusal stops with the verifier's
/// report, as it stops a build. The layout answers are not consulted: a frame
/// with an array receipt is skipped.
pub fn verifyRows(a: A, io: Io, path: []const u8, out: *Io.Writer) !void {
    const Wire = @import("opt/kernel_wire.zig");
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 30));
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..4], @import("graph_receipt.zig").RawRows.magic)) return error.BadFixture;
    var rest: Wire.Reader = .{ .bytes = bytes[4..] };
    var frames: usize = 0;
    var skipped: usize = 0;
    while (true) {
        const size = rest.word();
        if (size == 0) break;
        if (size > rest.bytes.len) return error.BadFixture;
        var frame: Wire.Reader = .{ .bytes = rest.bytes[0..size] };
        rest.bytes = rest.bytes[size..];
        _ = frame.word(); // lane
        _ = frame.word(); // ordinal
        const kind = frame.word();
        const graph_size = frame.word();
        if (graph_size > frame.bytes.len) return error.BadFixture;
        if (kind != 0) continue; // a later stage or a digest's value
        var r: Wire.Reader = .{ .bytes = frame.bytes[0..graph_size] };
        if (try verifyFrame(a, &r)) frames += 1 else skipped += 1;
    }
    if (rest.bytes.len != 0) return error.BadFixture;
    try out.print("{d} graphs verified, {d} skipped: array receipts read checked layouts\n", .{ frames, skipped });
    try out.flush();
}

fn verifyFrame(a: A, r: anytype) !bool {
    _ = r.word(); // inputs
    _ = try r.flat(a, ?G.Ty);
    _ = try r.flat(a, []const G.Ty);
    var g: G.Graph = .{ .a = a, .shape = try r.flat(a, G.Shape) };
    g.sanitize = try r.flat(a, G.Sanitizer);
    g.trace = try r.flat(a, G.Trace);
    g.checks = try r.flat(a, bool);
    g.compact_copies = try r.flat(a, bool);
    g.snapshot_copies = try r.flat(a, bool);
    g.types = .fromOwnedSlice(try r.flat(a, []G.Ty));
    g.blocks = .fromOwnedSlice(try r.flat(a, []G.Basic));
    g.insts = .fromOwnedSlice(try r.flat(a, []G.Inst));
    g.slots = .fromOwnedSlice(try r.flat(a, []G.Storage));
    g.item_bounds = .fromOwnedSlice(try r.flat(a, []G.ItemBounds));
    g.input_homes = .fromOwnedSlice(try r.flat(a, []G.InputHome));
    for (0..r.word()) |_| {
        const row = try r.flat(a, struct { u32, G.Projection });
        try g.projections.put(a, @fromBackingInt(row[0]), row[1]);
    }
    g.access_lines = .fromOwnedSlice(try r.flat(a, []G.AccessLine));
    const flags = r.word();
    if ((flags & 1 != 0) != Verify.trace_lines) return error.OtherVerifierRules;
    var counts: [6]u32 = undefined;
    for (&counts) |*c| c.* = r.word();
    const blank: G.Shape = .{ .params = &.{}, .result = null };
    const entries = try a.alloc(G.Shape, counts[0]);
    const imports = try a.alloc(G.Shape, counts[1]);
    @memset(entries, blank);
    @memset(imports, blank);
    for ([_][]G.Shape{ entries, imports, &.{} }) |space| {
        for (0..r.word()) |_| {
            const k = r.word();
            const shape = try r.flat(a, G.Shape);
            if (space.len != 0) space[k] = shape;
        }
    }
    for (g.item_bounds.items) |item| if (item.backing == .array) return false;
    Verify.after_pass = if (flags & 2 != 0) "transport" else null;
    defer Verify.after_pass = null;
    _ = Verify.indexed(.init("rows", "frame"), &g, entries, imports, counts[2], counts[3], counts[4], counts[5]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBounds => Verify.fail("item access outside its bounds witness"),
        error.InvalidEdge => Verify.fail("jump arguments do not match the target's parameters"),
    };
    return true;
}
