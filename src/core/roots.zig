//! Typed boundary recipes for startup and test launchers.
const declAt = @import("../checked.zig").declAt;
const std = @import("std");
const F = @import("../checked.zig").facts;
const G = @import("graph.zig");
const V = @import("values.zig");
const Text = @import("text.zig");
const Types = V.Types;

/// A real root has neither a simulated world nor a stop. This is actual
/// backing supplied by the launcher, not the address of a descriptor copy.
pub fn realIo(g: *G.Graph, types: Types, ty: F.ValueTypeId) !G.Value {
    const l = V.layout(types, ty).?;
    const stored = if (l == .address) V.layout(types, l.address).? else l;
    const addr = try V.reserve(g, stored);
    if (l == .address) g.expose(addr);
    try V.zeroBytes(g, addr, stored.bytes());
    return addr;
}

/// The launchers own the World and pass its two ABI words in order. Check
/// the declared nested layout before admitting a root; the private entry sees
/// a typed, borrowed World, not a C aggregate or an owning fixture.
pub const SimWorld = struct {
    stored: V.Layout,
    state_offset: u32,
    stops_offset: u32,

    pub fn plan(types: Types, ty: F.ValueTypeId) ?SimWorld {
        const named = ty.source.namedIndex() orelse return null;
        const decl = declAt(types, named).*;
        if (!std.mem.eql(u8, decl.name, "testing::World") or decl.fields.len != 1) return null;
        const l = V.layout(types, ty) orelse return null;
        const stored = if (l == .address) V.layout(types, l.address).? else l;
        if (!stored.isHome()) return null;
        const root = V.field(types, ty, 0);
        const io: F.ValueTypeId = .{ .source = root.source };
        const io_decl = declAt(types, root.source.namedIndex() orelse return null).*;
        if (root.indirect or !std.mem.eql(u8, decl.fields[0].name, "root") or
            !std.mem.eql(u8, io_decl.name, "std::Io") or io_decl.fields.len != 2) return null;
        const state = V.field(types, io, 0);
        const stops = V.field(types, io, 1);
        for ([_]V.Member{ state, stops }, [_][]const u8{ "state", "stops" }, io_decl.fields) |member, name, field| {
            if (member.indirect or F.layout(types, .{ .source = member.source }) != .raw_pointer or
                !std.mem.eql(u8, field.name, name)) return null;
        }
        return .{ .stored = stored, .state_offset = root.offset + state.offset, .stops_offset = root.offset + stops.offset };
    }

    pub fn bind(world: SimWorld, g: *G.Graph, state: G.Value, stops: G.Value) !G.Value {
        const addr = try V.reserve(g, world.stored);
        g.expose(addr);
        try V.write(g, try V.itemAddress(g, addr, world.state_offset), state);
        try V.write(g, try V.itemAddress(g, addr, world.stops_offset), stops);
        return addr;
    }
};

/// The shared platform thunk owns the argv item array through the adapter
/// call. The slice home borrows it; each String in it borrows libc's bytes.
pub fn argv(g: *G.Graph, types: Types, ty: F.ValueTypeId, items: G.Value, count: G.Value) !G.Value {
    const home = try V.reserve(g, V.layout(types, ty).?);
    const info = V.list(types, ty).?;
    try V.write(g, try V.itemAddress(g, home, info.items.offset), items);
    try V.write(g, try V.itemAddress(g, home, info.count.offset), count);
    return home;
}

/// The admitted literal forms for a hosted failure. Field addressing is
/// recorded once from the error declaration; diagnostic data is not owned.
/// The launcher owns the resulting text until it prints the error and checks
/// the heap.
pub fn recordTestError(g: *G.Graph, value: V.Value, display: @import("display.zig").Emitter, loc: G.Site, at: G.Value, trace: ?G.Value) !void {
    if (trace) |tag| try Text.call(g, .error_trace_capture, &.{tag});
    const buffer = try Text.buffer(g);
    try display.render(g, buffer, value, true, loc);
    try Text.call(g, .record_test_error, &.{ buffer, at });
}
