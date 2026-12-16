//! Read-only graph and demand observations. The receipt owns its storage and
//! never asks the compiler to run another pass, check or cache lookup.
const std = @import("std");
const G = @import("graph.zig");
const C = @import("../checked.zig");
const P = @import("plan.zig");
const Image = @import("../native/image.zig");
const Keys = @import("../checker/body_receipt.zig").CoreKeys;
const A = std.mem.Allocator;
const Ix = @import("index.zig");
const RowTape = @import("opt/kernel_wire.zig").Tape;
const Io = std.Io;
const Name = Image.Name;
const Hash = std.crypto.hash.Blake3;
const Digest = [16]u8;
const Body = struct { key: []const u8, variant: []const u8 };

pub const env_name = "KOVA_INTERNAL_CORE_GRAPHS";
pub const rows_env_name = "KOVA_INTERNAL_CORE_GRAPH_ROWS";
pub var active: ?*Dump = null;
pub var lane: ?*Lane = null;

pub const Dump = struct {
    w: *Io.Writer,
    keys: Keys,
    raw: ?*RawRows = null,
    images: usize = 0,
    failed: bool = false,
    constants: std.ArrayList(Digest) = .empty,

    pub fn constant(d: *Dump, ty: anytype, data: ?G.Static, types: C.Decls) void {
        if (d.failed) return;
        var e: Encoder = .{ .keys = &d.keys, .types = types };
        const reads = C.Reads.current;
        C.Reads.current = null;
        defer C.Reads.current = reads;
        e.add(.row, .{ ty, data });
        if (lane) |l| {
            l.event("plan-constant", finish(&e.hashes[@backingInt(Field.row)]));
            return;
        }
        d.constants.append(d.keys.a, finish(&e.hashes[@backingInt(Field.row)])) catch {
            d.failed = true;
        };
    }

    pub fn start(d: *Dump) void {
        active = d;
        @import("../checker/body_receipt.zig").core_keys = &d.keys;
        d.w.writeAll("core-graphs\t1\n") catch {
            d.failed = true;
        };
    }

    pub fn stop(d: *Dump) !void {
        @import("../checker/body_receipt.zig").core_keys = null;
        active = null;
        if (d.failed or d.keys.failed) return error.IncompleteReceipt;
        try d.w.print("end\t{d}\n", .{d.images});
        try d.w.flush();
    }
};

pub const Lane = struct {
    d: *Dump,
    a: A,
    number: usize,
    names: Image.NameMap(Body) = .empty,
    variants: std.AutoHashMapUnmanaged(*const anyopaque, usize) = .empty,
    caller: ?Name = null,
    rows: usize = 0,

    pub fn start(l: *Lane, d: *Dump, a: A, p: *const P.Plan, target: anytype, action: anytype, route: []const u8) void {
        l.* = .{ .d = d, .a = a, .number = d.images };
        d.images += 1;
        lane = l;
        l.header(p, target, action, route) catch {
            d.failed = true;
        };
    }

    pub fn stop(l: *Lane) void {
        lane = null;
        l.d.w.print("end-lane\t{d}\t{d}\n", .{ l.number, l.rows }) catch {
            l.d.failed = true;
        };
    }

    fn function(l: *const Lane, p: *const P.Plan, i: u32) ?Keys.Key {
        const id = p.module.functionAt(i).identity orelse return null;
        return l.d.keys.bodies.get(id.ptr);
    }

    fn closure(l: *Lane, p: *const P.Plan, i: usize) A.Error!?Keys.Key {
        const binding = p.closures.items[i].binding;
        if (binding != .lexical) return null;
        const src = binding.lexical;
        const parent = if (src.parent) |id| (try l.closure(p, @backingInt(id))) else l.function(p, src.function);
        const siblings = if (src.parent) |id| p.closures.items[@backingInt(id)].binding.lexical.anon.body.anons else p.module.functionAt(src.function).body.anons;
        // A summary-only parent hasn't replayed yet. Its closure still carries
        // its source span; the ordinal here only separates generated siblings.
        return if (parent) |k| try k.closure(l.a, if (src.index < siblings.len) siblings else &.{src.anon}, if (src.index < siblings.len) src.index else 0) else null;
    }

    fn register(l: *Lane, name: Name, key: ?Keys.Key, variant: []const u8) !void {
        if (key) |k| try l.names.put(l.a, name, .{ .key = k.text, .variant = variant });
    }

    pub fn derived(l: *Lane, name: Name, original: Name, variant: []const u8) void {
        if (l.d.failed) return;
        if (l.names.get(original)) |body| l.names.put(l.a, name, .{ .key = body.key, .variant = variant }) catch {
            l.d.failed = true;
        };
    }

    pub fn copy(l: *Lane, name: Name, original: Name, ordinal: usize) void {
        if (l.d.failed) return;
        const variant = std.fmt.allocPrint(l.a, "specialised:{d}", .{ordinal}) catch {
            l.d.failed = true;
            return;
        };
        l.derived(name, original, variant);
    }

    fn bodyKey(l: *const Lane, name: Name) Body {
        return l.names.get(name) orelse .{ .key = "", .variant = "generated" };
    }

    fn writeBody(l: *const Lane, name: Name) Io.Writer.Error!void {
        const body = l.bodyKey(name);
        if (body.key.len != 0) {
            try l.d.w.print("{s}\t{s}", .{ body.key, body.variant });
        } else {
            // Recipes have no checked body or source span. Keep that separate
            // from a source key, and preserve the recipe's logical names.
            try l.d.w.print("-\t-\t0\t0\t{s}\tordinary\t{x}:{x}", .{ body.variant, name.scope, name.spelling });
        }
    }

    fn header(l: *Lane, p: *const P.Plan, target: anytype, action: anytype, route: []const u8) !void {
        const w = l.d.w;
        const types = p.module.typeDecls();
        try w.print("lane\t{d}\t{f}\t{t}\t{s}\t{s}\t{x}\t{t}\t{}\t{}\t{t}\t{x}\n", .{
            l.number,                   target,       action,  route,    if (p.release) "release" else "dev",
            &l.d.keys.snapshot,         p.convention, p.trace, p.checks, p.sanitizer,
            &l.hash(p.optimise, types),
        });
        for (l.d.constants.items) |h| l.event("plan-constant", h);
        l.d.constants.clearRetainingCapacity();
        for (p.roots, 0..) |i, n| l.event("root", .{ n, p.index.get(i) });
        for (p.entries.items, 0..) |e, i| {
            const variant: []const u8 = if (e.handoff) |h| @tagName(h) else "base";
            const key = l.function(p, e.function);
            try l.register(e.name, key, variant);
            try l.row("entry");
            try w.print("{d}\t", .{i});
            try l.writeBody(e.name);
            try w.print("\t{x}\n", .{&l.hash(.{ e.shape, e.handoff, e.covered, e.summary != null, e.result_home, e.dev_operator, e.calls, e.referenced }, types)});
        }
        for (p.call_edges.items) |e| l.event("edge", .{ e[0], e[1] });
        for (p.closures.items, 0..) |c, i| {
            try l.register(c.name, try l.closure(p, i), "base");
            l.event("closure", .{ i, c.name });
        }
        for (p.imports.items, 0..) |r, i| l.event("import", .{ i, r.name, l.hash(r.shape, types) });
        for (p.exports.items, 0..) |r, i| {
            try l.register(r.name, l.function(p, r.function), "c-export");
            l.event("export", .{ i, r.name });
        }
        for (p.callbacks.items, 0..) |r, i| {
            if (r.target == .kova) {
                const variant = try std.fmt.allocPrint(l.a, "c-callback:{d}", .{i});
                try l.register(r.name, l.function(p, r.target.kova.function), variant);
            }
            l.event("callback", .{ i, r.name, l.hash(r.proto, types) });
        }
        for (p.passes.items, 0..) |r, i| {
            const variant = try std.fmt.allocPrint(l.a, "outline:{d}", .{@backingInt(r.facts.site)});
            try l.register(r.name, if (r.lexical) |id| try l.closure(p, @backingInt(id)) else l.function(p, r.function), variant);
            l.event("outline", .{ i, r.name });
        }
        for (p.discovery_recipes.keys()) |r| l.event("recipe", r);
        for (p.key_recipes.items) |r| l.event("key-recipe", .{ r.name, l.hash(r.ty, types) });
        for (p.clone_recipes.items) |r| l.event("clone-recipe", r.name);
        for (p.display_entries.items) |r| l.event("display-recipe", r.name);
        for (p.visits.items) |r| l.event("visit-recipe", r);
        for (p.cleanup.steps.items) |r| l.event("cleanup-recipe", r.name);
        for (p.tasks.items) |r| {
            const key = if (r.lexical) |id| try l.closure(p, @backingInt(id)) else l.function(p, r.parent);
            const Saved = @import("task_record.zig").Saved;
            const OccId = @import("../checked.zig").facts.OccId;
            const publication: ?struct { OccId, []const Saved, []const u32 } = if (r.publication) |v| .{ v.statement, v.bindings, v.slots } else null;
            l.event("task-recipe", .{ r.names, r.occurrence.site, l.hash(.{ r.args, r.result, r.error_tag, publication, r.bytes }, types) });
            for (std.enums.values(@import("task_record.zig").Callback), r.names) |role, name| {
                const variant = try std.fmt.allocPrint(l.a, "task:{d}:{t}", .{ @backingInt(r.occurrence.site), role });
                try l.register(name, key, variant);
            }
        }
        for (p.witness_tables.items) |r| {
            l.event("witness-recipe", .{ r.name, r.display, l.hash(r.bases, types) });
            for (r.methods, 0..) |m, i| if (m) |method| {
                l.event("witness-method", .{ i, method.target, l.hash(.{ method.receiver, method.shape, method.receiver_index }, types) });
            } else l.event("witness-method", .{i});
        }
    }

    pub fn bindings(l: *Lane, b: @import("bindings.zig").Set, types: C.Decls) void {
        if (l.d.failed) return;
        for (b.private, b.shapes, 0..) |name, shape, i| {
            l.event("binding", .{ i, name, l.hash(shape, types) });
        }
    }

    pub fn witness(l: *Lane, name: Name, slots: []const ?Name) void {
        l.event("witness-slots", .{ name, l.hash(slots, .{}) });
    }

    pub fn gap(l: *Lane, g: P.Gap, types: C.Decls) void {
        l.event("gap", .{ g.entry, g.reason, g.occurrence, l.hash(.{ g.record, g.at }, types) });
    }

    pub fn preOpt(l: *Lane, name: Name, ix: *const Ix.Index, types: C.Decls) void {
        const ordinal = l.rows;
        l.observe(name, "pre-opt", "verified", ix.g, types);
        if (l.d.failed) return;
        if (l.d.raw) |raw| raw.body(l.number, ordinal, ix) catch {
            raw.failed = true;
        };
    }

    pub fn observe(l: *Lane, name: Name, stage: []const u8, status: []const u8, g: *const G.Graph, types: C.Decls) void {
        if (l.d.failed) return;
        const reads = C.Reads.current;
        C.Reads.current = null;
        defer C.Reads.current = reads;
        l.graph(name, stage, status, g, types) catch {
            l.d.failed = true;
        };
    }

    fn graph(l: *Lane, name: Name, stage: []const u8, status: []const u8, g: *const G.Graph, types: C.Decls) !void {
        var h: Encoder = .{ .keys = &l.d.keys, .types = types };
        h.add(.abi, g.shape);
        h.add(.lanes, g.types.items);
        h.add(.slots, g.slots.items);
        h.add(.slots, g.item_bounds.items);
        h.add(.slots, g.input_homes.items);
        // Lookup by the graph's value order, not the map's bucket order.
        if (g.projections.count() != 0) for (0..g.types.items.len) |i| {
            if (g.projections.get(@fromBackingInt(@intCast(i)))) |x| h.add(.slots, .{ i, x });
        };
        h.add(.sites, .{ g.sanitize, g.trace, g.checks, g.compact_copies, g.snapshot_copies });
        h.add(.sites, g.access_lines.items);
        h.add(.ops, g.insts.items.len);
        for (g.insts.items, 0..) |inst, i| {
            h.position = i;
            h.add(.ops, inst);
        }
        h.add(.blocks, g.blocks.items.len);
        for (g.blocks.items, 0..) |block, i| {
            h.position = g.insts.items.len + i;
            h.add(.blocks, block);
        }
        try l.row("graph");
        try l.writeBody(name);
        try l.d.w.print("\t{s}\t{s}", .{ stage, status });
        for (h.hashes[0..@backingInt(Field.row)]) |*b| try l.d.w.print("\t{x}", .{&finish(b)});
        try l.d.w.writeByte('\n');
    }

    pub fn keptVariant(l: *Lane, name: Name, kind: []const u8, v: ?*const anyopaque, costs: anytype) void {
        if (l.d.failed) return;
        if (v) |ptr| l.variants.put(l.a, ptr, l.variants.count()) catch {
            l.d.failed = true;
            return;
        };
        l.event("variant", .{ name, kind, l.variantId(v), costs });
    }

    pub fn variantId(l: *const Lane, v: ?*const anyopaque) ?usize {
        return if (v) |ptr| l.variants.get(ptr) else null;
    }

    pub fn admission(l: *Lane, where: anytype, target: G.Code, v: ?*const anyopaque, reason: []const u8, cost: anytype) void {
        if (l.caller) |caller| l.event("inline-admission", .{ caller, where, target, l.variantId(v), reason, cost });
    }

    pub fn event(l: *Lane, kind: []const u8, value: anytype) void {
        if (l.d.failed) return;
        l.writeEvent(kind, value) catch {
            l.d.failed = true;
        };
    }

    fn writeEvent(l: *Lane, kind: []const u8, value: anytype) !void {
        try l.row(kind);
        try writeValue(l.d.w, value);
        try l.d.w.writeByte('\n');
    }

    fn row(l: *Lane, kind: []const u8) !void {
        try l.d.w.print("{s}\t{d}\t{d}\t", .{ kind, l.number, l.rows });
        l.rows += 1;
    }

    fn hash(l: *const Lane, value: anytype, types: C.Decls) Digest {
        const reads = C.Reads.current;
        C.Reads.current = null;
        defer C.Reads.current = reads;
        var h: Encoder = .{ .keys = &l.d.keys, .types = types };
        h.add(.row, value);
        return finish(&h.hashes[@backingInt(Field.row)]);
    }
};

// The tape is small row data, not whole graphs. Keep its admitted IDs and
// prices readable so a moved or refused call can be found without a rerun.
fn writeValue(w: *Io.Writer, value: anytype) Io.Writer.Error!void {
    const T = @TypeOf(value);
    if (T == Name) return writeValue(w, .{ value.scope, @as([]const u8, value.spelling) });
    switch (@typeInfo(T)) {
        .void => try w.writeAll("-"),
        .bool => try w.print("{}", .{value}),
        .int, .comptime_int => try w.print("{d}", .{value}),
        .@"enum" => |info| if (info.mode == .exhaustive)
            try w.writeAll(@tagName(value))
        else
            try w.print("{d}", .{@backingInt(value)}),
        .optional => if (value) |v| try writeValue(w, v) else try w.writeAll("null"),
        .@"struct" => |info| {
            try w.writeByte('(');
            inline for (info.field_names, 0..) |field, i| {
                if (i != 0) try w.writeByte(',');
                try writeValue(w, @field(value, field));
            }
            try w.writeByte(')');
        },
        .@"union" => switch (value) {
            inline else => |v, tag| {
                try w.print("{t}:", .{tag});
                try writeValue(w, v);
            },
        },
        .array => |a| if (a.child == u8) try w.print("{x}", .{&value}) else {
            try w.writeByte('[');
            for (&value, 0..) |v, i| {
                if (i != 0) try w.writeByte(',');
                try writeValue(w, v);
            }
            try w.writeByte(']');
        },
        .pointer => try w.print("\"{f}\"", .{std.zig.fmtString(@as([]const u8, value))}),
        else => @compileError("not a tape payload: " ++ @typeName(T)),
    }
}

const Field = enum { lanes, ops, blocks, slots, sites, constants, abi, row };

fn finish(h: *const Hash) Digest {
    var full: [32]u8 = undefined;
    h.final(&full);
    return full[0..16].*;
}

const Encoder = struct {
    keys: *const Keys,
    types: C.Decls,
    hashes: [@typeInfo(Field).@"enum".field_names.len]Hash = @splat(.init(.{})),
    position: usize = 0,

    fn add(e: *Encoder, comptime field: Field, value: anytype) void {
        const h = &e.hashes[@backingInt(field)];
        const T = @TypeOf(value);
        if (T == Name) return e.add(field, .{ value.scope, @as([]const u8, value.spelling) });
        if (T == C.Loc) {
            const f = e.keys.file(value.file);
            return e.add(field, .{ f.package, f.path, value.line, value.col, value.in_std });
        }
        if (T == G.Site) {
            if (field == .ops or field == .blocks) return e.side(.sites, field, value);
            const f = e.keys.file(value.file);
            return e.add(field, .{ f.package, f.path, value.line, value.col, value.inherited, value.untraced, value.relayed });
        }
        if (T == G.Shape and field == .ops) return e.side(.abi, field, value);
        if (T == G.Leaves) return e.add(field, .{ value.size, value.alignment, value.lanes() });
        if (T == C.Type) {
            if (value.isOptional()) return e.add(field, .{ @as([]const u8, "?"), value.item() });
            if (value.isUnion()) return e.add(field, .{ @as([]const u8, "!"), value.unionValue(), value.unionError() });
            if (value.namedIndex()) |i| {
                const d = C.declAt(e.types, i);
                return e.add(field, .{ @as([]const u8, "named"), d.identity orelse d.name });
            }
            return e.add(field, @as([]const u8, @tagName(value)));
        }
        if (T == G.Op and field == .ops) {
            switch (value) {
                inline .iconst, .fconst, .data_addr, .static_addr => |v, tag| {
                    e.add(field, @as([]const u8, @tagName(tag)));
                    e.side(.constants, field, v);
                    return;
                },
                else => {},
            }
        }
        switch (@typeInfo(T)) {
            .void => {},
            .bool => h.update(&.{@intFromBool(value)}),
            .int, .comptime_int => {
                const bits: u64 = if (@typeInfo(T) == .int and @typeInfo(T).int.signedness == .signed) @bitCast(@as(i64, value)) else value;
                h.update(&std.mem.toBytes(std.mem.nativeToLittle(u64, bits)));
            },
            .@"enum" => |info| if (info.mode == .exhaustive)
                e.add(field, @as([]const u8, @tagName(value)))
            else
                e.add(field, @backingInt(value)),
            .optional => {
                e.add(field, value != null);
                if (value) |v| e.add(field, v);
            },
            .@"struct" => |info| inline for (info.field_names) |name| e.add(field, @field(value, name)),
            .@"union" => switch (value) {
                inline else => |v, tag| {
                    e.add(field, @as([]const u8, @tagName(tag)));
                    e.add(field, v);
                },
            },
            .array => for (&value) |v| e.add(field, v),
            .pointer => |p| switch (p.size) {
                .one => e.add(field, value.*),
                .slice => {
                    e.add(field, value.len);
                    if (p.child == u8) h.update(value) else for (value) |v| e.add(field, v);
                },
                else => @compileError("not a receipt payload: " ++ @typeName(T)),
            },
            else => @compileError("not a receipt payload: " ++ @typeName(T)),
        }
    }

    fn side(e: *Encoder, comptime dest: Field, comptime from: Field, value: anytype) void {
        e.add(dest, .{ from, e.position, value });
    }
};

/// A replay fixture for the graph-local boundary, separate from the TSV
/// digest receipt. Each frame is joined to its pre-opt row by lane/ordinal.
pub const RawRows = struct {
    w: *Io.Writer,
    tape: RowTape,
    failed: bool = false,

    pub fn start(r: *RawRows) void {
        r.w.writeAll("CGI1") catch {
            r.failed = true;
        };
    }

    pub fn stop(r: *RawRows) !void {
        if (r.failed) return error.IncompleteReceipt;
        try r.w.writeAll(&.{ 0, 0, 0, 0 });
        try r.w.flush();
    }

    fn body(r: *RawRows, lane_number: usize, ordinal: usize, ix: *const Ix.Index) !void {
        if (r.failed) return;
        const t = &r.tape;
        t.bytes.clearRetainingCapacity();
        defer if (t.bytes.capacity > 256 * 1024) t.bytes.clearAndFree(t.a);
        try t.word(0); // frame size
        try t.len(lane_number);
        try t.len(ordinal);
        try t.word(0); // graph size
        const g = ix.g;
        try t.len(g.shape.inputs());
        try t.flat(.{ g.shape.result, g.shape.results, g.shape, g.sanitize, g.trace, g.checks, g.compact_copies, g.snapshot_copies });
        try t.flat(.{ g.types.items, g.blocks.items, g.insts.items, g.slots.items, g.item_bounds.items, g.input_homes.items });
        try t.len(g.projections.count());
        if (g.projections.count() != 0) for (0..g.types.items.len) |i| {
            if (g.projections.get(@fromBackingInt(@intCast(i)))) |x| try t.flat(.{ @as(u32, @intCast(i)), x });
        };
        try t.flat(g.access_lines.items);
        t.patch(12, t.bytes.items.len - 16);
        try t.flat(.{ ix.defs, ix.pred_start, ix.pred_list, ix.rpo, ix.rank, ix.idom, ix.dom });
        t.patch(0, t.bytes.items.len - 4);
        try r.w.writeAll(t.bytes.items);
    }
};
