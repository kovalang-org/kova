//! Immutable body facts. Consumers see occurrence keys and typed operands, not the checked tree.

const declAt = @import("checked.zig").declAt;
const std = @import("std");
const C = @import("checked.zig");
const V = @import("value_types.zig");
pub const ValueTypeId = V.ValueTypeId;
pub const layout = V.layout;

pub const OccId = enum(u32) { root, _ };
pub const BindingId = enum(u32) { _ };
pub const PlaceId = enum(u32) { _ };

/// Module-local declaration identity. Specialization supplies its interned
/// function index, which identifies the canonical substitution in this module.
pub const BodyKey = struct {
    root: Root,
    instance: u32 = template,
    lexical: ?*const Frame = null,

    pub const template = std.math.maxInt(u32);
    pub const Root = packed struct(u32) { ordinal: u31, test_: bool = false };
    pub const Frame = struct { parent: ?*const Frame, ordinal: u32 };

    pub fn nested(key: BodyKey, a: std.mem.Allocator, ordinal: u32) !BodyKey {
        const frame = try a.create(Frame);
        frame.* = .{ .parent = key.lexical, .ordinal = ordinal };
        var out = key;
        out.lexical = frame;
        return out;
    }

    pub fn hash(key: BodyKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&key.root));
        h.update(std.mem.asBytes(&key.instance));
        var rest = key.lexical;
        while (rest) |frame| : (rest = frame.parent) h.update(std.mem.asBytes(&frame.ordinal));
        return h.final();
    }

    pub fn eql(a: BodyKey, b: BodyKey) bool {
        if (@as(u32, @bitCast(a.root)) != @as(u32, @bitCast(b.root)) or a.instance != b.instance) return false;
        var left = a.lexical;
        var right = b.lexical;
        while (left != right) {
            const l = left orelse return false;
            const r = right orelse return false;
            if (l.ordinal != r.ordinal) return false;
            left = l.parent;
            right = r.parent;
        }
        return true;
    }
};

/// A home is not necessarily a place. In particular, materializing a snapshot
/// does not give it the storage identity of the value it snapshots.
pub fn TypedValue(comptime Repr: type) type {
    return struct {
        type: ValueTypeId,
        repr: Repr,
        place: ?PlaceId = null,
    };
}

pub const Signature = struct {
    formals: Range,
    result: ValueTypeId,
    result_role: enum { returned, yielded } = .returned,
    in_formal: ?u32 = null,
    convention: union(enum) { kova, indirect: C.Type, interface: u32, foreign: *const C.ExportFn } = .kova,
};

pub const Role = enum(u3) { root, binding, expression, statement, block, call, destination };

pub const Occurrence = extern struct {
    parent: OccId,
    /// Exclusive end in the original template, including any omitted children.
    end: u32,
    meta: packed struct(u32) { role: Role, value: u29 },

    // Reserve an index for untyped rows; even a body with a billion bytes of
    // checked nodes is far below this limit. Never silently truncate an ID.
    const no_value = std.math.maxInt(u29);

    pub fn init(parent: OccId, end: u32, role: Role, value: ?u32) Occurrence {
        return .{ .parent = parent, .end = end, .meta = .{ .role = role, .value = if (value) |i| @intCast(i) else no_value } };
    }

    pub fn valueIndex(row: Occurrence) ?u32 {
        return if (row.meta.value == no_value) null else row.meta.value;
    }
};

pub const Value = struct { type: ValueTypeId, place: ?PlaceId = null };
/// An operand base describes transient or unknown backing. A place base can
/// also be a path-dependent selection; its projections are not owner homes.
pub const Projection = struct {
    base: union(enum) { place: PlaceId, operand: OccId },
    step: Step,
    result: ?OccId = null,

    pub const Step = union(enum) {
        field: u32,
        variant_field: struct { variant: u32, field: u32 },
        payload,
        error_arm,
        item: OccId,
        item_any,
        indirection,
        raw_item: OccId,
    };
};

pub const Place = union(enum) {
    /// The direct home, not a path-dependent read selection.
    binding: BindingId,
    selection: BindingId,
    synthetic: Synthetic,
    projected: Projection,
};

pub const BindingOwner = struct { binding: u32, mode: ValueTypeId.Mode };
pub const OwnerHome = struct { place: PlaceId, type: ValueTypeId };
pub const Synthetic = struct {
    value: OccId,
    role: enum { pending_owner, match_subject, argument_home, item_backing, text_builder, task_result, task_argument },
};
pub const TemporaryHome = struct { site: u32, place: PlaceId };

pub const Extent = enum { caller, scope, expression, call, iterator_pass, task_group, lock, match_ };
pub const Range = struct {
    start: u32 = 0,
    len: u32 = 0,

    pub fn slice(r: Range, items: anytype) @TypeOf(items) {
        return items[r.start..][0..r.len];
    }
};

pub const Boundary = struct {
    // Adjacent words, with the ordinal in the low half of the lookup key.
    ordinal: u32 = 0,
    site: OccId,
    role: enum { binding, argument, foreign_argument, store, returned, yielded, join_input, projection, null_test },
    input: OccId,
    destination: union(enum) { binding: BindingId, place: OccId, mode: ValueTypeId.Mode, join: OccId },
    adjustment: enum { pass, copy, take, borrow, adapt_callback, unwrap, inject_optional, inject_success, inject_error, erase_interface } = .pass,
    /// For a selected binding, choose the installed home or the adapted
    /// operand (which need not have a statically known backing place).
    select: ?enum { home, operand } = null,
    write_back: bool = false,
    /// A primitive read through a place that another argument changes or frees, or an
    /// earlier `mut` one changes in the call: the checker let the call go because a
    /// primitive is copied at its turn, so a formal that would read it where it lies
    /// reads a copy made then.
    copied_at_turn: bool = false,
    /// Authorizes a call-scoped home when the operand has no place. An `in`
    /// result may borrow the original backing carried by a copied descriptor,
    /// never bytes in the argument home itself.
    materialize_argument: bool = false,
    borrow_group: ?BindingId = null,
    borrow_result: ?OccId = null,
    foreign: ?ForeignOperand = null,
    items: ?ItemAdaptation = null,

    /// Eager preparation is at the operand's acquisition point. Item
    /// transfer is at invocation; backing stays with the caller.
    pub const ItemAdaptation = union(enum) {
        snapshot: PlaceId,
        list: ListItems,
        array: struct { source: OccId, owner: ?PlaceId },
        forward: PlaceId,
    };

    pub const ListItems = struct {
        owner: PlaceId,
        backing: PlaceId,
        /// The whole List in the task record, not the parent's operand home.
        record: ?PlaceId = null,
    };

    pub const ForeignOperand = enum { value, null_pointer, pointer, snapshot_address, place_address, callback_context, items, string, counted, counted_address };
};

/// Typed acquisition instruction, independent of any release instruction.
/// The source type is recovered from the occurrence (including overlays).
pub const Storage = struct {
    place: PlaceId,
    begin: Point,
    extent: Extent,
    acquisition: Acquisition = .cell,

    pub const Acquisition = union(enum) {
        cell,
        owned_value: OccId,
        item_run: OccId,
        snapshot_backing: OccId,
        text_builder: OccId,
        error_payload: OccId,
        task_result: OccId,
        task_argument: PlaceId,
        list_backing: PlaceId,
    };
};

/// Only a checked std primitive can change an owning run through a raw
/// storage boundary. The run keeps responsibility for its remaining suffix
/// after a prefix take; the taken value has its own ordinary duty.
pub const RunEffect = struct {
    point: Point,
    run: BindingId,
    effect: union(enum) {
        adopt: BindingId,
        take_prefix: struct { traversal: OccId, index: BindingId },
    },
};

/// Component-specific transfer of backing. Join alternatives remain separate
/// Boundary rows; storage for a copied aggregate isn't backing evidence.
pub const Component = struct {
    object: OccId,
    input: OccId,
    step: union(enum) { field: u32, variant_field: struct { variant: u32, field: u32 } },
};

pub const Capture = struct {
    source: union(enum) { binding: BindingId, operand: OccId },
    role: union(enum) { iterator, lexical: BindingId, worker: u32, callee, saved_operand: u32 },
    type: ValueTypeId,
    action: enum { snapshot, share_cell, forward, take, narrow },
    uses: C.Iterate.Uses,
    delivery: enum { direct, retained_by_task, passed_to_worker } = .direct,
};

pub const CaptureSite = struct { site: OccId, entries: Range };

/// Lexical pass of an iterator call. The pass exit unwinds up to the
/// caller's retained prefix; the caller status-2 edge unwinds the prefix.
pub const IteratorPass = struct {
    site: OccId,
    call: OccId,
    scope: OccId,
    item: ?BindingId,
    index: ?BindingId,
    item_mode: ValueTypeId.Mode,
    caller: TailId,

    pub fn itemType(pass: IteratorPass, body: Body) ?ValueTypeId {
        const value_ = body.value(pass.call) orelse return null;
        return value_.type.withMode(pass.item_mode);
    }
};

pub const TaskRecord = struct {
    site: OccId,
    call: OccId,
    publication: ?OccId,
    result_home: ?PlaceId = null,
    group: BindingId,
    propagates_error: bool,

    /// Ordinal zero is the record-wide checkpoint. Argument instructions
    /// at a phase are visited in operand order, reversed for cleanup.
    pub fn argumentPoint(site: OccId, role: Point.Role, ordinal: u32) Point {
        return .{ .site = site, .role = role, .ordinal = ordinal + 1 };
    }

    pub const Outcome = enum { unstarted, group_success, group_failure, selected_failure, crossed };
    pub const Disposition = enum { uninitialized, publish, take_error, dispose };

    /// One disposition per record. Failure selection is a property of the
    /// group, not a test of a local initiation flag. A non-propagating
    /// result union publishes both arms as an ordinary value.
    pub fn disposition(record: TaskRecord, outcome: Outcome) Disposition {
        return switch (outcome) {
            .unstarted => .uninitialized,
            .group_success => if (record.publication != null) .publish else .dispose,
            .selected_failure => if (record.propagates_error) .take_error else .dispose,
            .group_failure, .crossed => .dispose,
        };
    }

    pub fn resultType(record: TaskRecord, body: Body) ?ValueTypeId {
        return if (body.value(record.call)) |v| v.type else null;
    }
};

/// Call-edge borrows separate reservation (when an operand is evaluated)
/// from simultaneous activation, and from end/write-back after invocation.
pub const CallBorrow = struct {
    reserve: Point,
    activate: Point,
    end: union(enum) { call: Point, group: BindingId, result: OccId },
    write_back: bool,
};
pub const Point = struct {
    site: OccId,
    role: @This().Role,
    ordinal: u32 = 0,

    fn order(lhs: Point, rhs: Point) std.math.Order {
        if (lhs.site != rhs.site) return std.math.order(@backingInt(lhs.site), @backingInt(rhs.site));
        if (lhs.role != rhs.role) return std.math.order(@backingInt(lhs.role), @backingInt(rhs.role));
        return std.math.order(lhs.ordinal, rhs.ordinal);
    }

    pub const Role = enum {
        entry,
        begin_expression,
        acquisition,
        expression_finish,
        call_invoke,
        call_return,
        install,
        take,
        before_replace,
        expression_end,
        scope_end,
        returned,
        failed_try,
        break_,
        continue_,
        loop_exhausted,
        iterator_returned,
        loop_backedge,
        yielded,
        resumed,
        stopped,
        present,
        absent,
        bypass,
        fatal,
        group_success,
        group_failure,
        task_enqueue,
        task_unstarted,
        task_invoked,
        task_completed,
    };
};

pub const Target = union(enum) { binding: BindingId, part: PartId, temporary: OccId, projection: PlaceId, storage: PlaceId };

pub const PartId = struct { root: PlaceId, ordinal: u32 };

/// Tracking for a store into a strict subplace. Descendant flag ordinals use
/// the root's part table and apply to the old value before the new install.
pub const PartialReplacement = struct {
    site: OccId,
    target: PlaceId,
    root: PlaceId,
    exact: ?u32,
    descendants: Range,
    rebuild_indirect: bool,
};
pub const Action = struct {
    target: Target,
    kind: enum { drop, drop_remainder, release_storage, transfer, set_live, clear_live, advance_cursor, end_storage, end_borrow, unlock, wait, cancel, publish, take_error, close },
    guard: enum { always, live } = .always,
};

pub const Cleanup = struct {
    point: Point,
    actions: Range = .{},
    /// A persistent stack of cleanup obligations. The edge unwinds [head, stop).
    head: TailId = .empty,
    stop: TailId = .empty,
    after: Range = .{},
};

pub const TailId = enum(u32) { empty, _ };
pub const Tail = struct { parent: TailId, actions: Range };

pub const TypeEdit = struct { value: u32, type: C.Type };
pub const Override = struct {
    types: []const TypeEdit = &.{},
    holes: []const Range = &.{},
};

pub const Template = struct {
    occurrences: []const Occurrence,
    /// Dense, indexed by the owning occurrence's value index.
    values: []const ValueRow,
    binding_count: u32,
    signature: Signature = .{ .formals = .{}, .result = .{ .source = .void } },
    tracked_parts: []const Parts = &.{},
    /// Sorted by site.
    replacements: []const PartialReplacement = &.{},
    replacement_parts: []const u32 = &.{},
    owners: []const BindingOwner = &.{},
    places: []const Place = &.{},
    temporary_homes: []const TemporaryHome = &.{},
    boundaries: []const Boundary = &.{},
    /// Sorted by place, preserving acquisition order for a repeated place.
    storage: []const Storage = &.{},
    run_effects: []const RunEffect = &.{},
    components: []const Component = &.{},
    capture_sites: []const CaptureSite = &.{},
    task_records: []const TaskRecord = &.{},
    iterator_passes: []const IteratorPass = &.{},
    captures: []const Capture = &.{},
    /// Sorted by (site, role, ordinal).
    points: []const Cleanup = &.{},
    /// In a stored template, consecutive offsets bound each site's point range.
    point_starts: []const u32 = &.{},
    tails: []const Tail = &.{},
    actions: []const Action = &.{},
};

/// One allocation per template. The body header and all nonempty columns
/// travel together; specialized bodies borrow the template and add edits.
const Packet = struct {
    entry: Body,
    template: Template,

    const alignment: std.mem.Alignment = blk: {
        var max_align: usize = @alignOf(Packet);
        for (@typeInfo(Template).@"struct".field_names) |name| {
            const T = @FieldType(Template, name);
            if (@typeInfo(T) == .pointer) max_align = @max(max_align, @alignOf(@typeInfo(T).pointer.child));
        }
        break :blk .fromByteUnits(max_align);
    };

    fn pack(template: Template, bytes: ?[]align(alignment.toByteUnits()) u8) usize {
        const out = if (bytes) |space| &@as(*Packet, @ptrCast(space.ptr)).template else null;
        var size: usize = @sizeOf(Packet);
        inline for (@typeInfo(Template).@"struct".field_names) |name| {
            const T = @FieldType(Template, name);
            if (comptime @typeInfo(T) == .pointer) {
                const from = @field(template, name);
                // Fill the derived column after sorting the points in the packet.
                const derived = comptime std.mem.eql(u8, name, "point_starts");
                const count = if (derived) (if (template.points.len != 0) template.occurrences.len + 1 else 0) else from.len;
                if (count != 0) {
                    const Element = @typeInfo(T).pointer.child;
                    size = std.mem.alignForward(usize, size, @alignOf(Element));
                    const len = count * @sizeOf(Element);
                    if (bytes) |space| {
                        const target = std.mem.bytesAsSlice(Element, @as([]align(@alignOf(Element)) u8, @alignCast(space[size..][0..len])));
                        if (!derived) @memcpy(target, from);
                        @field(out.?, name) = target;
                    }
                    size += len;
                } else if (out) |dst| {
                    // An empty column can still point into a reusable list.
                    @field(dst, name) = &.{};
                }
            } else if (out) |dst| @field(dst, name) = @field(template, name);
        }
        return size;
    }
};

/// A caller still needs formal modes and places when the body comes from
/// a cache or the standard library archive.
pub fn boundary(a: std.mem.Allocator, root: BodyKey.Root, values: []ValueRow, sig: Signature) !*const Body {
    const n = sig.formals.len;
    const rows = try a.alloc(Occurrence, n + 1);
    rows[0] = .init(.root, n + 1, .root, null);
    for (values, 0..) |*value, i| {
        rows[i + 1] = .init(.root, @intCast(i + 2), .binding, @intCast(i));
        value.setPlace(@fromBackingInt(@intCast(i)));
    }
    return store(a, .{ .occurrences = rows, .values = values, .binding_count = n, .signature = sig }, .{ .root = root });
}

pub fn store(a: std.mem.Allocator, template: Template, key: BodyKey) !*const Body {
    const size = Packet.pack(template, null);
    const bytes = try a.alignedAlloc(u8, Packet.alignment, size);
    const packet: *Packet = @ptrCast(bytes.ptr);
    _ = Packet.pack(template, bytes);
    std.mem.sort(Cleanup, @constCast(packet.template.points), {}, struct {
        fn less(_: void, lhs: Cleanup, rhs: Cleanup) bool {
            return lhs.point.order(rhs.point) == .lt;
        }
    }.less);
    const starts = @constCast(packet.template.point_starts);
    if (starts.len != 0) {
        var filled: usize = 0;
        for (packet.template.points, 0..) |*row, i| {
            const through = @as(usize, @backingInt(row.point.site)) + 1;
            if (through == filled) continue;
            if (through >= starts.len) @panic("internal compiler error: cleanup site outside its body");
            @memset(starts[filled..through], @intCast(i));
            filled = through;
        }
        @memset(starts[filled..], @intCast(packet.template.points.len));
    }
    std.mem.sort(PartialReplacement, @constCast(packet.template.replacements), {}, struct {
        fn less(_: void, lhs: PartialReplacement, rhs: PartialReplacement) bool {
            return @backingInt(lhs.site) < @backingInt(rhs.site);
        }
    }.less);
    std.mem.sort(Storage, @constCast(packet.template.storage), {}, struct {
        fn less(_: void, lhs: Storage, rhs: Storage) bool {
            return @backingInt(lhs.place) < @backingInt(rhs.place);
        }
    }.less);
    packet.entry = .{ .template = &packet.template, .key = key };
    return &packet.entry;
}

pub fn packetBytes(template: Template) usize {
    return Packet.pack(template, null);
}

pub const Parts = struct { root: PlaceId, paths: []const []const C.Part };

/// A template's type, mode and backing place travel together. Keep the
/// presence flag beside the mode so the place keeps its full ID width.
pub const ValueRow = struct {
    source: C.Type,
    mode: ValueTypeId.Mode = .value,
    place_id: PlaceId = @fromBackingInt(0),
    backing: enum(u8) { none, place, raw_source } = .none,

    pub fn place(row: ValueRow) ?PlaceId {
        return if (row.backing == .place) row.place_id else null;
    }

    pub fn rawSource(row: ValueRow) ?PlaceId {
        return if (row.backing == .raw_source) row.place_id else null;
    }

    pub fn setPlace(row: *ValueRow, backing: PlaceId) void {
        std.debug.assert(row.backing == .none);
        row.place_id = backing;
        row.backing = .place;
    }

    /// A raw read has source storage for immediate projections, but that
    /// storage is not a place the resulting value can borrow from.
    pub fn setRawSource(row: *ValueRow, source: PlaceId) void {
        std.debug.assert(row.backing == .none);
        row.place_id = source;
        row.backing = .raw_source;
    }
};

pub const Body = struct {
    template: *const Template,
    overlay: Override = .{},
    key: BodyKey = .{ .root = .{ .ordinal = 0 } },

    pub fn occurrence(b: Body, id: OccId) ?Occurrence {
        const i = @backingInt(id);
        if (i >= b.template.occurrences.len) return null;
        for (b.overlay.holes) |hole| {
            if (i < hole.start) break;
            if (i - hole.start < hole.len) return null;
        }
        return b.template.occurrences[i];
    }

    pub fn value(b: Body, id: OccId) ?Value {
        const meta = (b.occurrence(id) orelse return null).meta;
        const i = meta.value;
        // Test the packed sentinel directly instead of materializing a ?u32.
        if (i == Occurrence.no_value) return null;
        const row = &b.template.values[i];
        const source = if (find(TypeEdit, "value", b.overlay.types, i)) |edit| edit.type else row.source;
        var mode = row.mode;
        const place_id = row.place();
        if (mode == .read_place and source.isOptional() and b.readsOrigin(place_id)) mode = ValueTypeId.readOriginMode(source);
        return .{ .type = .{ .source = source, .mode = mode }, .place = place_id };
    }

    pub fn rawSource(b: Body, id: OccId) ?PlaceId {
        const i = (b.occurrence(id) orelse return null).valueIndex() orelse return null;
        return b.template.values[i].rawSource();
    }

    // A read-only origin formal carries presence around the payload's
    // place. The actual need not have a stored optional cell at all.
    // Normalize after specialization, including narrowed reads of it.
    noinline fn readsOrigin(b: Body, place_id: ?PlaceId) bool {
        const origin = b.formal(b.template.signature.in_formal orelse return false);
        var rest = place_id;
        while (rest) |p| switch (b.place(p)) {
            .binding, .selection => |local| return local == origin,
            .projected => |projection| {
                if (projection.step != .payload or projection.base != .place) return false;
                rest = projection.base.place;
            },
            .synthetic => return false,
        };
        return false;
    }

    pub fn binding(b: Body, id: BindingId) Value {
        return b.value(@fromBackingInt(@backingInt(id) + 1)).?;
    }

    pub fn ownerHome(b: Body, id: BindingId) ?OwnerHome {
        const key = @backingInt(id);
        const owner = find(BindingOwner, "binding", b.template.owners, key) orelse return null;
        return .{ .place = @fromBackingInt(key), .type = b.binding(id).type.withMode(owner.mode) };
    }

    /// The semantic home of a pending operand or held match subject, not an
    /// incidental home chosen by layout or register allocation.
    pub fn temporaryHome(b: Body, site: OccId) ?PlaceId {
        _ = b.occurrence(site) orelse return null;
        return (find(TemporaryHome, "site", b.template.temporary_homes, @backingInt(site)) orelse return null).place;
    }

    pub fn place(b: Body, id: PlaceId) Place {
        const index = @backingInt(id);
        const n = b.template.binding_count;
        return if (index < n) .{ .binding = @fromBackingInt(index) } else b.template.places[index - n];
    }

    pub fn placeType(b: Body, id: PlaceId, types: []const C.TypeDecl) ?C.Type {
        const p = switch (b.place(id)) {
            .binding, .selection => |local| return b.binding(local).type.source,
            .synthetic => |home| return (b.value(home.value) orelse return null).type.source,
            .projected => |p| p,
        };
        if (p.result) |site| return (b.value(site) orelse return null).type.source;
        const parent = switch (p.base) {
            .place => |base| b.placeType(base, types) orelse return null,
            .operand => |base| (b.value(base) orelse return null).type.source,
        };
        return switch (p.step) {
            .payload => if (parent.isOptional()) parent.item() else if (parent.isUnion()) parent.unionValue() else null,
            .error_arm => if (parent.isUnion()) parent.unionError() else null,
            else => blk: {
                const d = declAt(types, parent.namedIndex() orelse return null).*;
                break :blk switch (p.step) {
                    .field => |field| d.fields[field].type,
                    .variant_field => |f| d.variants.?[f.variant].fields[f.field].type,
                    .indirection, .raw_item => d.pointee,
                    .item, .item_any => if (d.array != null) d.fields[0].type else if (d.slice) |t| t else if (d.list) |l| declAt(types, d.fields[l.items].type.namedIndex() orelse return null).pointee else null,
                    else => unreachable,
                };
            },
        };
    }

    pub fn signature(b: Body, result: C.Type) Signature {
        var out = b.template.signature;
        out.result.source = result;
        return out;
    }

    pub fn formal(b: Body, ordinal: u32) BindingId {
        const formals = b.template.signature.formals;
        std.debug.assert(ordinal < formals.len);
        return @fromBackingInt(formals.start + ordinal);
    }

    pub fn partPaths(b: Body, root: PlaceId) []const []const C.Part {
        var lo: usize = 0;
        var hi = b.template.tracked_parts.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const row = b.template.tracked_parts[mid];
            if (row.root == root) return row.paths;
            if (@backingInt(row.root) < @backingInt(root)) lo = mid + 1 else hi = mid;
        }
        return &.{};
    }

    pub fn partPath(b: Body, target: PartId) []const C.Part {
        return b.partPaths(target.root)[target.ordinal];
    }

    pub fn targetPlace(b: Body, target: Target) ?PlaceId {
        return switch (target) {
            .binding => |id| @fromBackingInt(@backingInt(id)),
            .part => |id| id.root,
            .temporary => |id| b.temporaryHome(id),
            .projection, .storage => |id| id,
        };
    }

    pub fn replacementAt(b: Body, site: OccId) ?PartialReplacement {
        _ = b.occurrence(site) orelse return null;
        const rows = b.template.replacements;
        const first = lowerId(PartialReplacement, "site", rows, @backingInt(site));
        return if (first < rows.len and rows[first].site == site) rows[first] else null;
    }

    pub fn storageAt(b: Body, place_id: PlaceId) ?Storage {
        const rows = b.template.storage;
        const first = lowerId(Storage, "place", rows, @backingInt(place_id));
        for (rows[first..]) |row| {
            if (row.place != place_id) break;
            if (b.occurrence(row.begin.site) != null) return row;
        }
        return null;
    }

    fn boundaryKey(site: OccId, ordinal: u32) u64 {
        return @as(u64, @backingInt(site)) << 32 | ordinal;
    }

    pub inline fn boundaryAt(b: Body, site: OccId, ordinal: u32) ?Boundary {
        // The search returns a nullable pointer; materialize the row at its use.
        const row = b.findBoundary(site, ordinal) orelse return null;
        return row.*;
    }

    noinline fn findBoundary(b: Body, site: OccId, ordinal: u32) ?*const Boundary {
        _ = b.occurrence(site) orelse return null;
        const key = boundaryKey(site, ordinal);
        const rows = b.template.boundaries;
        var lo: usize = 0;
        var hi = rows.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const row = &rows[mid];
            const candidate = boundaryKey(row.site, row.ordinal);
            if (candidate == key) return if (b.occurrence(row.input) != null) row else null;
            if (candidate < key) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    /// The consecutive boundaries starting at ordinal zero, stopping at the
    /// first missing ordinal or omitted input, like repeated `boundaryAt` calls.
    pub fn boundaryPrefix(b: *const Body, site: OccId) BoundaryPrefix {
        const rows = b.template.boundaries;
        return .{
            .body = b,
            .site = site,
            .rest = if (b.occurrence(site) != null) rows[lowerId(Boundary, "site", rows, @backingInt(site))..] else &.{},
        };
    }

    pub const BoundaryPrefix = struct {
        body: *const Body,
        site: OccId,
        rest: []const Boundary,
        ordinal: u32 = 0,

        pub fn next(it: *BoundaryPrefix) ?Boundary {
            if (it.rest.len == 0) return null;
            const row = it.rest[0];
            if (row.site != it.site or row.ordinal != it.ordinal or it.body.occurrence(row.input) == null) return null;
            it.rest = it.rest[1..];
            it.ordinal += 1;
            return row;
        }
    };

    pub fn destinationType(b: Body, row: Boundary) ValueTypeId {
        return switch (row.destination) {
            .binding => |binding_id| if (row.select == .home) b.ownerHome(binding_id).?.type else b.binding(binding_id).type,
            .place, .join => |site| b.value(site).?.type,
            .mode => |mode| .{ .source = if (b.value(row.input)) |v| v.type.source else .void, .mode = mode },
        };
    }

    pub fn callBorrow(b: Body, site: OccId, ordinal: u32) ?CallBorrow {
        const row = b.boundaryAt(site, ordinal) orelse return null;
        if (row.role != .argument or row.adjustment != .borrow) return null;
        return .{
            .reserve = .{ .site = row.input, .role = .acquisition },
            .activate = .{ .site = site, .role = .call_invoke, .ordinal = ordinal },
            .end = if (row.borrow_group) |group|
                .{ .group = group }
            else if (row.borrow_result) |result|
                .{ .result = result }
            else
                .{ .call = .{ .site = site, .role = .call_return, .ordinal = ordinal } },
            .write_back = row.write_back,
        };
    }

    pub fn iteratorPassAt(b: Body, site: OccId) ?IteratorPass {
        _ = b.occurrence(site) orelse return null;
        for (b.template.iterator_passes) |pass| if (pass.site == site) return pass;
        return null;
    }

    /// Preserve the action IDs from the source exit while restricting it
    /// to the continuation's lexical part of the unwind.
    pub fn passExit(b: Body, pass: IteratorPass, p: Point) ?Actions {
        switch (p.role) {
            .returned, .failed_try, .iterator_returned, .stopped => {},
            else => return null,
        }
        var row = b.cleanupAt(p) orelse return null;
        const scope = b.occurrence(pass.scope) orelse return null;
        const site = @backingInt(p.site);
        if (site < @backingInt(pass.scope) or site >= scope.end) return null;
        // A nested continuation unwinds its own pass before reporting
        // status to this one. Only the nested call's status edge belongs here.
        for (b.template.iterator_passes) |nested| {
            const start = @backingInt(nested.scope);
            if (start <= @backingInt(pass.scope) or start > site) continue;
            if (b.occurrence(nested.scope)) |child| if (site < child.end) return null;
        }
        row.stop = pass.caller;
        return b.actionsOf(row);
    }

    pub fn taskRecordAt(b: Body, site: OccId) ?TaskRecord {
        _ = b.occurrence(site) orelse return null;
        for (b.template.task_records) |record| if (record.site == site) return record;
        return null;
    }

    /// A task argument or final publication place stays reserved until the
    /// matching group closes, whether or not the worker ever starts.
    pub fn taskBorrowEnd(b: Body, task: OccId, input: OccId) ?BindingId {
        const record = b.taskRecordAt(task) orelse return null;
        if (record.publication == input) return record.group;
        var entries = b.capturesAt(task) orelse return null;
        while (entries.next()) |entry| {
            if (entry.source == .operand and entry.source.operand == input and entry.uses.borrow)
                return record.group;
        }
        return null;
    }

    pub fn capturesAt(b: Body, id: OccId) ?CaptureEntries {
        _ = b.occurrence(id) orelse return null;
        for (b.template.capture_sites) |s| if (s.site == id) return .{ .body = b, .rest = s.entries.slice(b.template.captures) };
        return null;
    }

    pub const CaptureEntries = struct {
        body: Body,
        rest: []const Capture,

        pub fn next(it: *CaptureEntries) ?Capture {
            if (it.rest.len == 0) return null;
            var entry = it.rest[0];
            it.rest = it.rest[1..];
            entry.type.source = switch (entry.source) {
                .binding => |id| it.body.binding(id).type.source,
                .operand => |id| it.body.value(id).?.type.source,
            };
            return entry;
        }
    };

    pub const ActionId = struct { point: Point, position: u32 };
    pub const Actions = struct {
        body: Body,
        list: []const Action,
        point: Point,
        tail: TailId,
        stop: TailId,
        position: u32 = 0,
        after: []const Action,

        pub fn next(it: *Actions, types: []const C.TypeDecl) ?struct { ActionId, Action } {
            while (true) {
                while (it.list.len == 0) {
                    if (it.tail == it.stop) {
                        if (it.after.len == 0) return null;
                        it.list = it.after;
                        it.after = &.{};
                        break;
                    }
                    const block = it.body.template.tails[@backingInt(it.tail) - 1];
                    it.tail = block.parent;
                    it.list = block.actions.slice(it.body.template.actions);
                }
                const a = it.list[0];
                it.list = it.list[1..];
                const id: ActionId = .{ .point = it.point, .position = it.position };
                it.position += 1;
                switch (a.kind) {
                    .drop, .set_live, .clear_live => {
                        const t: ValueTypeId = switch (a.target) {
                            .binding => |local| (it.body.ownerHome(local) orelse continue).type,
                            .temporary => |site| (it.body.value(site) orelse continue).type,
                            .part => return .{ id, a },
                            .projection, .storage => |place_id| .{ .source = it.body.placeType(place_id, types) orelse return .{ id, a } },
                        };
                        if (!t.needsDrop(types)) continue;
                    },
                    else => {},
                }
                return .{ id, a };
            }
        }
    };

    pub fn actionsAt(b: Body, p: Point) ?Actions {
        return b.actionsOf(b.cleanupAt(p) orelse return null);
    }

    pub fn actionsOf(b: Body, c: Cleanup) Actions {
        return .{ .body = b, .list = c.actions.slice(b.template.actions), .point = c.point, .tail = c.head, .stop = c.stop, .after = c.after.slice(b.template.actions) };
    }

    /// Index in the packed template, not a semantic ID. Implicit empty
    /// points have no row; consumers filter specialization holes as needed.
    pub fn cleanupIndex(b: Body, p: Point) ?usize {
        const rows = b.template.points;
        const starts = b.template.point_starts;
        var from: usize = 0;
        var to = rows.len;
        if (starts.len != 0) {
            const site = @as(usize, @backingInt(p.site));
            if (site + 1 >= starts.len) return null;
            from = starts[site];
            to = starts[site + 1];
        }
        const i = from + std.sort.lowerBound(Cleanup, rows[from..to], p, struct {
            fn compare(key: Point, entry: Cleanup) std.math.Order {
                return key.order(entry.point);
            }
        }.compare);
        return if (i < to and p.order(rows[i].point) == .eq) i else null;
    }

    pub fn cleanupAt(b: Body, p: Point) ?Cleanup {
        const row = b.occurrence(p.site) orelse return null;
        if (b.cleanupIndex(p)) |i| return b.template.points[i];
        if (p.ordinal == 0 and switch (p.role) {
            .expression_end => row.meta.role == .statement,
            .scope_end => row.meta.role == .root or row.meta.role == .block,
            else => false,
        }) return .{ .point = p };
        return null;
    }
};

fn lowerId(comptime T: type, comptime field: []const u8, rows: []const T, key: u32) usize {
    return std.sort.lowerBound(T, rows, key, struct {
        fn compare(wanted: u32, row: T) std.math.Order {
            return std.math.order(wanted, @backingInt(@field(row, field)));
        }
    }.compare);
}

fn find(comptime T: type, comptime field: []const u8, rows: []const T, key: u32) ?*const T {
    var lo: usize = 0;
    var hi = rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const row = &rows[mid];
        const k = @field(row.*, field);
        if (k == key) return row;
        if (k < key) lo = mid + 1 else hi = mid;
    }
    return null;
}

/// The copier walks template edges even when a node is shared. Only changed
/// rows and holes are retained. A fresh cursor belongs to each lexical frame.
pub const Replay = struct {
    base: *const Body,
    next: u32,
    edits: std.ArrayList(TypeEdit) = .empty,
    holes: std.ArrayList(Range) = .empty,

    pub fn init(base: *const Body) Replay {
        return .{ .base = base, .next = base.template.binding_count + 1 };
    }

    pub fn take(replay: *Replay, role: Role) OccId {
        const at = replay.next;
        const row = replay.base.template.occurrences[at];
        std.debug.assert(row.meta.role == role);
        replay.next += 1;
        return @fromBackingInt(at);
    }

    pub fn edit(replay: *Replay, arena: std.mem.Allocator, id: OccId, t: C.Type) !void {
        const i = replay.base.template.occurrences[@backingInt(id)].valueIndex().?;
        if (replay.base.template.values[i].source == t) return;
        try replay.edits.append(arena, .{ .value = i, .type = t });
    }

    pub fn omit(replay: *Replay, arena: std.mem.Allocator, role: Role) !void {
        const id = replay.take(role);
        const start = @backingInt(id);
        const end = replay.base.template.occurrences[start].end;
        try replay.holes.append(arena, .{ .start = start, .len = end - start });
        replay.next = end;
    }

    /// A resolved default can collapse an arithmetic subtree to its root,
    /// including inside an aggregate. Keep the template's owning use and skip
    /// each removed child subtree before taking the next sibling's key.
    pub fn finishFold(replay: *Replay, arena: std.mem.Allocator, id: OccId) !void {
        const end = replay.base.template.occurrences[@backingInt(id)].end;
        while (replay.next < end) try replay.omit(arena, .expression);
        std.debug.assert(replay.next == end);
    }

    pub fn seal(replay: Replay, arena: std.mem.Allocator, instance: u32) !*const Body {
        std.debug.assert(replay.next == replay.base.template.occurrences.len);
        if (replay.edits.items.len == 0 and replay.holes.items.len == 0 and instance == replay.base.key.instance) return replay.base;
        // Expression results arrive from the copier after their children.
        // Canonicalize the sparse column before lookup.
        std.mem.sort(TypeEdit, replay.edits.items, {}, struct {
            fn less(_: void, a: TypeEdit, b: TypeEdit) bool {
                return a.value < b.value;
            }
        }.less);
        const copy = try arena.create(Body);
        copy.* = replay.base.*;
        copy.key.instance = instance;
        copy.overlay = .{ .types = replay.edits.items, .holes = replay.holes.items };
        return copy;
    }
};

test "empty facts columns do not retain reusable row addresses" {
    var rows: [1]Action = undefined;
    const empty = rows[0..0];
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const body = try store(arena.allocator(), .{
        .occurrences = &.{Occurrence.init(.root, 1, .root, null)},
        .values = &.{},
        .binding_count = 0,
        .actions = empty,
    }, .{ .root = .{ .ordinal = 0 } });
    try std.testing.expectEqual(@as(usize, 0), body.template.actions.len);
    try std.testing.expect(body.template.actions.ptr != empty.ptr);
}

test "cleanup expansion keeps edge order and stable action ids on a no-drop instance" {
    const site: OccId = @fromBackingInt(2);
    const binding_id: BindingId = @fromBackingInt(0);
    const owner: Target = .{ .binding = binding_id };
    const group: Target = .{ .temporary = site };
    const success: Point = .{ .site = site, .role = .group_success };
    const failure: Point = .{ .site = site, .role = .group_failure };
    const template: Template = .{
        .occurrences = &.{
            Occurrence.init(.root, 3, .root, null),
            Occurrence.init(.root, 2, .binding, 0),
            Occurrence.init(.root, 3, .statement, null),
        },
        .values = &.{.{ .source = .string, .backing = .place }},
        .binding_count = 1,
        .owners = &.{.{ .binding = 0, .mode = .value }},
        .actions = &.{
            .{ .target = group, .kind = .wait },
            .{ .target = group, .kind = .publish },
            .{ .target = group, .kind = .wait },
            .{ .target = group, .kind = .take_error },
            .{ .target = owner, .kind = .drop, .guard = .live },
            .{ .target = group, .kind = .close },
            .{ .target = group, .kind = .end_borrow },
        },
        .tails = &.{.{ .parent = .empty, .actions = .{ .start = 4, .len = 1 } }},
        .points = &.{
            .{ .point = success, .actions = .{ .start = 0, .len = 2 }, .head = @fromBackingInt(1), .after = .{ .start = 5, .len = 2 } },
            .{ .point = failure, .actions = .{ .start = 2, .len = 2 }, .head = @fromBackingInt(1), .after = .{ .start = 5, .len = 2 } },
        },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const owning = try store(arena.allocator(), template, .{ .root = .{ .ordinal = 0 } });
    var ordered = owning.actionsAt(success).?;
    for ([_]@FieldType(Action, "kind"){ .wait, .publish, .drop, .close, .end_borrow }) |kind|
        try std.testing.expectEqual(kind, ordered.next(&.{}).?[1].kind);
    try std.testing.expect(ordered.next(&.{}) == null);
    var plain = owning.*;
    plain.overlay.types = &.{.{ .value = 0, .type = .u64 }};
    var pruned = plain.actionsAt(failure).?;
    _ = pruned.next(&.{}).?;
    try std.testing.expectEqual(.take_error, pruned.next(&.{}).?[1].kind);
    const id, const close = pruned.next(&.{}).?;
    try std.testing.expectEqual(.close, close.kind);
    try std.testing.expectEqual(@as(u32, 3), id.position);

    const implicit: Point = .{ .site = site, .role = .expression_end };
    try std.testing.expect(plain.cleanupAt(implicit) != null);
    try std.testing.expect(plain.cleanupAt(.{ .site = site, .role = .group_failure, .ordinal = 1 }) == null);
    plain.overlay.holes = &.{.{ .start = @backingInt(site), .len = 1 }};
    try std.testing.expect(plain.cleanupAt(implicit) == null);
    try std.testing.expect(plain.cleanupAt(failure) == null);
}

test "nested iterator exits belong to the innermost pass" {
    const outer_scope: OccId = @fromBackingInt(2);
    const inner_site: OccId = @fromBackingInt(3);
    const inner_scope: OccId = @fromBackingInt(4);
    const ret_site: OccId = @fromBackingInt(5);
    const outer: IteratorPass = .{ .site = @fromBackingInt(1), .scope = outer_scope, .call = .root, .item = null, .index = null, .item_mode = .value, .caller = .empty };
    const inner: IteratorPass = .{ .site = inner_site, .scope = inner_scope, .call = .root, .item = null, .index = null, .item_mode = .value, .caller = @fromBackingInt(1) };
    const returned: Point = .{ .site = ret_site, .role = .returned };
    const status: Point = .{ .site = inner_site, .role = .iterator_returned };
    const template: Template = .{
        .occurrences = &.{
            Occurrence.init(.root, 6, .root, null),
            Occurrence.init(.root, 6, .statement, null),
            Occurrence.init(@fromBackingInt(1), 6, .block, null),
            Occurrence.init(outer_scope, 6, .statement, null),
            Occurrence.init(inner_site, 6, .block, null),
            Occurrence.init(inner_scope, 6, .statement, null),
        },
        .values = &.{},
        .binding_count = 0,
        .iterator_passes = &.{ outer, inner },
        .points = &.{ .{ .point = status, .head = @fromBackingInt(1) }, .{ .point = returned, .head = @fromBackingInt(2) } },
    };
    const b: Body = .{ .template = &template };
    try std.testing.expect(b.passExit(outer, returned) == null);
    try std.testing.expectEqual(inner.caller, b.passExit(inner, returned).?.stop);
    try std.testing.expectEqual(outer.caller, b.passExit(outer, status).?.stop);
}
