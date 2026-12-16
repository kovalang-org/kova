//! Realize admitted layouts and transport typed values at use sites.
const declAt = @import("../checked.zig").declAt;
const std = @import("std");
const Walk = @import("walk.zig");
const G = @import("graph.zig");
const F = @import("../facts.zig");
const Shape = @import("../value_types.zig").Shape;
pub const Types = @typeInfo(@TypeOf(F.layout)).@"fn".param_types[0].?;

pub const Value = F.TypedValue(union(enum) { unit, absent, lane: G.Value, backing: G.Value, object: Home, callable: [2]G.Value });
pub const Home = struct {
    pub const Reuse = union(enum) { none, binding, snapshot, call_result: G.Slot };

    address: G.Value,
    /// An eager plain-data snapshot can serve as a binding cell or as
    /// argument storage. A fresh call result can become its binding cell
    /// only on a whole, exact-layout install.
    reuse: Reuse = .none,
};
pub const Array = struct { count: u32, item: Extent };
pub const Extent = struct { size: u32, alignment: u32 };

/// Frame slots and member offsets are encoded as x86-64 32-bit displacements.
/// A wider object has no layout here (the pre-scan's `value layout`), so no
/// later size or offset computation can overflow.
pub const max_extent: u64 = std.math.maxInt(i32);

fn fitExtent(size: u64, alignment: u32) ?Extent {
    const aligned = std.mem.alignForward(u64, size, alignment);
    return if (aligned <= max_extent) .{ .size = @intCast(aligned), .alignment = alignment } else null;
}
pub const Layout = union(enum) {
    unit,
    lane: G.Ty,
    array: Array,
    address: F.ValueTypeId,
    nullable_address: F.ValueTypeId,
    object: Extent,
    callback,

    pub fn bytes(l: Layout) Extent {
        return switch (l) {
            .unit => .{ .size = 0, .alignment = 1 },
            .lane => |t| .{ .size = t.bytes(), .alignment = t.bytes() },
            .array => |a| .{ .size = a.count * a.item.size, .alignment = a.item.alignment },
            .address, .nullable_address => .{ .size = 8, .alignment = 8 },
            .object => |x| x,
            .callback => .{ .size = 16, .alignment = 8 },
        };
    }

    pub fn isHome(l: Layout) bool {
        return l == .array or l == .object;
    }

    pub fn laneFor(l: Layout) ?G.Ty {
        return switch (l) {
            .unit => null,
            .lane => |t| t,
            else => .ptr,
        };
    }
};

pub fn scalar(t: @FieldType(F.ValueTypeId, "source")) ?G.Ty {
    return if (t == .f32) .f32 else if (t == .f64) .f64 else if (t == .bool) .bool_ else if (t.isInt()) .{ .int = .{ .bits = t.bits(), .signed = t.isSigned() } } else null;
}

/// The native home is contiguous lanes, aligned to the scalar lane.
pub const Lanes = struct {
    lane: G.Ty,
    count: u8,

    pub fn readLane(v: Lanes, g: *G.Graph, base: G.Value, i: usize) !G.Value {
        return read(g, v.lane, try itemAddress(g, base, i * v.lane.bytes()));
    }

    pub fn writeLane(v: Lanes, g: *G.Graph, base: G.Value, i: usize, value: G.Value) !void {
        try write(g, try itemAddress(g, base, i * v.lane.bytes()), value);
    }
};

pub fn lanes(t: @FieldType(F.ValueTypeId, "source")) ?Lanes {
    return if (t.isLanes()) .{ .lane = scalar(t.lane()).?, .count = t.laneCount() } else null;
}

pub fn layout(types: Types, ty: F.ValueTypeId) ?Layout {
    const memo = Layouts.forTypes(types) orelse return layoutMiss(types, ty, null);
    const entry = memo.recentEntry(ty);
    if (entry.key) |key| {
        if (key.source == ty.source and key.mode == ty.mode) return entry.value;
    }
    return layoutMiss(types, ty, entry);
}

// Keep recursive realization and its scratch off the memo-hit path.
noinline fn layoutMiss(types: Types, ty: F.ValueTypeId, entry: ?*Layouts.Recent) ?Layout {
    const value = realize(types, F.layout(types, ty));
    // Realizing child types can replace this entry. Publish only the finished result.
    if (entry) |e| e.* = .{ .key = ty, .value = value };
    return value;
}

// `kova_string` (runtime/core/core.h): pointer, byte count and capacity.
pub const string_cap_offset = 2 * G.word.bytes();
pub const string_extent: Extent = .{ .size = string_cap_offset + G.word.bytes(), .alignment = G.word.bytes() };

fn realize(types: Types, shape: Shape) ?Layout {
    return switch (shape) {
        .unit => .unit,
        .group_handle => .{ .lane = .ptr },
        .lane => |lane| switch (lane) {
            .scalar => |t| .{ .lane = scalar(t) orelse return null },
            .vector => |t| blk: {
                const vector = lanes(t).?;
                const stride = vector.lane.bytes();
                break :blk .{ .object = .{ .size = @as(u32, stride) * vector.count, .alignment = stride } };
            },
            .ptr => null,
        },
        .address => |stored| if (layout(types, stored) != null) .{ .address = stored } else null,
        .raw_pointer, .function => .{ .lane = .ptr },
        .string => .{ .object = string_extent },
        .interface => .{ .object = @import("witness.zig").pair },
        .slice, .item_run => .{ .object = .{ .size = 16, .alignment = 8 } },
        .callback => .callback,
        .optional => |p| blk: {
            const inner = layout(types, p.payload) orelse return null;
            if (inner == .address and p.niche == .null_ptr) break :blk .{ .nullable_address = inner.address };
            if (p.niche == .null_ptr and F.layout(types, p.payload) == .string) break :blk inner;
            // A function or raw pointer's optional is its bare address in a home.
            if (p.niche == .null_ptr and inner == .lane) break :blk .{ .object = inner.bytes() };
            if (p.niche == .zero_field) break :blk inner;
            if (p.niche != .none) return null;
            const value = inner.bytes();
            break :blk .{ .object = fitExtent(@as(u64, value.size) + 1, value.alignment) orelse return null };
        },
        .result => |r| blk: {
            const ok = (layout(types, r.ok) orelse return null).bytes();
            const err = (layout(types, r.err) orelse return null).bytes();
            const alignment = @max(resultTagLane(types).bytes(), ok.alignment, err.alignment);
            break :blk .{ .object = fitExtent(std.mem.alignForward(u64, @max(ok.size, err.size), alignment) + alignment, alignment) orelse return null };
        },
        .c_object => |record| cRecord(record),
        .object, .copy_view => |t| Layouts.named(types, t.namedIndex().?),
    };
}

/// Layouts for one image. Keep each named type's extent: its fields can
/// recursively reach the same types, and their work must stay bounded by
/// the type graph. A small recent table answers `(source, mode)` keys:
/// `source` includes the concrete named instance and its wrappers. Layouts
/// use the fixed x86-64 widths; any C layout is in the declarations. `image`
/// installs the table for the thread that builds the image.
///
/// Per thread, not carried with `types`: `Types` is a view, the parameter
/// of `F.layout`, passed through some 170 signatures; a field of the plan
/// would reach only the calls that hold it. A memo here serves every caller
/// and can't give a wrong answer: it answers only for the very view it was
/// made for (both slices and the private overrides), which is immutable and outlives the image,
/// so no other slice can take its address meanwhile; and `image` puts back
/// the previous table on every exit, errors included. Another thread, or a
/// call outside `image`, computes directly: slower, never different.
pub const Layouts = struct {
    types: Types,
    error_traces: bool = false,
    /// Mark computed entries without clearing every layout and lane set.
    ready: std.DynamicBitSetUnmanaged,
    known: []?Layout,
    /// By named index, twice (its object, its copy view): a record's copy lanes.
    record_lanes: []RecordLanes,
    /// Direct-mapped and bounded; a collision only causes recomputation.
    recent: [128]Recent = @splat(.{}),

    const Recent = struct { key: ?F.ValueTypeId = null, value: ?Layout = undefined };

    pub threadlocal var active: ?*Layouts = null;

    pub fn init(a: std.mem.Allocator, types: Types) !Layouts {
        return .{
            .types = types,
            .ready = try .initEmpty(a, 3 * types.len),
            .known = try a.alloc(?Layout, types.len),
            .record_lanes = try a.alloc(RecordLanes, 2 * types.len),
        };
    }

    fn forTypes(types: Types) ?*Layouts {
        const memo = active orelse return null;
        return if (memo.types.local.ptr == types.local.ptr and memo.types.frozen.ptr == types.frozen.ptr and memo.types.changed == types.changed and memo.types.len == types.len) memo else null;
    }

    fn recentEntry(memo: *Layouts, ty: F.ValueTypeId) *Recent {
        const source = @backingInt(ty.source);
        const mode: u64 = @backingInt(ty.mode);
        // Take the high bits of the multiply, so wrappers encoded in the
        // upper part of the source key contribute. Mix the mode afterwards
        // so modes of one source have different homes.
        const shift = @clz(@as(u64, memo.recent.len - 1));
        const hash = (source *% 0x9e3779b97f4a7c15) >> @intCast(shift);
        return &memo.recent[(hash ^ mode) % memo.recent.len];
    }

    fn named(types: Types, i: usize) ?Layout {
        const memo = forTypes(types) orelse return namedLayout(types, i);
        if (memo.ready.isSet(i)) return memo.known[i];
        const l = namedLayout(types, i);
        memo.known[i] = l;
        memo.ready.set(i);
        return l;
    }
};

fn namedLayout(types: Types, i: usize) ?Layout {
    const d = declAt(types, i).*;
    if (d.c_record) |record| return cRecord(record);
    if (d.array) |count| {
        const item = (layout(types, .{ .source = d.fields[0].type }) orelse return null).bytes();
        const bytes = std.math.mul(u64, count, item.size) catch return null;
        if (bytes > max_extent) return null;
        return .{ .array = .{ .count = std.math.cast(u32, count) orelse return null, .item = item } };
    }
    if (d.variants) |variants| {
        var size: u32 = 0;
        var alignment: u32 = 4;
        for (variants) |variant| {
            const fields = fieldsExtent(types, variant.fields) orelse return null;
            size = @max(size, fields.size);
            alignment = @max(alignment, fields.alignment);
        }
        return .{ .object = fitExtent(std.mem.alignForward(u64, size, alignment) + alignment, alignment) orelse return null };
    }
    return .{ .object = fieldsExtent(types, d.fields) orelse return null };
}

fn cRecord(record: *const @import("../checked.zig").CRecord) ?Layout {
    if (record.unbuilt != null or record.function != null or record.alignment == 0 or
        record.alignment > max_extent or record.size > max_extent) return null;
    return .{ .object = .{ .size = @intCast(record.size), .alignment = @intCast(record.alignment) } };
}

pub fn isCapability(types: Types, ty: F.ValueTypeId) bool {
    const decl = declAt(types, ty.source.namedIndex() orelse return false).*;
    return decl.interface != null and std.mem.eql(u8, decl.name, "std::Capability");
}

const Field = @import("../checked.zig").TypeDecl.Field;

fn memberExtent(types: Types, f: Field) ?Extent {
    if (f.c_at != null) return null;
    // A box is a pointer. Its pointee has an independent layout; walking
    // it here would make a recursive type have no finite representation.
    if (f.indirect) return .{ .size = 8, .alignment = 8 };
    return (layout(types, .{ .source = f.type }) orelse return null).bytes();
}

fn fieldsExtent(types: Types, fields: []const Field) ?Extent {
    var size: u64 = 0;
    var alignment: u32 = 1;
    for (fields) |f| {
        const x = memberExtent(types, f) orelse return null;
        alignment = @max(alignment, x.alignment);
        size = std.mem.alignForward(u64, size, x.alignment) + x.size;
        if (size > max_extent) return null;
    }
    return fitExtent(size, alignment);
}

pub const Member = struct {
    source: @FieldType(F.ValueTypeId, "source"),
    offset: u32,
    indirect: bool,
    foreign: bool = false,

    pub fn address(m: Member, g: *G.Graph, base: G.Value) !G.Value {
        const cell = try itemAddress(g, base, m.offset);
        return if (m.indirect) read(g, .ptr, cell) else cell;
    }

    /// The type its storage holds: a copy view's members are views too.
    pub fn stored(m: Member, types: Types, object: F.ValueTypeId) F.ValueTypeId {
        return .{ .source = m.source, .mode = if (F.layout(types, object) == .copy_view) .read_view else .value };
    }

    /// Construction alone allocates a box. Replacement installs into the
    /// existing pointee, so addresses into a live field do not move.
    pub fn init(m: Member, g: *G.Graph, types: Types, base: G.Value, v: Value, at: ?G.Value, padding: Padding) !void {
        const cell = try itemAddress(g, base, m.offset);
        const ty: F.ValueTypeId = .{ .source = m.source };
        const dest = if (m.indirect) blk: {
            const allocated = try resize(g, try g.emit(.ptr, .pnull), try g.emit(G.word, .{ .iconst = 1 }), layout(types, ty).?.bytes(), at.?);
            try write(g, cell, allocated);
            break :blk allocated;
        } else cell;
        try installWithPadding(g, types, ty, dest, v, if (m.indirect) .preserve else padding);
    }
};

/// The heap block at `ptr` (null for none) moved to one with room for `n`
/// items of `item`. Past the alignment malloc gives every block, the
/// runtime starts it at a multiple of the item's own, also when it moves.
pub fn resize(g: *G.Graph, ptr: G.Value, n: G.Value, item: Extent, at: G.Value) !G.Value {
    const stride = try g.emit(G.word, .{ .iconst = item.size });
    if (item.alignment <= @import("../target.zig").heap_alignment)
        return g.emit(.ptr, .{ .runtime_call = .{ .callee = .resize, .args = try g.a.dupe(G.Value, &.{ ptr, n, stride, at }) } });
    const alignment = try g.emit(G.word, .{ .iconst = item.alignment });
    return g.emit(.ptr, .{ .runtime_call = .{ .callee = .resize_aligned, .args = try g.a.dupe(G.Value, &.{ ptr, n, stride, at, alignment }) } });
}

pub fn free(g: *G.Graph, ptr: G.Value) !void {
    try g.effect(.{ .runtime_call = .{ .callee = .free, .args = try g.a.dupe(G.Value, &.{ptr}) } });
}
pub fn field(types: Types, ty: F.ValueTypeId, index: u32) Member {
    const fields = declAt(types, ty.source.namedIndex().?).fields;
    const f = fields[index];
    if (f.c_at) |at| return .{ .source = f.type, .offset = @intCast(at.offset), .indirect = false, .foreign = true };
    return member(types, fields, index);
}

pub fn namedField(types: Types, ty: F.ValueTypeId, name: []const u8) ?u32 {
    const d = declAt(types, ty.source.namedIndex() orelse return null).*;
    for (d.fields, 0..) |f, i| if (std.mem.eql(u8, f.name, name)) return @intCast(i);
    return null;
}

pub fn variantField(types: Types, ty: F.ValueTypeId, arm: u32, index: u32) Member {
    return member(types, declAt(types, ty.source.namedIndex().?).variants.?[arm].fields, index);
}

fn member(types: Types, fields: []const Field, index: u32) Member {
    var cursor: MemberCursor = .{};
    for (fields[0..index]) |f| _ = cursor.next(types, f);
    return cursor.next(types, fields[index]);
}

/// Iterate a realized record or variant's stored members in declaration order.
pub const MemberCursor = struct {
    end: u32 = 0,

    pub fn next(cursor: *MemberCursor, types: Types, f: Field) Member {
        const extent = memberExtent(types, f).?;
        const offset = std.mem.alignForward(u32, cursor.end, extent.alignment);
        cursor.end = offset + extent.size;
        return .{ .source = f.type, .offset = offset, .indirect = f.indirect };
    }
};

pub fn reserve(g: *G.Graph, l: Layout) !G.Value {
    const extent = l.bytes();
    return slot(g, extent);
}

/// A home whose contents have a realized value layout, not just a byte extent.
pub fn reserveTyped(g: *G.Graph, l: Layout, ty: F.ValueTypeId) !G.Value {
    const extent = l.bytes();
    const range = try g.addSlot(.{ .size = extent.size, .alignment = extent.alignment, .stored = ty });
    return g.emit(.ptr, .{ .slot_addr = range });
}

/// Reserve an object before writing it. In an ASan image an adopted home
/// may be exposed later; its initialization must run with the slot live too.
pub fn freshHome(g: *G.Graph, types: Types, ty: F.ValueTypeId, reuse: Adopt) !Home {
    return adoptable(g, types, ty, reuse, try reserveTyped(g, layout(types, ty).?, ty));
}

/// A fresh home whose bytes are rounded up to whole words: a C call writes a
/// record result in whole words.
pub fn freshWordHome(g: *G.Graph, types: Types, ty: F.ValueTypeId, reuse: Adopt) !Home {
    const extent = layout(types, ty).?.bytes();
    const range = try g.addSlot(.{ .size = std.mem.alignForward(u32, extent.size, 8), .alignment = @max(8, extent.alignment), .stored = ty });
    return adoptable(g, types, ty, reuse, try g.emit(.ptr, .{ .slot_addr = range }));
}

const Adopt = enum { binding, snapshot };

fn adoptable(g: *G.Graph, types: Types, ty: F.ValueTypeId, reuse: Adopt, home: G.Value) !Home {
    if (!plainObject(types, if (reuse == .snapshot) ty.withMode(.value) else ty) and
        (reuse == .snapshot or !wideRecordOptional(types, ty))) return .{ .address = home };
    g.sourceCell(home);
    try g.localLife(home, true);
    return .{ .address = home, .reuse = if (reuse == .snapshot) .snapshot else .binding };
}

pub fn slot(g: *G.Graph, extent: Extent) !G.Value {
    const range = try g.slot(extent.size, extent.alignment);
    return g.emit(.ptr, .{ .slot_addr = range });
}

pub fn read(g: *G.Graph, ty: G.Ty, pointer: G.Value) !G.Value {
    return g.emit(ty, .{ .load = .{ .pointer = pointer } });
}

pub fn write(g: *G.Graph, pointer: G.Value, value: G.Value) !void {
    try g.effect(.{ .store = .{ .pointer = pointer, .value = value } });
}

pub fn readCBool(g: *G.Graph, pointer: G.Value) !G.Value {
    const byte = try read(g, G.status, pointer);
    const zero = try g.emit(G.status, .{ .iconst = 0 });
    return g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ byte, zero } } });
}

pub fn snapshot(g: *G.Graph, types: Types, meta: F.Value, source: G.Value) !Value {
    return snapshotFrom(g, types, meta, source, false);
}

/// A read of a binding's own storage through fields alone (a parameter's
/// place included): no pointer or raw item on the way, so only a write the
/// body makes can change it, as for a whole read of the binding.
pub fn bindingFieldRead(body: *const F.Body, id: F.OccId) bool {
    var place = (body.value(id) orelse return false).place orelse return false;
    for (0..16) |_| switch (body.place(place)) {
        .binding, .selection => return true,
        .projected => |p| {
            if (p.step != .field or p.base != .place) return false;
            place = p.base.place;
        },
        .synthetic => return false,
    };
    return false;
}

/// Only a checked whole binding or item read offers its source to snapshot
/// forwarding. A general storage read can address raw memory, whose read
/// must stay here.
pub fn readBinding(g: *G.Graph, types: Types, meta: F.Value, stored: F.ValueTypeId, source: G.Value) !Value {
    if (g.snapshot_copies and sameRepr(types, meta.type, stored) and plainSnapshot(types, meta.type))
        return snapshotFrom(g, types, meta, source, true);
    return readStored(g, types, meta, stored, source);
}

fn snapshotFrom(g: *G.Graph, types: Types, meta: F.Value, source: G.Value, forwardable: bool) !Value {
    const shape = F.layout(types, meta.type);
    const l = realize(types, shape).?;
    return fromFacts(meta, switch (l) {
        .unit => .unit,
        .lane => |lane| .{ .lane = try read(g, lane, source) },
        .address, .nullable_address => .{ .backing = try read(g, .ptr, source) },
        .callback => .{ .callable = .{ try read(g, .ptr, source), try read(g, .ptr, try itemAddress(g, source, 8)) } },
        .array, .object => blk: {
            const home = try freshHome(g, types, meta.type, .snapshot);
            if (forwardable) {
                try copySnapshot(g, home.address, source, l.bytes());
            } else try copyObject(g, types, home.address, source, shape, l.bytes(), .preserve);
            break :blk .{ .object = home };
        },
    });
}

/// A normal detached read and install, composed without an intermediate
/// object. A freshly constructed arm clears the padding a snapshot skips.
pub fn readStoredInto(g: *G.Graph, types: Types, fact: F.Value, stored: F.ValueTypeId, source: G.Value, output: ?G.Value) !Value {
    if (output) |out| {
        const shape = F.layout(types, fact.type);
        if (shape == .object and std.meta.eql(fact.type, stored)) {
            try copyObject(g, types, out, source, shape, layout(types, stored).?.bytes(), .clear);
            return fromFacts(fact, .{ .object = .{ .address = out } });
        }
        // Stored as it is read: the bytes are the value.
        if (wideRecord(types, fact.type) and sameRepr(types, fact.type, stored)) {
            try copyBytes(g, out, source, layout(types, stored).?.bytes());
            return fromFacts(fact, .{ .object = .{ .address = out } });
        }
    }
    return readStored(g, types, fact, stored, source);
}

/// Read storage that holds a `stored` value as the occurrence's type. Both
/// have one source type, or the occurrence reads the narrowed payload of a
/// stored optional or result, which starts at its storage. They differ in
/// view-ness only, so wrappers keep their tags and only leaves change: a view
/// of an inline object is its address, and a stored view is followed for a
/// copy. Bytes are reused only where the two have one representation.
pub fn readStored(g: *G.Graph, types: Types, fact: F.Value, stored: F.ValueTypeId, source: G.Value) std.mem.Allocator.Error!Value {
    if (fact.type.source != stored.source) {
        const shape = F.layout(types, stored);
        const projected = if (shape == .result) try resultAddress(g, types, stored, source, false) else source;
        return readStored(g, types, fact, switch (shape) {
            .optional => |o| o.payload,
            .result => |r| r.ok,
            else => unreachable,
        }, projected);
    }
    if (sameRepr(types, fact.type, stored)) return snapshot(g, types, fact, source);
    const want = layout(types, fact.type).?;
    const have = layout(types, stored).?;
    if (have == .address) return readStored(g, types, fact, have.address, try read(g, .ptr, source));
    switch (want) {
        .address => {
            // Only storage of the place's own bytes is that place (`holdsPlace`).
            if (!sameRepr(types, want.address, stored)) @panic("core: a place read from storage of another representation");
            g.expose(source);
            return fromFacts(fact, .{ .backing = source });
        },
        .nullable_address => {
            const payload = try readStored(g, types, .{ .type = F.layout(types, fact.type).optional.payload }, F.layout(types, stored).optional.payload, source);
            const absent = try g.emit(.ptr, .pnull);
            const pointer = try g.emit(.ptr, .{ .select = .{ .cond = try storedPresent(g, types, stored, source), .yes = payload.repr.backing, .no = absent } });
            return fromFacts(fact, .{ .backing = pointer });
        },
        .object => {
            const home = try reserveTyped(g, want, fact.type);
            try zeroBytes(g, home, want.bytes());
            const yes = try g.block();
            const done = try g.block();
            switch (F.layout(types, fact.type)) {
                .optional => |o| {
                    g.end(.{ .branch = .{ .cond = try storedPresent(g, types, stored, source), .yes = yes, .no = done } });
                    g.begin(yes);
                    try install(g, types, o.payload, home, try readStored(g, types, .{ .type = o.payload }, F.layout(types, stored).optional.payload, source));
                    // A niche payload is its own presence; only a tagged optional has a tag.
                    if (o.niche == .none) try write(g, try itemAddress(g, home, layout(types, o.payload).?.bytes().size), try g.emit(.bool_, .{ .iconst = 1 }));
                    g.end(.{ .jump = .{ .to = done } });
                },
                .result => |r| {
                    const s = F.layout(types, stored).result;
                    const no = try g.block();
                    g.end(.{ .branch = .{ .cond = try read(g, .bool_, try sumTag(g, types, stored, source)), .yes = yes, .no = no } });
                    g.begin(yes);
                    try install(g, types, r.err, home, try readStored(g, types, .{ .type = r.err }, s.err, source));
                    const lane = resultTagLane(types);
                    try write(g, try sumTag(g, types, fact.type, home), if (lane == .bool_)
                        try g.emit(.bool_, .{ .iconst = 1 })
                    else
                        try read(g, lane, try sumTag(g, types, stored, source)));
                    g.end(.{ .jump = .{ .to = done } });
                    g.begin(no);
                    try install(g, types, r.ok, home, try readStored(g, types, .{ .type = r.ok }, s.ok, source));
                    g.end(.{ .jump = .{ .to = done } });
                },
                else => unreachable,
            }
            g.begin(done);
            return fromFacts(fact, .{ .object = .{ .address = home } });
        },
        else => unreachable,
    }
}

/// Presence of the optional stored at `source`: a nullable view holds its pointer.
pub fn storedPresent(g: *G.Graph, types: Types, stored: F.ValueTypeId, source: G.Value) !G.Value {
    const nullable = layout(types, stored).? == .nullable_address;
    return present(g, types, .{ .type = stored, .repr = if (nullable) .{ .backing = try read(g, .ptr, source) } else .{ .object = .{ .address = source } } });
}

/// Whether values of two types have the same bytes: wrappers alike, leaf by leaf.
/// Both keys resolve in one declaration table and target; this does not check layout support.
pub fn sameRepr(types: Types, a: F.ValueTypeId, b: F.ValueTypeId) bool {
    if (std.meta.eql(a, b)) return true;
    const x = F.layout(types, a);
    const y = F.layout(types, b);
    if (x == .optional and y == .optional)
        return std.meta.eql(x.optional.niche, y.optional.niche) and sameRepr(types, x.optional.payload, y.optional.payload);
    if (x == .result and y == .result)
        return sameRepr(types, x.result.ok, y.result.ok) and sameRepr(types, x.result.err, y.result.err);
    return std.meta.eql(layout(types, a), layout(types, b));
}

/// How an entry accepts a formal passed by a function-value prototype. A
/// generic body's `T` formal can be a read view even where the prototype
/// passes a call-scoped copy of plain data.
pub fn offeredFormal(types: Types, formal: F.ValueTypeId, offered: F.ValueTypeId) ?enum { identity, read_home } {
    if (formal.source != offered.source) return null;
    if (sameRepr(types, formal, offered)) return .identity;
    if (formal.mode != .read_view) return null;
    const dest = layout(types, formal) orelse return null;
    const input = layout(types, offered) orelse return null;
    if (offered.mode == .copy and dest == .address and input.isHome() and sameRepr(types, dest.address, offered)) return .identity;
    if (formal.source.isOptional() and input == .object and (offered.mode == .copy or offered.mode == .value) and
        !offered.withMode(.value).needsDrop(types)) return .read_home;
    return null;
}

/// Read the prototype's by-value optional at entry. The caller's home
/// outlives the call; the view addresses its payload, not its tag or a copy.
pub fn readOfferedHome(g: *G.Graph, types: Types, formal: F.ValueTypeId, offered: F.ValueTypeId, home: G.Value) !G.Value {
    return address(try readStored(g, types, .{ .type = formal }, offered, home));
}

// Keep small normalized objects as lanes; large homes must not expand to
// one core instruction sequence per lane.
pub const inline_bytes = 64;

pub fn copyBytes(g: *G.Graph, dest: G.Value, src: G.Value, extent: Extent) !void {
    // Keep fixed word transfers whole in dev instead of building two
    // address expressions and a load and store for each word.
    if (extent.size > inline_bytes or (extent.alignment >= G.word.bytes() and g.compactWordCopy(extent.size))) {
        return g.effect(.{ .mem_copy = .{ .dest = dest, .src = src, .bytes = extent.size } });
    }
    const width = laneBytes(extent);
    const lane: G.Ty = .{ .int = .{ .bits = width * 8, .signed = false } };
    for (0..extent.size / width) |i| try copyLaneAt(g, dest, src, i * width, lane);
}

fn copyLaneAt(g: *G.Graph, dest: G.Value, src: G.Value, offset: usize, lane: G.Ty) !void {
    const from = try itemAddress(g, src, offset);
    const to = try itemAddress(g, dest, offset);
    try write(g, to, try read(g, lane, from));
}

/// A plain record with an exact whole-byte copy, including padding. Keep
/// small tagged layouts on their existing typed lane path.
pub fn plainSnapshot(types: Types, ty: F.ValueTypeId) bool {
    if (!plainObject(types, ty) and !plainView(types, ty)) return false;
    const extent = layout(types, ty).?.bytes();
    if (extent.size > inline_bytes) return true;
    return extent.size >= 32 and extent.alignment >= G.word.bytes() and
        declAt(types, ty.source.namedIndex().?).variants == null;
}

pub fn copySnapshot(g: *G.Graph, dest: G.Value, src: G.Value, extent: Extent) !void {
    try g.effect(.{ .mem_copy = .{ .dest = dest, .src = src, .bytes = extent.size, .snapshot = true } });
}

pub const Padding = enum { preserve, clear };

/// Small sum copies skip tag padding. Construction clears those skipped
/// bytes when there was no whole-record fill. The payload still travels
/// unconditionally, without a test of the tag or an arm transfer.
fn copyObject(g: *G.Graph, types: Types, dest: G.Value, src: G.Value, shape: Shape, extent: Extent, padding: Padding) std.mem.Allocator.Error!void {
    if (extent.size > inline_bytes) return copyBytes(g, dest, src, extent);
    const tag: G.Ty = switch (shape) {
        .optional => |opt| {
            // A record's own field holds its absence.
            if (opt.niche == .zero_field) return copyRecord(g, types, dest, src, opt.payload, extent, padding);
            if (opt.niche != .none) return copyBytes(g, dest, src, extent);
            const bytes = try copyMember(g, types, dest, src, 0, opt.payload, padding);
            return copyTag(g, dest, src, bytes.size, .bool_, extent, padding);
        },
        .slice => {
            if (g.compact_copies) return copyBytes(g, dest, src, extent);
            // A descriptor copy doesn't turn its backing pointer into an
            // integer: keep its type so unchanged words can stay in SSA.
            try copyLaneAt(g, dest, src, 0, .ptr);
            return copyLaneAt(g, dest, src, G.word.bytes(), G.word);
        },
        .result => resultTagLane(types),
        .object, .copy_view => |named| if (declAt(types, named.namedIndex().?).variants != null) enum_tag else return copyRecord(g, types, dest, src, .{ .source = named, .mode = if (shape == .copy_view) .read_view else .value }, extent, padding),
        else => return copyBytes(g, dest, src, extent),
    };
    // Results and variants share their payload storage between arms. Copy
    // that region as bytes without choosing an arm's interpretation.
    const offset = sumTagOffset(extent);
    try copyBytes(g, dest, src, .{ .size = offset, .alignment = extent.alignment });
    try copyTag(g, dest, src, offset, tag, extent, padding);
}

fn copyTag(g: *G.Graph, dest: G.Value, src: G.Value, offset: u32, tag: G.Ty, extent: Extent, padding: Padding) !void {
    if (padding == .clear) {
        const value = try read(g, tag, try itemAddress(g, src, offset));
        try writeZeroPaddedLane(g, dest, offset, extent.size, extent.alignment, value, tag);
    } else try copyLaneAt(g, dest, src, offset, tag);
}

/// A record's fields are written one at a time, at their own widths, and
/// its padding by a separate zero store or not at all. A copy that read a
/// word with padding in it (`{u32, usize}`'s first word, or three bools)
/// would wait for those stores to reach the cache instead of taking its
/// bytes from the store buffer, more than 10 cycles, and promotion can't
/// make one cell of mixed widths. So a release copy splits such a word at
/// the bounds of its fields, reads each at its width and writes it widened
/// over the padding after it, as construction does (`fieldStore`): the
/// padding is no part of the value. A word the fields fill stays whole, as
/// snapshots and containers' item copies read it; so do a sum's payload,
/// an array, a C layout (an `export struct` too: C may compare or write
/// its bytes, padding included) and development copies.
fn copyRecord(g: *G.Graph, types: Types, dest: G.Value, src: G.Value, ty: F.ValueTypeId, extent: Extent, padding: Padding) std.mem.Allocator.Error!void {
    const decl = declAt(types, ty.source.namedIndex().?).*;
    if (g.compact_copies or !fieldWise(decl)) return copyBytes(g, dest, src, extent);
    const bounds = RecordLanes.of(types, ty, decl);
    const word = laneBytes(extent);
    var at: u32 = 0;
    while (at < extent.size) {
        var next = at + 1;
        while (next < extent.size and !bounds.bounds.isSet(next)) next += 1;
        // A word its fields fill stays whole, as other copies (snapshots,
        // containers' items) read it.
        const whole = at % word == 0 and for (at..at + word) |b| {
            if (!bounds.covered.isSet(b)) break false;
        } else true;
        const width = if (whole) word else for ([_]u32{ 8, 4, 2, 1 }) |w| {
            if (w <= extent.alignment and at % w == 0 and at + w <= next) break w;
        } else unreachable;
        const lane: G.Ty = .{ .int = .{ .bits = @intCast(width * 8), .signed = false } };
        if (bounds.covered.isSet(at)) {
            // Written over the padding after it, as construction writes it.
            var gap = at + width;
            while (gap < extent.size and !bounds.covered.isSet(gap)) gap += 1;
            const value = try read(g, lane, try itemAddress(g, src, at));
            at += try writeWidenedLane(g, dest, at, gap, extent.alignment, value, lane);
            continue;
        } else if (padding == .clear) try write(g, try itemAddress(g, dest, at), try g.emit(lane, .{ .iconst = 0 }));
        at += width;
    }
}

/// A record's lane bounds: where a member starts or ends, and which bytes
/// a member covers.
const RecordLanes = struct {
    bounds: Bits = .empty,
    covered: Bits = .empty,

    const Bits = std.bit_set.IntegerBitSet(inline_bytes + 1);

    fn of(types: Types, ty: F.ValueTypeId, decl: @import("../checked.zig").TypeDecl) RecordLanes {
        const memo = Layouts.forTypes(types);
        // Its members are views exactly when it is a copy view (`Member.stored`),
        // whatever mode names that layout.
        const key = 2 * ty.source.namedIndex().? + @intFromBool(F.layout(types, ty) == .copy_view);
        if (memo) |m| if (m.ready.isSet(types.len + key)) return m.record_lanes[key];
        var l: RecordLanes = .{};
        l.fields(types, decl.fields, ty, 0);
        if (memo) |m| {
            m.record_lanes[key] = l;
            m.ready.set(types.len + key);
        }
        return l;
    }

    fn fields(l: *RecordLanes, types: Types, members: []const Field, object: F.ValueTypeId, base: u32) void {
        var cursor: MemberCursor = .{};
        for (members) |f| {
            const m = cursor.next(types, f);
            if (m.indirect) l.span(base + m.offset, 8) else l.member(types, m.stored(types, object), base + m.offset);
        }
    }

    fn member(l: *RecordLanes, types: Types, ty: F.ValueTypeId, base: u32) void {
        const shape = F.layout(types, ty);
        const bytes = (layout(types, ty) orelse return).bytes();
        switch (shape) {
            .object, .copy_view => |named| {
                const decl = declAt(types, named.namedIndex().?).*;
                if (fieldWise(decl)) return l.fields(types, decl.fields, ty, base);
            },
            .optional => |opt| switch (opt.niche) {
                .none => {
                    const payload = (layout(types, opt.payload) orelse return).bytes();
                    l.member(types, opt.payload, base);
                    return l.span(base + payload.size, 1);
                },
                .zero_field => return l.member(types, opt.payload, base),
                else => {},
            },
            else => {},
        }
        // Lanes of `copyBytes`: a scalar is one, a word of a wider member one each.
        const width = laneBytes(bytes);
        var at: u32 = 0;
        while (at < bytes.size) : (at += width) l.span(base + at, width);
    }

    fn span(l: *RecordLanes, at: u32, len: u32) void {
        l.bounds.set(at);
        l.bounds.set(at + len);
        l.covered.setRangeValue(.{ .start = at, .end = at + len }, true);
    }
};

/// A Kova record, whose fields `copyRecord` reads one by one.
pub fn fieldWise(decl: @import("../checked.zig").TypeDecl) bool {
    if (decl.variants != null or decl.array != null or decl.c_record != null or decl.exported) return false;
    for (decl.fields) |f| if (f.c_at != null) return false;
    return true;
}

/// Copy a value of `ty` at `offset` in its own lanes; its extent.
fn copyMember(g: *G.Graph, types: Types, dest: G.Value, src: G.Value, offset: u32, ty: F.ValueTypeId, padding: Padding) std.mem.Allocator.Error!Extent {
    const shape = F.layout(types, ty);
    const l = realize(types, shape).?;
    const bytes = l.bytes();
    switch (l) {
        .unit => {},
        .lane => |lane| try copyLaneAt(g, dest, src, offset, lane),
        .address, .nullable_address => try copyLaneAt(g, dest, src, offset, .ptr),
        .object => try copyObject(g, types, try itemAddress(g, dest, offset), try itemAddress(g, src, offset), shape, bytes, padding),
        .array, .callback => try copyBytes(g, try itemAddress(g, dest, offset), try itemAddress(g, src, offset), bytes),
    }
    return bytes;
}

pub fn zeroBytes(g: *G.Graph, dest: G.Value, extent: Extent) !void {
    if (extent.size > inline_bytes) return g.effect(.{ .mem_fill = .{
        .dest = dest,
        .byte = try g.emit(G.status, .{ .iconst = 0 }),
        .bytes = extent.size,
    } });
    const width = laneBytes(extent);
    const lane: G.Ty = .{ .int = .{ .bits = width * 8, .signed = false } };
    const zero = try g.emit(lane, .{ .iconst = 0 });
    for (0..extent.size / width) |i| try write(g, try itemAddress(g, dest, i * width), zero);
}

/// Clear only the gap between installed members, with no access spanning
/// a member. A large alignment gap stays one bulk fill.
pub fn zeroPadding(g: *G.Graph, base: G.Value, start: u32, end: u32, alignment: u32) !void {
    if (start == end) return;
    if (end - start > inline_bytes) return zeroBytes(g, try itemAddress(g, base, start), .{ .size = end - start, .alignment = 1 });
    var offset = start;
    while (offset < end) {
        for ([_]u32{ 8, 4, 2, 1 }) |width| {
            if (alignment >= width and offset % width == 0 and end - offset >= width) {
                const lane: G.Ty = .{ .int = .{ .bits = @intCast(width * 8), .signed = false } };
                try write(g, try itemAddress(g, base, offset), try g.emit(lane, .{ .iconst = 0 }));
                offset += width;
                break;
            }
        }
    }
}

/// Store an unsigned lane and the following initialized padding. Widen the
/// store only into bytes already owed to this construction, never over a
/// neighboring field or skipped tag padding.
pub fn writeZeroPaddedLane(g: *G.Graph, base: G.Value, offset: u32, end: u32, alignment: u32, value: G.Value, ty: G.Ty) !void {
    const stored = try writeWidenedLane(g, base, offset, end, alignment, value, ty);
    try zeroPadding(g, base, offset + stored, end, alignment);
}

/// Store a scalar lane widened over the zero bytes after it, up to `end`;
/// the bytes it stored.
pub fn writeWidenedLane(g: *G.Graph, base: G.Value, offset: u32, end: u32, alignment: u32, value: G.Value, ty: G.Ty) !u32 {
    const stored = widenedLane(ty, offset, end, alignment);
    try write(g, try itemAddress(g, base, offset), try widen(g, value, ty, stored));
    return stored.bytes();
}

/// The lane a scalar of `ty` at `offset` is stored as: the widest unsigned
/// one the alignment permits over the zero bytes after it, up to `end`.
pub fn widenedLane(ty: G.Ty, offset: u32, end: u32, alignment: u32) G.Ty {
    for ([_]u32{ 8, 4, 2 }) |width| {
        if (width <= ty.bytes()) break;
        if (alignment >= width and offset % width == 0 and end - offset >= width)
            return .{ .int = .{ .bits = @intCast(width * 8), .signed = false } };
    }
    return ty;
}

/// `value`'s bits zero-extended to `to`, a signed or float lane by way of
/// the unsigned one of its width (`promote` reads the value back through
/// both conversions).
pub fn widen(g: *G.Graph, value: G.Value, ty: G.Ty, to: G.Ty) !G.Value {
    if (std.meta.eql(ty, to)) return value;
    const bits: G.Ty = .{ .int = .{ .bits = @intCast(ty.bytes() * 8), .signed = false } };
    const unsigned = switch (ty) {
        .int => |i| if (i.signed) try g.emit(bits, .{ .convert = value }) else value,
        .f32, .f64 => try g.emit(bits, .{ .bitcast = value }),
        .bool_, .ptr => value,
    };
    return g.emit(to, .{ .convert = unsigned });
}

/// What a store of `value` holds in its low bytes where `value` is a
/// `widen` result: the unsigned lane `bits` (or a bool), zero-extended, and
/// the signed or float `source` it holds the bits of, if any. `ops` gives a
/// value's operation (`op(value) ?*const G.Op`), as a pass sees it.
pub fn widened(ops: anytype, value: G.Value) ?struct { bits: G.Value, source: ?G.Value } {
    const g: *const G.Graph = ops.g;
    const op = ops.op(value) orelse return null;
    const to = g.ty(value);
    if (op.* != .convert or to != .int or to.int.signed) return null;
    const bits = op.convert;
    switch (g.ty(bits)) {
        .bool_ => return .{ .bits = bits, .source = null },
        .int => |i| if (i.signed or i.bits >= to.int.bits) return null,
        else => return null,
    }
    const inner = ops.op(bits) orelse return .{ .bits = bits, .source = null };
    const source = switch (inner.*) {
        .convert, .bitcast => |x| x,
        else => return .{ .bits = bits, .source = null },
    };
    const ty = g.ty(source);
    const same = ty.bytes() == g.ty(bits).bytes() and (ty.isFloat() or (ty == .int and ty.int.signed));
    return .{ .bits = bits, .source = if (same) source else null };
}

/// The lane a record's scalar field `index` is stored as, widened over the
/// padding after it so that its word is one store: a copy that reads the
/// word whole (a snapshot, a container's item, a word copy of a binding)
/// can't take its bytes from two stores, or from a store narrower than
/// itself, and waits for them to reach the cache instead, more than 10
/// cycles. The padding is the record's own: no value reads it. Null for a
/// field stored as it is, and for a C layout, whose padding C may read.
pub fn fieldStore(types: Types, ty: F.ValueTypeId, index: u32) ?G.Ty {
    const decl = declAt(types, ty.source.namedIndex() orelse return null).*;
    if (!fieldWise(decl)) return null;
    const m = member(types, decl.fields, index);
    if (m.indirect) return null;
    const lane = entryLane(types, .{ .source = m.source }) orelse return null;
    const extent = (layout(types, ty) orelse return null).bytes();
    const end = if (index + 1 < decl.fields.len) member(types, decl.fields, index + 1).offset else extent.size;
    const stored = widenedLane(lane, m.offset, end, extent.alignment);
    return if (std.meta.eql(stored, lane)) null else stored;
}

/// Whole words at most: an alignment past a word divides the size into words too.
fn laneBytes(extent: Extent) u8 {
    return @min(extent.alignment, 8);
}

/// A raw pointer is a pointer lane; its optional is the same bare address
/// in a home, as C stores `T *`: null is absent.
pub const Pointer = enum { lane, home };
pub fn cPointer(types: Types, ty: F.ValueTypeId) ?Pointer {
    const shape = F.layout(types, ty);
    if (shape == .raw_pointer) return .lane;
    return if (shape == .optional and F.layout(types, shape.optional.payload) == .raw_pointer) .home else null;
}

/// A C pointer lane as a value of `ty`.
pub fn fromCPointer(g: *G.Graph, types: Types, ty: F.ValueTypeId, pointer: G.Value) !@FieldType(Value, "repr") {
    switch (cPointer(types, ty).?) {
        .lane => return .{ .lane = pointer },
        .home => {
            const home = try reserve(g, layout(types, ty).?);
            try write(g, home, pointer);
            return .{ .object = .{ .address = home } };
        },
    }
}

pub fn foreignArgument(g: *G.Graph, row: F.Boundary, input: ?Value) !G.Value {
    std.debug.assert(row.role == .foreign_argument and !row.write_back);
    switch (row.foreign.?) {
        .value => {
            std.debug.assert(row.adjustment == .copy);
            return input.?.repr.lane;
        },
        .null_pointer => {
            std.debug.assert(row.adjustment == .pass and row.input == .root and input == null);
            return g.emit(.ptr, .pnull);
        },
        .pointer => {
            std.debug.assert(row.adjustment == .pass);
            return cPointerLane(g, input.?);
        },
        else => unreachable,
    }
}

/// An operand after a C prototype's `...`, widened by C's default argument promotions.
pub fn promote(g: *G.Graph, value: G.Value) !G.Value {
    const from = g.ty(value);
    const to = @import("foreign.zig").promoted(from);
    if (std.meta.eql(from, to)) return value;
    return g.emit(to, if (to.isFloat()) .{ .numeric_convert = .{ .value = value } } else .{ .convert = value });
}

/// The address a C pointer value holds; absent is null.
pub fn cPointerLane(g: *G.Graph, v: Value) !G.Value {
    return switch (v.repr) {
        .absent => g.emit(.ptr, .pnull),
        .lane => |p| p,
        .object => |home| read(g, .ptr, home.address),
        else => unreachable,
    };
}

pub fn entryLane(types: Types, ty: F.ValueTypeId) ?G.Ty {
    const shape = F.layout(types, ty);
    return if (shape == .function) .ptr else if (shape == .lane and shape.lane == .scalar) scalar(shape.lane.scalar) else null;
}

pub fn abiScalar(types: Types, ty: F.ValueTypeId) ?G.Ty {
    return entryLane(types, ty) orelse if (cPointer(types, ty) != null) G.Ty.ptr else null;
}

pub fn fromFacts(f: F.Value, repr: @FieldType(Value, "repr")) Value {
    return .{ .type = f.type, .place = f.place, .repr = repr };
}

pub fn address(v: Value) G.Value {
    return switch (v.repr) {
        .object => |x| x.address,
        .backing => |p| p,
        else => unreachable,
    };
}

/// A scoped binding of a returned place installs its first operand as backing
/// and forwards its second without a representation change.
pub fn boundPlaceCovered(types: Types, body: *const F.Body, id: F.OccId) bool {
    const base: F.OccId = @fromBackingInt(@backingInt(id) + 1);
    const base_type = (body.value(base) orelse return false).type;
    if ((layout(types, base_type) orelse return false) != .address) return false;
    const tail: F.OccId = @fromBackingInt(body.occurrence(base).?.end);
    const from = (body.value(tail) orelse return false).type;
    const to = (body.value(id) orelse return false).type;
    return from.source == to.source and layout(types, from) != null and sameRepr(types, from, to);
}

/// A returned or yielded place needs the operand's storage even where the
/// operand's own read would detach a lane or copy a descriptor or record.
/// Null when the operand's layout already serves the destination.
pub fn outputType(types: Types, input: F.ValueTypeId, dest: F.ValueTypeId) ?F.ValueTypeId {
    return if (outputNeedsBacking(types, input, dest)) dest else null;
}

fn outputNeedsBacking(types: Types, input: F.ValueTypeId, dest: F.ValueTypeId) bool {
    const from = F.layout(types, input);
    return switch (F.layout(types, dest)) {
        .address => |v| from != .address or from.address.source != v.source,
        .optional => |v| outputNeedsBacking(types, if (from == .optional) from.optional.payload else input, v.payload),
        .result => |v| outputNeedsBacking(types, if (from == .result) from.result.ok else input, v.ok),
        else => false,
    };
}

/// Whether translation can supply the place: through optional/success
/// injection to a borrowed binding, field, item or indirection read. A
/// snapshot is never promoted to backing.
/// An argument can also project from a place-less operand's home.
pub fn backingOperandCovered(types: Types, body: *const F.Body, row: F.Boundary, dest: F.ValueTypeId) bool {
    return backingOutput(types, body, row.input, dest, row.adjustment == .borrow, if (row.role == .argument) .argument else .projected);
}

fn backingOutput(types: Types, body: *const F.Body, id: F.OccId, dest: F.ValueTypeId, borrow: bool, route: Route) bool {
    const input = body.value(id) orelse return false;
    const shape = F.layout(types, dest);
    if (input.type.source == dest.source) {
        // Even a wrapper with the correct layout may need to adapt its payload.
        if (body.boundaryAt(id, 0)) |conversion| switch (conversion.adjustment) {
            .inject_optional => if (shape == .optional) return backingOutput(types, body, conversion.input, shape.optional.payload, borrow, route),
            .inject_success => if (shape == .result) return backingOutput(types, body, conversion.input, shape.result.ok, borrow, route),
            .inject_error => if (shape == .result) return true,
            else => {},
        };
    }
    if (outputType(types, input.type, dest) == null) return true;
    return (shape == .address or shape == .optional) and input.type.source == dest.source and borrow and placeRead(types, body, id, route);
}

/// A checked place can supply the backing of an interface receiver. A
/// place-less value is instead handled by the checked temporary or a snapshot.
pub fn witnessPlace(types: Types, body: *const F.Body, id: F.OccId) ?F.ValueTypeId {
    const ty = body.value(id).?.type;
    if (layout(types, ty) == null or !placeRead(types, body, id, .projected)) return null;
    return ty.withMode(.read_place);
}

pub fn interfacePair(types: Types, ty: F.ValueTypeId) bool {
    return F.layout(types, ty.withMode(.read_view)) == .interface;
}

pub fn interfaceArgumentCovered(types: Types, dest: F.ValueTypeId, src: F.ValueTypeId) bool {
    if (dest.source != src.source) return false;
    return switch (layout(types, src) orelse return false) {
        .address => |storage| storage.source == dest.source,
        // An addressed formal gets the pair's address. A writable formal
        // needs a writable pair; a read-only one also takes a fresh read pair,
        // whose data pointer, never the pair's home, is the checked origin.
        .object => layout(types, dest).? != .address or src.mode == .write_view or
            dest.mode == .read_place or dest.mode == .read_place_leaf,
        else => false,
    };
}

/// A nullable origin borrows the payload, through a stored tag or an
/// injection. An addressed borrow of a place reads it at that place through
/// every projection: an outer row or record read into a snapshot on the way
/// would hand out the snapshot's address, which ends with this frame while a
/// result borrowed from the argument can outlive it (`tail(c[i][j])`).
pub fn borrowedArgumentType(types: Types, body: *const F.Body, row: F.Boundary, dest: F.ValueTypeId) ?F.ValueTypeId {
    if (row.adjustment != .borrow or row.write_back or row.items != null) return null;
    // A pending owner or an authorized copy is evaluated in its own layout.
    // A nullable view formal borrows a checked place's payload the same way.
    if (dest.mode == .read_place_leaf or (dest.mode == .read_view and layout(types, dest).? == .nullable_address))
        return if (backingOperandCovered(types, body, row, dest)) dest else null;
    if (layout(types, dest).? != .address) return null;
    const input = body.value(row.input).?;
    if (input.type.source != dest.source or !placeRead(types, body, row.input, .argument)) return null;
    return dest;
}

/// The type of the copy a read-only view formal, as a type parameter's, takes of
/// a primitive (`[2]u8`, `?[4]u64`; a lane is read at once anyway) where the
/// checker let the call go because it is copied at its turn
/// (`F.Boundary.copied_at_turn`): a later argument changes or frees the place
/// it lies in, or an earlier `mut` one changes it in the call (`add(mut a, a)`).
/// Made then, as a formal of its own type takes it, wherever the view would read
/// bytes that aren't the value's own: an address, or an optional holding one
/// (`a: ?T` of `T = ?[2]u8`, or the payload of a `?T` formal). Null where the
/// formal borrows the operand.
pub fn copiedArgumentType(types: Types, row: F.Boundary, dest: F.ValueTypeId) ?F.ValueTypeId {
    if (!row.copied_at_turn or dest.mode != .read_view or row.adjustment != .borrow or row.write_back or row.items != null) return null;
    const stored = dest.withMode(.value);
    if (!primitive(types, stored)) return null;
    const object = layout(types, stored) orelse return null;
    if (object != .array and object != .object) return null;
    if (sameRepr(types, dest, stored)) return null;
    return stored;
}

/// An inline run can start at the address its typed operand computes: in
/// its checked place (a constant's static storage included), through a
/// narrowed payload too, or in the home of the place-less operand it
/// projects from.
pub fn inlineArrayPlaceType(types: Types, body: *const F.Body, id: F.OccId) ?F.ValueTypeId {
    if (!placeRead(types, body, id, .run)) return null;
    return body.value(id).?.type.withMode(.read_place);
}

pub const InlineProjection = enum { field, item };

/// Immediate scalar projections can use the checked inline storage instead
/// of copying it. Keep descriptor reads and pending owners on their usual
/// path, with the same evaluation and cleanup points.
pub fn scalarBaseType(types: Types, body: *const F.Body, id: F.OccId, projection: InlineProjection, result_places: bool) ?F.ValueTypeId {
    const input = body.value(id).?.type;
    const expected: std.meta.Tag(Layout) = if (projection == .field) .object else .array;
    if (layout(types, input).? != expected or !placeRead(types, body, id, .{ .scalar = result_places })) return null;
    return input.withMode(.read_place);
}

/// `.argument` and `.run` also accept a projection from a place-less
/// operand: it addresses the home that operand is evaluated into.
const Route = union(enum) { projected, argument, scalar: bool, run };

/// Can this evaluation read the checked place without reading a transport
/// address or replaying a dynamic projection? Follow the projection's typed
/// base, not the origin set (which may name several alternatives).
fn placeRead(types: Types, body: *const F.Body, id: F.OccId, route: Route) bool {
    const input = body.value(id) orelse return false;
    if (route == .scalar and body.temporaryHome(id) != null) return false;
    if ((layout(types, input.type) orelse return false) == .address) return true;
    const place = input.place orelse (if (route == .scalar) body.rawSource(id) else null) orelse return false;
    return switch (body.place(place)) {
        .binding, .selection => |b| holdsPlace(types, bindingStorage(body, b)),
        .synthetic => false,
        .projected => |p| p.result == id and switch (p.step) {
            // A scalar field read through a pointer reads that field alone: C
            // may hand back a record shorter than its struct.
            .indirection, .raw_item => true,
            .field, .variant_field, .item, .payload => blk: {
                // A narrowed payload lives in its wrapper's storage.
                if (route != .run and p.step == .payload) {
                    break :blk if (route == .scalar)
                        route.scalar and narrowedResultBase(types, body, id, p)
                    else
                        payloadBase(types, body, id, route);
                }
                const child: F.OccId = @fromBackingInt(@backingInt(id) + 1);
                const base = body.value(child) orelse break :blk false;
                if ((layout(types, base.type) orelse break :blk false) == .address) break :blk true;
                if (p.step == .item and route != .scalar) {
                    if (@import("descriptor.zig").layout(types, base.type)) |run| {
                        if (run.backing == .descriptor and run.stride != null) break :blk true;
                    }
                }
                // A place-less operand is its own materialization: the
                // home it is evaluated into.
                if ((route == .run or route == .argument) and p.base == .operand and base.place == null) break :blk true;
                const source = base.place orelse if (route == .scalar) body.rawSource(child) else null;
                break :blk p.base == .place and p.base.place == source and placeRead(types, body, child, route);
            },
            else => false,
        },
    };
}

/// The type a binding's cell holds: its own, or for an iterator pass's item
/// the yield's transport, which the pass installs (`Translate`'s passes).
fn bindingStorage(body: *const F.Body, b: F.BindingId) F.ValueTypeId {
    for (body.template.iterator_passes) |pass| if (pass.item == b) if (pass.itemType(body.*)) |ty| return ty;
    return body.binding(b).type;
}

/// Whether a cell storing `stored` is a place of its type: it holds that
/// type's stored bytes, or their address. A nullable view (a read-only
/// optional formal) or a wrapper of view leaves holds neither: its tags
/// survive, but its payload is an address, not the payload.
pub fn holdsPlace(types: Types, stored: F.ValueTypeId) bool {
    const l = layout(types, stored) orelse return false;
    return l == .address or sameRepr(types, stored, stored.withMode(.value));
}

pub fn plainObject(types: Types, ty: F.ValueTypeId) bool {
    return F.layout(types, ty) == .object and !ty.withMode(.value).needsDrop(types);
}

pub fn wideOwnedRecord(types: Types, ty: F.ValueTypeId) bool {
    if (ty.mode != .value or F.layout(types, ty) != .object or !ty.needsDrop(types)) return false;
    const realized = layout(types, ty).?;
    return realized == .object and realized.object.size > inline_bytes;
}

/// A record that owns nothing, large enough to need a whole byte copy, with
/// its members inline: plain data, or a copy of a record of views (a
/// `Groups` borrowed from a text). It can be built where it is kept.
pub fn wideRecord(types: Types, ty: F.ValueTypeId) bool {
    const shape = F.layout(types, ty);
    if (shape != .object and shape != .copy_view) return false;
    if (layout(types, ty).?.bytes().size <= inline_bytes) return false;
    const decl = declAt(types, ty.source.namedIndex() orelse return false).*;
    if (decl.variants != null) return false;
    for (decl.fields) |f| if (f.indirect or f.c_at != null) return false;
    return !ty.needsDrop(types);
}

/// A tagged optional of an inline record that owns nothing, large enough to
/// need a whole byte copy: plain data, or a copy of a record of views (a
/// `?Groups` borrowed from a text), which owns nothing either.
pub fn wideRecordOptional(types: Types, ty: F.ValueTypeId) bool {
    if (!ty.source.isOptional()) return false;
    if (ty.mode != .value and ty.mode != .copy and ty.mode != .read_view) return false;
    const opt = F.layout(types, ty).optional;
    const payload = F.layout(types, opt.payload);
    if (opt.niche != .none or (payload != .object and payload != .copy_view)) return false;
    return layout(types, ty).?.bytes().size > inline_bytes and !ty.needsDrop(types);
}

/// Composing a detached plain-data payload read with a return-arm install
/// can avoid an intermediate optional even when the optional is small.
pub fn plainOptionalPlace(types: Types, body: *const F.Body, id: F.OccId) ?F.ValueTypeId {
    const ty = body.value(id).?.type;
    const stored = ty.withMode(.value);
    if (F.layout(types, ty) != .optional or stored.needsDrop(types) or !sameRepr(types, ty, stored) or
        !placeRead(types, body, id, .{ .scalar = false })) return null;
    return ty.withMode(.read_place);
}

pub fn wideTaggedResult(types: Types, ty: F.ValueTypeId) bool {
    if (!ty.source.isUnion() and !ty.source.isOptional()) return false;
    switch (F.layout(types, ty)) {
        .result => {},
        .optional => |o| if (o.niche != .none) return false,
        else => return false,
    }
    return layout(types, ty).?.bytes().size > inline_bytes;
}

/// Test only the tag at a checked inline place, without a snapshot.
pub fn wideTagPlace(types: Types, body: *const F.Body, id: F.OccId) ?F.ValueTypeId {
    const ty = body.value(id).?.type;
    if (!wideTaggedResult(types, ty.withMode(.value)) or !placeRead(types, body, id, .{ .scalar = true })) return null;
    return ty.withMode(.read_place);
}

/// The checked unwrap already selects the active payload. Read from the
/// wrapper's place rather than converting and copying the whole wrapper.
pub fn narrowedResultPlace(types: Types, body: *const F.Body, id: F.OccId) ?F.ValueTypeId {
    const place = body.value(id).?.place orelse return null;
    switch (body.place(place)) {
        .projected => |p| if (p.result != id or p.step != .payload or !narrowedResultBase(types, body, id, p)) return null,
        else => return null,
    }
    return body.value(@fromBackingInt(@backingInt(id) + 1)).?.type.withMode(.read_place);
}

fn narrowedResultBase(types: Types, body: *const F.Body, id: F.OccId, p: @FieldType(F.Place, "projected")) bool {
    const child: F.OccId = @fromBackingInt(@backingInt(id) + 1);
    const base = body.value(child).?;
    // A nullable view alone proves only a leaf address, not storage for its tag.
    return p.base == .place and p.base.place == base.place and wideTaggedResult(types, base.type.withMode(.value)) and
        placeRead(types, body, child, .{ .scalar = true });
}

/// The copy view of a record that owns nothing: its bytes are the record's.
fn plainView(types: Types, ty: F.ValueTypeId) bool {
    return F.layout(types, ty) == .copy_view and !ty.withMode(.value).needsDrop(types);
}

/// A declaration can choose its storage once, after evaluating the RHS.
/// An assignment cannot: it must keep the existing destination identity.
pub fn bindingHome(types: Types, dest: F.ValueTypeId, value: Value) ?G.Value {
    if (value.repr != .object or value.repr.object.reuse == .none or dest.source != value.type.source or
        !(plainObject(types, dest) or wideRecordOptional(types, dest)) or !sameRepr(types, dest, value.type)) return null;
    return value.repr.object.address;
}

/// A by-value argument must have caller-owned storage independent of its
/// source. A consumed eager snapshot already provides it; keep the original
/// evaluation point and do not copy again. Only ordinary plain-data layouts
/// can skip installation: view normalization and owner transfers still use it.
pub fn callOperand(g: *G.Graph, types: Types, dest: F.ValueTypeId, value: Value) !G.Value {
    if (value.repr == .object and value.repr.object.reuse == .snapshot and dest.source == value.type.source and
        (plainObject(types, dest) or plainView(types, dest)) and !convertsWrapper(types, dest, value)) return value.repr.object.address;
    return (try transfer(g, types, dest, value)).?;
}

/// Calls from a read recipe can address original backing or the semantic
/// home of a checked pending owner, never the address of a copied view.
pub fn readArgumentCovered(types: Types, formal: F.ValueTypeId, input: F.ValueTypeId, semantic_home: bool) bool {
    const dest = layout(types, formal) orelse return false;
    if (dest != .address) return installs(types, formal, input);
    return sameRepr(types, formal, input) or (semantic_home and std.meta.eql(dest.address, input));
}

pub fn readArgument(g: *G.Graph, types: Types, formal: F.ValueTypeId, input: Value, semantic_home: bool) !G.Value {
    std.debug.assert(readArgumentCovered(types, formal, input.type, semantic_home));
    if (layout(types, formal).? == .address) {
        const backing = address(input);
        g.expose(backing);
        return backing;
    }
    if (input.repr == .backing) g.expose(input.repr.backing);
    return callOperand(g, types, formal, input);
}

/// The stored type of a place `atTurn` reads its value from; null for a
/// value that is no place.
fn storedAtTurn(types: Types, ty: F.ValueTypeId) ?F.ValueTypeId {
    const stored: F.ValueTypeId = .{ .source = ty.source };
    const place = layout(types, ty) orelse return null;
    return if (place == .address and sameRepr(types, place.address, stored)) stored else null;
}

/// The lane of an operand once `atTurn` has read it: a primitive read
/// through a place is its stored lane.
pub fn laneAtTurn(types: Types, ty: F.ValueTypeId) ?G.Ty {
    return entryLane(types, storedAtTurn(types, ty) orelse ty);
}

/// An operand read through a place as the value its storage holds: a lane
/// read now, and an object, such as the optional `a ?? b` or `a == b` reads,
/// read in place. With `copy`, a later operand follows, which the checker
/// lets change or free the place of a primitive (an optional `?usize`, an
/// array `[4]u8`, a vector): such an object is copied now. `typeAtTurn` is
/// the type it reads.
pub fn atTurn(g: *G.Graph, types: Types, v: Value, copy: bool) !Value {
    if (v.repr != .backing) return v;
    const stored = storedAtTurn(types, v.type) orelse return v;
    return switch (layout(types, stored) orelse return v) {
        .lane => |lane| .{ .type = stored, .repr = .{ .lane = try read(g, lane, v.repr.backing) } },
        .array, .object => if (copy and primitive(types, stored))
            snapshot(g, types, .{ .type = stored }, v.repr.backing)
        else
            .{ .type = stored, .repr = .{ .object = .{ .address = v.repr.backing } } },
        else => v,
    };
}

/// A primitive, as the checker's: a number, a `bool`, a vector or a
/// function, or an optional or an array of one.
fn primitive(types: Types, ty: F.ValueTypeId) bool {
    const b = ty.source.base();
    if (b.isUnion() or b == .string) return false;
    const i = b.namedIndex() orelse return true;
    return declAt(types, i).primitive;
}

/// The type of an operand `atTurn` reads.
pub fn typeAtTurn(types: Types, ty: F.ValueTypeId) F.ValueTypeId {
    const stored = storedAtTurn(types, ty) orelse return ty;
    return switch (layout(types, stored) orelse return ty) {
        .lane, .array, .object => stored,
        else => ty,
    };
}

/// Plain data read through a place, copied now: a field of a record literal
/// installed after later fields are evaluated keeps the value it had at its
/// turn, even when a later field changes or frees the place.
pub fn copyAtTurn(g: *G.Graph, types: Types, v: Value) !Value {
    if (v.repr != .backing) return v;
    const stored = storedAtTurn(types, v.type) orelse return v;
    return switch (layout(types, stored) orelse return v) {
        .lane => |lane| .{ .type = stored, .repr = .{ .lane = try read(g, lane, v.repr.backing) } },
        .array, .object => if (!stored.needsDrop(types)) snapshot(g, types, .{ .type = stored }, v.repr.backing) else v,
        else => v,
    };
}

/// A by-address transfer is either a fresh object snapshot or checked backing,
/// according to the declared formal. Private storage is never promoted to backing.
pub fn transfer(g: *G.Graph, types: Types, dest: F.ValueTypeId, value: Value) !?G.Value {
    if (convertsWrapper(types, dest, value)) {
        // The read is already a fresh home, or the pointer lane of a view.
        const view = try readStored(g, types, .{ .type = dest }, value.type, value.repr.object.address);
        return if (view.repr == .object) view.repr.object.address else try transfer(g, types, dest, view);
    }
    const l = layout(types, dest).?;
    return switch (l) {
        .unit => null,
        .lane => |lane| if (value.repr == .backing) try read(g, lane, value.repr.backing) else value.repr.lane,
        .address => value.repr.backing,
        .nullable_address => if (value.repr == .absent) try g.emit(.ptr, .pnull) else value.repr.backing,
        .callback => unreachable,
        .array, .object => blk: {
            const home = try reserveTyped(g, l, dest);
            try install(g, types, dest, home, value);
            break :blk home;
        },
    };
}

/// The lane that `install` would store for `v` in a home of the lane type `dest`.
pub fn laneOf(g: *G.Graph, types: Types, dest: F.ValueTypeId, v: Value) std.mem.Allocator.Error!G.Value {
    if (!installs(types, dest, v.type)) @panic("core: a value's type differs from its destination's");
    const lane = layout(types, dest).?.lane;
    return if (v.repr == .backing) read(g, lane, v.repr.backing) else v.repr.lane;
}

pub fn install(g: *G.Graph, types: Types, dest: F.ValueTypeId, home: G.Value, v: Value) std.mem.Allocator.Error!void {
    return installWithPadding(g, types, dest, home, v, .preserve);
}

pub fn installWithPadding(g: *G.Graph, types: Types, dest: F.ValueTypeId, home: G.Value, v: Value, padding: Padding) std.mem.Allocator.Error!void {
    const shape = F.layout(types, dest);
    const l = realize(types, shape).?;
    if (l == .lane) return write(g, home, try laneOf(g, types, dest, v));
    if (!installs(types, dest, v.type)) @panic("core: a value's type differs from its destination's");
    switch (l) {
        .lane => unreachable,
        .address => try write(g, home, v.repr.backing),
        .nullable_address => try write(g, home, (try transfer(g, types, dest, v)).?),
        .callback => {
            try write(g, home, v.repr.callable[0]);
            try write(g, try itemAddress(g, home, 8), v.repr.callable[1]);
        },
        .array, .object => {
            if (v.repr == .absent) return zeroBytes(g, home, l.bytes());
            if (shape == .optional and layout(types, v.type).? == .nullable_address)
                return optionalOfNullable(g, types, dest, home, l, v);
            // A wrapper of other leaves (a success place stored as a view)
            // converts as a read does: tags kept, each leaf to the destination's.
            if (convertsWrapper(types, dest, v)) {
                const converted = try readStored(g, types, .{ .type = dest }, v.type, v.repr.object.address);
                return copyObject(g, types, home, address(converted), shape, l.bytes(), padding);
            }
            // Every branch below copies the destination's extent from the source.
            const source = address(v);
            switch (shape) {
                .string => |mode| {
                    if (mode != .non_owning) return copyBytes(g, home, source, l.bytes());
                    // The view borrows the bytes, not the allocation.
                    try copyBytes(g, home, source, .{ .size = string_cap_offset, .alignment = string_extent.alignment });
                    const zero = try g.emit(G.word, .{ .iconst = 0 });
                    try write(g, try itemAddress(g, home, string_cap_offset), zero);
                },
                .copy_view => |record| {
                    const decl = declAt(types, record.namedIndex().?).*;
                    // Realized enum views here contain only detached plain data,
                    // as does the view of a record that owns nothing.
                    if (decl.variants != null) return copyObject(g, types, home, source, shape, l.bytes(), padding);
                    if (plainView(types, dest)) return copyObject(g, types, home, source, shape, l.bytes(), padding);
                    const members = decl.fields;
                    for (members, 0..) |m, i| {
                        const f = field(types, dest, @intCast(i));
                        const dest_ty: F.ValueTypeId = .{ .source = m.type, .mode = .read_view };
                        const from = try itemAddress(g, source, f.offset);
                        const to = try itemAddress(g, home, f.offset);
                        const src = if (entryLane(types, dest_ty)) |lane| fromFacts(.{ .type = dest_ty }, .{ .lane = try read(g, lane, from) }) else fromFacts(.{ .type = dest_ty }, .{ .object = .{ .address = from } });
                        try install(g, types, dest_ty, to, src);
                    }
                },
                else => try copyObject(g, types, home, source, shape, l.bytes(), padding),
            }
        },
        // Unit has no bytes to install, even as the active arm of a result.
        .unit => std.debug.assert(v.repr == .unit),
    }
}

/// The checked base of a payload projection: its evaluation reads the same
/// place, or already yields the payload's address.
fn payloadBase(types: Types, body: *const F.Body, id: F.OccId, route: Route) bool {
    const p = body.place(body.value(id).?.place.?).projected;
    const child: F.OccId = @fromBackingInt(@backingInt(id) + 1);
    const base = body.value(child) orelse return false;
    switch (layout(types, base.type) orelse return false) {
        .address, .nullable_address => return true,
        else => {},
    }
    return p.base == .place and p.base.place == base.place and placeRead(types, body, child, route);
}

/// What borrowed array storage holds for an item: its read view where that
/// lays out as the item does (a String clears its capacity, a record
/// copies its fields' views), else the bytes of the item it borrows. Either
/// way the storage owns nothing, and nothing drops it.
pub fn borrowedItem(types: Types, item: F.ValueTypeId) F.ValueTypeId {
    const view = item.withMode(.read_view);
    const l = layout(types, view) orelse return item;
    if (l == .address or l == .nullable_address) return item;
    return if (std.meta.eql(l.bytes(), (layout(types, item) orelse return item).bytes())) view else item;
}

/// Whether `install` can write a value of type `src` into a home of `dest`:
/// the pre-scan's view of the same precondition `install` checks. Types
/// decide, not extents: a value of another source type has other bytes even
/// where it has as many (an array is not a slice descriptor). Within one
/// source type, the modes convert by layout.
pub fn installs(types: Types, dest: F.ValueTypeId, src: F.ValueTypeId) bool {
    if (dest.source != src.source) return false;
    const l = layout(types, dest) orelse return false;
    if (l == .address) return (layout(types, src) orelse return false) == .address;
    // A nullable view takes a pointer lane, or reads it from an owning wrapper.
    if (l == .nullable_address and (layout(types, src) orelse return false) == .object) return wrapperOfOtherLeaves(types, dest, src);
    if (l != .array and l != .object) return true;
    const shape = F.layout(types, dest);
    if (shape == .optional and (layout(types, src) orelse return false) == .nullable_address)
        return installs(types, shape.optional.payload, F.layout(types, src).optional.payload);
    if (wrapperOfOtherLeaves(types, dest, src)) return true;
    return std.meta.eql(copyExtent(types, src), l.bytes());
}

fn convertsWrapper(types: Types, dest: F.ValueTypeId, v: Value) bool {
    return v.repr == .object and wrapperOfOtherLeaves(types, dest, v.type);
}

/// An optional or result object whose leaves differ from the destination's in
/// view-ness only: its bytes are not the destination's, even at one extent.
/// `transfer` and `install` convert it as a read does (`readStored`): tags
/// kept, an owner's inline leaf becomes its address, the owner stays put.
fn wrapperOfOtherLeaves(types: Types, dest: F.ValueTypeId, src: F.ValueTypeId) bool {
    const shape = F.layout(types, dest);
    if (shape != .optional and shape != .result) return false;
    if (dest.source != src.source or (layout(types, src) orelse return false) != .object) return false;
    return !sameRepr(types, dest, src);
}

/// The bytes an object can be copied from: its own, or those of the storage it addresses.
fn copyExtent(types: Types, ty: F.ValueTypeId) ?Extent {
    const l = layout(types, ty) orelse return null;
    return switch (l) {
        .array, .object => l.bytes(),
        .address => (layout(types, l.address) orelse return null).bytes(),
        else => null,
    };
}

/// An optional object from a nullable place or view: absent for null, else the
/// payload read through the pointer, then the presence tag.
/// A wide tagged optional of plain data zeroes only its tag and the bytes
/// after it on the present edge, where the payload's whole copy writes the
/// rest, and all of it on the absent edge.
fn optionalOfNullable(g: *G.Graph, types: Types, dest: F.ValueTypeId, home: G.Value, l: Layout, v: Value) std.mem.Allocator.Error!void {
    const opt = F.layout(types, dest).optional;
    const payload = layout(types, opt.payload).?.bytes();
    const split = opt.niche == .none and plainObject(types, opt.payload) and payload.size > inline_bytes;
    if (!split) try zeroBytes(g, home, l.bytes());
    const pointer = v.repr.backing;
    const nil = try g.emit(.ptr, .pnull);
    const some = try g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ pointer, nil } } });
    const yes = try g.block();
    const no = if (split) try g.block() else null;
    const done = try g.block();
    g.end(.{ .branch = .{ .cond = some, .yes = yes, .no = no orelse done } });
    g.begin(yes);
    const inner = F.layout(types, v.type).optional.payload;
    try install(g, types, opt.payload, home, fromFacts(.{ .type = inner }, .{ .backing = pointer }));
    if (opt.niche == .none) {
        const tag = try g.emit(.bool_, .{ .iconst = 1 });
        if (split) {
            try writeZeroPaddedLane(g, home, payload.size, l.bytes().size, l.bytes().alignment, tag, .bool_);
        } else try write(g, try itemAddress(g, home, payload.size), tag);
    }
    g.end(.{ .jump = .{ .to = done } });
    if (no) |b| {
        g.begin(b);
        try zeroBytes(g, home, l.bytes());
        g.end(.{ .jump = .{ .to = done } });
    }
    g.begin(done);
}

/// A read-only argument may use the storage of a pending owner the caller
/// keeps through the call: call-scoped, or held to the end of the expression
/// for an `in` result. A nullable `in` formal borrows the payload in that
/// same home, whether the optional was made by the call operand or injected
/// for the boundary. A transport copy is not its place.
pub fn argumentOwnerHome(types: Types, body: *const F.Body, row: F.Boundary, dest: F.ValueTypeId) ?F.PlaceId {
    if (row.destination != .mode or row.destination.mode != .read_place or row.materialize_argument) return null;
    const home = body.temporaryHome(row.input) orelse return null;
    const storage = body.storageAt(home) orelse return null;
    if (storage.extent != .call and storage.extent != .expression) return null;
    if (storage.acquisition != .owned_value or storage.acquisition.owned_value != row.input) return null;

    const input = (body.value(row.input) orelse return null).type;
    const formal = layout(types, dest) orelse return null;
    if (formal == .address) return if (std.meta.eql(formal.address, input)) home else null;
    if (dest.mode != .read_place_leaf or input.mode != .value or !wrapperOfOtherLeaves(types, dest, input)) return null;
    return home;
}

/// The facts authorize a copy of a place-less argument for an addressed
/// formal: call-scoped for a descriptor, whose copy keeps the original's
/// pointer, or a home held as long as an owner would be (`argument_home`)
/// for a value a borrowed result can address.
pub fn materializesArgument(body: *const F.Body, row: F.Boundary) bool {
    if (row.materialize_argument) return true;
    if (row.destination != .mode or row.destination.mode != .read_place) return false;
    const home = body.temporaryHome(row.input) orelse return false;
    return body.place(home).synthetic.role == .argument_home;
}

/// Whether `materializeArgument` can copy a value of type `src` for `dest`.
pub fn materializes(types: Types, dest: F.ValueTypeId, src: F.ValueTypeId) bool {
    return switch (layout(types, dest) orelse return false) {
        .address => |stored| installs(types, stored, src),
        // An optional object read as the formal reads its storage: tags
        // kept, the payload's address when present.
        .nullable_address => (layout(types, src) orelse return false) == .object and
            F.layout(types, src) == .optional and src.source == dest.source,
        else => false,
    };
}

/// Create the distinct place the boundary authorizes (`materializesArgument`).
/// Copying a descriptor preserves its backing and does not transfer ownership.
pub fn materializeArgument(g: *G.Graph, types: Types, body: *const F.Body, row: F.Boundary, dest: F.ValueTypeId, value: Value) !G.Value {
    std.debug.assert(materializesArgument(body, row));
    switch (layout(types, dest).?) {
        .address => |stored| {
            // A detached read already made the caller home. Unlike an
            // addressed source, it can back the borrow without another copy.
            if (value.repr == .object and value.repr.object.reuse == .snapshot and
                std.meta.eql(stored, value.type) and !stored.needsDrop(types)) return value.repr.object.address;
            const copy = if (F.layout(types, stored) == .string) stored.withMode(.read_view) else stored;
            const addr = try reserveTyped(g, layout(types, stored).?, stored);
            try install(g, types, copy, addr, value);
            return addr;
        },
        .nullable_address => {
            const home = try reserve(g, layout(types, value.type).?);
            try install(g, types, value.type, home, value);
            return (try readStored(g, types, .{ .type = dest }, value.type, home)).repr.backing;
        },
        else => unreachable,
    }
}

pub fn capture(g: *G.Graph, types: Types, ca: F.Capture, stored: F.ValueTypeId, cell: G.Value) !G.Value {
    return switch (ca.action) {
        .snapshot => blk: {
            const value = try readStored(g, types, .{ .type = ca.type }, stored, cell);
            if (value.repr == .object) break :blk value.repr.object.address;
            const home = try reserve(g, layout(types, ca.type).?);
            try install(g, types, ca.type, home, value);
            break :blk home;
        },
        .share_cell, .forward => cell,
        .take, .narrow => unreachable,
    };
}

pub const List = struct { items: Member, count: Member, gap: Member, item: F.ValueTypeId };
pub fn list(types: Types, ty: F.ValueTypeId) ?List {
    const index = ty.source.namedIndex() orelse return null;
    const decl = declAt(types, index).*;
    const words = decl.list orelse return null;
    if (decl.fields.len != 4 and decl.fields.len != 2) return null;
    const items = field(types, ty, words.items);
    const count = field(types, ty, words.count);
    const item = pointee(types, .{ .source = items.source }) orelse return null;
    // The owning descriptor declares its front gap immediately after capacity.
    return .{ .items = items, .count = count, .gap = if (decl.fields.len == 4) field(types, ty, 3) else count, .item = item };
}

pub fn pointee(types: Types, ty: F.ValueTypeId) ?F.ValueTypeId {
    const index = ty.source.base().namedIndex() orelse return null;
    const t = declAt(types, index).pointee orelse return null;
    return .{ .source = t };
}

/// Tag follows the shared payload storage. For addressed values, use the
/// pointee layout, not the extent of the pointer lane that denotes it.
pub fn sumTag(g: *G.Graph, types: Types, ty: F.ValueTypeId, home: G.Value) !G.Value {
    const object = layout(types, ty).?;
    const extent = (if (object == .address) layout(types, object.address).? else object).bytes();
    return itemAddress(g, home, sumTagOffset(extent));
}

pub fn sumTagOffset(extent: Extent) u32 {
    return extent.size - extent.alignment;
}

// The low byte remains a boolean. In development the other three bytes
// carry a task-local trace ticket. Copies move the whole tag; tests of
// presence need only the same byte they read in release images.
pub fn resultTagLane(types: Types) G.Ty {
    return if (Layouts.forTypes(types)) |memo| if (memo.error_traces) enum_tag else .bool_ else .bool_;
}

pub const signed32: G.Ty = .{ .int = .{ .bits = 32, .signed = true } };
pub const enum_tag: G.Ty = .{ .int = .{ .bits = 32, .signed = false } };

/// A result copy reads whole payload words, including the inactive bytes.
/// Write a narrow scalar and those zeros in one store, just as copyTag does
/// for an optional inside the payload. A null value is already in place.
pub fn finishResult(g: *G.Graph, types: Types, ty: F.ValueTypeId, out: G.Value, value: ?Value, failed: bool, padding: Padding) !void {
    const extent = layout(types, ty).?.bytes();
    const tag = sumTagOffset(extent);
    const shape = F.layout(types, ty).result;
    const leaf = if (failed) shape.err else shape.ok;
    const l = layout(types, leaf).?;
    const bytes = l.bytes();
    var written = bytes.size;
    if (l == .lane) {
        const lane = try laneOf(g, types, leaf, value.?);
        written = try writeWidenedLane(g, out, 0, tag, extent.alignment, lane, l.lane);
    } else {
        if (value) |v| try installWithPadding(g, types, leaf, out, v, .clear);
        const width = laneBytes(extent);
        if (extent.size <= inline_bytes and bytes.alignment < width and bytes.size > 0 and bytes.size <= width) {
            try packResultWord(g, types, out, leaf, bytes.size, width);
            written = width;
        }
    }
    try zeroPadding(g, out, written, tag, extent.alignment);
    // Only a direct return of a small result skips outer tag padding.
    const flag = try g.emit(.bool_, .{ .iconst = @intFromBool(failed) });
    if (padding == .clear or extent.size > inline_bytes) {
        try writeZeroPaddedLane(g, out, tag, extent.size, extent.alignment, flag, .bool_);
    } else try write(g, try itemAddress(g, out, tag), flag);
}

/// The other arm can raise the alignment: the error enum in usize!IoError
/// occupies half a word, and both lanes of ?u16 fit in one IoError word.
/// Pack at most one such word. Read the installed fields at their own
/// widths, not the arm's alignment: two adjacent bytes can share a halfword.
/// Splitting the shared copy instead would penalize the opposite arm.
fn packResultWord(g: *G.Graph, types: Types, out: G.Value, leaf: F.ValueTypeId, size: u32, width: u8) !void {
    var fields: RecordLanes = .{};
    fields.member(types, leaf, 0);
    const word: G.Ty = .{ .int = .{ .bits = width * 8, .signed = false } };
    var bits: ?G.Value = null;
    var at: u32 = 0;
    while (at < size) {
        if (!fields.covered.isSet(at)) {
            at += 1;
            continue;
        }
        var end = at + 1;
        while (!fields.bounds.isSet(end)) end += 1;
        const lane: G.Ty = .{ .int = .{ .bits = @intCast((end - at) * 8), .signed = false } };
        const value = try read(g, lane, try itemAddress(g, out, at));
        var part = try widen(g, value, lane, word);
        if (at != 0) {
            const scale = try g.emit(word, .{ .iconst = @as(u64, 1) << @intCast(at * 8) });
            part = try g.emit(word, .{ .arithmetic = .{ .op = .mul, .operands = .{ part, scale } } });
        }
        bits = if (bits) |prev| try g.emit(word, .{ .arithmetic = .{ .op = .bit_or, .operands = .{ prev, part } } }) else part;
        at = end;
    }
    try write(g, out, bits orelse try g.emit(word, .{ .iconst = 0 }));
}

/// The caller selects the active edge. A stored payload uses the layout
/// of its wrapper, not the size or representation of the projected read.
pub fn project(g: *G.Graph, types: Types, source: Value, fact: F.Value, error_arm: bool) !Value {
    return projectInto(g, types, source, fact, error_arm, null);
}

pub fn projectInto(g: *G.Graph, types: Types, source: Value, fact: F.Value, error_arm: bool, output: ?G.Value) !Value {
    // A place of the wrapper projects from the storage it addresses.
    const wrapper = switch (layout(types, source.type).?) {
        .nullable_address => if (source.repr == .backing) return fromFacts(fact, source.repr) else source.type,
        .address => |stored| stored,
        else => source.type,
    };
    const ty = switch (F.layout(types, wrapper)) {
        .optional => |p| p.payload,
        .result => |r| if (error_arm) r.err else r.ok,
        else => unreachable,
    };
    const base = address(source);
    const projected = if (wrapper.source.isUnion()) try resultAddress(g, types, wrapper, base, error_arm) else base;
    return readStoredInto(g, types, fact, ty, projected, output);
}

/// An inline arm can itself contain arrays. Keep its identity even though the
/// two arms share the same byte offset. Scalar and addressed arms cannot put
/// an inline array at this projection.
pub fn resultAddress(g: *G.Graph, types: Types, wrapper: F.ValueTypeId, base: G.Value, error_arm: bool) !G.Value {
    if (g.layout_types == null) return base;
    const result = F.layout(types, wrapper).result;
    const arm = if (error_arm) result.err else result.ok;
    if (!layout(types, arm).?.isHome()) return base;
    return projectedAddress(g, base, 0, .{ .result_arm = if (error_arm) .err else .ok });
}

pub fn optionalSome(g: *G.Graph, types: Types, ty: F.ValueTypeId, v: Value) !Value {
    const l = layout(types, ty).?;
    if (l == .nullable_address) return fromFacts(.{ .type = ty }, .{ .backing = v.repr.backing });
    return optionalSomeAt(g, types, ty, try reserveTyped(g, l, ty), v);
}

/// A present optional in `home`, whose payload `v` may already be in place
/// there (a call's result written into it).
pub fn optionalSomeAt(g: *G.Graph, types: Types, ty: F.ValueTypeId, home: G.Value, v: Value) !Value {
    const opt = F.layout(types, ty).optional;
    if (v.repr != .object or v.repr.object.address != home) try install(g, types, opt.payload, home, v);
    if (opt.niche == .none) {
        const tag = try itemAddress(g, home, layout(types, opt.payload).?.bytes().size);
        try write(g, tag, try g.emit(.bool_, .{ .iconst = 1 }));
    }
    return fromFacts(.{ .type = ty }, .{ .object = .{ .address = home } });
}

/// Fill the optional's active payload only on the predicate's success edge.
/// The other edge leaves the zeroed representation of absence untouched.
pub fn optionalLane(g: *G.Graph, types: Types, ty: F.ValueTypeId, test_: union(enum) { condition: G.Value, check: G.Check }, compute: union(enum) { value: G.Value, convert: G.Value, arithmetic: struct { op: G.Arithmetic, operands: G.Pair } }) std.mem.Allocator.Error!Home {
    const l = layout(types, ty).?;
    const payload = layout(types, F.layout(types, ty).optional.payload).?;
    const home = try reserve(g, l);
    try zeroBytes(g, home, l.bytes());
    const yes = try g.block();
    const no = try g.block();
    const join = try g.block();
    const at = g.current.?;
    g.end(switch (test_) {
        .condition => |cond| .{ .branch = .{ .cond = cond, .yes = yes, .no = no } },
        .check => |pred| .{ .check = .{ .pred = pred, .success = yes, .failure = no, .fatal = false } },
    });
    g.begin(no);
    g.end(.{ .jump = .{ .to = join } });
    g.begin(yes);
    const value = switch (compute) {
        .value => |v| v,
        .convert => |v| try g.emit(payload.lane, .{ .numeric_convert = .{ .value = v, .checked_at = if (test_ == .check) at else null } }),
        .arithmetic => |op| computed: {
            const division = op.op == .div;
            var overflow_at: ?G.Block = null;
            if (division and payload.lane.int.signed) {
                overflow_at = g.current.?;
                const fits = try g.block();
                const overflow = try g.block();
                g.end(.{ .check = .{ .pred = .{ .fits = .{ .op = .div, .operands = op.operands } }, .success = fits, .failure = overflow, .fatal = false } });
                g.begin(overflow);
                g.end(.{ .jump = .{ .to = join } });
                g.begin(fits);
            }
            break :computed try g.emit(payload.lane, .{ .arithmetic = .{
                .op = op.op,
                .operands = op.operands,
                .checked_at = if (division) at else null,
                .overflow_at = overflow_at,
            } });
        },
    };
    std.debug.assert(std.meta.eql(g.ty(value), payload.lane));
    try write(g, home, value);
    try write(g, try itemAddress(g, home, payload.bytes().size), try g.emit(.bool_, .{ .iconst = 1 }));
    g.end(.{ .jump = .{ .to = join } });
    g.begin(join);
    return .{ .address = home };
}

pub fn present(g: *G.Graph, types: Types, v: Value) !G.Value {
    if (v.repr == .absent) return g.emit(.bool_, .{ .iconst = 0 });
    const l = layout(types, v.type).?;
    if (l == .nullable_address) {
        const nil = try g.emit(.ptr, .pnull);
        return g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ v.repr.backing, nil } } });
    }
    const opt = F.layout(types, v.type).optional;
    if (opt.niche == .null_ptr) {
        const nil = try g.emit(.ptr, .pnull);
        const ptr = try read(g, .ptr, address(v));
        return g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ ptr, nil } } });
    }
    if (opt.niche == .zero_field) {
        const generation = field(types, opt.payload, opt.niche.zero_field);
        const lane = scalar(generation.source).?;
        const bits = try read(g, lane, try generation.address(g, address(v)));
        const zero = try g.emit(lane, .{ .iconst = 0 });
        return g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ bits, zero } } });
    }
    return read(g, .bool_, try itemAddress(g, address(v), layout(types, opt.payload).?.bytes().size));
}

pub fn takenPart(table: *const F.Body, types: Types, site: F.OccId) ?F.PartId {
    var actions = table.actionsAt(.{ .site = site, .role = .take }) orelse return null;
    while (actions.next(types)) |row| {
        const a = row[1];
        if (a.kind == .clear_live and a.target == .part) return a.target.part;
    }
    return null;
}

pub fn remainderType(table: *const F.Body, a: F.Action) ?F.ValueTypeId {
    return switch (a.target) {
        .binding => |id| if (a.guard == .live or a.guard == .always) table.binding(id).type else null,
        .temporary => |id| if (a.guard == .always or a.guard == .live) (table.value(id) orelse return null).type.withMode(.item_run) else null,
        else => null,
    };
}

pub fn listBackingOwner(table: *const F.Body, call: F.OccId, items: @FieldType(F.Boundary.ItemAdaptation, "list")) ?F.OccId {
    const row = table.storageAt(items.backing) orelse return null;
    if (row.begin.site != call or row.begin.role != .call_invoke or
        row.acquisition != .list_backing or row.acquisition.list_backing != items.owner) return null;
    const owner = table.storageAt(row.acquisition.list_backing) orelse return null;
    return if (owner.acquisition == .owned_value) owner.acquisition.owned_value else null;
}

pub fn cleanupAction(table: *const F.Body, a: F.Action) bool {
    return switch (a.kind) {
        .end_storage, .end_borrow => true,
        .unlock => a.target == .binding and table.binding(a.target.binding).type.source == .void,
        .wait, .cancel, .publish, .take_error, .close => a.target == .binding and table.binding(a.target.binding).type.mode == .group_handle,
        .set_live, .clear_live => switch (a.target) {
            .binding, .part => true,
            .temporary => table.value(a.target.temporary) != null,
            else => false,
        },
        .advance_cursor => a.target == .binding and table.binding(a.target.binding).type.mode == .item_run,
        .drop_remainder => if (remainderType(table, a)) |ty| ty.mode == .item_run else false,
        .release_storage => switch (a.target) {
            .part => true,
            .storage => |id| switch ((table.storageAt(id) orelse return false).acquisition) {
                .text_builder, .snapshot_backing, .list_backing => true,
                else => false,
            },
            else => false,
        },
        .transfer => switch (a.target) {
            .storage => (switch ((table.storageAt(a.target.storage) orelse return false).acquisition) {
                .text_builder, .task_argument => true,
                else => false,
            }),
            .binding => (table.ownerHome(a.target.binding) orelse return false).type.mode == .item_run,
            .temporary => table.value(a.target.temporary) != null,
            .projection => (table.storageAt(a.target.projection) orelse return false).acquisition == .error_payload,
            .part => false,
        },
        .drop => switch (a.target) {
            .binding, .part => true,
            .temporary => table.value(a.target.temporary) != null,
            .projection => a.guard == .always,
            .storage => (table.storageAt(a.target.storage) orelse return false).acquisition == .task_argument,
        },
    };
}

pub fn itemAddress(g: *G.Graph, base: G.Value, bytes: u64) !G.Value {
    return if (bytes == 0) base else offsetAddress(g, base, bytes);
}

/// A layout projection is a distinct proof even at the same byte address.
/// A checked item receipt can follow it to the exact field or arm layout.
pub fn projectedAddress(g: *G.Graph, base: G.Value, bytes: u64, step: G.Projection) !G.Value {
    const pointer = try offsetAddress(g, base, bytes);
    try g.projections.put(g.a, pointer, step);
    return pointer;
}

fn offsetAddress(g: *G.Graph, base: G.Value, bytes: u64) !G.Value {
    const offset = try g.emit(G.word, .{ .iconst = bytes });
    return g.emit(.ptr, .{ .ptr_add = .{ base, offset } });
}

pub const KeyKind = enum {
    equal,
    hash,

    /// The runner that walks this operation's recursive recipes.
    pub fn walk(kind: KeyKind) Walk.Kind {
        return switch (kind) {
            .equal => .equal,
            .hash => .hash,
        };
    }
};

/// Fully planned operation on one value or two values of the same source type.
pub const KeyInput = struct { value: Value, semantic_home: bool = false };

/// Generated helpers borrow typed storage; a written method follows its own
/// signature. No padding or inactive payload participates.
pub const KeyOp = union(enum) {
    unit,
    lane: G.Ty,
    bytes,
    hash_builtin: struct { entry: G.Entry, lane: G.Ty },
    generated: struct { index: usize, stored: F.ValueTypeId },
    written: struct { entry: G.Entry, formal: F.ValueTypeId },

    pub fn admits(op: KeyOp, types: Types, operand: F.ValueTypeId, semantic_home: bool) bool {
        return switch (op) {
            .written => |w| readArgumentCovered(types, w.formal, operand, semantic_home),
            .generated => |key| installs(types, key.stored, operand),
            else => layout(types, operand) != null,
        };
    }

    /// Already on the present edge. A borrowed method that needs backing can
    /// use the payload inside the pending optional owner, not a new snapshot.
    pub fn activeInput(op: KeyOp, g: *G.Graph, types: Types, source: KeyInput) E!KeyInput {
        const stored = F.layout(types, source.value.type).optional.payload;
        const dest = if (op == .written and source.semantic_home and layout(types, op.written.formal).? == .address)
            op.written.formal
        else
            stored;
        return .{ .value = try project(g, types, source.value, .{ .type = dest }, false) };
    }

    pub fn apply(op: KeyOp, g: *G.Graph, types: Types, checked_count: usize, lhs: KeyInput, rhs: ?KeyInput, site: ?G.Site) E!G.Value {
        if (op == .written) {
            const f = op.written;
            const left = try readArgument(g, types, f.formal, lhs.value, lhs.semantic_home);
            if (rhs) |r| {
                const right = try readArgument(g, types, f.formal, r.value, r.semantic_home);
                return invokeKeyAt(g, .bool_, f.entry, &.{ left, right }, site);
            }
            return invokeKeyAt(g, G.word, f.entry, &.{left}, site);
        }
        if (op == .unit) return g.emit(.bool_, .{ .iconst = 1 });
        const left = try op.input(g, types, lhs.value);
        const right = if (rhs) |arg| try op.input(g, types, arg.value) else null;
        return op.operands(g, checked_count, left, right, site);
    }

    fn input(op: KeyOp, g: *G.Graph, types: Types, v: Value) E!G.Value {
        if (op == .generated) {
            return keyStorage(g, types, op.generated.stored, v);
        }
        const lane: ?G.Ty = switch (op) {
            .lane => |l| l,
            .hash_builtin => |h| if (h.lane != .ptr) h.lane else null,
            .bytes => null,
            else => unreachable,
        };
        if (lane) |l| return if (v.repr == .lane) v.repr.lane else read(g, l, address(v));
        return address(v);
    }

    fn operands(op: KeyOp, g: *G.Graph, checked_count: usize, left: G.Value, right: ?G.Value, site: ?G.Site) E!G.Value {
        return switch (op) {
            .lane => equalLanes(g, left, right.?),
            .bytes => byteEqual(g, left, right.?),
            .hash_builtin => |h| blk: {
                const arg = if (h.lane == .ptr) s: {
                    const l = layout(.{}, .{ .source = .string }).?;
                    const home = try reserve(g, l);
                    try copyBytes(g, home, left, l.bytes());
                    break :s home;
                } else try g.emit(G.word, .{ .convert = left });
                break :blk invokeKeyAt(g, G.word, h.entry, &.{arg}, site);
            },
            .generated => |key| invokeKeyAt(g, if (right == null) G.word else .bool_, @fromBackingInt(@intCast(checked_count + key.index)), if (right) |r| &.{ left, r } else &.{left}, site),
            .unit, .written => unreachable,
        };
    }

    fn atStorage(op: KeyOp, g: *G.Graph, types: Types, checked_count: usize, stored: F.ValueTypeId, left: G.Value, right: ?G.Value) E!G.Value {
        if (op == .unit) return g.emit(.bool_, .{ .iconst = 1 });
        if (op == .written) {
            // The recipe starts at the actual member, not at a transport copy.
            const l = try readStored(g, types, .{ .type = op.written.formal }, stored, left);
            const r = if (right) |addr| KeyInput{ .value = try readStored(g, types, .{ .type = op.written.formal }, stored, addr) } else null;
            return op.apply(g, types, checked_count, .{ .value = l }, r, null);
        }
        const lane: ?G.Ty = switch (op) {
            .lane => |l| l,
            .hash_builtin => |h| if (h.lane != .ptr) h.lane else null,
            .bytes, .generated => null,
            else => unreachable,
        };
        const l = if (lane) |ty| try read(g, ty, left) else left;
        const r = if (right) |addr| if (lane) |ty| try read(g, ty, addr) else addr else null;
        return op.operands(g, checked_count, l, r, null);
    }
};

/// Give a read recipe its canonical storage. If a wrapper transports a
/// different layout, normalize it without acquiring an ownership duty.
pub fn keyStorage(g: *G.Graph, types: Types, dest: F.ValueTypeId, v: Value) E!G.Value {
    const have = layout(types, v.type).?;
    const stored = if (have == .address) have.address else v.type;
    if ((v.repr == .object or (v.repr == .backing and have == .address)) and sameRepr(types, dest, stored))
        return address(v);
    const home = try reserve(g, layout(types, dest).?);
    try install(g, types, dest, home, v);
    return home;
}

const E = std.mem.Allocator.Error;
pub const KeyMember = struct { field: Member, op: KeyOp };
pub const KeyBody = struct {
    operation: KeyKind,
    stored: F.ValueTypeId,
    structure: union(enum) {
        fields: []const KeyMember,
        variants: []const []const KeyMember,
        run: struct {
            length: union(enum) { fixed: u32, descriptor: struct { items: u32, count: u32 } },
            stride: u32,
            item: F.ValueTypeId,
            op: KeyOp,
            /// The hidden std calls an item's comparison runs under in
            /// development, as `List<T> == List<T>` calls `[]T == []T`.
            std_frames: u32 = 0,
        },
        packed_array: struct { bytes: u32, hash: KeyOp },
        optional: KeyOp,
        result: struct { ok: KeyOp, err: KeyOp },
    },
    hash_int: G.Entry = undefined,
    hash_mix: G.Entry = undefined,

    pub const equal_shape: G.Shape = .{ .params = &.{ .ptr, .ptr }, .result = .bool_ };
    pub const hash_shape: G.Shape = .{ .params = &.{.ptr}, .result = G.word };

    pub fn shape(body: KeyBody) G.Shape {
        return switch (body.operation) {
            .equal => equal_shape,
            .hash => hash_shape,
        };
    }

    /// `trace`: development, which counts hidden std frames.
    pub fn emit(body: KeyBody, a: std.mem.Allocator, types: Types, checked_count: usize, trace: bool) E!G.Graph {
        var g = try G.Graph.init(a, body.shape());
        const right: ?G.Value = if (body.operation == .equal) @fromBackingInt(1) else null;
        try body.emitInto(&g, types, checked_count, @fromBackingInt(0), right, null, trace);
        return g;
    }

    pub fn visit(body: KeyBody, v: *Walk.Visit, types: Types, checked_count: usize, trace: bool) E!void {
        const right = if (body.operation == .equal) v.second else null;
        try body.emitInto(v.g, types, checked_count, v.first, right, v, trace);
    }

    /// The generated recipes this one applies, in any order.
    pub fn children(body: KeyBody, a: std.mem.Allocator) E![]const u32 {
        var out: std.ArrayList(u32) = .empty;
        switch (body.structure) {
            .fields => |members| for (members) |m| try generatedChild(a, &out, m.op),
            .variants => |arms| for (arms) |members| for (members) |m| try generatedChild(a, &out, m.op),
            .run => |run| try generatedChild(a, &out, run.op),
            .packed_array => |array| try generatedChild(a, &out, array.hash),
            .optional => |op| try generatedChild(a, &out, op),
            .result => |ops| {
                try generatedChild(a, &out, ops.ok);
                try generatedChild(a, &out, ops.err);
            },
        }
        return out.items;
    }

    /// In a walk, a recursive member ends the visit and the walk compares or
    /// hashes it before resuming here; any mismatch leaves the whole walk with
    /// false, and a hash resumes with the member's hash beside its own so far.
    fn emitInto(body: KeyBody, g: *G.Graph, types: Types, checked_count: usize, left: G.Value, right: ?G.Value, walk: ?*Walk.Visit, trace: bool) E!void {
        const absent_hash = 0x9e3779b97f4a7c15;
        switch (body.structure) {
            .fields => |members| try body.fields(g, types, checked_count, members, left, right, null, null, walk),
            .variants => |arms| {
                const tag = try read(g, enum_tag, try sumTag(g, types, body.stored, left));
                const miss = if (right != null) try g.block() else null;
                if (right) |r| try requireEqual(g, try equalLanes(g, tag, try read(g, enum_tag, try sumTag(g, types, body.stored, r))), miss.?);
                for (arms, 0..) |members, n| {
                    const next = if (n + 1 < arms.len) try g.block() else null;
                    if (next) |block| try requireEqual(g, try equalLanes(g, tag, try g.emit(enum_tag, .{ .iconst = n })), block);
                    try body.fields(g, types, checked_count, members, left, right, n, miss, walk);
                    if (next) |block| g.begin(block);
                }
                if (miss) |block| try returnBool(g, block, false, walk);
            },
            .optional => |op| {
                const payload = F.layout(types, body.stored).optional.payload;
                const has = try storedPresent(g, types, body.stored, left);
                if (right) |r| {
                    const miss = try g.block();
                    try requireEqual(g, try equalLanes(g, has, try storedPresent(g, types, body.stored, r)), miss);
                    const none = try g.block();
                    try requireEqual(g, has, none);
                    try exit(g, walk, try walkedAt(g, walk, op, types, checked_count, payload, left, right, 0));
                    try returnBool(g, none, true, walk);
                    try returnBool(g, miss, false, walk);
                } else {
                    const none = try g.block();
                    try requireEqual(g, has, none);
                    try exit(g, walk, try walkedAt(g, walk, op, types, checked_count, payload, left, null, 0));
                    g.begin(none);
                    try exit(g, walk, try g.emit(G.word, .{ .iconst = absent_hash }));
                }
            },
            .result => |ops| {
                const fail = try read(g, .bool_, try sumTag(g, types, body.stored, left));
                const miss = try g.block();
                try requireEqual(g, try equalLanes(g, fail, try read(g, .bool_, try sumTag(g, types, body.stored, right.?))), miss);
                const ok = try g.block();
                try requireEqual(g, fail, ok);
                const result = F.layout(types, body.stored).result;
                try exit(g, walk, try walkedAt(g, walk, ops.err, types, checked_count, result.err, left, right, 0));
                g.begin(ok);
                try exit(g, walk, try walkedAt(g, walk, ops.ok, types, checked_count, result.ok, left, right, 0));
                try returnBool(g, miss, false, walk);
            },
            .run => |run| {
                const miss = if (right != null) try g.block() else null;
                const acc = if (right == null) try slot(g, .{ .size = 8, .alignment = 8 }) else null;
                if (acc) |cell| try write(g, cell, try g.emit(G.word, .{ .iconst = 0 }));
                var lbase = left;
                var rbase = right;
                const count = switch (run.length) {
                    .fixed => |count| try g.emit(G.word, .{ .iconst = count }),
                    .descriptor => |d| count: {
                        lbase = try read(g, .ptr, try itemAddress(g, left, d.items));
                        const n = try read(g, G.word, try itemAddress(g, left, d.count));
                        if (right) |r| {
                            rbase = try read(g, .ptr, try itemAddress(g, r, d.items));
                            const other = try read(g, G.word, try itemAddress(g, r, d.count));
                            try requireEqual(g, try equalLanes(g, n, other), miss.?);
                        }
                        break :count n;
                    },
                };
                if (walk) |v| if (run.op == .generated and v.walks(@intCast(run.op.generated.index))) {
                    try v.run(run.std_frames);
                    // The frame keeps the cursor: one item per visit, then the
                    // rest. A hash keeps its hash so far beside it and mixes in
                    // the item the last visit hashed.
                    const i = v.cursor;
                    if (acc) |cell| {
                        const mixing = try g.block();
                        const ready = try g.block();
                        g.end(.{ .branch = .{ .cond = try equalLanes(g, i, try g.emit(G.word, .{ .iconst = 0 })), .yes = ready, .no = mixing } });
                        g.begin(mixing);
                        try write(g, cell, try invokeKey(g, G.word, body.hash_mix, &.{ v.second, try v.hashed() }));
                        g.end(.{ .jump = .{ .to = ready } });
                        g.begin(ready);
                    }
                    const more = try g.block();
                    const done = if (acc != null) try g.block() else v.head;
                    g.end(.{ .branch = .{ .cond = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, count } } }), .yes = more, .no = done } });
                    g.begin(more);
                    const offset = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ i, try g.emit(G.word, .{ .iconst = run.stride }) } } });
                    const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, try g.emit(G.word, .{ .iconst = 1 }) } } });
                    const item = try g.emit(.ptr, .{ .ptr_add = .{ lbase, offset } });
                    const id: u32 = @intCast(run.op.generated.index);
                    if (acc) |cell| {
                        try v.itemFold(id, item, try read(g, G.word, cell), next);
                        g.begin(done);
                        try exit(g, walk, try read(g, G.word, cell));
                        return;
                    }
                    try v.item(id, item, try g.emit(.ptr, .{ .ptr_add = .{ rbase.?, offset } }), next);
                    // Only differing counts reach the miss.
                    if (run.length == .descriptor) try returnBool(g, miss.?, false, walk);
                    return;
                };
                const loop = try RunLoop.begin(g, count);
                const offset = try loop.offset(g, run.stride);
                const l = try g.emit(.ptr, .{ .ptr_add = .{ lbase, offset } });
                const r = if (rbase) |r| try g.emit(.ptr, .{ .ptr_add = .{ r, offset } }) else null;
                const result = try walkedAt(g, walk, run.op, types, checked_count, run.item, l, r, if (trace) run.std_frames else 0);
                if (miss) |block| try requireEqual(g, result, block) else try write(g, acc.?, try invokeKey(g, G.word, body.hash_mix, &.{ try read(g, G.word, acc.?), result }));
                try loop.finish(g);
                try exit(g, walk, if (acc) |cell| try read(g, G.word, cell) else try g.emit(.bool_, .{ .iconst = 1 }));
                if (miss) |block| try returnBool(g, block, false, walk);
            },
            .packed_array => |array| {
                const ty: F.ValueTypeId = .{ .source = .string, .mode = .read_view };
                const home = try reserve(g, layout(types, ty).?);
                try zeroBytes(g, home, layout(types, ty).?.bytes());
                try write(g, home, left);
                try write(g, try itemAddress(g, home, 8), try g.emit(G.word, .{ .iconst = array.bytes }));
                try exit(g, walk, try array.hash.apply(g, types, checked_count, .{ .value = .{ .type = ty, .repr = .{ .object = .{ .address = home } } } }, null, null));
            },
        }
    }

    fn fields(body: KeyBody, g: *G.Graph, types: Types, checked_count: usize, members: []const KeyMember, left: G.Value, right: ?G.Value, tag: ?usize, variant_miss: ?G.Block, walk: ?*Walk.Visit) E!void {
        const own_miss = if (right != null and members.len != 0 and variant_miss == null) try g.block() else null;
        var acc: G.Value = undefined;
        if (body.operation == .hash) {
            const start = try g.emit(G.word, .{ .iconst = tag orelse 0 });
            acc = if (tag == null) start else try invokeKey(g, G.word, body.hash_int, &.{start});
        }
        for (members) |m| {
            const l = try m.field.address(g, left);
            const stored = m.field.stored(types, body.stored);
            if (right) |other| {
                const result = try walkedAt(g, walk, m.op, types, checked_count, stored, l, try m.field.address(g, other), 0);
                try requireEqual(g, result, variant_miss orelse own_miss.?);
            } else {
                const h = try hashedAt(g, walk, m.op, types, checked_count, stored, l, acc);
                acc = try invokeKey(g, G.word, body.hash_mix, &.{ h.acc, h.child });
            }
        }
        try exit(g, walk, if (right != null) try g.emit(.bool_, .{ .iconst = 1 }) else acc);
        if (own_miss) |block| try returnBool(g, block, false, walk);
    }
};

fn returnBool(g: *G.Graph, block: G.Block, value: bool, walk: ?*Walk.Visit) E!void {
    g.begin(block);
    try exit(g, walk, try g.emit(.bool_, .{ .iconst = @intFromBool(value) }));
}

/// A recipe's result: returned, or in a walk a hash for the frame below, a
/// pass to the next frame or a mismatch out of the whole walk.
fn exit(g: *G.Graph, walk: ?*Walk.Visit, result: G.Value) E!void {
    const v = walk orelse return g.end(.{ .ret = result });
    if (v.result != null) return v.give(result);
    g.end(.{ .ret = result });
}

fn generatedChild(a: std.mem.Allocator, out: *std.ArrayList(u32), op: KeyOp) E!void {
    if (op == .generated) try out.append(a, @intCast(op.generated.index));
}

/// `own` is the hidden std calls of the run whose item this is.
fn walkedAt(g: *G.Graph, walk: ?*Walk.Visit, op: KeyOp, types: Types, checked_count: usize, stored: F.ValueTypeId, left: G.Value, right: ?G.Value, own: u32) E!G.Value {
    if (right == null) return (try hashedAt(g, walk, op, types, checked_count, stored, left, try g.emit(G.word, .{ .iconst = 0 }))).child;
    if (walk) |v| if (op == .generated and v.walks(@intCast(op.generated.index))) {
        try v.descend(@intCast(op.generated.index), left, right.?);
        return g.emit(.bool_, .{ .iconst = 1 });
    };
    // Only a call can reach a written hook.
    const link = if (op == .written or op == .generated) try Walk.linkStd(g, walk, own) else null;
    const result = try op.atStorage(g, types, checked_count, stored, left, right);
    try Walk.unlinkStd(g, link);
    return result;
}

/// A member's hash beside the hash so far. In a walk a recursive member ends
/// the visit; the frame keeps `acc` until the walk resumes here.
fn hashedAt(g: *G.Graph, walk: ?*Walk.Visit, op: KeyOp, types: Types, checked_count: usize, stored: F.ValueTypeId, at: G.Value, acc: G.Value) E!Walk.Folded {
    if (walk) |v| if (op == .generated and v.walks(@intCast(op.generated.index)))
        return v.fold(@intCast(op.generated.index), at, acc);
    return .{ .acc = acc, .child = try op.atStorage(g, types, checked_count, stored, at, null) };
}

/// Emits a counted loop whose state is private to the recipe. The induction
/// variable's use is dominated by the unsigned count test.
pub const RunLoop = struct {
    head: G.Block,
    done: G.Block,
    index: G.Value,

    pub fn begin(g: *G.Graph, count: G.Value) E!RunLoop {
        const head = try g.blockWith(&.{G.word});
        const body = try g.block();
        const done = try g.block();
        try g.jumpWith(head, &.{try g.emit(G.word, .{ .iconst = 0 })});
        g.begin(head);
        const i = g.param(head, 0);
        const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, count } } });
        g.end(.{ .branch = .{ .cond = more, .yes = body, .no = done } });
        g.begin(body);
        return .{ .head = head, .done = done, .index = i };
    }

    pub fn offset(loop: RunLoop, g: *G.Graph, stride: u32) E!G.Value {
        return g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ loop.index, try g.emit(G.word, .{ .iconst = stride }) } } });
    }

    pub fn finish(loop: RunLoop, g: *G.Graph) E!void {
        const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ loop.index, try g.emit(G.word, .{ .iconst = 1 }) } } });
        try g.jumpWith(loop.head, &.{next});
        g.begin(loop.done);
    }
};

fn requireEqual(g: *G.Graph, cond: G.Value, miss: G.Block) E!void {
    const hit = try g.block();
    g.end(.{ .branch = .{ .cond = cond, .yes = hit, .no = miss } });
    g.begin(hit);
}

fn invokeKey(g: *G.Graph, result: G.Ty, entry: G.Entry, args: []const G.Value) E!G.Value {
    return invokeKeyAt(g, result, entry, args, null);
}

fn invokeKeyAt(g: *G.Graph, result: G.Ty, entry: G.Entry, args: []const G.Value, site: ?G.Site) E!G.Value {
    return g.emit(result, .{ .call = .{ .callee = entry, .args = try g.a.dupe(G.Value, args), .site = site } });
}

pub fn equalLanes(g: *G.Graph, lhs: G.Value, rhs: G.Value) E!G.Value {
    return g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ lhs, rhs } } });
}

pub fn byteSlice(types: Types, ty: F.ValueTypeId) bool {
    return F.layout(types, ty) == .slice and declAt(types, ty.source.namedIndex().?).slice == .u8;
}

fn byteEqual(g: *G.Graph, left: G.Value, right: G.Value) E!G.Value {
    const len = try read(g, G.word, try itemAddress(g, left, 8));
    const len2 = try read(g, G.word, try itemAddress(g, right, 8));
    const done = try g.blockWith(&.{.bool_});
    const differ = try g.block();
    try requireEqual(g, try equalLanes(g, len, len2), differ);
    try g.jumpWith(done, &.{try equalByteRuns(g, try read(g, .ptr, left), try read(g, .ptr, right), len)});
    g.begin(differ);
    try g.jumpWith(done, &.{try g.emit(.bool_, .{ .iconst = 0 })});
    g.begin(done);
    return g.param(done, 0);
}

pub fn equalByteRuns(g: *G.Graph, left: G.Value, right: G.Value, len: G.Value) E!G.Value {
    const args = try g.a.dupe(G.Value, &.{ left, right, len });
    const cmp = try g.emit(signed32, .{ .runtime_call = .{ .callee = .bytes_equal, .args = args } });
    return equalLanes(g, cmp, try g.emit(signed32, .{ .iconst = 0 }));
}

test "installs refuses a value of another type with the same extent" {
    const types: Types = .{};
    const bytes: F.ValueTypeId = .{ .source = .u8x16 };
    const signed: F.ValueTypeId = .{ .source = .i8x16 };
    try std.testing.expectEqual(layout(types, bytes), layout(types, signed));
    try std.testing.expect(installs(types, bytes, bytes));
    try std.testing.expect(!installs(types, bytes, signed));
    try std.testing.expect(!readArgumentCovered(types, bytes, signed, true));
}

test "small result stores cover the words a copy reads" {
    const Source = @import("../checked.zig").Type;
    const fault: Source = .ofNamed(0);
    const mixed: Source = .ofNamed(1);
    const types: Types = .init(&.{
        .{ .name = "Fault", .fields = @constCast(&[_]Field{.{ .name = "code", .type = .u32 }}), .variants = null },
        .{ .name = "Mixed", .fields = @constCast(&[_]Field{ .{ .name = "id", .type = .u16 }, .{ .name = "a", .type = .u8 }, .{ .name = "b", .type = .u8 } }), .variants = null },
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .ptr, .ptr, .bool_ }, .result = null });
    const out: G.Value = @fromBackingInt(0);
    const flag: Value = .{ .type = .{ .source = .bool }, .repr = .{ .lane = @fromBackingInt(2) } };
    try finishResult(&g, types, .{ .source = .errorUnion(.bool, fault) }, out, flag, false, .preserve);
    const opt: Value = .{ .type = .{ .source = Source.u32.optional() }, .repr = .{ .object = .{ .address = @fromBackingInt(1) } } };
    try finishResult(&g, types, .{ .source = .errorUnion(opt.type.source, fault) }, out, opt, false, .clear);
    // In place: do not reload the two byte fields with a halfword load.
    try finishResult(&g, types, .{ .source = .errorUnion(mixed, fault) }, out, null, false, .preserve);
    g.end(.{ .ret = null });

    var loads: std.ArrayList(u8) = .empty;
    var stores: std.ArrayList(u8) = .empty;
    for (g.insts.items) |inst| switch (inst.op) {
        .load => try loads.append(arena.allocator(), g.ty(inst.result.?).bytes()),
        .store => |s| try stores.append(arena.allocator(), g.ty(s.value).bytes()),
        else => {},
    };
    try std.testing.expectEqualSlices(u8, &.{ 4, 1, 2, 1, 1 }, loads.items);
    try std.testing.expectEqualSlices(u8, &.{ 4, 1, 4, 4, 4, 4, 1 }, stores.items);
}

test "typed copies of nested scalar optionals use payload and tag lanes" {
    const types: Types = .{};
    const ty: F.ValueTypeId = .{ .source = @import("../checked.zig").Type.f32.optional().optional() };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .ptr, .ptr }, .result = null });

    const value = try snapshot(&g, types, .{ .type = ty }, @fromBackingInt(0));
    try install(&g, types, ty, @fromBackingInt(1), value);
    g.end(.{ .ret = null });

    // A dynamic source can have either tag unset. Both copies must still
    // move the payload and the two tags without widening or branching.
    const lanes_in_order = [_]G.Ty{ .f32, .bool_, .bool_, .f32, .bool_, .bool_ };
    var loads: usize = 0;
    var stores: usize = 0;
    for (g.insts.items) |inst| switch (inst.op) {
        .load => {
            try std.testing.expect(loads < lanes_in_order.len);
            try std.testing.expectEqual(lanes_in_order[loads], g.ty(inst.result.?));
            loads += 1;
        },
        .store => |s| {
            try std.testing.expect(stores < lanes_in_order.len);
            try std.testing.expectEqual(lanes_in_order[stores], g.ty(s.value));
            stores += 1;
        },
        .iconst, .ptr_add, .slot_addr => {},
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(lanes_in_order.len, loads);
    try std.testing.expectEqual(lanes_in_order.len, stores);
    try std.testing.expectEqual(@as(usize, 1), g.blocks.items.len);
}
