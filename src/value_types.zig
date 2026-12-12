//! Canonical checked value types and their target-independent shapes.

const declAt = @import("checked.zig").declAt;
const std = @import("std");
const C = @import("checked.zig");

pub const Access = enum { read, write };
pub const Ownership = enum { copy, own };

/// A structural type key. Reuse the checked type interner for leaves and for
/// the order of wrappers; the semantic constructor describes the success
/// leaf, except for places of whole objects. No target pointer type is interned.
pub const ValueTypeId = struct {
    source: C.Type,
    mode: Mode = .value,

    pub const Mode = enum(u8) {
        value,
        copy,
        read_view,
        write_view,
        read_place,
        write_place,
        read_place_leaf,
        write_place_leaf,
        write_place_success,
        callback,
        item_run,
        group_handle,
    };

    pub const Type = union(enum) {
        unit,
        data: struct { source: C.Type, ownership: Ownership },
        view: struct { source: C.Type, access: Access },
        place: struct { stored: ValueTypeId, access: Access },
        optional: ValueTypeId,
        result: struct { ok: ValueTypeId, err: ValueTypeId },
        callback: C.Type,
        item_run: C.Type,
        group_handle,
    };

    /// A read-only return origin carries any optional tags around the
    /// payload's place; the caller need not have a stored optional cell.
    pub fn readOriginMode(source: C.Type) Mode {
        return if (source.isOptional()) .read_place_leaf else .read_place;
    }

    pub fn with(v: ValueTypeId, source: C.Type) ValueTypeId {
        return .{ .source = source, .mode = v.mode };
    }

    pub fn withMode(v: ValueTypeId, mode: Mode) ValueTypeId {
        return .{ .source = v.source, .mode = mode };
    }

    /// `write_place_success` names a result whose success is a place; of a
    /// type that isn't a result (the success `try` hands on), it is that place.
    pub fn canonical(v: ValueTypeId) ValueTypeId {
        return if (v.mode == .write_place_success and !v.source.isUnion()) v.withMode(.write_place) else v;
    }

    pub fn unpack(id: ValueTypeId, types: []const C.TypeDecl) Type {
        const v = id.canonical();
        switch (v.mode) {
            .read_place, .write_place => return .{ .place = .{
                .stored = .{ .source = v.source },
                .access = if (v.mode == .read_place) .read else .write,
            } },
            .group_handle => return .group_handle,
            else => {},
        }
        const t = v.source;
        if (t.isOptional()) return .{ .optional = v.with(t.item()) };
        if (t.isUnion()) return .{ .result = .{ .ok = v.with(t.unionValue()), .err = .{ .source = t.unionError() } } };
        if (t == .void) return .unit;
        const d = declaration(types, t);
        return switch (v.mode) {
            .value, .copy => if (d != null and d.?.slice != null)
                .{ .view = .{ .source = t, .access = .read } }
            else
                .{ .data = .{ .source = t, .ownership = if (v.mode == .value and owns(types, t)) .own else .copy } },
            .read_view, .write_view => .{ .view = .{ .source = t, .access = if (v.mode == .read_view) .read else .write } },
            .read_place_leaf, .write_place_leaf => .{ .place = .{
                .stored = .{ .source = t },
                .access = if (v.mode == .read_place_leaf) .read else .write,
            } },
            .callback => .{ .callback = t },
            .item_run => .{ .item_run = if (d) |decl| decl.slice orelse t else t },
            .read_place, .write_place, .write_place_success, .group_handle => unreachable,
        };
    }

    pub fn needsDrop(v: ValueTypeId, types: []const C.TypeDecl) bool {
        return switch (v.unpack(types)) {
            .data => |d| d.ownership == .own,
            .item_run => |t| owns(types, t),
            .optional => |inner| inner.needsDrop(types),
            .result => |r| r.ok.needsDrop(types) or r.err.needsDrop(types),
            else => false,
        };
    }
};

fn declaration(types: []const C.TypeDecl, t: C.Type) ?*const C.TypeDecl {
    return if (t.namedIndex()) |i| declAt(types, i) else null;
}

fn owns(types: []const C.TypeDecl, t: C.Type) bool {
    const leaf = t.base();
    if (leaf.isUnion()) return owns(types, leaf.unionValue()) or owns(types, leaf.unionError());
    if (leaf == .string) return true;
    return if (declaration(types, leaf)) |d| d.needs_drop else false;
}

/// The address lane belongs to the lowered form rather than the checker's
/// source types. Realizing its width and classifying it at calls are separate.
pub const Lane = union(enum) { scalar: C.Type, vector: C.Type, ptr };
pub const Niche = union(enum) { none, null_ptr, zero_field: u32 };

pub const Shape = union(enum) {
    unit,
    lane: Lane,
    raw_pointer: C.Type,
    function: C.Type,
    address: ValueTypeId,
    object: C.Type,
    copy_view: C.Type,
    c_object: *const C.CRecord,
    string: enum { owned, non_owning },
    slice: C.Type,
    optional: struct { payload: ValueTypeId, niche: Niche },
    result: struct { ok: ValueTypeId, err: ValueTypeId },
    interface: C.Type,
    callback: C.Type,
    item_run: C.Type,
    group_handle,

    fn niche(shape: Shape, types: []const C.TypeDecl) Niche {
        return switch (shape) {
            // A raw pointer's optional is C's `T *`: null is absent, so wrapping a
            // null `Ptr<T>` (`ptr::nowhere()`) gives `null`.
            .string, .address, .function, .raw_pointer, .group_handle => .null_ptr,
            .object, .copy_view => |t| if (declaration(types, t).?.null_field) |f| .{ .zero_field = f } else .none,
            else => .none,
        };
    }
};

/// Children are symbolic type keys, not flattened byte layouts. The type
/// declaration supplies field order, variant arms, array length and C contract.
pub fn layout(types: []const C.TypeDecl, id: ValueTypeId) Shape {
    return switch (id.unpack(types)) {
        .unit => .unit,
        .data => |d| leafLayout(types, d.source, false, d.ownership),
        .view => |v| leafLayout(types, v.source, true, .copy),
        .place => |p| .{ .address = p.stored },
        .optional => |p| .{ .optional = .{ .payload = p, .niche = layout(types, p).niche(types) } },
        .result => |r| .{ .result = .{ .ok = r.ok, .err = r.err } },
        .callback => |f| .{ .callback = f },
        .item_run => |t| .{ .item_run = t },
        .group_handle => .group_handle,
    };
}

/// Descriptor leaf layout needs only the source type and its declared slice
/// item, so the facts producer can query it before checked declarations exist.
pub fn descriptorLayout(t: C.Type, slice_item: ?C.Type, ownership: Ownership) ?Shape {
    if (t == .string) return .{ .string = if (ownership == .own) .owned else .non_owning };
    return if (slice_item) |item| .{ .slice = item } else null;
}

/// A read view of a number, `bool` or vector is a copy of its lanes: it
/// keeps nothing of the storage it was read from.
pub fn laneView(t: C.Type) bool {
    return t.isNumber() or t == .bool or t.isLanes();
}

fn leafLayout(types: []const C.TypeDecl, t: C.Type, view: bool, ownership: Ownership) Shape {
    const d = declaration(types, t);
    if (d) |decl| std.debug.assert(!decl.generic and t != .err);
    if (descriptorLayout(t, if (d) |decl| decl.slice else null, ownership)) |shape| return shape;
    if (t.isLanes()) return .{ .lane = .{ .vector = t } };
    const decl = d orelse return .{ .lane = .{ .scalar = t } };
    if (decl.interface != null) return .{ .interface = t };
    if (decl.func != null) return .{ .function = t };
    if (decl.pointee != null or decl.c_signature != null or decl.export_fn != null) return .{ .raw_pointer = t };
    if (view) {
        if (decl.copies_view) return .{ .copy_view = t };
        return .{ .address = .{ .source = t } };
    }
    if (decl.c_record) |record| return .{ .c_object = record };
    return .{ .object = t };
}

test "optional wrappers preserve presence independently of places and views" {
    const addressed: C.Type = .ofNamed(0);
    const record: C.Type = .ofNamed(1);
    const types: []const C.TypeDecl = &.{
        .{ .name = "Addressed", .fields = &.{}, .variants = null, .needs_drop = true },
        .{ .name = "Record", .fields = &.{}, .variants = null, .copies_view = true },
    };
    const view: ValueTypeId = .{ .source = addressed.optional().optional(), .mode = .read_view };
    const outer = layout(types, view).optional;
    try std.testing.expect(outer.niche == .none);
    const inner = layout(types, outer.payload).optional;
    try std.testing.expect(inner.niche == .null_ptr);
    try std.testing.expect(layout(types, inner.payload) == .address);
    const place = layout(types, .{ .source = addressed.optional(), .mode = .write_place });
    try std.testing.expect(place == .address and place.address.source.isOptional());
    try std.testing.expect(layout(types, .{ .source = record, .mode = .read_view }) == .copy_view);
    try std.testing.expect(layout(types, .{ .source = record }) == .object);
    const opt_string: C.Type = C.Type.string.optional();
    const opt = layout(types, .{ .source = opt_string, .mode = .read_view }).optional;
    try std.testing.expect(opt.niche == .null_ptr and layout(types, opt.payload).string == .non_owning);
    try std.testing.expect(layout(types, .{ .source = C.Type.u64.optional() }).optional.niche == .none);
    const result = layout(types, .{ .source = C.Type.errorUnion(opt_string, addressed), .mode = .read_view }).result;
    try std.testing.expect(!result.ok.needsDrop(types) and result.err.needsDrop(types));
}
