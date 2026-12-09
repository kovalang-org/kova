//! Typed interface pairs, erased receiver adapters and immutable witness tables.
const std = @import("std");
const G = @import("graph.zig");
const V = @import("values.zig");
const F = @import("../facts.zig");
const image = @import("../native/image.zig");

const word = 8;
pub const table_scope = "core witness";
pub const method_scope = "core witness method";
pub const pair: V.Extent = .{ .size = 2 * word, .alignment = word };

pub const Table = struct {
    name: image.Name,
    methods: []?Method,
    bases: []const u32,
    /// Display entries (text, then literal) for the implementing type, when
    /// a value of this interface is displayed in that form.
    display: [2]?u32 = .{ null, null },
};

pub const Method = struct {
    name: image.Name,
    target: G.Entry,
    receiver: F.ValueTypeId,
    shape: G.Shape,
    receiver_index: usize,
};

pub fn name(a: std.mem.Allocator, index: u32) !image.Name {
    return .{ .scope = table_scope, .spelling = try std.fmt.allocPrintSentinel(a, "w{d}", .{index}, 0) };
}

pub fn methodName(a: std.mem.Allocator, index: u32, slot: usize) !image.Name {
    return .{ .scope = method_scope, .spelling = try std.fmt.allocPrintSentinel(a, "w{d}_{d}", .{ index, slot }, 0) };
}

pub fn backingCovered(types: V.Types, ty: F.ValueTypeId, writable: bool, owner_home: bool, original_place: bool) bool {
    const shape = V.layout(types, ty) orelse return false;
    if (writable) return shape == .address and shape.address.source == ty.source;
    if (shape == .address) return shape.address.source == ty.source;
    const stored = ty.withMode(.value);
    if (original_place or owner_home) return V.layout(types, stored) != null;
    // A detached plain value, descriptor or view can be materialized for the
    // call: a nullable view's payload is copied, as borrowed bytes nothing
    // drops. Never create a second owner.
    return shape != .callback and !ty.needsDrop(types) and V.installs(types, stored, ty);
}

pub fn materialize(g: *G.Graph, types: V.Types, input: V.Value) !G.Value {
    const stored = input.type.withMode(.value);
    const home = try V.reserve(g, V.layout(types, stored).?);
    try V.install(g, types, stored, home, input);
    return home;
}

pub fn pack(g: *G.Graph, data: G.Value, table: G.Value) !V.Home {
    const dst = try V.slot(g, pair);
    try V.write(g, dst, data);
    try V.write(g, try V.itemAddress(g, dst, word), table);
    return .{ .address = dst };
}

pub fn upcast(g: *G.Graph, input: V.Value, base_slot: usize) !V.Home {
    const from = V.address(input);
    const data = try V.read(g, .ptr, from);
    const table = try V.read(g, .ptr, try V.itemAddress(g, from, word));
    const base = try V.read(g, .ptr, try V.itemAddress(g, table, word * base_slot));
    return pack(g, data, base);
}

fn forwardingArgs(a: std.mem.Allocator, shape: G.Shape) ![]G.Value {
    const args = try a.alloc(G.Value, shape.params.len);
    for (args, 0..) |*arg, i| arg.* = @fromBackingInt(@intCast(i));
    return args;
}

fn forward(g: *G.Graph, op: G.Op) !void {
    if (g.shape.result) |ty| {
        g.end(.{ .ret = try g.emit(ty, op) });
    } else {
        try g.effect(op);
        g.end(.{ .ret = null });
    }
}

pub fn dispatch(a: std.mem.Allocator, shape: G.Shape, receiver_index: usize, slot: usize, sanitize: G.Sanitizer) !G.Graph {
    var g = try G.Graph.init(a, shape);
    g.sanitize = sanitize;
    const args = try forwardingArgs(a, shape);
    const input = args[receiver_index];
    args[receiver_index] = try V.read(&g, .ptr, input);
    const table = try V.read(&g, .ptr, try V.itemAddress(&g, input, word));
    const code = try V.read(&g, .ptr, try V.itemAddress(&g, table, word * slot));
    try forward(&g, .{ .call_indirect = .{ .shape = shape, .code = code, .args = args, .site = null } });
    return g;
}

/// `x.format(mut out)` on an interface value: the table's text display entry
/// takes the output first, then the erased data pointer.
pub fn formatDispatch(a: std.mem.Allocator, word_index: usize, sanitize: G.Sanitizer) !G.Graph {
    const Display = @import("display.zig");
    var g = try G.Graph.init(a, Display.shape);
    g.sanitize = sanitize;
    try Display.Emitter.dynamic(&g, @fromBackingInt(1), @fromBackingInt(0), word_index);
    g.end(.{ .ret = null });
    return g;
}

/// The erased lane addresses the original concrete storage. Only the receiver
/// is re-marshalled; the other lanes already have the declared slot ABI.
pub fn method(a: std.mem.Allocator, types: V.Types, m: Method, sanitize: G.Sanitizer) !G.Graph {
    var g = try G.Graph.init(a, m.shape);
    g.sanitize = sanitize;
    const args = try forwardingArgs(a, m.shape);
    const concrete = try V.readStored(&g, types, .{ .type = m.receiver }, m.receiver.withMode(.value), args[m.receiver_index]);
    args[m.receiver_index] = try V.callOperand(&g, types, m.receiver, concrete);
    try forward(&g, .{ .call = .{ .callee = m.target, .args = args, .site = null } });
    return g;
}

/// A table of `slots`' addresses, each stored by `pointer`, the machine's pointer fixup.
pub fn fragment(a: std.mem.Allocator, sym: image.Name, slots: []const ?image.Name, pointer: image.Kind) !image.Fragment {
    const bytes = try a.alloc(u8, word * slots.len);
    @memset(bytes, 0);
    var symbols: std.ArrayList(image.Symbol) = .empty;
    var fixups: std.ArrayList(image.Fixup) = .empty;
    try symbols.append(a, .{ .linkage = .{ .global = .{ .name = sym, .range = .{ .section = 0, .size = bytes.len } } } });
    for (slots, 0..) |m, slot| {
        const target = m orelse continue;
        try fixups.append(a, .{ .section = 0, .offset = word * slot, .symbol = symbols.items.len, .kind = pointer });
        try symbols.append(a, .{ .linkage = .{ .imported = target } });
    }
    return .{
        .sections = try a.dupe(image.Section, &.{.{ .permissions = .read_only, .alignment = .@"8", .bytes = bytes }}),
        .symbols = symbols.items,
        .fixups = fixups.items,
    };
}
