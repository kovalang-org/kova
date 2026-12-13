//! Track which checked bodies reach C so a declaration marked `#c` can be rejected if it never does.
const std = @import("std");
const C = @import("../checked.zig");
const ast = @import("../ast.zig");
const tables = @import("tables.zig");

const Allocator = std.mem.Allocator;
pub const Node = union(enum) { function: u32, held: u32, formatted: u32, unknown };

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

    pub fn formats(g: *Graph, types: []const C.Type) !void {
        if (g.active) for (types) |t| try addType(g.arena, &g.edges, t, .formatted);
    }

    const Seen = std.AutoArrayHashMapUnmanaged(Node, void);

    pub fn validate(g: *Graph, m: anytype, tests: []const C.Test, test_edges: []const []const Node) !void {
        const table = m.table;
        var seen: Seen = .empty;
        for (table.allSigs(), 0..) |sig, start| {
            const mark = sig.c_call_mark orelse continue;
            // One mark on the declaration, not a different contract for each type argument.
            // Open bodies may call a constraint or drop a value whose type isn't known yet.
            if (C.functionRow(m.functions.items, start).generic or sig.twin) continue;
            // A body unchecked, or checked with an error, is no evidence that it reaches no C.
            if (m.unchecked.unknown(@intCast(start))) continue;
            seen.clearRetainingCapacity();
            try seen.put(g.arena, .{ .function = @intCast(start) }, {});
            if (!try g.reachesC(m, &seen)) try report(table, sig, mark);
        }
        for (tests, test_edges) |t, edges| {
            const mark = t.c_call_mark orelse continue;
            if (hasCall(t.body)) continue;
            seen.clearRetainingCapacity();
            for (edges) |edge| try seen.put(g.arena, edge, {});
            if (!try g.reachesC(m, &seen)) {
                const site = t.c_mark_site.?;
                const diags = table.list.diags;
                try removeMark(diags, site.src, site.at, try diags.print("test \"{s}\" has `#c({t})`, but reaches no C call", .{ t.name, mark }), try fixFor(diags, mark));
            }
        }
    }

    fn reachesC(g: *Graph, m: anytype, seen: *Seen) !bool {
        const table = m.table;
        var n: usize = 0;
        while (n < seen.count()) : (n += 1) {
            switch (seen.keys()[n]) {
                .unknown => return true,
                .function => |i| {
                    // A deferred std body isn't an unknown call. Visit it only if
                    // the mark needs it, before reading rows that may move as
                    // specialization adds instances.
                    if (m.unchecked.pending(i) and C.functionRow(m.functions.items, i).in_std)
                        try m.visitBody(i, false);
                    const f = C.functionRow(m.functions.items, i).*;
                    if (hasCall(f.body)) return true;
                    if (f.dispatch or m.unchecked.unknown(i)) return true;
                    if (f.generic) {
                        const sig = table.sigAt(i);
                        if (sig.kind != .declared) return true;
                        const walk: @import("../checked_walk.zig").Walk(Template, false) = .{ .hooks = .{ .arena = g.arena, .seen = seen, .receiver = sig.owner_type } };
                        try walk.body(f.body, false);
                        continue;
                    }
                    if (i < g.bodies.items.len) for (g.bodies.items[i]) |to| try seen.put(g.arena, to, {});
                },
                inline .held, .formatted => |i, op| {
                    const t = table.typeAt(i).*;
                    // Formatting an interface dispatches through its table, just
                    // like a method call. The concrete formatter may call C.
                    if (t.iface != null and op == .formatted) return true;
                    if (t.pointer or t.func != null or t.iface != null) continue;
                    if (t.open or t.param) return true;
                    // Follow the declared operations, never the set of instances a
                    // different body happened to need. Holding a value doesn't format it.
                    const d = table.typeAt(t.decl(i)).*;
                    if (op == .formatted) {
                        if (d.std_ifaces.contains(.format)) if (table.findAttached(i, "format")) |f| {
                            try seen.put(g.arena, .{ .function = f }, {});
                            if (table.formatIsLiteral(i)) continue;
                        };
                    } else for ([_][]const u8{ "cleanup", "clone", "==", "<", "hash" }, 0..) |name, k| {
                        const has = switch (k) {
                            0, 1 => d.drops,
                            2 => d.std_ifaces.contains(.eq),
                            3 => d.std_ifaces.contains(.ord),
                            else => d.std_ifaces.contains(.hash),
                        };
                        if (!has) continue;
                        const f = (if (k == 2 or k == 3)
                            @import("declared_operators.zig").comparison(&table.operators, table.list, if (k == 2) .eq else .lt, C.Type.ofNamed(i))
                        else
                            table.findAttached(i, name)) orelse continue;
                        try seen.put(g.arena, .{ .function = f }, {});
                    }
                    for (t.args) |a| try addType(g.arena, seen, a, op);
                    for (t.fields) |f| try addType(g.arena, seen, f.type, op);
                    for (t.variants orelse &.{}) |v| for (v.fields) |f| try addType(g.arena, seen, f.type, op);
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

// Implicit generic operations need not have a compiled instance. Follow
// their checked templates. The held type already covers the receiver;
// other open types, indirect calls and constraints stay conservative.
const Template = struct {
    arena: Allocator,
    seen: *Graph.Seen,
    receiver: ?C.Type,

    pub fn ty(h: Template, t: C.Type) !C.Type {
        if (t != h.receiver) try addType(h.arena, h.seen, t, .held);
        return t;
    }

    pub fn bodyFormats(h: Template, _: anytype, types: []const C.Type, comptime _: bool) !void {
        for (types) |t| try addType(h.arena, h.seen, t, .formatted);
    }

    pub fn assignmentTarget(h: Template, c: C.Call) !u32 {
        try h.seen.put(h.arena, if (c.through == null) .{ .function = c.func } else .unknown, {});
        return c.func;
    }

    pub fn call(h: Template, walk: anytype, c: C.Call) error{OutOfMemory}!void {
        try walk.callOperands(c, try h.assignmentTarget(c));
    }

    pub fn funcValue(h: Template, f: @FieldType(C.Expr.Kind, "func"), _: C.Type) !void {
        try h.seen.put(h.arena, .{ .function = f.func }, {});
    }
};

fn addType(arena: Allocator, seen: *Graph.Seen, t: C.Type, comptime op: std.meta.Tag(Node)) error{OutOfMemory}!void {
    const b = t.base();
    if (b.isUnion()) {
        try addType(arena, seen, b.unionValue(), op);
        try addType(arena, seen, b.unionError(), op);
    } else if (b.namedIndex()) |i| try seen.put(arena, @unionInit(Node, @tagName(op), i), {});
}

pub fn hasCall(body: C.Body) bool {
    if (body.foreign_call != null) return true;
    for (body.anons) |a| if (hasCall(a.body)) return true;
    return false;
}
