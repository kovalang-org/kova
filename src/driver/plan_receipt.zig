//! Record a plan in an active graph receipt, in discovery order.
const std = @import("std");
const C = @import("../checked.zig");
const P = @import("../core/plan.zig");
const Lane = @import("../core/graph_receipt.zig").Lane;
const Raw = @import("../core/graph_receipt.zig").RawRows;
const Keys = @import("../checker/body_receipt.zig").CoreKeys;
const A = std.mem.Allocator;

pub fn header(l: *Lane, p: *const P.Plan, target: anytype, action: anytype, route: []const u8) !void {
    const w = l.d.w;
    const types = p.module.typeDecls();
    try w.print("lane\t{d}\t{f}\t{t}\t{s}\t{s}\t{x}\t{t}\t{}\t{}\t{t}\t{x}\n", .{
        l.number,                   target,       action,  route,    if (p.release) "release" else "dev",
        &l.d.keys.snapshot,         p.convention, p.trace, p.checks, p.sanitizer,
        &l.hash(p.optimise, types),
    });
    l.neutral(Raw.lane_ordinal, p.optimise);
    for (l.d.constants.items) |c| {
        const ordinal = l.rows;
        l.event("plan-constant", c[0]);
        if (l.d.raw) |raw| raw.bytes(l.number, ordinal, c[1]) catch {
            raw.failed = true;
        };
    }
    l.d.constants.clearRetainingCapacity();
    for (p.roots, 0..) |i, n| l.event("root", .{ n, p.index.get(i) });
    for (p.entries.items, 0..) |e, i| {
        const variant: []const u8 = if (e.handoff) |h| @tagName(h) else "base";
        const key = function(l, p, e.function);
        try l.register(e.name, key, variant);
        const ordinal = l.rows;
        const row = .{ e.shape, e.handoff, e.covered, e.summary != null, e.result_home, e.dev_operator, e.calls, e.referenced };
        try l.row("entry");
        try w.print("{d}\t", .{i});
        try l.writeBody(e.name, w);
        try w.print("\t{x}\n", .{&l.hash(row, types)});
        l.neutral(ordinal, row);
    }
    for (p.call_edges.items) |e| l.event("edge", .{ e[0], e[1] });
    for (p.closures.items, 0..) |c, i| {
        try l.register(c.name, try closure(l, p, i), "base");
        l.event("closure", .{ i, c.name });
    }
    for (p.imports.items, 0..) |r, i| l.digestEvent("import", .{ i, r.name }, r.shape, types);
    for (p.exports.items, 0..) |r, i| {
        try l.register(r.name, function(l, p, r.function), "c-export");
        l.event("export", .{ i, r.name });
    }
    for (p.callbacks.items, 0..) |r, i| {
        if (r.target == .kova) {
            const variant = try std.fmt.allocPrint(l.a, "c-callback:{d}", .{i});
            try l.register(r.name, function(l, p, r.target.kova.function), variant);
        }
        l.digestEvent("callback", .{ i, r.name }, r.proto, types);
    }
    for (p.passes.items, 0..) |r, i| {
        const variant = try std.fmt.allocPrint(l.a, "outline:{d}", .{@backingInt(r.facts.site)});
        try l.register(r.name, if (r.lexical) |id| try closure(l, p, @backingInt(id)) else function(l, p, r.function), variant);
        l.event("outline", .{ i, r.name });
    }
    for (p.discovery_recipes.keys()) |r| l.event("recipe", r);
    for (p.key_recipes.items) |r| l.digestEvent("key-recipe", .{r.name}, r.ty, types);
    for (p.clone_recipes.items) |r| l.event("clone-recipe", r.name);
    for (p.display_entries.items) |r| l.event("display-recipe", r.name);
    for (p.visits.items) |r| l.event("visit-recipe", r);
    for (p.cleanup.steps.items) |r| l.event("cleanup-recipe", r.name);
    for (p.tasks.items) |r| {
        const key = if (r.lexical) |id| try closure(l, p, @backingInt(id)) else function(l, p, r.parent);
        const Saved = @import("../core/task_record.zig").Saved;
        const OccId = @import("../checked.zig").facts.OccId;
        const publication: ?struct { OccId, []const Saved, []const u32 } = if (r.publication) |v| .{ v.statement, v.bindings, v.slots } else null;
        l.digestEvent("task-recipe", .{ r.names, r.occurrence.site }, .{ r.args, r.result, r.error_tag, publication, r.bytes }, types);
        for (std.enums.values(@import("../core/task_record.zig").Callback), r.names) |role, name| {
            const variant = try std.fmt.allocPrint(l.a, "task:{d}:{t}", .{ @backingInt(r.occurrence.site), role });
            try l.register(name, key, variant);
        }
    }
    for (p.witness_tables.items) |r| {
        l.digestEvent("witness-recipe", .{ r.name, r.display }, r.bases, types);
        for (r.methods, 0..) |m, i| if (m) |method| {
            l.digestEvent("witness-method", .{ i, method.target }, .{ method.receiver, method.shape, method.receiver_index }, types);
        } else l.event("witness-method", .{i});
    }
}

fn function(l: *const Lane, p: *const P.Plan, i: u32) ?Keys.Key {
    const id = p.module.functionAt(i).identity orelse return null;
    return l.d.keys.bodies.get(id.ptr);
}

fn closure(l: *Lane, p: *const P.Plan, i: usize) A.Error!?Keys.Key {
    const binding = p.closures.items[i].binding;
    if (binding != .lexical) return null;
    const src = binding.lexical;
    const parent = if (src.parent) |id| (try closure(l, p, @backingInt(id))) else function(l, p, src.function);
    const siblings = if (src.parent) |id| p.closures.items[@backingInt(id)].binding.lexical.anon.body.anons else p.module.functionAt(src.function).body.anons;
    // A summary-only parent hasn't replayed yet. Its closure still carries
    // its source span; the ordinal here only separates generated siblings.
    return if (parent) |k| try k.closure(l.a, if (src.index < siblings.len) siblings else &.{src.anon}, if (src.index < siblings.len) src.index else 0) else null;
}

pub fn gap(l: *Lane, g: P.Gap, types: C.Decls) void {
    l.digestEvent("gap", .{ g.entry, g.reason, g.occurrence }, .{ g.record, g.at }, types);
}
