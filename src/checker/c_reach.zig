//! Track which checked bodies reach C so a declaration marked `#c` can be rejected if it never does.
const std = @import("std");
const C = @import("../checked.zig");
const ast = @import("../ast.zig");
const tables = @import("tables.zig");
const Unchecked = @import("../checker.zig").Unchecked;

const Allocator = std.mem.Allocator;
pub const Node = union(enum) { function: u32, held: u32, unknown };

pub const Graph = struct {
    arena: Allocator,
    active: bool = false,
    edges: std.AutoArrayHashMapUnmanaged(Node, void) = .empty,
    bodies: std.ArrayList([]const Node) = .empty,

    pub fn add(g: *Graph, node: Node) error{OutOfMemory}!void {
        if (g.active) try g.edges.put(g.arena, node, {});
    }

    pub fn finish(g: *Graph, i: u32) !void {
        // A body revisited once reached keeps what its first visit found: an error there,
        // which leaves what it reaches unknown, is reported once.
        if (g.active and i < g.bodies.items.len) for (g.bodies.items[i]) |n| try g.edges.put(g.arena, n, {});
        const edges = try g.take();
        if (edges.len == 0) return;
        if (i >= g.bodies.items.len) try g.bodies.appendNTimes(g.arena, &.{}, i + 1 - g.bodies.items.len);
        g.bodies.items[i] = edges;
    }

    pub fn take(g: *Graph) ![]const Node {
        g.active = false;
        const edges = try g.arena.dupe(Node, g.edges.keys());
        g.edges.clearRetainingCapacity();
        return edges;
    }

    const Ops = [6]?u32;
    const Operations = std.AutoHashMapUnmanaged(u32, Ops);
    const Seen = std.AutoArrayHashMapUnmanaged(Node, void);

    pub fn validate(g: *Graph, table: *const tables.Table, functions: []const C.Function, tests: []const C.Test, test_edges: []const []const Node, fns: []const tables.TypeFns, unchecked: *const Unchecked) !void {
        var seen: Seen = .empty;
        // The type operations the ordinary reach pass has materialized, including concrete
        // generic cleanup methods. More than one entry can name a type (its format separately).
        var operations: Operations = .empty;
        for (fns) |ops| {
            const slot = try operations.getOrPut(g.arena, ops.type);
            if (!slot.found_existing) slot.value_ptr.* = @splat(null);
            for ([_]?u32{ ops.drop, ops.clone, ops.eq, ops.lt, ops.hash, ops.format }, slot.value_ptr) |f, *out| if (f) |i| {
                out.* = i;
            };
        }
        for (table.allSigs(), 0..) |sig, start| {
            const mark = sig.c_call_mark orelse continue;
            // One mark on the declaration, not a different contract for each type argument.
            // Open bodies may call a constraint or drop a value whose type isn't known yet.
            if (C.functionRow(functions, start).generic or sig.twin) continue;
            // A body unchecked, or checked with an error, is no evidence that it reaches no C.
            if (unchecked.unknown(functions, @intCast(start))) continue;
            seen.clearRetainingCapacity();
            try seen.put(g.arena, .{ .function = @intCast(start) }, {});
            if (!try g.reachesC(table, functions, &operations, unchecked, &seen)) try report(table, sig, mark);
        }
        for (tests, test_edges) |t, edges| {
            const mark = t.c_call_mark orelse continue;
            if (hasCall(t.body)) continue;
            seen.clearRetainingCapacity();
            for (edges) |edge| try seen.put(g.arena, edge, {});
            if (!try g.reachesC(table, functions, &operations, unchecked, &seen)) {
                const site = t.c_mark_site.?;
                const diags = table.list.diags;
                try removeMark(diags, site.src, site.at, try diags.print("test \"{s}\" has `#c({t})`, but reaches no C call", .{ t.name, mark }), try fixFor(diags, mark));
            }
        }
    }

    fn reachesC(g: *Graph, table: *const tables.Table, functions: []const C.Function, operations: *const Operations, unchecked: *const Unchecked, seen: *Seen) !bool {
        var n: usize = 0;
        while (n < seen.count()) : (n += 1) {
            switch (seen.keys()[n]) {
                .unknown => return true,
                .function => |i| {
                    const f = C.functionRow(functions, i).*;
                    if (hasCall(f.body)) return true;
                    if (f.generic or f.dispatch) return true;
                    if (unchecked.unknown(functions, i)) return true;
                    if (i < g.bodies.items.len) for (g.bodies.items[i]) |to| try seen.put(g.arena, to, {});
                },
                .held => |i| {
                    const t = table.typeAt(i).*;
                    if (t.pointer or t.func != null or t.iface != null) continue;
                    if (t.open or t.param) return true;
                    const concrete = operations.get(i) orelse @as(Ops, @splat(null));
                    // Development builds may not have instantiated a dead body's implicit operations. A declared non-generic method still
                    // has its checked body; an unmade generic one is not evidence of purity.
                    const d = table.typeAt(t.decl(i)).*;
                    for ([_][]const u8{ "cleanup", "clone", "==", "<", "hash", "format" }, concrete, 0..) |name, instance, k| {
                        if (instance) |f| {
                            try seen.put(g.arena, .{ .function = f }, {});
                            continue;
                        }
                        const has = switch (k) {
                            0, 1 => d.drops,
                            2 => d.std_ifaces.contains(.eq),
                            3 => d.std_ifaces.contains(.ord),
                            4 => d.std_ifaces.contains(.hash),
                            else => d.std_ifaces.contains(.format),
                        };
                        if (!has) continue;
                        const f = (if (k == 2 or k == 3)
                            @import("declared_operators.zig").comparison(&table.operators, table.list, if (k == 2) .eq else .lt, C.Type.ofNamed(i))
                        else
                            table.findAttached(i, name)) orelse continue;
                        try seen.put(g.arena, .{ .function = f }, {});
                    }
                    for (t.args) |a| try addHeld(g.arena, seen, a);
                    for (t.fields) |f| try addHeld(g.arena, seen, f.type);
                    for (t.variants orelse &.{}) |v| for (v.fields) |f| try addHeld(g.arena, seen, f.type);
                },
            }
        }
        return false;
    }
};

fn report(table: *const tables.Table, sig: tables.Signature, mark: ast.CCallMark) !void {
    const d = table.list.diags;
    const message = try d.print("`{s}` has `#c({t})`, but reaches no C call", .{ @import("written_types.zig").ownName(sig), mark });
    const fix = try fixFor(d, mark);
    // Only an error needs the mark's offset; the signature need not keep it.
    for (table.units) |u| {
        if (u.src != sig.src) continue;
        for (u.file.decls) |decl| {
            if (decl != .func or decl.func.name.start != sig.name_start) continue;
            for (decl.func.marks) |m| if (m.cCall() == mark) {
                return removeMark(d, sig.src, m.start, message, fix);
            };
        }
    }
    try d.add(sig.src, sig.name_start, "c-call-mark", message, fix);
}

fn fixFor(d: *@import("../diag.zig").List, mark: ast.CCallMark) ![]const u8 {
    return d.print("remove `#c({t})`; it goes only on a function or test that can reach a `c::` call or `ptr::call`", .{mark});
}

fn removeMark(d: *@import("../diag.zig").List, src: *const @import("../diag.zig").Source, at: u32, message: []const u8, fix: []const u8) !void {
    const line = src.lineCol(at).line;
    const starts = src.line_starts;
    const end: u32 = if (line < starts.len) starts[line] else @intCast(src.text.len);
    try d.addEdit(src, at, "c-call-mark", message, fix, try d.arena.dupe(@import("../diag.zig").Piece, &.{.{ .start = starts[line - 1], .end = end, .text = "" }}));
}

fn addHeld(arena: Allocator, seen: *std.AutoArrayHashMapUnmanaged(Node, void), t: C.Type) !void {
    const b = t.base();
    if (b.isUnion()) {
        try addHeld(arena, seen, b.unionValue());
        try addHeld(arena, seen, b.unionError());
    } else if (b.namedIndex()) |i| try seen.put(arena, .{ .held = i }, {});
}

pub fn hasCall(body: C.Body) bool {
    if (body.foreign_call != null) return true;
    for (body.anons) |a| if (hasCall(a.body)) return true;
    return false;
}
