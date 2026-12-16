//! Read-only graph and demand observations. The receipt owns its storage and
//! never asks the compiler to run another pass, check or cache lookup.
const std = @import("std");
const G = @import("graph.zig");
const C = @import("../checked.zig");
const Image = @import("../image/image.zig");
const Keys = @import("../checker/body_receipt.zig").CoreKeys;
const A = std.mem.Allocator;
const Ix = @import("index.zig");
const RowTape = @import("opt/kernel_wire.zig").Tape;
const Io = std.Io;
const Name = Image.Name;
const Hash = std.crypto.hash.Blake3;
const Digest = [16]u8;
const Body = struct { key: []const u8, variant: []const u8 };
const Inputs = @import("verifier_inputs.zig");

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
    constants: std.ArrayList(struct { Digest, []const u8 }) = .empty,

    pub fn constant(d: *Dump, ty: anytype, data: ?G.Static, types: C.Decls) void {
        if (d.failed) return;
        if (lane) |l| return l.digestEvent("plan-constant", .{}, .{ ty, data }, types);
        var e: Encoder = .{ .keys = &d.keys, .types = types };
        const reads = C.Reads.current;
        C.Reads.current = null;
        defer C.Reads.current = reads;
        e.add(.row, .{ ty, data });
        // Planning folds constants before its lane starts; the lane header
        // writes them first, so keep their neutral rows until then.
        var row: RowTape = .{ .a = d.keys.a };
        if (d.raw != null) row.neutral(.{ ty, data }) catch {
            d.failed = true;
        };
        d.constants.append(d.keys.a, .{ finish(&e.hashes[@backingInt(Field.row)]), row.bytes.items }) catch {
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
    /// The entry shapes and pass of the latest verification, which the next
    /// pre-opt frame records as its verifier's inputs.
    verified: struct { shapes: []const G.Shape = &.{}, pass: bool = false } = .{},

    pub fn start(l: *Lane, d: *Dump, a: A) void {
        l.* = .{ .d = d, .a = a, .number = d.images };
        d.images += 1;
        lane = l;
    }

    pub fn stop(l: *Lane) void {
        lane = null;
        l.d.w.print("end-lane\t{d}\t{d}\n", .{ l.number, l.rows }) catch {
            l.d.failed = true;
        };
    }

    pub fn register(l: *Lane, name: Name, key: ?Keys.Key, variant: []const u8) !void {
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

    pub fn writeBody(l: *const Lane, name: Name, w: *Io.Writer) Io.Writer.Error!void {
        const body = l.bodyKey(name);
        if (body.key.len != 0) {
            try w.print("{s}\t{s}", .{ body.key, body.variant });
        } else {
            // Recipes have no checked body or source span. Keep that separate
            // from a source key, and preserve the recipe's logical names.
            try w.print("-\t-\t0\t0\t{s}\tordinary\t{x}:{x}", .{ body.variant, name.scope, name.spelling });
        }
    }

    pub fn bindings(l: *Lane, b: @import("bindings.zig").Set, types: C.Decls) void {
        if (l.d.failed) return;
        for (b.private, b.shapes, 0..) |name, shape, i| {
            l.digestEvent("binding", .{ i, name }, shape, types);
        }
    }

    pub fn witness(l: *Lane, name: Name, slots: []const ?Name) void {
        l.digestEvent("witness-slots", .{name}, slots, .{});
    }

    pub fn verifying(l: *Lane, shapes: []const G.Shape, pass: bool) void {
        l.verified = .{ .shapes = shapes, .pass = pass };
    }

    pub fn preOpt(l: *Lane, name: Name, ix: *const Ix.Index, types: C.Decls, set: *const Inputs.Bindings) void {
        l.observeWith(name, "pre-opt", "verified", ix.g, .{ .ix = ix, .shapes = l.verified.shapes, .pass = l.verified.pass, .bindings = set }, types);
    }

    pub fn observe(l: *Lane, name: Name, stage: []const u8, status: []const u8, g: *const G.Graph, types: C.Decls) void {
        l.observeWith(name, stage, status, g, null, types);
    }

    fn observeWith(l: *Lane, name: Name, stage: []const u8, status: []const u8, g: *const G.Graph, verified: ?Inputs.Of, types: C.Decls) void {
        if (l.d.failed) return;
        const ordinal = l.rows;
        const reads = C.Reads.current;
        C.Reads.current = null;
        defer C.Reads.current = reads;
        l.graph(name, stage, status, g, types) catch {
            l.d.failed = true;
            return;
        };
        // A pass that left the graph as it was (or never ran) gives an empty
        // part: the graph is the body's previous frame's, and only the
        // receipt row says which pass kept it.
        const kept = std.mem.eql(u8, status, "unchanged") or std.mem.eql(u8, status, "skipped");
        if (l.d.raw) |raw| raw.graph(l.number, ordinal, if (kept) null else g, verified) catch {
            raw.failed = true;
        };
    }

    /// A tape row whose last field is a digest of `value`. The neutral rows
    /// hold `value` itself under the row's ordinal (`RawRows`).
    pub fn digestEvent(l: *Lane, kind: []const u8, fields: anytype, value: anytype, types: C.Decls) void {
        if (l.d.failed) return;
        const ordinal = l.rows;
        const h = l.hash(value, types);
        if (@typeInfo(@TypeOf(fields)).@"struct".field_names.len == 0) l.event(kind, h) else l.event(kind, fields ++ .{h});
        l.neutral(ordinal, value);
    }

    /// The neutral row of a digest the receipt wrote at `ordinal`.
    pub fn neutral(l: *Lane, ordinal: usize, value: anytype) void {
        if (l.d.failed) return;
        if (l.d.raw) |raw| raw.value(l.number, ordinal, value) catch {
            raw.failed = true;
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
        try l.writeBody(name, l.d.w);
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

    pub fn row(l: *Lane, kind: []const u8) !void {
        try l.d.w.print("{s}\t{d}\t{d}\t", .{ kind, l.number, l.rows });
        l.rows += 1;
    }

    pub fn hash(l: *const Lane, value: anytype, types: C.Decls) Digest {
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

/// The neutral rows of the receipt, for another implementation to compare
/// byte for byte. Each frame joins to its TSV row by lane and ordinal: every
/// graph row at its stage, and the value behind every other digest. Values
/// use the graph kernel wire's flat form (`kernel_wire.zig`).
pub const RawRows = struct {
    w: *Io.Writer,
    tape: RowTape,
    failed: bool = false,

    pub const magic = "CGI3";
    /// The lane header's frame, which has no tape ordinal.
    pub const lane_ordinal = std.math.maxInt(u32);
    pub const Kind = enum(u32) {
        /// A `pre-opt` graph with its verifier's inputs, and its verified
        /// index.
        verified,
        /// A graph at a later stage, without an index; an empty part if
        /// the stage is `unchanged` or `skipped`.
        graph,
        /// The value a tape row or lane header digests.
        value,
    };

    pub fn start(r: *RawRows) void {
        r.w.writeAll(magic) catch {
            r.failed = true;
        };
    }

    pub fn stop(r: *RawRows) !void {
        if (r.failed) return error.IncompleteReceipt;
        try r.w.writeAll(&.{ 0, 0, 0, 0 });
        try r.w.flush();
    }

    fn graph(r: *RawRows, lane_number: usize, ordinal: usize, graph_rows: ?*const G.Graph, verified: ?Inputs.Of) !void {
        if (r.failed) return;
        const t = try r.begin(lane_number, ordinal, if (verified != null) .verified else .graph);
        const g = graph_rows orelse return r.end();
        try t.len(g.shape.inputs());
        try t.flat(.{ g.shape.result, g.shape.results, g.shape, g.sanitize, g.trace, g.checks, g.compact_copies, g.snapshot_copies });
        try t.flat(.{ g.types.items, g.blocks.items, g.insts.items, g.slots.items, g.item_bounds.items, g.input_homes.items });
        try t.len(g.projections.count());
        if (g.projections.count() != 0) for (0..g.types.items.len) |i| {
            if (g.projections.get(@fromBackingInt(@intCast(i)))) |x| try t.flat(.{ @as(u32, @intCast(i)), x });
        };
        try t.flat(g.access_lines.items);
        if (verified) |v| try Inputs.write(t, v);
        t.patch(16, t.bytes.items.len - 20);
        if (verified) |v| try t.flat(.{ v.ix.defs, v.ix.pred_start, v.ix.pred_list, v.ix.rpo, v.ix.rank, v.ix.idom, v.ix.dom });
        try r.end();
    }

    fn value(r: *RawRows, lane_number: usize, ordinal: usize, v: anytype) !void {
        if (r.failed) return;
        const t = try r.begin(lane_number, ordinal, .value);
        try t.neutral(v);
        t.patch(16, t.bytes.items.len - 20);
        try r.end();
    }

    pub fn bytes(r: *RawRows, lane_number: usize, ordinal: usize, row: []const u8) !void {
        if (r.failed) return;
        const t = try r.begin(lane_number, ordinal, .value);
        try t.bytes.appendSlice(t.a, row);
        t.patch(16, row.len);
        try r.end();
    }

    /// Frame: size of the rest, lane, ordinal, kind, part size, the part
    /// (graph rows or value), then a `verified` frame's index rows.
    fn begin(r: *RawRows, lane_number: usize, ordinal: usize, kind: Kind) !*RowTape {
        const t = &r.tape;
        t.bytes.clearRetainingCapacity();
        try t.word(0);
        try t.len(lane_number);
        try t.len(ordinal);
        try t.word(@backingInt(kind));
        try t.word(0);
        return t;
    }

    fn end(r: *RawRows) !void {
        const t = &r.tape;
        defer if (t.bytes.capacity > 256 * 1024) t.bytes.clearAndFree(t.a);
        t.patch(0, t.bytes.items.len - 4);
        try r.w.writeAll(t.bytes.items);
    }
};
